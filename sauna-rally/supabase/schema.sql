-- サウナスタンプラリー：サーバー側の押印判定（Supabase / PostgreSQL）
-- 端末から送られた位置をサーバーで判定し、合格したときだけスタンプを記録する。
-- ルールは index.html の RULES・judge() と campaigns.json と同じ。値を変えるときは両方そろえる。
-- ふだんのスタンプ（campaign_id が null）は位置情報だけで、1施設1つ。
-- キャンペーンのスタンプは、施設のQRで押す（require_gps=true なら位置情報も）。キャンペーンごとに1施設1つ。
-- QRの鍵は facility_keys にだけ置き、端末からは読めない。

create table if not exists public.facilities (
  id        text primary key,
  name      text not null,
  short     text not null,
  region    text not null,
  lat       double precision not null,
  lng       double precision not null,
  radius_m  integer not null default 300,
  active    boolean not null default true,  -- false：位置を確認中（スタンプを押せない）
  source    text[] not null default '{}',   -- 'bs'（ブレインスリープ設置）/ 'saucolle'（サウコレ！で紹介）
  geo       text,                           -- 座標の出どころ：bs（公式マップ）/ addr（住所の番地まで一致）/ area（町・字まで）/ checked（航空写真で確認済み）
  addr      text
);
alter table public.facilities add column if not exists source text[] not null default '{}';
alter table public.facilities add column if not exists geo text;
alter table public.facilities add column if not exists addr text;
alter table public.facilities add column if not exists pref text;
alter table public.facilities add column if not exists city text;  -- 市区町村（地図のポップアップ）  -- 都道府県（スタンプ帳を都道府県ごとに見る）
alter table public.facilities add column if not exists ig_url text; -- サウコレ！の紹介投稿

create table if not exists public.stamps (
  id          bigint generated always as identity primary key,
  user_id     uuid not null references auth.users(id) on delete cascade,
  facility_id text not null references public.facilities(id),
  stamped_at  timestamptz not null default now(),
  stamp_date  date not null default (now() at time zone 'Asia/Tokyo')::date,
  lat         double precision,
  lng         double precision,
  accuracy_m  double precision,
  distance_m  double precision,
  campaign_id text                        -- null＝ふだんのスタンプ
);
create unique index if not exists stamps_once on public.stamps (user_id, facility_id, coalesce(campaign_id, ''));

-- キャンペーン（campaigns.json と同じ値）。facilities_all=true なら全施設が対象、false なら campaign_facilities の施設
create table if not exists public.campaigns (
  id             text primary key,
  name           text not null,
  starts_at      timestamptz not null,
  ends_at        timestamptz not null,
  require_qr     boolean not null default true,
  require_gps    boolean not null default true,   -- false：QRだけで押せる（位置情報を見ない）
  facilities_all boolean not null default false
);
alter table public.campaigns add column if not exists require_gps boolean not null default true;
create table if not exists public.campaign_facilities (
  campaign_id text references public.campaigns(id),
  facility_id text references public.facilities(id),
  primary key (campaign_id, facility_id)
);

-- 施設ごとのQRの鍵（qr-keys.json と同じ値を入れる）。select ポリシーを作らないので端末からは読めない
create table if not exists public.facility_keys (
  facility_id text primary key references public.facilities(id),
  qr_key      text not null
);

-- 不合格も含めた試行ログ（不正の傾向を後から見るため）
create table if not exists public.checkin_attempts (
  id          bigint generated always as identity primary key,
  user_id     uuid,
  facility_id text,
  campaign_id text,
  at          timestamptz not null default now(),
  lat         double precision,
  lng         double precision,
  accuracy_m  double precision,
  distance_m  double precision,
  result      text not null
);

alter table public.facilities       enable row level security;
alter table public.stamps           enable row level security;
alter table public.checkin_attempts enable row level security;
alter table public.facility_keys    enable row level security;
alter table public.campaigns        enable row level security;
alter table public.campaign_facilities enable row level security;
drop policy if exists "campaigns readable" on public.campaigns;
create policy "campaigns readable" on public.campaigns for select using (true);
drop policy if exists "campaign facilities readable" on public.campaign_facilities;
create policy "campaign facilities readable" on public.campaign_facilities for select using (true);

drop policy if exists "facilities readable" on public.facilities;
create policy "facilities readable" on public.facilities for select using (true);
drop policy if exists "own stamps readable" on public.stamps;
create policy "own stamps readable" on public.stamps for select using (auth.uid() = user_id);
-- stamps / checkin_attempts への insert は stamp_checkin() 経由のみ（ポリシーを作らない）
-- 「新しいテーブルに自動でAPIの権限を付けない」設定のプロジェクトでも動くように、読む権限をはっきり付ける
grant usage on schema public to anon, authenticated;
grant select on public.facilities, public.campaigns, public.campaign_facilities to anon, authenticated;
grant select on public.stamps to authenticated;

create or replace function public.distance_m(lat1 double precision, lng1 double precision, lat2 double precision, lng2 double precision)
returns double precision language sql immutable strict as $$  -- strict：どれかが null なら null（least() が null を無視するため）
  select 2 * 6371008.8 * asin(least(1, sqrt(
    power(sin(radians(lat2 - lat1) / 2), 2) +
    cos(radians(lat1)) * cos(radians(lat2)) * power(sin(radians(lng2 - lng1) / 2), 2)
  )))
$$;

drop function if exists public.stamp_checkin(text, double precision, double precision, double precision);
drop function if exists public.stamp_checkin(text, text, double precision, double precision, double precision);
create or replace function public.stamp_checkin(p_facility text, p_campaign text, p_key text, p_lat double precision, p_lng double precision, p_accuracy double precision)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  c_max_accuracy  constant double precision := 150;
  c_grace         constant double precision := 50;
  c_daily_limit   constant integer := 10;
  c_max_speed_kmh constant double precision := 250;
  v_uid   uuid := auth.uid();
  v_f     facilities%rowtype;
  v_c     campaigns%rowtype;
  v_d     double precision;
  v_today date := (now() at time zone 'Asia/Tokyo')::date;
  v_last  stamps%rowtype;
  v_km    double precision;
  v_h     double precision;
  v_res   text;
begin
  if v_uid is null then
    return jsonb_build_object('ok', false, 'code', 'not_signed_in');
  end if;

  select * into v_f from facilities where id = p_facility and active;
  if not found then
    v_res := 'unknown_facility';
  elsif p_campaign is null and exists (select 1 from stamps where user_id = v_uid and facility_id = p_facility) then
    v_res := 'already';
  elsif p_campaign is not null and not exists (
      select 1 from campaigns c where c.id = p_campaign
        and (c.facilities_all or exists (select 1 from campaign_facilities cf where cf.campaign_id = c.id and cf.facility_id = p_facility))) then
    v_res := 'not_in_campaign';
  elsif p_campaign is not null and (select now() < starts_at or now() > ends_at from campaigns where id = p_campaign) then
    v_res := 'out_of_period';
  elsif p_campaign is not null and exists (select 1 from stamps where user_id = v_uid and facility_id = p_facility and campaign_id = p_campaign) then
    v_res := 'already';
  elsif p_campaign is not null and (select require_qr from campaigns where id = p_campaign) and coalesce(p_key, '') = '' then
    v_res := 'need_qr';
  elsif p_campaign is not null and (select require_qr from campaigns where id = p_campaign)
        and not exists (select 1 from facility_keys where facility_id = p_facility and qr_key = p_key) then
    v_res := 'bad_qr';
  elsif p_campaign is not null and not (select require_gps from campaigns where id = p_campaign) then
    -- QRだけのキャンペーン：位置は見ず、1日の上限だけ確かめる
    if (select count(*) from stamps where user_id = v_uid and stamp_date = v_today) >= c_daily_limit then
      v_res := 'daily_limit';
    else
      v_res := 'ok';
    end if;
  elsif p_accuracy is null or p_accuracy > c_max_accuracy then
    v_res := 'low_accuracy';
  else
    v_d := distance_m(p_lat, p_lng, v_f.lat, v_f.lng);
    if v_d - least(p_accuracy, c_grace) > v_f.radius_m then
      v_res := 'too_far';
    elsif (select count(*) from stamps where user_id = v_uid and stamp_date = v_today) >= c_daily_limit then
      v_res := 'daily_limit';
    else
      select * into v_last from stamps where user_id = v_uid and lat is not null order by stamped_at desc limit 1;  -- QRだけのスタンプは位置がないので除く
      if found then
        v_km := distance_m(v_last.lat, v_last.lng, p_lat, p_lng) / 1000;
        v_h  := greatest(extract(epoch from (now() - v_last.stamped_at)) / 3600, 1.0 / 60);
        if v_km > 1 and v_km / v_h > c_max_speed_kmh then
          v_res := 'too_fast';
        end if;
      end if;
      v_res := coalesce(v_res, 'ok');
    end if;
  end if;

  insert into checkin_attempts (user_id, facility_id, campaign_id, lat, lng, accuracy_m, distance_m, result)
  values (v_uid, p_facility, p_campaign, p_lat, p_lng, p_accuracy, v_d, v_res);

  if v_res = 'ok' then
    insert into stamps (user_id, facility_id, campaign_id, lat, lng, accuracy_m, distance_m)
    values (v_uid, p_facility, p_campaign, p_lat, p_lng, p_accuracy, v_d);
  end if;

  return jsonb_build_object('ok', v_res = 'ok', 'code', v_res, 'distance_m', round(coalesce(v_d, 0)));
end;
$$;

revoke all on function public.stamp_checkin(text, text, text, double precision, double precision, double precision) from public;
grant execute on function public.stamp_checkin(text, text, text, double precision, double precision, double precision) to authenticated;

-- ============ ログイン（LINE / Google）とスタンプの引き継ぎ ============
-- 最初は匿名ログイン（Anonymous sign-ins）で押せる。LINEかGoogleでログインすると、
--  1) そのアカウントがまだ使われていなければ、匿名ユーザーにそのまま紐づく（linkIdentity：user_id が変わらないので、スタンプもそのまま）
--  2) すでに別の端末でログインしたアカウントなら、そのアカウントでログインし直し、匿名のスタンプを移す（begin_merge → finish_merge）
-- stamp_checkin は匿名でも押せる（ログインは必須にしない）。景品の応募だけログインを求める（index.html）。

-- プロフィール：表示名と、キャンペーン応募に使う情報。本人だけが読み書きできる
create table if not exists public.profiles (
  user_id        uuid primary key references auth.users(id) on delete cascade,
  display_name   text check (char_length(display_name) between 1 and 20),
  full_name      text check (char_length(full_name) <= 50),
  full_name_kana text check (char_length(full_name_kana) <= 50),
  phone          text check (phone ~ '^[0-9-]{10,13}$'),
  email          text check (char_length(email) <= 120 and email like '%_@_%'),
  postal_code    text check (postal_code ~ '^[0-9]{3}-[0-9]{4}$'),
  prefecture     text check (char_length(prefecture) <= 10),
  address        text check (char_length(address) <= 120),
  building       text check (char_length(building) <= 120),
  updated_at     timestamptz not null default now()
);
alter table public.profiles enable row level security;
drop policy if exists "profiles_select_own" on public.profiles;
drop policy if exists "profiles_insert_own" on public.profiles;
drop policy if exists "profiles_update_own" on public.profiles;
create policy "profiles_select_own" on public.profiles for select to authenticated using (user_id = auth.uid());
create policy "profiles_insert_own" on public.profiles for insert to authenticated with check (user_id = auth.uid());
create policy "profiles_update_own" on public.profiles for update to authenticated using (user_id = auth.uid()) with check (user_id = auth.uid());
grant select, insert, update on public.profiles to authenticated;

create extension if not exists pgcrypto with schema extensions;

-- 引き継ぎ用の合言葉。匿名のうちに発行し、ログイン後に使う。1時間で無効。端末からは読めない
create table if not exists public.merge_tokens (
  token      text primary key,
  anon_uid   uuid not null,
  created_at timestamptz not null default now()
);
alter table public.merge_tokens enable row level security;

create or replace function public.begin_merge()
returns text
language plpgsql
security definer
set search_path = public
as $$
declare
  v_uid   uuid := auth.uid();
  v_token text;
begin
  if v_uid is null or coalesce((auth.jwt() ->> 'is_anonymous')::boolean, false) is not true then
    return null;  -- 匿名ユーザーのときだけ発行する
  end if;
  delete from merge_tokens where anon_uid = v_uid or created_at < now() - interval '1 hour';
  v_token := encode(extensions.gen_random_bytes(24), 'hex');
  insert into merge_tokens (token, anon_uid) values (v_token, v_uid);
  return v_token;
end;
$$;

create or replace function public.finish_merge(p_token text)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  v_uid  uuid := auth.uid();
  v_anon uuid;
  v_n    integer := 0;
begin
  if v_uid is null or coalesce((auth.jwt() ->> 'is_anonymous')::boolean, false) then
    return jsonb_build_object('ok', false, 'code', 'not_signed_in');
  end if;
  delete from merge_tokens where token = p_token and created_at > now() - interval '1 hour'
    returning anon_uid into v_anon;
  if v_anon is null then
    return jsonb_build_object('ok', false, 'code', 'bad_token');
  end if;
  if v_anon = v_uid then
    return jsonb_build_object('ok', true, 'code', 'same_user', 'moved', 0);
  end if;
  -- 移す元は匿名ユーザーだけ（ログイン済みのアカウントのスタンプは動かさない）
  if not exists (select 1 from auth.users where id = v_anon and is_anonymous) then
    return jsonb_build_object('ok', false, 'code', 'not_anonymous');
  end if;

  -- 同じ施設（同じキャンペーン）のスタンプが両方にあれば、先に押した方を残す
  delete from stamps t using stamps a
   where t.user_id = v_uid and a.user_id = v_anon
     and t.facility_id = a.facility_id and coalesce(t.campaign_id, '') = coalesce(a.campaign_id, '')
     and a.stamped_at < t.stamped_at;
  delete from stamps a using stamps t
   where a.user_id = v_anon and t.user_id = v_uid
     and a.facility_id = t.facility_id and coalesce(a.campaign_id, '') = coalesce(t.campaign_id, '');
  update stamps set user_id = v_uid where user_id = v_anon;
  get diagnostics v_n = row_count;
  update checkin_attempts set user_id = v_uid where user_id = v_anon;
  -- 匿名のうちに決めた表示名は、ログイン先にまだ表示名がなければ引き継ぐ
  insert into profiles (user_id, display_name)
    select v_uid, display_name from profiles where user_id = v_anon and display_name is not null
  on conflict (user_id) do update set display_name = excluded.display_name
    where profiles.display_name is null;
  delete from auth.users where id = v_anon and is_anonymous;  -- 空になった匿名ユーザーを消す
  return jsonb_build_object('ok', true, 'code', 'merged', 'moved', v_n);
end;
$$;

revoke all on function public.begin_merge() from public;
revoke all on function public.finish_merge(text) from public;
grant execute on function public.begin_merge() to authenticated;
grant execute on function public.finish_merge(text) to authenticated;
