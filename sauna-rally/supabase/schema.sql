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
  radius_m       integer not null default 1000,   -- require_gps のときの判定半径。不正防止（出回ったQRを遠くから使わせない）だけなので広め
  facilities_all boolean not null default false
);
alter table public.campaigns add column if not exists require_gps boolean not null default true;
alter table public.campaigns add column if not exists radius_m integer not null default 1000;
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
  c_daily_limit   constant integer := 5;   -- 2026-12-20 10→5
  c_max_speed_kmh constant double precision := 250;
  c_camp_max_acc  constant double precision := 1000; -- キャンペーン：館内・地下の粗い位置でも押せるように
  c_camp_grace    constant double precision := 500;
  v_radius double precision;
  v_maxacc double precision := c_max_accuracy;
  v_grace  double precision := c_grace;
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
  v_radius := v_f.radius_m;
  if p_campaign is not null then
    select * into v_c from campaigns where id = p_campaign;
    if found then v_radius := v_c.radius_m; v_maxacc := c_camp_max_acc; v_grace := c_camp_grace; end if;
  end if;

  if v_f.id is null then
    v_res := 'unknown_facility';
  elsif p_campaign is null and exists (select 1 from stamps where user_id = v_uid and facility_id = p_facility) then
    v_res := 'already';
  elsif p_campaign is not null and not exists (
      select 1 from campaigns c where c.id = p_campaign
        and (c.facilities_all or exists (select 1 from campaign_facilities cf where cf.campaign_id = c.id and cf.facility_id = p_facility))) then
    v_res := 'not_in_campaign';
  elsif p_campaign is not null and not public.is_campaign_admin(p_campaign) and (select now() < starts_at or now() > ends_at from campaigns where id = p_campaign) then
    -- そのキャンペーンの運営メンバー（is_campaign_admin）は期間外でもデモで押せる。開始前に押した分は admin_clear_test_stamps で消す
    v_res := 'out_of_period';
  elsif p_campaign is not null and coalesce((auth.jwt() ->> 'is_anonymous')::boolean, false) then
    -- 2026-12-20 キャンペーンのスタンプはログイン（LINE/Google）した人だけ。ふだんのスタンプはログインなしでも押せる
    v_res := 'login_required';
  elsif p_campaign is not null and exists (select 1 from stamps where user_id = v_uid and facility_id = p_facility and campaign_id = p_campaign) then
    v_res := 'already';
  elsif p_campaign is not null and (select require_qr from campaigns where id = p_campaign) and coalesce(p_key, '') = '' then
    v_res := 'need_qr';
  elsif p_campaign is not null and (select require_qr from campaigns where id = p_campaign)
        and not exists (select 1 from facility_keys where facility_id = p_facility and qr_key = p_key) then
    v_res := 'bad_qr';
  elsif p_campaign is not null and (public.is_campaign_admin(p_campaign) or not (select require_gps from campaigns where id = p_campaign)) then
    -- QRだけのキャンペーン、または運営メンバーのデモ：位置は見ない。1日の上限は一般の人だけ
    if not public.is_campaign_admin(p_campaign) and (select count(*) from stamps where user_id = v_uid and stamp_date = v_today) >= c_daily_limit then
      v_res := 'daily_limit';
    else
      v_res := 'ok';
    end if;
  elsif p_lat is null or p_lng is null or p_accuracy is null
        or p_lat = 'NaN' or p_lng = 'NaN' or p_accuracy = 'NaN'
        or p_lat not between -90 and 90 or p_lng not between -180 and 180 or p_accuracy < 0 then
    -- 位置が必要なのに、位置が空・正しくない（2026-12-20：空だと距離が null になり合格していた）
    v_res := 'no_location';
  elsif p_accuracy > v_maxacc then
    v_res := 'low_accuracy';
  else
    v_d := distance_m(p_lat, p_lng, v_f.lat, v_f.lng);
    if v_d - least(p_accuracy, v_grace) > v_radius then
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
  -- 手渡し特典の受け取り記録も移す（両方にあればログイン先を残す）
  delete from perk_receipts a using perk_receipts t
   where a.user_id = v_anon and t.user_id = v_uid and a.campaign_id = t.campaign_id and a.tier_n = t.tier_n;
  update perk_receipts set user_id = v_uid where user_id = v_anon;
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

-- ============ キャンペーンの景品応募（全員プレゼント・抽選） ============
-- campaigns.json の tiers と同じ値を campaign_tiers に入れる（seed.sql）。kind：
--   handout … 施設の受付で手渡し（応募なし）
--   gift    … 条件を満たして応募した全員に発送
--   lottery … 条件を満たして応募した人から抽選（winners＝当選数の目安）
-- 応募はLINE/Googleでログインしたユーザーだけ（匿名は不可）。apply_prize() 経由でだけ入る。
-- 応募者の氏名・住所・連絡先は、応募した時点のプロフィール（profiles）を prize_entries に写して残す。
-- 個人情報は本人と運営（admins）だけが読める。

alter table public.campaigns add column if not exists apply_open  boolean not null default true;  -- false：このアプリでは応募を受け付けない（仮掲載など）
alter table public.campaigns add column if not exists apply_until timestamptz;                    -- 応募の締め切り（null＝開催期間の終わり）

create table if not exists public.campaign_tiers (
  campaign_id text not null references public.campaigns(id) on delete cascade,
  n           integer not null,          -- 必要なスタンプの数
  label       text not null,
  kind        text not null check (kind in ('handout','gift','lottery')),
  winners     integer,                   -- 抽選の当選数（目安。抽選のときの初期値）
  primary key (campaign_id, n)
);
alter table public.campaign_tiers enable row level security;
drop policy if exists "campaign tiers readable" on public.campaign_tiers;
create policy "campaign tiers readable" on public.campaign_tiers for select using (true);
grant select on public.campaign_tiers to anon, authenticated;

-- 運営（応募一覧を見る・抽選する人）。2つの登録のしかた：
--   admin_members … メールアドレスで登録（Googleでログインしたときのメールと照合）。role：owner（メンバーを追加・削除できる）/ staff
--   admins        … ユーザーIDで登録（メールのないLINEアカウントなど）。owner と同じ扱い
-- 最初の owner は SQL Editor で：insert into public.admin_members (email, role) values ('<Googleのメール>', 'owner');
-- 以降は運営ページ（admin.html）の「運営メンバー」で owner が追加・削除する。
create table if not exists public.admins (
  user_id uuid primary key references auth.users(id) on delete cascade,
  note    text
);
alter table public.admins enable row level security;  -- ポリシーなし：端末からは読めない（is_admin() で確かめる）

create table if not exists public.admin_members (
  email    text primary key check (email = lower(trim(email)) and email like '%@%'),
  role     text not null default 'staff' check (role in ('owner','staff')),
  note     text,
  added_by uuid,
  added_at timestamptz not null default now(),
  campaigns text[]  -- 担当キャンペーン。null＝すべて（2026-12-20）
);
alter table public.admin_members enable row level security;  -- ポリシーなし：admin_member_list() で読む

-- いまのユーザーの運営の権限：null（運営ではない）/ 'staff' / 'owner'。メールは確認済みのものだけ照合する
create or replace function public.admin_role()
returns text
language sql
stable
security definer
set search_path = public
as $$
  select case
    when auth.uid() is null or coalesce((auth.jwt() ->> 'is_anonymous')::boolean, false) then null
    when exists (select 1 from admins where user_id = auth.uid()) then 'owner'
    else (select m.role from admin_members m join auth.users u on lower(u.email) = m.email
           where u.id = auth.uid() and u.email_confirmed_at is not null
           order by (m.role = 'owner') desc limit 1)
  end
$$;

create or replace function public.is_admin()
returns boolean
language sql
stable
security definer
set search_path = public
as $$
  select public.admin_role() is not null
$$;
revoke all on function public.admin_role() from public;
revoke all on function public.is_admin() from public;
grant execute on function public.admin_role() to authenticated;
grant execute on function public.is_admin() to authenticated;

-- 運営メンバーの一覧（運営なら見られる）
create or replace function public.admin_member_list()
returns jsonb
language plpgsql
stable
security definer
set search_path = public
as $$
begin
  if not is_admin() then return null; end if;
  return coalesce((select jsonb_agg(jsonb_build_object('email', m.email, 'role', m.role, 'note', m.note, 'added_at', m.added_at,
           'signed_in', exists (select 1 from auth.users u where lower(u.email) = m.email)) order by m.added_at)
         from admin_members m), '[]'::jsonb);
end;
$$;

-- 運営メンバーを追加・変更する（owner だけ）
create or replace function public.admin_member_add(p_email text, p_role text default 'staff', p_note text default null)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare v_email text := lower(trim(p_email));
begin
  if admin_role() is distinct from 'owner' then return jsonb_build_object('ok', false, 'code', 'not_owner'); end if;
  if v_email !~ '^[^@\s]+@[^@\s]+\.[^@\s]+$' then return jsonb_build_object('ok', false, 'code', 'bad_email'); end if;
  if p_role not in ('owner','staff') then return jsonb_build_object('ok', false, 'code', 'bad_role'); end if;
  insert into admin_members (email, role, note, added_by) values (v_email, p_role, nullif(trim(p_note), ''), auth.uid())
  on conflict (email) do update set role = excluded.role, note = coalesce(excluded.note, admin_members.note);
  return jsonb_build_object('ok', true, 'code', 'added');
end;
$$;

-- 運営メンバーを外す（owner だけ。自分自身は外せない）
create or replace function public.admin_member_remove(p_email text)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare v_email text := lower(trim(p_email));
begin
  if admin_role() is distinct from 'owner' then return jsonb_build_object('ok', false, 'code', 'not_owner'); end if;
  if v_email = (select lower(email) from auth.users where id = auth.uid()) then return jsonb_build_object('ok', false, 'code', 'self'); end if;
  delete from admin_members where email = v_email;
  return jsonb_build_object('ok', found, 'code', case when found then 'removed' else 'not_found' end);
end;
$$;
revoke all on function public.admin_member_list() from public;
revoke all on function public.admin_member_add(text, text, text) from public;
revoke all on function public.admin_member_remove(text) from public;
grant execute on function public.admin_member_list() to authenticated;
grant execute on function public.admin_member_add(text, text, text) to authenticated;
grant execute on function public.admin_member_remove(text) to authenticated;

create table if not exists public.prize_entries (
  id             bigint generated always as identity primary key,
  campaign_id    text not null references public.campaigns(id),
  tier_n         integer not null,
  user_id        uuid not null references auth.users(id) on delete cascade,
  stamps_count   integer not null,               -- 応募した時点のキャンペーンのスタンプ数
  kind           text not null,                  -- gift / lottery（応募した時点）
  full_name      text not null,
  full_name_kana text,
  postal_code    text not null,
  prefecture     text,
  address        text not null,                  -- 市区町村・番地
  building       text,
  phone          text not null,
  email          text,
  status         text not null default 'applied' check (status in ('applied','won','lost','shipped','canceled')),
  note           text,                           -- 運営のメモ
  applied_at     timestamptz not null default now(),
  drawn_at       timestamptz,
  shipped_at     timestamptz,
  survey         jsonb,                          -- 応募時のアンケート回答 {"設問ID": 答え}
  unique (campaign_id, tier_n, user_id),
  foreign key (campaign_id, tier_n) references public.campaign_tiers(campaign_id, n)
);
-- 提供同意の記録（2026-12-20）：応募したときの提供先（campaigns.config.shareTo）と同意した日時。提供先がないキャンペーンは null
alter table public.prize_entries add column if not exists consent_share_to text;
alter table public.prize_entries add column if not exists consent_at       timestamptz;
alter table public.prize_entries enable row level security;
drop policy if exists "own entries readable" on public.prize_entries;
create policy "own entries readable" on public.prize_entries for select using (auth.uid() = user_id or public.is_admin());
-- insert / update は関数経由だけ（ポリシーを作らない）
grant select on public.prize_entries to authenticated;

-- 応募する。p_tier はその特典に必要なスタンプの数
drop function if exists public.apply_prize(text, integer);
drop function if exists public.apply_prize(text, integer, jsonb);
create or replace function public.apply_prize(p_campaign text, p_tier integer, p_survey jsonb default null, p_consent boolean default null)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  v_uid uuid := auth.uid();
  v_c   campaigns%rowtype;
  v_t   campaign_tiers%rowtype;
  v_n   integer;
  v_p   jsonb;
  v_id  bigint;
  v_share text;
begin
  if v_uid is null or coalesce((auth.jwt() ->> 'is_anonymous')::boolean, false) then
    return jsonb_build_object('ok', false, 'code', 'need_login');
  end if;
  select * into v_c from campaigns where id = p_campaign;
  if not found then return jsonb_build_object('ok', false, 'code', 'unknown_campaign'); end if;
  select * into v_t from campaign_tiers where campaign_id = p_campaign and n = p_tier;
  if not found or v_t.kind not in ('gift','lottery') then return jsonb_build_object('ok', false, 'code', 'not_applicable'); end if;
  if not v_c.apply_open then return jsonb_build_object('ok', false, 'code', 'apply_closed'); end if;
  -- 2026-12-20 そのキャンペーンの運営メンバー（is_campaign_admin）は期間外でもデモで応募できる。開始前の応募は admin_clear_test_stamps で消す
  if (now() < v_c.starts_at or now() > coalesce(v_c.apply_until, v_c.ends_at)) and not public.is_campaign_admin(p_campaign) then
    return jsonb_build_object('ok', false, 'code', 'out_of_period');
  end if;
  if exists (select 1 from prize_entries where campaign_id = p_campaign and tier_n = p_tier and user_id = v_uid) then
    return jsonb_build_object('ok', false, 'code', 'already');
  end if;
  select count(*) into v_n from stamps where user_id = v_uid and campaign_id = p_campaign;
  if v_n < v_t.n then return jsonb_build_object('ok', false, 'code', 'not_enough', 'stamps', v_n); end if;

  -- 応募者情報の提供先（キャンペーン設定の shareTo）があるときは、同意（p_consent=true）がないと応募できない。
  -- 同意した日時と、そのときの提供先を応募に残す（2026-12-20）
  v_share := nullif(trim(coalesce(v_c.config->>'shareTo', '')), '');
  if v_share is not null and p_consent is not true then
    return jsonb_build_object('ok', false, 'code', 'need_consent');
  end if;

  -- プロフィール（マイページの「プロフィール編集」で入力、上の「プロフィール」の節）。お名前・電話・郵便番号・都道府県・住所が必要
  select to_jsonb(p) into v_p from profiles p where p.user_id = v_uid;
  if v_p is null or coalesce(trim(v_p->>'full_name'), '') = '' or coalesce(trim(v_p->>'postal_code'), '') = ''
     or coalesce(trim(v_p->>'prefecture'), '') = ''
     or coalesce(trim(v_p->>'address'), '') = '' or coalesce(trim(v_p->>'phone'), '') = '' then
    return jsonb_build_object('ok', false, 'code', 'need_profile');
  end if;

  insert into prize_entries (campaign_id, tier_n, user_id, stamps_count, kind, full_name, full_name_kana, postal_code, prefecture, address, building, phone, email, survey, consent_share_to, consent_at)
  values (p_campaign, p_tier, v_uid, v_n, v_t.kind, trim(v_p->>'full_name'), nullif(trim(v_p->>'full_name_kana'), ''),
          trim(v_p->>'postal_code'), trim(v_p->>'prefecture'), trim(v_p->>'address'), nullif(trim(v_p->>'building'), ''), trim(v_p->>'phone'),
          coalesce(nullif(trim(v_p->>'email'), ''), (select email from auth.users where id = v_uid)),
          case when jsonb_typeof(p_survey) = 'object' and length(p_survey::text) <= 8000 then p_survey end,
          v_share, case when v_share is not null then now() end)
  returning id into v_id;
  return jsonb_build_object('ok', true, 'code', 'applied', 'id', v_id);
end;
$$;

-- 応募を取り消す（抽選の前だけ）
create or replace function public.cancel_prize(p_campaign text, p_tier integer)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
begin
  delete from prize_entries where campaign_id = p_campaign and tier_n = p_tier and user_id = auth.uid() and status = 'applied' and drawn_at is null;
  return jsonb_build_object('ok', found, 'code', case when found then 'canceled' else 'cannot_cancel' end);
end;
$$;

-- 運営：抽選する。まだ抽選していない応募から p_winners 人を無作為に当選、残りを落選にする
create or replace function public.admin_draw(p_campaign text, p_tier integer, p_winners integer)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare v_won integer; v_lost integer;
begin
  if not is_admin() then return jsonb_build_object('ok', false, 'code', 'not_admin'); end if;
  if p_winners is null or p_winners < 0 then return jsonb_build_object('ok', false, 'code', 'bad_count'); end if;
  if not exists (select 1 from campaign_tiers where campaign_id = p_campaign and n = p_tier and kind = 'lottery') then
    return jsonb_build_object('ok', false, 'code', 'not_lottery');
  end if;
  with pick as (
    select id from prize_entries
     where campaign_id = p_campaign and tier_n = p_tier and status = 'applied'
     order by gen_random_uuid() limit p_winners
  )
  update prize_entries e set status = 'won', drawn_at = now() from pick where e.id = pick.id;
  get diagnostics v_won = row_count;
  update prize_entries set status = 'lost', drawn_at = now()
   where campaign_id = p_campaign and tier_n = p_tier and status = 'applied';
  get diagnostics v_lost = row_count;
  return jsonb_build_object('ok', true, 'code', 'drawn', 'won', v_won, 'lost', v_lost);
end;
$$;

-- 運営：抽選をやり直す（当選・落選を応募済みに戻す。発送済みは戻さない）
create or replace function public.admin_reset_draw(p_campaign text, p_tier integer)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare v_n integer;
begin
  if not is_admin() then return jsonb_build_object('ok', false, 'code', 'not_admin'); end if;
  update prize_entries set status = 'applied', drawn_at = null
   where campaign_id = p_campaign and tier_n = p_tier and status in ('won','lost');
  get diagnostics v_n = row_count;
  return jsonb_build_object('ok', true, 'code', 'reset', 'count', v_n);
end;
$$;

-- 運営：1件の状態を変える（発送済み・取り消しなど）とメモ
create or replace function public.admin_set_entry(p_id bigint, p_status text, p_note text default null)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
begin
  if not is_admin() then return jsonb_build_object('ok', false, 'code', 'not_admin'); end if;
  if p_status not in ('applied','won','lost','shipped','canceled') then return jsonb_build_object('ok', false, 'code', 'bad_status'); end if;
  update prize_entries set status = p_status, note = coalesce(p_note, note),
         shipped_at = case when p_status = 'shipped' then coalesce(shipped_at, now()) else shipped_at end
   where id = p_id;
  return jsonb_build_object('ok', found, 'code', case when found then 'updated' else 'not_found' end);
end;
$$;

revoke all on function public.apply_prize(text, integer, jsonb, boolean) from public;
revoke all on function public.cancel_prize(text, integer) from public;
revoke all on function public.admin_draw(text, integer, integer) from public;
revoke all on function public.admin_reset_draw(text, integer) from public;
revoke all on function public.admin_set_entry(bigint, text, text) from public;
grant execute on function public.apply_prize(text, integer, jsonb, boolean) to authenticated;
grant execute on function public.cancel_prize(text, integer) to authenticated;
grant execute on function public.admin_draw(text, integer, integer) to authenticated;
grant execute on function public.admin_reset_draw(text, integer) to authenticated;
grant execute on function public.admin_set_entry(bigint, text, text) to authenticated;

-- ============ キャンペーンの設定（スタンプラリー設定ページ admin.html で編集） ============
-- 2026-12-05 から、キャンペーンの正本はこのDB。campaigns.json はサーバーにつながらないとき（お試し版）の予備。
-- 画面に出す項目（補足・主催・説明・押印ラベル・カード枠数・特典の注記・バナー）は config（jsonb）にまとめる。
alter table public.campaigns add column if not exists config    jsonb not null default '{}'::jsonb;
alter table public.campaigns add column if not exists published boolean not null default true;   -- false：下書き（アプリに出さない）
alter table public.campaigns add column if not exists sort      integer not null default 0;
alter table public.campaigns add column if not exists updated_at timestamptz;

-- アプリが読むキャンペーン一覧（campaigns.json と同じ形）。p_all=true は運営だけ（下書きも含める）
create or replace function public.campaign_list(p_all boolean default false)
returns jsonb
language sql
stable
security definer
set search_path = public
as $$
  select coalesce(jsonb_agg(
    c.config
    || jsonb_build_object(
      'id', c.id, 'name', c.name,
      'start', to_char(c.starts_at at time zone 'Asia/Tokyo', 'YYYY-MM-DD"T"HH24:MI:SS"+09:00"'),
      'end',   to_char(c.ends_at   at time zone 'Asia/Tokyo', 'YYYY-MM-DD"T"HH24:MI:SS"+09:00"'),
      'checkin', case when c.require_gps then 'qr+gps' else 'qr' end,
      'radius', c.radius_m,
      'apply', c.apply_open,
      'applyUntil', case when c.apply_until is null then null else to_char(c.apply_until at time zone 'Asia/Tokyo', 'YYYY-MM-DD"T"HH24:MI:SS"+09:00"') end,
      'published', c.published, 'sort', c.sort,
      'facilities', case when c.facilities_all then to_jsonb('all'::text)
                    else coalesce((select jsonb_agg(cf.facility_id order by cf.facility_id) from campaign_facilities cf where cf.campaign_id = c.id), '[]'::jsonb) end,
      'tiers', coalesce((select jsonb_agg(jsonb_strip_nulls(jsonb_build_object('n', t.n, 'label', t.label, 'kind', t.kind, 'winners', t.winners)) order by t.n)
                         from campaign_tiers t where t.campaign_id = c.id), '[]'::jsonb)
    ) order by c.sort, c.starts_at), '[]'::jsonb)
  from campaigns c
  where c.published or (p_all and public.is_admin())
$$;
revoke all on function public.campaign_list(boolean) from public;
grant execute on function public.campaign_list(boolean) to anon, authenticated;

-- 運営：キャンペーンを作る・直す。p は campaign_list() と同じ形
create or replace function public.admin_save_campaign(p jsonb)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  v_id   text := trim(p->>'id');
  v_fac  jsonb := p->'facilities';
  v_tier jsonb;
  v_ns   integer[];
  v_bad  integer;
begin
  if not is_admin() then return jsonb_build_object('ok', false, 'code', 'not_admin'); end if;
  if v_id is null or v_id !~ '^[a-z0-9][a-z0-9-]{1,60}$' then return jsonb_build_object('ok', false, 'code', 'bad_id'); end if;
  if coalesce(trim(p->>'name'), '') = '' then return jsonb_build_object('ok', false, 'code', 'need_name'); end if;
  if (p->>'start') is null or (p->>'end') is null or (p->>'end')::timestamptz <= (p->>'start')::timestamptz then
    return jsonb_build_object('ok', false, 'code', 'bad_period');
  end if;
  select array_agg((t->>'n')::integer) into v_ns from jsonb_array_elements(coalesce(p->'tiers', '[]'::jsonb)) t;
  if exists (select 1 from jsonb_array_elements(coalesce(p->'tiers', '[]'::jsonb)) t
             where coalesce((t->>'n')::integer, 0) < 1 or coalesce(trim(t->>'label'), '') = '' or (t->>'kind') not in ('handout','gift','lottery'))
     or (select count(*) from unnest(v_ns)) <> (select count(distinct x) from unnest(v_ns) x) then
    return jsonb_build_object('ok', false, 'code', 'bad_tiers');
  end if;
  -- 応募がある特典は消せない
  select min(e.tier_n) into v_bad from prize_entries e where e.campaign_id = v_id and not (e.tier_n = any(coalesce(v_ns, '{}')));
  if v_bad is not null then return jsonb_build_object('ok', false, 'code', 'tier_has_entries', 'n', v_bad); end if;

  insert into campaigns (id, name, starts_at, ends_at, require_qr, require_gps, radius_m, facilities_all, apply_open, apply_until, config, published, sort, updated_at)
  values (v_id, trim(p->>'name'), (p->>'start')::timestamptz, (p->>'end')::timestamptz, true,
          coalesce(p->>'checkin', 'qr+gps') like '%gps%', greatest(100, coalesce((p->>'radius')::integer, 1000)),
          jsonb_typeof(v_fac) = 'string', coalesce((p->>'apply')::boolean, true), nullif(p->>'applyUntil', '')::timestamptz,
          p - array['id','name','start','end','checkin','radius','apply','applyUntil','facilities','tiers','published','sort'],
          coalesce((p->>'published')::boolean, true), coalesce((p->>'sort')::integer, 0), now())
  on conflict (id) do update set name = excluded.name, starts_at = excluded.starts_at, ends_at = excluded.ends_at,
    require_gps = excluded.require_gps, radius_m = excluded.radius_m, facilities_all = excluded.facilities_all,
    apply_open = excluded.apply_open, apply_until = excluded.apply_until, config = excluded.config,
    published = excluded.published, sort = excluded.sort, updated_at = now();

  -- 対象施設（"all" ならすべて）
  delete from campaign_facilities where campaign_id = v_id;
  if jsonb_typeof(v_fac) = 'array' then
    insert into campaign_facilities (campaign_id, facility_id)
    select distinct v_id, f from jsonb_array_elements_text(v_fac) f where exists (select 1 from facilities where id = f);
    -- QRの鍵がない施設には作る
    insert into facility_keys (facility_id, qr_key)
    select cf.facility_id, substr(translate(encode(extensions.gen_random_bytes(12), 'base64'), '+/=', 'xyz'), 1, 8)
      from campaign_facilities cf where cf.campaign_id = v_id
    on conflict (facility_id) do nothing;
  else
    insert into facility_keys (facility_id, qr_key)
    select f.id, substr(translate(encode(extensions.gen_random_bytes(12), 'base64'), '+/=', 'xyz'), 1, 8) from facilities f
    on conflict (facility_id) do nothing;
  end if;

  -- 特典
  delete from campaign_tiers t where t.campaign_id = v_id and not (t.n = any(coalesce(v_ns, '{}')));
  for v_tier in select * from jsonb_array_elements(coalesce(p->'tiers', '[]'::jsonb)) loop
    insert into campaign_tiers (campaign_id, n, label, kind, winners)
    values (v_id, (v_tier->>'n')::integer, trim(v_tier->>'label'), v_tier->>'kind', nullif(v_tier->>'winners', '')::integer)
    on conflict (campaign_id, n) do update set label = excluded.label, kind = excluded.kind, winners = excluded.winners;
  end loop;
  return jsonb_build_object('ok', true, 'code', 'saved', 'id', v_id);
end;
$$;

-- 運営：キャンペーンを消す（スタンプや応募がないときだけ。あるときは下書きに戻す）
create or replace function public.admin_delete_campaign(p_id text)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
begin
  if not is_admin() then return jsonb_build_object('ok', false, 'code', 'not_admin'); end if;
  if exists (select 1 from stamps where campaign_id = p_id) or exists (select 1 from prize_entries where campaign_id = p_id) then
    return jsonb_build_object('ok', false, 'code', 'in_use');
  end if;
  delete from campaign_tiers where campaign_id = p_id;
  delete from campaign_facilities where campaign_id = p_id;
  delete from campaigns where id = p_id;
  return jsonb_build_object('ok', found, 'code', 'deleted');
end;
$$;

-- 運営：QR POP の印刷用に、キャンペーンの対象施設のQRの鍵を読む（qr.html）
create or replace function public.admin_qr_keys(p_campaign text)
returns jsonb
language sql
stable
security definer
set search_path = public
as $$
  select case when not public.is_admin() then null else coalesce((
    select jsonb_object_agg(k.facility_id, k.qr_key) from facility_keys k
     where exists (select 1 from campaigns c where c.id = p_campaign
                    and (c.facilities_all or exists (select 1 from campaign_facilities cf where cf.campaign_id = c.id and cf.facility_id = k.facility_id)))
  ), '{}'::jsonb) end
$$;
revoke all on function public.admin_save_campaign(jsonb) from public;
revoke all on function public.admin_delete_campaign(text) from public;
revoke all on function public.admin_qr_keys(text) from public;
grant execute on function public.admin_save_campaign(jsonb) to authenticated;
grant execute on function public.admin_delete_campaign(text) to authenticated;
grant execute on function public.admin_qr_keys(text) to authenticated;

-- キャンペーンのバナー画像（Supabase Storage、公開バケット）。運営だけが置ける
insert into storage.buckets (id, name, public) values ('campaign-images', 'campaign-images', true) on conflict (id) do nothing;
drop policy if exists "campaign images admin insert" on storage.objects;
drop policy if exists "campaign images admin update" on storage.objects;
drop policy if exists "campaign images admin delete" on storage.objects;
create policy "campaign images admin insert" on storage.objects for insert to authenticated with check (bucket_id = 'campaign-images' and public.is_admin());
create policy "campaign images admin update" on storage.objects for update to authenticated using (bucket_id = 'campaign-images' and public.is_admin());
create policy "campaign images admin delete" on storage.objects for delete to authenticated using (bucket_id = 'campaign-images' and public.is_admin());

-- ダッシュボードの集計（運営だけ・件数だけ）。本番へは migrations/2026-12-05-admin-dashboard.sql
create or replace function public.admin_dashboard(p_days integer default 30)
returns jsonb
language plpgsql
stable
security definer
set search_path = public
as $$
declare
  v_days  integer := least(greatest(coalesce(p_days, 30), 7), 366);
  v_today date    := (now() at time zone 'Asia/Tokyo')::date;
  v_from  date;
begin
  if not is_admin() then return null; end if;
  v_from := v_today - (v_days - 1);
  return jsonb_build_object(
    'generated_at', now(),
    'days', v_days,
    -- アカウント（アプリを開いて押そうとした人を含む。運営のアカウントも入る）
    'users', (select jsonb_build_object(
        'total',     count(*),
        'anonymous', count(*) filter (where u.is_anonymous),
        'signed_in', count(*) filter (where not u.is_anonymous),
        'new_today', count(*) filter (where (u.created_at at time zone 'Asia/Tokyo')::date = v_today),
        'new_7d',    count(*) filter (where (u.created_at at time zone 'Asia/Tokyo')::date > v_today - 7))
      from auth.users u),
    -- 参加者＝スタンプを1つ以上押した人
    'participants', (select jsonb_build_object(
        'total',     count(*),
        'signed_in', count(*) filter (where not coalesce(u.is_anonymous, true)),
        'active_7d', count(*) filter (where p.last_date > v_today - 7),
        'active_today', count(*) filter (where p.last_date = v_today))
      from (select s.user_id, max(s.stamp_date) as last_date from stamps s group by s.user_id) p
      left join auth.users u on u.id = p.user_id),
    'stamps', (select jsonb_build_object(
        'total',    count(*),
        'regular',  count(*) filter (where s.campaign_id is null),
        'campaign', count(*) filter (where s.campaign_id is not null),
        'today',    count(*) filter (where s.stamp_date = v_today),
        'last_7d',  count(*) filter (where s.stamp_date > v_today - 7),
        'facilities', count(distinct s.facility_id))
      from stamps s),
    'facilities_total', (select count(*) from facilities where active),
    -- 日別（日本時間）：押印数・押した人・新しい参加者・新しいアカウント
    'daily', (select coalesce(jsonb_agg(jsonb_build_object(
          'd', to_char(g.d, 'YYYY-MM-DD'),
          'stamps',   coalesce(st.n, 0),
          'stampers', coalesce(st.u, 0),
          'new_participants', coalesce(np.n, 0),
          'new_users', coalesce(nu.n, 0)) order by g.d), '[]'::jsonb)
      from generate_series(v_from, v_today, interval '1 day') as g(d)
      left join (select stamp_date, count(*) n, count(distinct user_id) u from stamps where stamp_date >= v_from group by stamp_date) st on st.stamp_date = g.d::date
      left join (select f, count(*) n from (select min(stamp_date) f from stamps group by user_id) x where f >= v_from group by f) np on np.f = g.d::date
      left join (select (created_at at time zone 'Asia/Tokyo')::date c, count(*) n from auth.users where (created_at at time zone 'Asia/Tokyo')::date >= v_from group by 1) nu on nu.c = g.d::date),
    -- スタンプの数ごとの人数
    'buckets', (select jsonb_build_object(
        '1',    count(*) filter (where n = 1),
        '2-4',  count(*) filter (where n between 2 and 4),
        '5-9',  count(*) filter (where n between 5 and 9),
        '10+',  count(*) filter (where n >= 10))
      from (select count(*) n from stamps group by user_id) x),
    'campaigns', (select coalesce(jsonb_agg(jsonb_build_object(
          'id', c.id, 'name', c.name, 'published', c.published,
          'start', to_char(c.starts_at at time zone 'Asia/Tokyo', 'YYYY-MM-DD'),
          'end',   to_char(c.ends_at   at time zone 'Asia/Tokyo', 'YYYY-MM-DD'),
          'facilities', case when c.facilities_all then (select count(*) from facilities where active)
                        else (select count(*) from campaign_facilities cf where cf.campaign_id = c.id) end,
          'participants', (select count(distinct s.user_id) from stamps s where s.campaign_id = c.id),
          'stamps',       (select count(*) from stamps s where s.campaign_id = c.id),
          'entries',      (select count(*) from prize_entries e where e.campaign_id = c.id and e.status <> 'canceled'),
          'won',          (select count(*) from prize_entries e where e.campaign_id = c.id and e.status in ('won','shipped'))
        ) order by c.sort, c.starts_at), '[]'::jsonb)
      from campaigns c),
    'top_facilities', (select coalesce(jsonb_agg(jsonb_build_object('id', t.id, 'name', t.name, 'pref', t.pref, 'stamps', t.n, 'users', t.u) order by t.n desc, t.id), '[]'::jsonb) from (
        select f.id, f.name, f.pref, count(*) n, count(distinct s.user_id) u
        from stamps s join facilities f on f.id = s.facility_id
        group by f.id, f.name, f.pref order by n desc, f.id limit 20) t),
    'prefs', (select coalesce(jsonb_agg(jsonb_build_object('pref', p.pref, 'facilities', p.fac, 'stamped_facilities', p.sf, 'stamps', p.st, 'users', p.us)
          order by p.st desc, p.fac desc), '[]'::jsonb)
      from (select coalesce(f.pref, '不明') pref, count(distinct f.id) fac, count(distinct s.facility_id) sf, count(s.id) st, count(distinct s.user_id) us
            from facilities f left join stamps s on s.facility_id = f.id
            where f.active group by 1) p),
    -- 押印の試行（不合格を含む）の結果別件数（期間内）
    'attempts', (select coalesce(jsonb_object_agg(result, n), '{}'::jsonb)
      from (select result, count(*) n from checkin_attempts where (at at time zone 'Asia/Tokyo')::date >= v_from group by result) a)
  );
end;
$$;
revoke all on function public.admin_dashboard(integer) from public, anon;
grant execute on function public.admin_dashboard(integer) to authenticated;

-- ============ 施設の設定（スタンプラリー設定ページ admin.html の「施設」タブで追加・編集） ============
-- 2026-12-05 から、施設の正本はこのDB。facilities.json はサーバーにつながらないとき（お試し版）の予備で、設定ページの変更は入らない。
alter table public.facilities add column if not exists stamp      text;                          -- スタンプ画像（img/stamps/… か Storage facility-stamps のURL）
alter table public.facilities add column if not exists published  boolean not null default true; -- false：非公開（アプリに出さず、押せない）
alter table public.facilities add column if not exists created_at timestamptz default now();
alter table public.facilities add column if not exists updated_at timestamptz;

-- 都道府県 → 地方（index.html の REGIONS と同じ区分）
create or replace function public.pref_region(p_pref text)
returns text
language sql
immutable
as $$
  select case
    when p_pref = '北海道' then 'hokkaido'
    when p_pref in ('青森県','岩手県','宮城県','秋田県','山形県','福島県') then 'tohoku'
    when p_pref in ('茨城県','栃木県','群馬県','埼玉県','千葉県','東京都','神奈川県') then 'kanto'
    when p_pref in ('新潟県','富山県','石川県','福井県','山梨県','長野県','岐阜県','静岡県','愛知県') then 'chubu'
    when p_pref in ('三重県','滋賀県','京都府','大阪府','兵庫県','奈良県','和歌山県') then 'kinki'
    when p_pref in ('鳥取県','島根県','岡山県','広島県','山口県','徳島県','香川県','愛媛県','高知県') then 'chushikoku'
    when p_pref in ('福岡県','佐賀県','長崎県','熊本県','大分県','宮崎県','鹿児島県') then 'kyushu'
    when p_pref = '沖縄県' then 'okinawa'
  end
$$;

-- アプリが読む施設一覧（facilities.json と同じ形）。p_all=true は運営だけ（非公開も含める）
create or replace function public.facility_list(p_all boolean default false)
returns jsonb
language sql
stable
security definer
set search_path = public
as $$
  select coalesce(jsonb_agg(jsonb_strip_nulls(jsonb_build_object(
      'id', f.id, 'name', f.name, 'short', f.short, 'lat', f.lat, 'lng', f.lng,
      'region', f.region, 'pref', f.pref, 'city', f.city, 'radius', f.radius_m,
      'source', to_jsonb(f.source), 'geo', f.geo, 'addr', f.addr, 'ig', f.ig_url, 'stamp', f.stamp,
      'pending', case when f.active or not f.published then null else true end,
      'hidden',  case when f.published then null else true end,
      'updated', case when p_all then f.updated_at end
    )) order by f.id), '[]'::jsonb)
  from facilities f
  where f.published or (p_all and public.is_admin())
$$;
revoke all on function public.facility_list(boolean) from public;
grant execute on function public.facility_list(boolean) to anon, authenticated;

-- 運営：施設を追加する・直す。p は facility_list() と同じ形。id が空なら新しいID（f436…）を振る
create or replace function public.admin_save_facility(p jsonb)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  v_id     text := nullif(trim(coalesce(p->>'id', '')), '');
  v_name   text := trim(coalesce(p->>'name', ''));
  v_pref   text := trim(coalesce(p->>'pref', ''));
  v_region text := public.pref_region(trim(coalesce(p->>'pref', '')));
  v_lat    double precision := nullif(p->>'lat', '')::double precision;
  v_lng    double precision := nullif(p->>'lng', '')::double precision;
  v_stamp  text := nullif(trim(coalesce(p->>'stamp', '')), '');
  v_ig     text := nullif(trim(coalesce(p->>'ig', '')), '');
  v_src    text[];
begin
  if not is_admin() then return jsonb_build_object('ok', false, 'code', 'not_admin'); end if;
  if v_name = '' then return jsonb_build_object('ok', false, 'code', 'need_name'); end if;
  if v_region is null then return jsonb_build_object('ok', false, 'code', 'bad_pref'); end if;
  if v_lat is null or v_lng is null or v_lat not between 20 and 46 or v_lng not between 122 and 154 then
    return jsonb_build_object('ok', false, 'code', 'bad_latlng');
  end if;
  if v_ig is not null and v_ig !~ '^https://(www\.)?instagram\.com/' then return jsonb_build_object('ok', false, 'code', 'bad_ig'); end if;
  if v_stamp is not null and v_stamp !~ '^(img/stamps/[A-Za-z0-9_.-]+|https://[a-z0-9]+\.supabase\.co/storage/v1/object/public/facility-stamps/.+)$' then
    return jsonb_build_object('ok', false, 'code', 'bad_stamp');
  end if;
  select coalesce(array_agg(distinct s), '{}') into v_src
    from jsonb_array_elements_text(coalesce(p->'source', '[]'::jsonb)) s where s ~ '^[a-z]{1,20}$';
  if v_ig is not null and not ('saucolle' = any(v_src)) then v_src := array_append(v_src, 'saucolle'); end if;

  if v_id is null then
    -- 新しいID：いまの最大の番号＋1（同時に保存されたときのため、ロックして振る）
    lock table facilities in share row exclusive mode;
    select 'f' || lpad((coalesce(max(substring(id from '^f(\d+)$')::integer), 0) + 1)::text, 3, '0') into v_id
      from facilities where id ~ '^f\d+$';
    insert into facilities (id, name, short, region, lat, lng, radius_m, active, source, geo, addr, pref, city, ig_url, stamp, published, created_at, updated_at)
    values (v_id, v_name, coalesce(nullif(trim(p->>'short'), ''), v_name), v_region, v_lat, v_lng,
            greatest(100, coalesce(nullif(p->>'radius', '')::integer, 300)),
            not coalesce((p->>'pending')::boolean, false), v_src, coalesce(nullif(p->>'geo', ''), 'admin'),
            nullif(trim(coalesce(p->>'addr', '')), ''), v_pref, nullif(trim(coalesce(p->>'city', '')), ''), v_ig, v_stamp,
            not coalesce((p->>'hidden')::boolean, false), now(), now());
    return jsonb_build_object('ok', true, 'code', 'created', 'id', v_id);
  end if;

  update facilities set name = v_name, short = coalesce(nullif(trim(p->>'short'), ''), v_name), region = v_region,
         lat = v_lat, lng = v_lng, radius_m = greatest(100, coalesce(nullif(p->>'radius', '')::integer, radius_m)),
         active = not coalesce((p->>'pending')::boolean, false), source = v_src,
         geo = coalesce(nullif(p->>'geo', ''), geo), addr = nullif(trim(coalesce(p->>'addr', '')), ''), pref = v_pref,
         city = nullif(trim(coalesce(p->>'city', '')), ''), ig_url = v_ig, stamp = v_stamp,
         published = not coalesce((p->>'hidden')::boolean, false), updated_at = now()
   where id = v_id;
  if not found then return jsonb_build_object('ok', false, 'code', 'not_found'); end if;
  return jsonb_build_object('ok', true, 'code', 'saved', 'id', v_id);
end;
$$;

-- 運営：施設を消す（スタンプ・キャンペーン・押印の記録がないときだけ。あるときは非公開にする）
create or replace function public.admin_delete_facility(p_id text)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
begin
  if not is_admin() then return jsonb_build_object('ok', false, 'code', 'not_admin'); end if;
  if exists (select 1 from stamps where facility_id = p_id) or exists (select 1 from campaign_facilities where facility_id = p_id)
     or exists (select 1 from checkin_attempts where facility_id = p_id) then
    return jsonb_build_object('ok', false, 'code', 'in_use');
  end if;
  delete from facility_keys where facility_id = p_id;
  delete from facilities where id = p_id;
  return jsonb_build_object('ok', found, 'code', case when found then 'deleted' else 'not_found' end);
end;
$$;
revoke all on function public.admin_save_facility(jsonb) from public;
revoke all on function public.admin_delete_facility(text) from public;
grant execute on function public.admin_save_facility(jsonb) to authenticated;
grant execute on function public.admin_delete_facility(text) to authenticated;

-- 非公開の施設は押せない（stamp_checkin は active を見るので、非公開のときは active も止める）
create or replace function public.facilities_hidden_inactive()
returns trigger
language plpgsql
as $$
begin
  if not new.published then new.active := false; end if;
  return new;
end;
$$;
drop trigger if exists facilities_hidden_inactive on public.facilities;
create trigger facilities_hidden_inactive before insert or update on public.facilities
  for each row execute function public.facilities_hidden_inactive();

-- 施設のスタンプ画像（Supabase Storage、公開バケット）。運営だけが置ける
insert into storage.buckets (id, name, public) values ('facility-stamps', 'facility-stamps', true) on conflict (id) do nothing;
drop policy if exists "facility stamps admin insert" on storage.objects;
drop policy if exists "facility stamps admin update" on storage.objects;
drop policy if exists "facility stamps admin delete" on storage.objects;
create policy "facility stamps admin insert" on storage.objects for insert to authenticated with check (bucket_id = 'facility-stamps' and public.is_admin());
create policy "facility stamps admin update" on storage.objects for update to authenticated using (bucket_id = 'facility-stamps' and public.is_admin());
create policy "facility stamps admin delete" on storage.objects for delete to authenticated using (bucket_id = 'facility-stamps' and public.is_admin());


-- ============ 2026-12-15 手渡し特典の受け取り記録 ============
create table if not exists public.perk_receipts (
  campaign_id text not null references public.campaigns(id) on delete cascade,
  tier_n      integer not null,
  user_id     uuid not null references auth.users(id) on delete cascade,
  facility_id text references public.facilities(id),   -- 受け取った施設（そのキャンペーンで最後に押した施設）
  received_at timestamptz not null default now(),
  primary key (campaign_id, tier_n, user_id)
);
alter table public.perk_receipts enable row level security;
drop policy if exists "own perks readable" on public.perk_receipts;
create policy "own perks readable" on public.perk_receipts for select using (auth.uid() = user_id or public.is_admin());
grant select on public.perk_receipts to authenticated;

-- 受付で「受け取り済み」にする（スタッフが参加者の画面で押す）。匿名でもよい（スタンプは匿名でも押せるため）
create or replace function public.claim_perk(p_campaign text, p_tier integer)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  v_uid uuid := auth.uid();
  v_t   campaign_tiers%rowtype;
  v_n   integer;
  v_fac text;
  v_at  timestamptz;
begin
  if v_uid is null then return jsonb_build_object('ok', false, 'code', 'not_signed_in'); end if;
  select * into v_t from campaign_tiers where campaign_id = p_campaign and n = p_tier;
  if not found or v_t.kind <> 'handout' then return jsonb_build_object('ok', false, 'code', 'not_applicable'); end if;
  select received_at into v_at from perk_receipts where campaign_id = p_campaign and tier_n = p_tier and user_id = v_uid;
  if v_at is not null then return jsonb_build_object('ok', true, 'code', 'already', 'received_at', v_at); end if;
  select count(*) into v_n from stamps where user_id = v_uid and campaign_id = p_campaign;
  if v_n < v_t.n then return jsonb_build_object('ok', false, 'code', 'not_enough', 'stamps', v_n); end if;
  select facility_id into v_fac from stamps where user_id = v_uid and campaign_id = p_campaign order by stamped_at desc limit 1;
  insert into perk_receipts (campaign_id, tier_n, user_id, facility_id) values (p_campaign, p_tier, v_uid, v_fac)
  returning received_at into v_at;
  return jsonb_build_object('ok', true, 'code', 'received', 'received_at', v_at);
end;
$$;
revoke all on function public.claim_perk(text, integer) from public;
grant execute on function public.claim_perk(text, integer) to authenticated;

-- 運営：受け取りの一覧（個人情報は返さない。参加者は番号だけ）
create or replace function public.admin_perk_list(p_campaign text)
returns jsonb
language sql
stable
security definer
set search_path = public
as $$
  select case when not public.is_admin() then null else coalesce((
    select jsonb_agg(jsonb_build_object('tier_n', r.tier_n, 'facility_id', r.facility_id, 'facility', f.name, 'pref', f.pref,
             'received_at', r.received_at, 'user', left(r.user_id::text, 8)) order by r.received_at desc)
      from perk_receipts r left join facilities f on f.id = r.facility_id
     where r.campaign_id = p_campaign), '[]'::jsonb) end
$$;
revoke all on function public.admin_perk_list(text) from public;
grant execute on function public.admin_perk_list(text) to authenticated;


-- ============ 3) キャンペーン別の内訳（ダッシュボード） ============
-- 運営だけ。日別（開始日〜終了日か今日の早い方）・施設別（対象施設すべて、0件も含む）・特典の到達人数。件数だけ返す
create or replace function public.admin_campaign_stats(p_campaign text)
returns jsonb
language plpgsql
stable
security definer
set search_path = public
as $$
declare
  v_c     campaigns%rowtype;
  v_today date := (now() at time zone 'Asia/Tokyo')::date;
  v_from  date;
  v_to    date;
begin
  if not is_admin() then return null; end if;
  select * into v_c from campaigns where id = p_campaign;
  if not found then return jsonb_build_object('error', 'unknown_campaign'); end if;
  v_from := (v_c.starts_at at time zone 'Asia/Tokyo')::date;
  v_to   := least((v_c.ends_at at time zone 'Asia/Tokyo')::date, v_today);
  -- 開始前のときも、押印があれば（テスト等）その日から出す
  v_from := least(v_from, coalesce((select min(stamp_date) from stamps where campaign_id = p_campaign), v_from));
  v_to   := greatest(v_to, coalesce((select max(stamp_date) from stamps where campaign_id = p_campaign), v_to));
  if v_to < v_from then v_to := v_from; end if;
  if v_to - v_from > 400 then v_from := v_to - 400; end if;
  return jsonb_build_object(
    'generated_at', now(),
    'id', v_c.id, 'name', v_c.name,
    'start', to_char(v_c.starts_at at time zone 'Asia/Tokyo', 'YYYY-MM-DD'),
    'end',   to_char(v_c.ends_at   at time zone 'Asia/Tokyo', 'YYYY-MM-DD'),
    'totals', (select jsonb_build_object(
        'stamps', count(*),
        'participants', count(distinct s.user_id),
        'signed_in', count(distinct s.user_id) filter (where not coalesce(u.is_anonymous, true)),
        'stamped_facilities', count(distinct s.facility_id),
        'facilities', case when v_c.facilities_all then (select count(*) from facilities where active)
                      else (select count(*) from campaign_facilities cf where cf.campaign_id = v_c.id) end)
      from stamps s left join auth.users u on u.id = s.user_id where s.campaign_id = p_campaign),
    'daily', (select coalesce(jsonb_agg(jsonb_build_object(
          'd', to_char(g.d, 'YYYY-MM-DD'),
          'stamps', coalesce(st.n, 0), 'participants', coalesce(st.u, 0), 'new_participants', coalesce(np.n, 0)) order by g.d), '[]'::jsonb)
      from generate_series(v_from, v_to, interval '1 day') g(d)
      left join (select stamp_date, count(*) n, count(distinct user_id) u from stamps where campaign_id = p_campaign group by stamp_date) st on st.stamp_date = g.d::date
      left join (select f, count(*) n from (select min(stamp_date) f from stamps where campaign_id = p_campaign group by user_id) x group by f) np on np.f = g.d::date),
    'facilities', (select coalesce(jsonb_agg(jsonb_build_object('id', f.id, 'name', f.name, 'pref', f.pref, 'city', f.city,
          'stamps', coalesce(x.n, 0), 'participants', coalesce(x.u, 0), 'perks', coalesce(pr.n, 0)) order by coalesce(x.n, 0) desc, f.id), '[]'::jsonb)
      from facilities f
      left join (select facility_id, count(*) n, count(distinct user_id) u from stamps where campaign_id = p_campaign group by facility_id) x on x.facility_id = f.id
      left join (select facility_id, count(*) n from perk_receipts where campaign_id = p_campaign group by facility_id) pr on pr.facility_id = f.id
      where (v_c.facilities_all and f.active) or exists (select 1 from campaign_facilities cf where cf.campaign_id = v_c.id and cf.facility_id = f.id)
         or x.n is not null),
    'tiers', (select coalesce(jsonb_agg(jsonb_build_object('n', t.n, 'label', t.label, 'kind', t.kind,
          'reached', (select count(*) from (select user_id from stamps where campaign_id = p_campaign group by user_id having count(*) >= t.n) r),
          'perks',   (select count(*) from perk_receipts p where p.campaign_id = p_campaign and p.tier_n = t.n),
          'entries', (select count(*) from prize_entries e where e.campaign_id = p_campaign and e.tier_n = t.n and e.status <> 'canceled'),
          'won',     (select count(*) from prize_entries e where e.campaign_id = p_campaign and e.tier_n = t.n and e.status in ('won','shipped'))) order by t.n), '[]'::jsonb)
      from campaign_tiers t where t.campaign_id = p_campaign)
  );
end;
$$;
revoke all on function public.admin_campaign_stats(text) from public, anon;
grant execute on function public.admin_campaign_stats(text) to authenticated;

-- 運営：開始前に押したテストのスタンプ（と受け取り記録・試行ログ）を消す
create or replace function public.admin_clear_test_stamps(p_campaign text)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  v_start timestamptz;
  v_s integer; v_p integer;
begin
  if not is_admin() then return jsonb_build_object('ok', false, 'code', 'not_admin'); end if;
  select starts_at into v_start from campaigns where id = p_campaign;
  if v_start is null then return jsonb_build_object('ok', false, 'code', 'unknown_campaign'); end if;
  delete from stamps where campaign_id = p_campaign and stamped_at < v_start;
  get diagnostics v_s = row_count;
  delete from perk_receipts where campaign_id = p_campaign and received_at < v_start;
  get diagnostics v_p = row_count;
  delete from checkin_attempts where campaign_id = p_campaign and at < v_start;
  return jsonb_build_object('ok', true, 'stamps', v_s, 'perks', v_p);
end;
$$;
revoke all on function public.admin_clear_test_stamps(text) from public, anon;
grant execute on function public.admin_clear_test_stamps(text) to authenticated;

-- 2026-12-20 キャンペーンごとの運営メンバー（admin_members.campaigns）
-- いまのユーザーが、そのキャンペーンの運営メンバーか
create or replace function public.is_campaign_admin(p_campaign text)
returns boolean
language sql
stable
security definer
set search_path = public
as $$
  select case
    when public.admin_role() is null then false
    when public.admin_role() = 'owner' then true
    else exists (select 1 from admin_members m join auth.users u on lower(u.email) = m.email
                  where u.id = auth.uid() and u.email_confirmed_at is not null
                    and (m.campaigns is null or p_campaign = any (m.campaigns)))
  end
$$;
revoke all on function public.is_campaign_admin(text) from public;
grant execute on function public.is_campaign_admin(text) to authenticated;

-- アプリ用：いまのユーザーが運営を担当するキャンペーン（運営でなければ null、すべてなら {"all":true}）
create or replace function public.my_admin_campaigns()
returns jsonb
language sql
stable
security definer
set search_path = public
as $$
  select case
    when public.admin_role() is null then null
    when public.admin_role() = 'owner' then jsonb_build_object('all', true, 'ids', '[]'::jsonb)
    else (select jsonb_build_object('all', m.campaigns is null, 'ids', to_jsonb(coalesce(m.campaigns, '{}'::text[])))
            from admin_members m join auth.users u on lower(u.email) = m.email
           where u.id = auth.uid() and u.email_confirmed_at is not null limit 1)
  end
$$;
revoke all on function public.my_admin_campaigns() from public;
grant execute on function public.my_admin_campaigns() to authenticated;

-- 運営メンバーの一覧に担当キャンペーンを足す
create or replace function public.admin_member_list()
returns jsonb
language plpgsql
stable
security definer
set search_path = public
as $$
begin
  if not is_admin() then return null; end if;
  return coalesce((select jsonb_agg(jsonb_build_object('email', m.email, 'role', m.role, 'note', m.note, 'added_at', m.added_at,
           'campaigns', to_jsonb(m.campaigns),
           'signed_in', exists (select 1 from auth.users u where lower(u.email) = m.email)) order by m.added_at)
         from admin_members m), '[]'::jsonb);
end;
$$;

-- 担当キャンペーンを決める（owner だけ）。p_campaigns が null ならすべて
create or replace function public.admin_member_set_campaigns(p_email text, p_campaigns text[])
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
begin
  if admin_role() is distinct from 'owner' then return jsonb_build_object('ok', false, 'code', 'not_owner'); end if;
  update admin_members set campaigns = p_campaigns where email = lower(trim(p_email));
  return jsonb_build_object('ok', found, 'code', case when found then 'saved' else 'not_found' end);
end;
$$;
revoke all on function public.admin_member_set_campaigns(text, text[]) from public, anon;
grant execute on function public.admin_member_set_campaigns(text, text[]) to authenticated;



-- ============ 2026-12-20 運営メンバーの権限をキャンペーン単位に ============
-- 担当キャンペーンが決まっている運営メンバー（admin_members.campaigns が null でない staff）は、設定ページでも担当キャンペーンだけを扱える：
--   キャンペーンの一覧・編集・削除、景品の応募（個人情報）・抽選・CSV、手渡し特典の受け取り、キャンペーン別の集計、QRの鍵、テストのスタンプの削除。
-- 全体のダッシュボード・施設の編集・運営メンバーの一覧・新しいキャンペーンの作成は「全体の運営」（管理者 owner と、担当が null＝すべての staff）だけ。
-- 本番へは migrations/2026-12-20-admin-campaign-scope.sql（この節と同じ内容）

-- 全体の運営か（owner、または担当キャンペーンが null の staff）
create or replace function public.is_full_admin()
returns boolean
language sql
stable
security definer
set search_path = public
as $$
  select case
    when public.admin_role() is null then false
    when public.admin_role() = 'owner' then true
    else exists (select 1 from admin_members m join auth.users u on lower(u.email) = m.email
                  where u.id = auth.uid() and u.email_confirmed_at is not null and m.campaigns is null)
  end
$$;
revoke all on function public.is_full_admin() from public, anon;
grant execute on function public.is_full_admin() to authenticated;

create or replace function public.campaign_list(p_all boolean default false)
returns jsonb
language sql
stable
security definer
set search_path = public
as $$
  select coalesce(jsonb_agg(
    c.config
    || jsonb_build_object(
      'id', c.id, 'name', c.name,
      'start', to_char(c.starts_at at time zone 'Asia/Tokyo', 'YYYY-MM-DD"T"HH24:MI:SS"+09:00"'),
      'end',   to_char(c.ends_at   at time zone 'Asia/Tokyo', 'YYYY-MM-DD"T"HH24:MI:SS"+09:00"'),
      'checkin', case when c.require_gps then 'qr+gps' else 'qr' end,
      'radius', c.radius_m,
      'apply', c.apply_open,
      'applyUntil', case when c.apply_until is null then null else to_char(c.apply_until at time zone 'Asia/Tokyo', 'YYYY-MM-DD"T"HH24:MI:SS"+09:00"') end,
      'published', c.published, 'sort', c.sort,
      'facilities', case when c.facilities_all then to_jsonb('all'::text)
                    else coalesce((select jsonb_agg(cf.facility_id order by cf.facility_id) from campaign_facilities cf where cf.campaign_id = c.id), '[]'::jsonb) end,
      'tiers', coalesce((select jsonb_agg(jsonb_strip_nulls(jsonb_build_object('n', t.n, 'label', t.label, 'kind', t.kind, 'winners', t.winners)) order by t.n)
                         from campaign_tiers t where t.campaign_id = c.id), '[]'::jsonb)
    ) order by c.sort, c.starts_at), '[]'::jsonb)
  from campaigns c
  -- p_all（設定ページ・QR印刷）：運営は担当のキャンペーンだけ（下書きも含む）。それ以外はアプリと同じ公開分
  where case when p_all and public.is_admin() then public.is_campaign_admin(c.id) else c.published end
$$;

drop policy if exists "own entries readable" on public.prize_entries;
create policy "own entries readable" on public.prize_entries for select using (auth.uid() = user_id or public.is_campaign_admin(campaign_id));
drop policy if exists "own perks readable" on public.perk_receipts;
create policy "own perks readable" on public.perk_receipts for select using (auth.uid() = user_id or public.is_campaign_admin(campaign_id));

create or replace function public.admin_draw(p_campaign text, p_tier integer, p_winners integer)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare v_won integer; v_lost integer;
begin
  if not is_campaign_admin(p_campaign) then return jsonb_build_object('ok', false, 'code', 'not_admin'); end if;
  if p_winners is null or p_winners < 0 then return jsonb_build_object('ok', false, 'code', 'bad_count'); end if;
  if not exists (select 1 from campaign_tiers where campaign_id = p_campaign and n = p_tier and kind = 'lottery') then
    return jsonb_build_object('ok', false, 'code', 'not_lottery');
  end if;
  with pick as (
    select id from prize_entries
     where campaign_id = p_campaign and tier_n = p_tier and status = 'applied'
     order by gen_random_uuid() limit p_winners
  )
  update prize_entries e set status = 'won', drawn_at = now() from pick where e.id = pick.id;
  get diagnostics v_won = row_count;
  update prize_entries set status = 'lost', drawn_at = now()
   where campaign_id = p_campaign and tier_n = p_tier and status = 'applied';
  get diagnostics v_lost = row_count;
  return jsonb_build_object('ok', true, 'code', 'drawn', 'won', v_won, 'lost', v_lost);
end;
$$;

create or replace function public.admin_reset_draw(p_campaign text, p_tier integer)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare v_n integer;
begin
  if not is_campaign_admin(p_campaign) then return jsonb_build_object('ok', false, 'code', 'not_admin'); end if;
  update prize_entries set status = 'applied', drawn_at = null
   where campaign_id = p_campaign and tier_n = p_tier and status in ('won','lost');
  get diagnostics v_n = row_count;
  return jsonb_build_object('ok', true, 'code', 'reset', 'count', v_n);
end;
$$;

create or replace function public.admin_set_entry(p_id bigint, p_status text, p_note text default null)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
begin
  if not is_campaign_admin((select campaign_id from prize_entries where id = p_id)) then return jsonb_build_object('ok', false, 'code', 'not_admin'); end if;
  if p_status not in ('applied','won','lost','shipped','canceled') then return jsonb_build_object('ok', false, 'code', 'bad_status'); end if;
  update prize_entries set status = p_status, note = coalesce(p_note, note),
         shipped_at = case when p_status = 'shipped' then coalesce(shipped_at, now()) else shipped_at end
   where id = p_id;
  return jsonb_build_object('ok', found, 'code', case when found then 'updated' else 'not_found' end);
end;
$$;

create or replace function public.admin_save_campaign(p jsonb)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  v_id   text := trim(p->>'id');
  v_fac  jsonb := p->'facilities';
  v_tier jsonb;
  v_ns   integer[];
  v_bad  integer;
begin
  if not is_admin() then return jsonb_build_object('ok', false, 'code', 'not_admin'); end if;
  -- 既存のキャンペーンは担当の運営だけ、新しいキャンペーンは全体の運営だけ
  if exists (select 1 from campaigns where id = v_id) then
    if not is_campaign_admin(v_id) then return jsonb_build_object('ok', false, 'code', 'not_admin'); end if;
  elsif not is_full_admin() then
    return jsonb_build_object('ok', false, 'code', 'not_full_admin');
  end if;
  if v_id is null or v_id !~ '^[a-z0-9][a-z0-9-]{1,60}$' then return jsonb_build_object('ok', false, 'code', 'bad_id'); end if;
  if coalesce(trim(p->>'name'), '') = '' then return jsonb_build_object('ok', false, 'code', 'need_name'); end if;
  if (p->>'start') is null or (p->>'end') is null or (p->>'end')::timestamptz <= (p->>'start')::timestamptz then
    return jsonb_build_object('ok', false, 'code', 'bad_period');
  end if;
  select array_agg((t->>'n')::integer) into v_ns from jsonb_array_elements(coalesce(p->'tiers', '[]'::jsonb)) t;
  if exists (select 1 from jsonb_array_elements(coalesce(p->'tiers', '[]'::jsonb)) t
             where coalesce((t->>'n')::integer, 0) < 1 or coalesce(trim(t->>'label'), '') = '' or (t->>'kind') not in ('handout','gift','lottery'))
     or (select count(*) from unnest(v_ns)) <> (select count(distinct x) from unnest(v_ns) x) then
    return jsonb_build_object('ok', false, 'code', 'bad_tiers');
  end if;
  -- 応募がある特典は消せない
  select min(e.tier_n) into v_bad from prize_entries e where e.campaign_id = v_id and not (e.tier_n = any(coalesce(v_ns, '{}')));
  if v_bad is not null then return jsonb_build_object('ok', false, 'code', 'tier_has_entries', 'n', v_bad); end if;

  insert into campaigns (id, name, starts_at, ends_at, require_qr, require_gps, radius_m, facilities_all, apply_open, apply_until, config, published, sort, updated_at)
  values (v_id, trim(p->>'name'), (p->>'start')::timestamptz, (p->>'end')::timestamptz, true,
          coalesce(p->>'checkin', 'qr+gps') like '%gps%', greatest(100, coalesce((p->>'radius')::integer, 1000)),
          jsonb_typeof(v_fac) = 'string', coalesce((p->>'apply')::boolean, true), nullif(p->>'applyUntil', '')::timestamptz,
          p - array['id','name','start','end','checkin','radius','apply','applyUntil','facilities','tiers','published','sort'],
          coalesce((p->>'published')::boolean, true), coalesce((p->>'sort')::integer, 0), now())
  on conflict (id) do update set name = excluded.name, starts_at = excluded.starts_at, ends_at = excluded.ends_at,
    require_gps = excluded.require_gps, radius_m = excluded.radius_m, facilities_all = excluded.facilities_all,
    apply_open = excluded.apply_open, apply_until = excluded.apply_until, config = excluded.config,
    published = excluded.published, sort = excluded.sort, updated_at = now();

  -- 対象施設（"all" ならすべて）
  delete from campaign_facilities where campaign_id = v_id;
  if jsonb_typeof(v_fac) = 'array' then
    insert into campaign_facilities (campaign_id, facility_id)
    select distinct v_id, f from jsonb_array_elements_text(v_fac) f where exists (select 1 from facilities where id = f);
    -- QRの鍵がない施設には作る
    insert into facility_keys (facility_id, qr_key)
    select cf.facility_id, substr(translate(encode(extensions.gen_random_bytes(12), 'base64'), '+/=', 'xyz'), 1, 8)
      from campaign_facilities cf where cf.campaign_id = v_id
    on conflict (facility_id) do nothing;
  else
    insert into facility_keys (facility_id, qr_key)
    select f.id, substr(translate(encode(extensions.gen_random_bytes(12), 'base64'), '+/=', 'xyz'), 1, 8) from facilities f
    on conflict (facility_id) do nothing;
  end if;

  -- 特典
  delete from campaign_tiers t where t.campaign_id = v_id and not (t.n = any(coalesce(v_ns, '{}')));
  for v_tier in select * from jsonb_array_elements(coalesce(p->'tiers', '[]'::jsonb)) loop
    insert into campaign_tiers (campaign_id, n, label, kind, winners)
    values (v_id, (v_tier->>'n')::integer, trim(v_tier->>'label'), v_tier->>'kind', nullif(v_tier->>'winners', '')::integer)
    on conflict (campaign_id, n) do update set label = excluded.label, kind = excluded.kind, winners = excluded.winners;
  end loop;
  return jsonb_build_object('ok', true, 'code', 'saved', 'id', v_id);
end;
$$;

create or replace function public.admin_delete_campaign(p_id text)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
begin
  if not is_campaign_admin(p_id) then return jsonb_build_object('ok', false, 'code', 'not_admin'); end if;
  if exists (select 1 from stamps where campaign_id = p_id) or exists (select 1 from prize_entries where campaign_id = p_id) then
    return jsonb_build_object('ok', false, 'code', 'in_use');
  end if;
  delete from campaign_tiers where campaign_id = p_id;
  delete from campaign_facilities where campaign_id = p_id;
  delete from campaigns where id = p_id;
  return jsonb_build_object('ok', found, 'code', 'deleted');
end;
$$;

create or replace function public.admin_qr_keys(p_campaign text)
returns jsonb
language sql
stable
security definer
set search_path = public
as $$
  select case when not public.is_campaign_admin(p_campaign) then null else coalesce((
    select jsonb_object_agg(k.facility_id, k.qr_key) from facility_keys k
     where exists (select 1 from campaigns c where c.id = p_campaign
                    and (c.facilities_all or exists (select 1 from campaign_facilities cf where cf.campaign_id = c.id and cf.facility_id = k.facility_id)))
  ), '{}'::jsonb) end
$$;

create or replace function public.admin_perk_list(p_campaign text)
returns jsonb
language sql
stable
security definer
set search_path = public
as $$
  select case when not public.is_campaign_admin(p_campaign) then null else coalesce((
    select jsonb_agg(jsonb_build_object('tier_n', r.tier_n, 'facility_id', r.facility_id, 'facility', f.name, 'pref', f.pref,
             'received_at', r.received_at, 'user', left(r.user_id::text, 8)) order by r.received_at desc)
      from perk_receipts r left join facilities f on f.id = r.facility_id
     where r.campaign_id = p_campaign), '[]'::jsonb) end
$$;

create or replace function public.admin_campaign_stats(p_campaign text)
returns jsonb
language plpgsql
stable
security definer
set search_path = public
as $$
declare
  v_c     campaigns%rowtype;
  v_today date := (now() at time zone 'Asia/Tokyo')::date;
  v_from  date;
  v_to    date;
begin
  if not is_campaign_admin(p_campaign) then return null; end if;
  select * into v_c from campaigns where id = p_campaign;
  if not found then return jsonb_build_object('error', 'unknown_campaign'); end if;
  v_from := (v_c.starts_at at time zone 'Asia/Tokyo')::date;
  v_to   := least((v_c.ends_at at time zone 'Asia/Tokyo')::date, v_today);
  -- 開始前のときも、押印があれば（テスト等）その日から出す
  v_from := least(v_from, coalesce((select min(stamp_date) from stamps where campaign_id = p_campaign), v_from));
  v_to   := greatest(v_to, coalesce((select max(stamp_date) from stamps where campaign_id = p_campaign), v_to));
  if v_to < v_from then v_to := v_from; end if;
  if v_to - v_from > 400 then v_from := v_to - 400; end if;
  return jsonb_build_object(
    'generated_at', now(),
    'id', v_c.id, 'name', v_c.name,
    'start', to_char(v_c.starts_at at time zone 'Asia/Tokyo', 'YYYY-MM-DD'),
    'end',   to_char(v_c.ends_at   at time zone 'Asia/Tokyo', 'YYYY-MM-DD'),
    'totals', (select jsonb_build_object(
        'stamps', count(*),
        'participants', count(distinct s.user_id),
        'signed_in', count(distinct s.user_id) filter (where not coalesce(u.is_anonymous, true)),
        'stamped_facilities', count(distinct s.facility_id),
        'facilities', case when v_c.facilities_all then (select count(*) from facilities where active)
                      else (select count(*) from campaign_facilities cf where cf.campaign_id = v_c.id) end)
      from stamps s left join auth.users u on u.id = s.user_id where s.campaign_id = p_campaign),
    'daily', (select coalesce(jsonb_agg(jsonb_build_object(
          'd', to_char(g.d, 'YYYY-MM-DD'),
          'stamps', coalesce(st.n, 0), 'participants', coalesce(st.u, 0), 'new_participants', coalesce(np.n, 0)) order by g.d), '[]'::jsonb)
      from generate_series(v_from, v_to, interval '1 day') g(d)
      left join (select stamp_date, count(*) n, count(distinct user_id) u from stamps where campaign_id = p_campaign group by stamp_date) st on st.stamp_date = g.d::date
      left join (select f, count(*) n from (select min(stamp_date) f from stamps where campaign_id = p_campaign group by user_id) x group by f) np on np.f = g.d::date),
    'facilities', (select coalesce(jsonb_agg(jsonb_build_object('id', f.id, 'name', f.name, 'pref', f.pref, 'city', f.city,
          'stamps', coalesce(x.n, 0), 'participants', coalesce(x.u, 0), 'perks', coalesce(pr.n, 0)) order by coalesce(x.n, 0) desc, f.id), '[]'::jsonb)
      from facilities f
      left join (select facility_id, count(*) n, count(distinct user_id) u from stamps where campaign_id = p_campaign group by facility_id) x on x.facility_id = f.id
      left join (select facility_id, count(*) n from perk_receipts where campaign_id = p_campaign group by facility_id) pr on pr.facility_id = f.id
      where (v_c.facilities_all and f.active) or exists (select 1 from campaign_facilities cf where cf.campaign_id = v_c.id and cf.facility_id = f.id)
         or x.n is not null),
    'tiers', (select coalesce(jsonb_agg(jsonb_build_object('n', t.n, 'label', t.label, 'kind', t.kind,
          'reached', (select count(*) from (select user_id from stamps where campaign_id = p_campaign group by user_id having count(*) >= t.n) r),
          'perks',   (select count(*) from perk_receipts p where p.campaign_id = p_campaign and p.tier_n = t.n),
          'entries', (select count(*) from prize_entries e where e.campaign_id = p_campaign and e.tier_n = t.n and e.status <> 'canceled'),
          'won',     (select count(*) from prize_entries e where e.campaign_id = p_campaign and e.tier_n = t.n and e.status in ('won','shipped'))) order by t.n), '[]'::jsonb)
      from campaign_tiers t where t.campaign_id = p_campaign)
  );
end;
$$;

create or replace function public.admin_clear_test_stamps(p_campaign text)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  v_start timestamptz;
  v_s integer; v_p integer; v_e integer;
begin
  if not is_campaign_admin(p_campaign) then return jsonb_build_object('ok', false, 'code', 'not_admin'); end if;
  select starts_at into v_start from campaigns where id = p_campaign;
  if v_start is null then return jsonb_build_object('ok', false, 'code', 'unknown_campaign'); end if;
  delete from stamps where campaign_id = p_campaign and stamped_at < v_start;
  get diagnostics v_s = row_count;
  delete from perk_receipts where campaign_id = p_campaign and received_at < v_start;
  get diagnostics v_p = row_count;
  delete from checkin_attempts where campaign_id = p_campaign and at < v_start;
  -- 2026-12-20 開始前に運営がデモで応募した分も消す
  delete from prize_entries where campaign_id = p_campaign and applied_at < v_start;
  get diagnostics v_e = row_count;
  return jsonb_build_object('ok', true, 'stamps', v_s, 'perks', v_p, 'entries', v_e);
end;
$$;

create or replace function public.admin_dashboard(p_days integer default 30)
returns jsonb
language plpgsql
stable
security definer
set search_path = public
as $$
declare
  v_days  integer := least(greatest(coalesce(p_days, 30), 7), 366);
  v_today date    := (now() at time zone 'Asia/Tokyo')::date;
  v_from  date;
begin
  if not is_full_admin() then return null; end if;
  v_from := v_today - (v_days - 1);
  return jsonb_build_object(
    'generated_at', now(),
    'days', v_days,
    -- アカウント（アプリを開いて押そうとした人を含む。運営のアカウントも入る）
    'users', (select jsonb_build_object(
        'total',     count(*),
        'anonymous', count(*) filter (where u.is_anonymous),
        'signed_in', count(*) filter (where not u.is_anonymous),
        'new_today', count(*) filter (where (u.created_at at time zone 'Asia/Tokyo')::date = v_today),
        'new_7d',    count(*) filter (where (u.created_at at time zone 'Asia/Tokyo')::date > v_today - 7))
      from auth.users u),
    -- 参加者＝スタンプを1つ以上押した人
    'participants', (select jsonb_build_object(
        'total',     count(*),
        'signed_in', count(*) filter (where not coalesce(u.is_anonymous, true)),
        'active_7d', count(*) filter (where p.last_date > v_today - 7),
        'active_today', count(*) filter (where p.last_date = v_today))
      from (select s.user_id, max(s.stamp_date) as last_date from stamps s group by s.user_id) p
      left join auth.users u on u.id = p.user_id),
    'stamps', (select jsonb_build_object(
        'total',    count(*),
        'regular',  count(*) filter (where s.campaign_id is null),
        'campaign', count(*) filter (where s.campaign_id is not null),
        'today',    count(*) filter (where s.stamp_date = v_today),
        'last_7d',  count(*) filter (where s.stamp_date > v_today - 7),
        'facilities', count(distinct s.facility_id))
      from stamps s),
    'facilities_total', (select count(*) from facilities where active),
    -- 日別（日本時間）：押印数・押した人・新しい参加者・新しいアカウント
    'daily', (select coalesce(jsonb_agg(jsonb_build_object(
          'd', to_char(g.d, 'YYYY-MM-DD'),
          'stamps',   coalesce(st.n, 0),
          'stampers', coalesce(st.u, 0),
          'new_participants', coalesce(np.n, 0),
          'new_users', coalesce(nu.n, 0)) order by g.d), '[]'::jsonb)
      from generate_series(v_from, v_today, interval '1 day') as g(d)
      left join (select stamp_date, count(*) n, count(distinct user_id) u from stamps where stamp_date >= v_from group by stamp_date) st on st.stamp_date = g.d::date
      left join (select f, count(*) n from (select min(stamp_date) f from stamps group by user_id) x where f >= v_from group by f) np on np.f = g.d::date
      left join (select (created_at at time zone 'Asia/Tokyo')::date c, count(*) n from auth.users where (created_at at time zone 'Asia/Tokyo')::date >= v_from group by 1) nu on nu.c = g.d::date),
    -- スタンプの数ごとの人数
    'buckets', (select jsonb_build_object(
        '1',    count(*) filter (where n = 1),
        '2-4',  count(*) filter (where n between 2 and 4),
        '5-9',  count(*) filter (where n between 5 and 9),
        '10+',  count(*) filter (where n >= 10))
      from (select count(*) n from stamps group by user_id) x),
    'campaigns', (select coalesce(jsonb_agg(jsonb_build_object(
          'id', c.id, 'name', c.name, 'published', c.published,
          'start', to_char(c.starts_at at time zone 'Asia/Tokyo', 'YYYY-MM-DD'),
          'end',   to_char(c.ends_at   at time zone 'Asia/Tokyo', 'YYYY-MM-DD'),
          'facilities', case when c.facilities_all then (select count(*) from facilities where active)
                        else (select count(*) from campaign_facilities cf where cf.campaign_id = c.id) end,
          'participants', (select count(distinct s.user_id) from stamps s where s.campaign_id = c.id),
          'stamps',       (select count(*) from stamps s where s.campaign_id = c.id),
          'entries',      (select count(*) from prize_entries e where e.campaign_id = c.id and e.status <> 'canceled'),
          'won',          (select count(*) from prize_entries e where e.campaign_id = c.id and e.status in ('won','shipped'))
        ) order by c.sort, c.starts_at), '[]'::jsonb)
      from campaigns c),
    'top_facilities', (select coalesce(jsonb_agg(jsonb_build_object('id', t.id, 'name', t.name, 'pref', t.pref, 'stamps', t.n, 'users', t.u) order by t.n desc, t.id), '[]'::jsonb) from (
        select f.id, f.name, f.pref, count(*) n, count(distinct s.user_id) u
        from stamps s join facilities f on f.id = s.facility_id
        group by f.id, f.name, f.pref order by n desc, f.id limit 20) t),
    'prefs', (select coalesce(jsonb_agg(jsonb_build_object('pref', p.pref, 'facilities', p.fac, 'stamped_facilities', p.sf, 'stamps', p.st, 'users', p.us)
          order by p.st desc, p.fac desc), '[]'::jsonb)
      from (select coalesce(f.pref, '不明') pref, count(distinct f.id) fac, count(distinct s.facility_id) sf, count(s.id) st, count(distinct s.user_id) us
            from facilities f left join stamps s on s.facility_id = f.id
            where f.active group by 1) p),
    -- 押印の試行（不合格を含む）の結果別件数（期間内）
    'attempts', (select coalesce(jsonb_object_agg(result, n), '{}'::jsonb)
      from (select result, count(*) n from checkin_attempts where (at at time zone 'Asia/Tokyo')::date >= v_from group by result) a)
  );
end;
$$;

create or replace function public.admin_member_list()
returns jsonb
language plpgsql
stable
security definer
set search_path = public
as $$
begin
  if not is_full_admin() then return null; end if;
  return coalesce((select jsonb_agg(jsonb_build_object('email', m.email, 'role', m.role, 'note', m.note, 'added_at', m.added_at,
           'campaigns', to_jsonb(m.campaigns),
           'signed_in', exists (select 1 from auth.users u where lower(u.email) = m.email)) order by m.added_at)
         from admin_members m), '[]'::jsonb);
end;
$$;

create or replace function public.admin_save_facility(p jsonb)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  v_id     text := nullif(trim(coalesce(p->>'id', '')), '');
  v_name   text := trim(coalesce(p->>'name', ''));
  v_pref   text := trim(coalesce(p->>'pref', ''));
  v_region text := public.pref_region(trim(coalesce(p->>'pref', '')));
  v_lat    double precision := nullif(p->>'lat', '')::double precision;
  v_lng    double precision := nullif(p->>'lng', '')::double precision;
  v_stamp  text := nullif(trim(coalesce(p->>'stamp', '')), '');
  v_ig     text := nullif(trim(coalesce(p->>'ig', '')), '');
  v_src    text[];
begin
  if not is_full_admin() then return jsonb_build_object('ok', false, 'code', 'not_admin'); end if;
  if v_name = '' then return jsonb_build_object('ok', false, 'code', 'need_name'); end if;
  if v_region is null then return jsonb_build_object('ok', false, 'code', 'bad_pref'); end if;
  if v_lat is null or v_lng is null or v_lat not between 20 and 46 or v_lng not between 122 and 154 then
    return jsonb_build_object('ok', false, 'code', 'bad_latlng');
  end if;
  if v_ig is not null and v_ig !~ '^https://(www\.)?instagram\.com/' then return jsonb_build_object('ok', false, 'code', 'bad_ig'); end if;
  if v_stamp is not null and v_stamp !~ '^(img/stamps/[A-Za-z0-9_.-]+|https://[a-z0-9]+\.supabase\.co/storage/v1/object/public/facility-stamps/.+)$' then
    return jsonb_build_object('ok', false, 'code', 'bad_stamp');
  end if;
  select coalesce(array_agg(distinct s), '{}') into v_src
    from jsonb_array_elements_text(coalesce(p->'source', '[]'::jsonb)) s where s ~ '^[a-z]{1,20}$';
  if v_ig is not null and not ('saucolle' = any(v_src)) then v_src := array_append(v_src, 'saucolle'); end if;

  if v_id is null then
    -- 新しいID：いまの最大の番号＋1（同時に保存されたときのため、ロックして振る）
    lock table facilities in share row exclusive mode;
    select 'f' || lpad((coalesce(max(substring(id from '^f(\d+)$')::integer), 0) + 1)::text, 3, '0') into v_id
      from facilities where id ~ '^f\d+$';
    insert into facilities (id, name, short, region, lat, lng, radius_m, active, source, geo, addr, pref, city, ig_url, stamp, published, created_at, updated_at)
    values (v_id, v_name, coalesce(nullif(trim(p->>'short'), ''), v_name), v_region, v_lat, v_lng,
            greatest(100, coalesce(nullif(p->>'radius', '')::integer, 300)),
            not coalesce((p->>'pending')::boolean, false), v_src, coalesce(nullif(p->>'geo', ''), 'admin'),
            nullif(trim(coalesce(p->>'addr', '')), ''), v_pref, nullif(trim(coalesce(p->>'city', '')), ''), v_ig, v_stamp,
            not coalesce((p->>'hidden')::boolean, false), now(), now());
    return jsonb_build_object('ok', true, 'code', 'created', 'id', v_id);
  end if;

  update facilities set name = v_name, short = coalesce(nullif(trim(p->>'short'), ''), v_name), region = v_region,
         lat = v_lat, lng = v_lng, radius_m = greatest(100, coalesce(nullif(p->>'radius', '')::integer, radius_m)),
         active = not coalesce((p->>'pending')::boolean, false), source = v_src,
         geo = coalesce(nullif(p->>'geo', ''), geo), addr = nullif(trim(coalesce(p->>'addr', '')), ''), pref = v_pref,
         city = nullif(trim(coalesce(p->>'city', '')), ''), ig_url = v_ig, stamp = v_stamp,
         published = not coalesce((p->>'hidden')::boolean, false), updated_at = now()
   where id = v_id;
  if not found then return jsonb_build_object('ok', false, 'code', 'not_found'); end if;
  return jsonb_build_object('ok', true, 'code', 'saved', 'id', v_id);
end;
$$;

create or replace function public.admin_delete_facility(p_id text)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
begin
  if not is_full_admin() then return jsonb_build_object('ok', false, 'code', 'not_admin'); end if;
  if exists (select 1 from stamps where facility_id = p_id) or exists (select 1 from campaign_facilities where facility_id = p_id)
     or exists (select 1 from checkin_attempts where facility_id = p_id) then
    return jsonb_build_object('ok', false, 'code', 'in_use');
  end if;
  delete from facility_keys where facility_id = p_id;
  delete from facilities where id = p_id;
  return jsonb_build_object('ok', found, 'code', case when found then 'deleted' else 'not_found' end);
end;
$$;


-- ============ 2026-12-20 運営メンバーに名前（必須）とメモを分ける ============
-- それまでメモ欄に名前を入れていたので、名前が空のメンバーはメモを名前に移してメモを空にする。
alter table public.admin_members add column if not exists name text check (char_length(name) <= 40);
update public.admin_members set name = trim(note), note = null
 where coalesce(trim(name), '') = '' and coalesce(trim(note), '') <> '';

-- 運営メンバーを追加・変更する（owner だけ）。新しく追加するときは名前が必須。
-- 既にいるメンバーは、p_name / p_note が null なら今の値のまま（権限だけ変えるとき）。p_note に空文字を渡すとメモを消す
drop function if exists public.admin_member_add(text, text, text);
create or replace function public.admin_member_add(p_email text, p_role text default 'staff', p_note text default null, p_name text default null)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare v_email text := lower(trim(p_email)); v_name text := nullif(trim(coalesce(p_name, '')), '');
begin
  if admin_role() is distinct from 'owner' then return jsonb_build_object('ok', false, 'code', 'not_owner'); end if;
  if v_email !~ '^[^@\s]+@[^@\s]+\.[^@\s]+$' then return jsonb_build_object('ok', false, 'code', 'bad_email'); end if;
  if p_role not in ('owner','staff') then return jsonb_build_object('ok', false, 'code', 'bad_role'); end if;
  if char_length(v_name) > 40 then return jsonb_build_object('ok', false, 'code', 'bad_name'); end if;
  if v_name is null and not exists (select 1 from admin_members where email = v_email and coalesce(trim(name), '') <> '') then
    return jsonb_build_object('ok', false, 'code', 'need_name');
  end if;
  insert into admin_members (email, role, name, note, added_by) values (v_email, p_role, v_name, nullif(trim(p_note), ''), auth.uid())
  on conflict (email) do update set role = excluded.role,
    name = coalesce(excluded.name, admin_members.name),
    note = case when p_note is null then admin_members.note else nullif(trim(p_note), '') end;
  return jsonb_build_object('ok', true, 'code', 'added');
end;
$$;
revoke all on function public.admin_member_add(text, text, text, text) from public, anon;
grant execute on function public.admin_member_add(text, text, text, text) to authenticated;

-- 運営メンバーの一覧に名前を足す（全体の運営だけ）
create or replace function public.admin_member_list()
returns jsonb
language plpgsql
stable
security definer
set search_path = public
as $$
begin
  if not is_full_admin() then return null; end if;
  return coalesce((select jsonb_agg(jsonb_build_object('email', m.email, 'name', m.name, 'role', m.role, 'note', m.note, 'added_at', m.added_at,
           'campaigns', to_jsonb(m.campaigns),
           'signed_in', exists (select 1 from auth.users u where lower(u.email) = m.email)) order by m.added_at)
         from admin_members m), '[]'::jsonb);
end;
$$;

-- お問い合わせフォーム（アプリのマイページ → 設定ページの「お問い合わせ」タブ）
-- 送るのは RPC submit_contact だけ（テーブルに直接は書けない・読めない）。読む・状態を変えるのは管理者（is_full_admin）だけ。

create table if not exists public.contacts (
  id bigint generated always as identity primary key,
  user_id uuid references auth.users(id) on delete set null,
  name text,
  email text not null,
  category text not null,
  body text not null,
  status text not null default 'new' check (status in ('new','doing','done')),
  note text,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);
create index if not exists contacts_created_idx on public.contacts (created_at desc);
create index if not exists contacts_user_idx on public.contacts (user_id, created_at desc);
alter table public.contacts enable row level security;
revoke all on public.contacts from anon, authenticated;

create or replace function public.submit_contact(p_name text, p_email text, p_category text, p_body text)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  v_uid uuid := auth.uid();
  v_email text := lower(trim(coalesce(p_email, '')));
  v_body text := trim(coalesce(p_body, ''));
  v_cat text := trim(coalesce(p_category, ''));
begin
  if v_uid is null then return jsonb_build_object('ok', false, 'code', 'need_session'); end if;
  if v_email !~ '^[^@\s]+@[^@\s]+\.[^@\s]+$' or length(v_email) > 120 then return jsonb_build_object('ok', false, 'code', 'bad_email'); end if;
  if v_cat not in ('stamp','prize','account','facility','other') then v_cat := 'other'; end if;
  if length(v_body) < 5 then return jsonb_build_object('ok', false, 'code', 'short_body'); end if;
  if length(v_body) > 2000 or length(coalesce(p_name, '')) > 50 then return jsonb_build_object('ok', false, 'code', 'too_long'); end if;
  -- 連投よけ：同じアカウントから1時間に5件まで
  if (select count(*) from contacts where user_id = v_uid and created_at > now() - interval '1 hour') >= 5 then
    return jsonb_build_object('ok', false, 'code', 'too_many');
  end if;
  insert into contacts (user_id, name, email, category, body) values (v_uid, nullif(trim(coalesce(p_name, '')), ''), v_email, v_cat, v_body);
  return jsonb_build_object('ok', true);
end
$$;
revoke all on function public.submit_contact(text, text, text, text) from public;
grant execute on function public.submit_contact(text, text, text, text) to authenticated;

create or replace function public.admin_list_contacts()
returns setof public.contacts
language plpgsql
stable
security definer
set search_path = public
as $$
begin
  if not public.is_full_admin() then raise exception 'forbidden' using errcode = '42501'; end if;
  return query select * from contacts order by created_at desc limit 1000;
end
$$;
revoke all on function public.admin_list_contacts() from public, anon;
grant execute on function public.admin_list_contacts() to authenticated;

create or replace function public.admin_update_contact(p_id bigint, p_status text, p_note text)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
begin
  if not public.is_full_admin() then return jsonb_build_object('ok', false, 'code', 'forbidden'); end if;
  if p_status not in ('new','doing','done') then return jsonb_build_object('ok', false, 'code', 'bad_status'); end if;
  update contacts set status = p_status, note = nullif(trim(coalesce(p_note, '')), ''), updated_at = now() where id = p_id;
  return jsonb_build_object('ok', found);
end
$$;
revoke all on function public.admin_update_contact(bigint, text, text) from public, anon;
grant execute on function public.admin_update_contact(bigint, text, text) to authenticated;

-- ============ 怪しい押し方のチェック（2026-12-20） ============
-- 運営：キャンペーンのスタンプ・押そうとした記録（checkin_attempts）から、不正の疑いがある参加者を出す。抽選の前に設定ページで確かめる。
-- 返すのは数字だけ（判定のしきい値・文言は admin.html）。担当キャンペーンの運営メンバー（is_campaign_admin）だけ
create or replace function public.admin_suspicious(p_campaign text)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare v jsonb;
begin
  if not public.is_campaign_admin(p_campaign) then return jsonb_build_object('ok', false, 'code', 'not_admin'); end if;
  with st as (
    select s.*, f.name as fname,
           lag(s.stamped_at)  over w as prev_at,
           lag(s.facility_id) over w as prev_f,
           lag(s.lat) over w as prev_lat, lag(s.lng) over w as prev_lng
      from stamps s join facilities f on f.id = s.facility_id
     where s.campaign_id = p_campaign
    window w as (partition by s.user_id order by s.stamped_at)
  ), su as (
    select user_id,
           count(*) as stamps,
           count(*) filter (where lat is not null and distance_m is not null and distance_m < 3) as exact_pos,
           count(*) filter (where accuracy_m is not null) as with_acc,
           count(distinct accuracy_m) filter (where accuracy_m is not null) as acc_kinds,
           count(*) filter (where prev_at is not null and prev_f <> facility_id and stamped_at - prev_at < interval '20 minutes') as rapid,
           max(stamped_at) as last_at
      from st group by user_id
  ), sd as (
    select user_id, max(n) as max_day from (select user_id, stamp_date, count(*) n from st group by 1, 2) x group by 1
  ), at as (
    select user_id,
           count(*) filter (where result = 'bad_qr') as bad_qr,
           count(*) filter (where result = 'no_location') as no_location,
           count(*) filter (where result = 'too_far') as too_far,
           count(*) filter (where result = 'too_fast') as too_fast,
           count(*) filter (where result = 'low_accuracy') as low_accuracy,
           count(*) filter (where result = 'daily_limit') as daily_limit
      from checkin_attempts where campaign_id = p_campaign and user_id is not null group by user_id
  ), u as (
    select coalesce(su.user_id, at.user_id) as user_id,
           coalesce(su.stamps, 0) stamps, coalesce(su.exact_pos, 0) exact_pos,
           (coalesce(su.with_acc, 0) >= 3 and su.acc_kinds = 1) as same_acc,
           coalesce(su.rapid, 0) rapid, coalesce(sd.max_day, 0) max_day, su.last_at,
           coalesce(at.bad_qr, 0) bad_qr, coalesce(at.no_location, 0) no_location, coalesce(at.too_far, 0) too_far,
           coalesce(at.too_fast, 0) too_fast, coalesce(at.low_accuracy, 0) low_accuracy, coalesce(at.daily_limit, 0) daily_limit
      from su full join at on at.user_id = su.user_id left join sd on sd.user_id = coalesce(su.user_id, at.user_id)
  ), flagged as (
    select u.*,
           (u.bad_qr * 3 + u.too_fast * 3 + u.exact_pos * 3 + case when u.same_acc then 3 else 0 end + u.rapid * 2
            + u.no_location + u.too_far + u.daily_limit) as score
      from u
     where u.bad_qr > 0 or u.too_fast > 0 or u.exact_pos > 0 or u.same_acc or u.rapid > 0
        or u.no_location > 0 or u.too_far >= 2 or u.daily_limit > 0
     order by score desc, stamps desc limit 300
  )
  select coalesce(jsonb_agg(jsonb_build_object(
           'user', left(fl.user_id::text, 8), 'user_id', fl.user_id, 'score', fl.score,
           'stamps', fl.stamps, 'exact_pos', fl.exact_pos, 'same_acc', fl.same_acc, 'rapid', fl.rapid, 'max_day', fl.max_day,
           'bad_qr', fl.bad_qr, 'no_location', fl.no_location, 'too_far', fl.too_far, 'too_fast', fl.too_fast,
           'low_accuracy', fl.low_accuracy, 'daily_limit', fl.daily_limit, 'last_at', fl.last_at,
           'anonymous', coalesce(au.is_anonymous, false),
           'staff', exists (select 1 from admins a where a.user_id = fl.user_id)
                    or exists (select 1 from admin_members m where m.email = lower(au.email) and au.email_confirmed_at is not null),
           'entries', (select coalesce(jsonb_agg(jsonb_build_object('id', e.id, 'tier', e.tier_n, 'status', e.status, 'name', e.full_name) order by e.id), '[]'::jsonb)
                         from prize_entries e where e.campaign_id = p_campaign and e.user_id = fl.user_id),
           'log', (select coalesce(jsonb_agg(x order by x->>'at' desc), '[]'::jsonb) from (
                     select jsonb_build_object('at', a.at, 'facility', coalesce(f.name, a.facility_id), 'result', a.result,
                                               'distance_m', round(a.distance_m::numeric), 'accuracy_m', round(a.accuracy_m::numeric)) x
                       from checkin_attempts a left join facilities f on f.id = a.facility_id
                      where a.campaign_id = p_campaign and a.user_id = fl.user_id
                      order by a.at desc limit 30) l)
         ) order by fl.score desc, fl.stamps desc), '[]'::jsonb)
    into v
    from flagged fl left join auth.users au on au.id = fl.user_id;
  return jsonb_build_object('ok', true, 'users', v);
end;
$$;
revoke all on function public.admin_suspicious(text) from public;
grant execute on function public.admin_suspicious(text) to authenticated;


-- ============ 2026-12-20 流入元の計測・施設ごとの結果レポート（migrations/2026-12-20-sources-facility-report.sql） ============
create table if not exists public.visit_sources (
  id          bigint generated always as identity primary key,
  user_id     uuid not null,
  source      text not null,     -- instagram / bs / poster / qr / line / x / facebook / search / web / direct / 計測リンクの任意の英数字
  medium      text,              -- link（計測リンク）/ qr / referrer / inapp / none
  campaign_id text,
  facility_id text,              -- 施設のQR POPから来たとき
  ref_host    text,              -- 参照元のドメイン（例 l.instagram.com）
  at          timestamptz not null default now(),
  at_date     date not null default (now() at time zone 'Asia/Tokyo')::date
);
create unique index if not exists visit_sources_daily on public.visit_sources (user_id, source, coalesce(campaign_id, ''), coalesce(facility_id, ''), at_date);
create index if not exists visit_sources_user on public.visit_sources (user_id, at);
create index if not exists visit_sources_campaign on public.visit_sources (campaign_id);
alter table public.visit_sources enable row level security;   -- ポリシーを作らないので端末からは読めない・書けない

create or replace function public.record_visit(p_source text, p_medium text default null, p_campaign text default null, p_facility text default null, p_ref text default null)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  v_uid uuid := auth.uid();
  v_src text := lower(coalesce(p_source, ''));
  v_med text := lower(coalesce(p_medium, ''));
  v_ref text := lower(coalesce(p_ref, ''));
  v_c   text;
  v_f   text;
begin
  if v_uid is null then return jsonb_build_object('ok', false, 'code', 'not_signed_in'); end if;
  if v_src !~ '^[a-z0-9_-]{1,32}$' then v_src := 'other'; end if;
  if v_med !~ '^[a-z0-9_-]{1,16}$' then v_med := null; end if;
  if v_ref !~ '^[a-z0-9.-]{1,100}$' then v_ref := null; end if;
  select id into v_c from campaigns where id = p_campaign;
  select id into v_f from facilities where id = p_facility;
  if (select count(*) from visit_sources where user_id = v_uid) >= 100 then
    return jsonb_build_object('ok', true, 'code', 'cap');   -- 1人の記録は100行まで（いたずら対策）
  end if;
  if v_src = 'direct' and (exists (select 1 from visit_sources where user_id = v_uid)
                           or exists (select 1 from stamps where user_id = v_uid)) then
    return jsonb_build_object('ok', true, 'code', 'skip');  -- 「直接」は最初の1回だけ（計測を始める前から使っている人は残さない）
  end if;
  insert into visit_sources (user_id, source, medium, campaign_id, facility_id, ref_host)
  values (v_uid, v_src, v_med, v_c, v_f, v_ref)
  on conflict do nothing;
  return jsonb_build_object('ok', true);
end;
$$;
revoke all on function public.record_visit(text, text, text, text, text) from public, anon;
grant execute on function public.record_visit(text, text, text, text, text) to authenticated;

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
  -- 手渡し特典の受け取り記録も移す（両方にあればログイン先を残す）
  delete from perk_receipts a using perk_receipts t
   where a.user_id = v_anon and t.user_id = v_uid and a.campaign_id = t.campaign_id and a.tier_n = t.tier_n;
  update perk_receipts set user_id = v_uid where user_id = v_anon;
  -- 流入元の記録も移す（同じ日・同じ流入元が両方にあればログイン先を残す）
  delete from visit_sources a using visit_sources t
   where a.user_id = v_anon and t.user_id = v_uid and a.source = t.source and a.at_date = t.at_date
     and coalesce(a.campaign_id, '') = coalesce(t.campaign_id, '') and coalesce(a.facility_id, '') = coalesce(t.facility_id, '');
  update visit_sources set user_id = v_uid where user_id = v_anon;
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

-- 流入元ごとの集計（運営だけ・件数だけ）。p_campaign を省くと全体（全体の集計を見られる運営だけ）
-- 1人を「最初に来た流入元」1つで数える。最初の押印より後の記録しかない人（計測を始める前から使っている人）は unknown
create or replace function public.admin_source_stats(p_campaign text default null)
returns jsonb
language plpgsql
stable
security definer
set search_path = public
as $$
declare
  v jsonb;
begin
  if p_campaign is null then
    if not is_full_admin() then return null; end if;
  elsif not is_campaign_admin(p_campaign) then
    return null;
  end if;
  with pop as (   -- 数える人：このキャンペーンの画面・QRに来た人と、このキャンペーンで押した人
    select user_id from visit_sources where p_campaign is null or campaign_id = p_campaign
    union
    select user_id from stamps where p_campaign is null or campaign_id = p_campaign
  ), fs as (
    select user_id, min(stamped_at) t, count(*) n from stamps where p_campaign is null or campaign_id = p_campaign group by user_id
  ), ft as (
    select distinct on (v.user_id) v.user_id, v.source, v.facility_id
      from visit_sources v join pop on pop.user_id = v.user_id left join fs on fs.user_id = v.user_id
     where fs.t is null or v.at <= fs.t + interval '5 minutes'
     order by v.user_id, v.at, v.id
  ), en as (
    select distinct user_id from prize_entries where (p_campaign is null or campaign_id = p_campaign) and status <> 'canceled'
  ), x as (
    select pop.user_id, coalesce(ft.source, 'unknown') as source, ft.facility_id,
           fs.user_id is not null as stamped, en.user_id is not null as entered, coalesce(fs.n, 0) as n
      from pop left join ft on ft.user_id = pop.user_id left join fs on fs.user_id = pop.user_id left join en on en.user_id = pop.user_id
  )
  select jsonb_build_object(
    'generated_at', now(), 'campaign', p_campaign,
    'totals', (select jsonb_build_object('people', count(*), 'stamped', count(*) filter (where stamped), 'entered', count(*) filter (where entered),
                                         'measured', count(*) filter (where source <> 'unknown')) from x),
    'sources', (select coalesce(jsonb_agg(r order by (r->>'people')::int desc), '[]'::jsonb) from (
        select jsonb_build_object('source', source, 'people', count(*), 'stamped', count(*) filter (where stamped),
                                  'entered', count(*) filter (where entered), 'stamps', sum(n)) r
          from x group by source) y),
    -- 施設のQR POPから始めた人（施設別）
    'qr_facilities', (select coalesce(jsonb_agg(r order by (r->>'people')::int desc), '[]'::jsonb) from (
        select jsonb_build_object('id', x.facility_id, 'name', coalesce(f.name, x.facility_id), 'people', count(*), 'stamped', count(*) filter (where stamped)) r
          from x left join facilities f on f.id = x.facility_id where x.source = 'qr' and x.facility_id is not null group by x.facility_id, f.name) y),
    -- 1回でもその流入元から来た人（最初でなくても数える。1人が複数に入る）
    'touches', (select coalesce(jsonb_object_agg(source, n), '{}'::jsonb) from (
        select v.source, count(distinct v.user_id) n from visit_sources v join pop on pop.user_id = v.user_id
         where p_campaign is null or v.campaign_id = p_campaign or v.campaign_id is null group by v.source) y),
    -- 計測リンクを使わずに来た人の参照元（上位15）
    'ref_hosts', (select coalesce(jsonb_agg(jsonb_build_object('host', ref_host, 'people', n) order by n desc), '[]'::jsonb) from (
        select v.ref_host, count(distinct v.user_id) n from visit_sources v join pop on pop.user_id = v.user_id
         where v.ref_host is not null and (p_campaign is null or v.campaign_id = p_campaign or v.campaign_id is null)
         group by v.ref_host order by n desc limit 15) y)
  ) into v;
  return v;
end;
$$;
revoke all on function public.admin_source_stats(text) from public, anon;
grant execute on function public.admin_source_stats(text) to authenticated;

-- 施設ごとの結果レポート（運営だけ・件数だけ）。キャンペーンの開始日から7日ごとの週別・曜日・時間帯（日本時間）など
create or replace function public.admin_facility_report(p_campaign text)
returns jsonb
language plpgsql
stable
security definer
set search_path = public
as $$
declare
  v_c     campaigns%rowtype;
  v_today date := (now() at time zone 'Asia/Tokyo')::date;
  v_from  date;
  v_to    date;
  v_weeks integer;
  v       jsonb;
begin
  if not is_campaign_admin(p_campaign) then return null; end if;
  select * into v_c from campaigns where id = p_campaign;
  if not found then return jsonb_build_object('error', 'unknown_campaign'); end if;
  v_from := (v_c.starts_at at time zone 'Asia/Tokyo')::date;
  v_to   := least((v_c.ends_at at time zone 'Asia/Tokyo')::date, v_today);
  v_from := least(v_from, coalesce((select min(stamp_date) from stamps where campaign_id = p_campaign), v_from));
  v_to   := greatest(v_to, coalesce((select max(stamp_date) from stamps where campaign_id = p_campaign), v_to));
  if v_to < v_from then v_to := v_from; end if;
  v_weeks := least((v_to - v_from) / 7 + 1, 60);
  with st as (
    select s.id, s.user_id, s.facility_id, s.stamped_at, s.stamp_date, (s.stamped_at at time zone 'Asia/Tokyo') as lt
      from stamps s where s.campaign_id = p_campaign
  ), pu as (
    select user_id, count(*) n, min(stamped_at) t from st group by user_id
  ), firsts as (   -- その人のこのキャンペーンで最初のスタンプ
    select distinct on (user_id) user_id, facility_id from st order by user_id, stamped_at, id
  ), ft as (       -- その人が最初に来た流入元（最初の押印より前）
    select distinct on (v.user_id) v.user_id, v.source, v.facility_id
      from visit_sources v join pu on pu.user_id = v.user_id
     where v.at <= pu.t + interval '5 minutes'
     order by v.user_id, v.at, v.id
  ), fac as (
    select f.id, f.name, f.pref, f.city from facilities f
     where (v_c.facilities_all and f.active)
        or exists (select 1 from campaign_facilities cf where cf.campaign_id = v_c.id and cf.facility_id = f.id)
        or exists (select 1 from st where st.facility_id = f.id)
  )
  select coalesce(jsonb_agg(jsonb_build_object(
      'id', fac.id, 'name', fac.name, 'pref', fac.pref, 'city', fac.city,
      'stamps', (select count(*) from st where st.facility_id = fac.id),
      'perks', (select count(*) from perk_receipts p where p.campaign_id = p_campaign and p.facility_id = fac.id),
      'first_here', (select count(*) from firsts where firsts.facility_id = fac.id),
      'pop_start', (select count(*) from ft where ft.source = 'qr' and ft.facility_id = fac.id),
      'avg_cards', (select round(avg(pu.n), 1) from st join pu on pu.user_id = st.user_id where st.facility_id = fac.id),
      'weekly', (select jsonb_agg(coalesce(q.c, 0) order by w) from generate_series(0, v_weeks - 1) w
                   left join (select (st.stamp_date - v_from) / 7 wk, count(*) c from st where st.facility_id = fac.id group by 1) q on q.wk = w),
      'dow', (select jsonb_agg(coalesce(q.c, 0) order by d) from generate_series(1, 7) d
                left join (select extract(isodow from lt)::int dw, count(*) c from st where st.facility_id = fac.id group by 1) q on q.dw = d),
      'hours', (select jsonb_agg(coalesce(q.c, 0) order by h) from generate_series(0, 23) h
                  left join (select extract(hour from lt)::int hr, count(*) c from st where st.facility_id = fac.id group by 1) q on q.hr = h),
      'attempts', (select coalesce(jsonb_object_agg(result, n), '{}'::jsonb) from (
                     select a.result, count(*) n from checkin_attempts a
                      where a.campaign_id = p_campaign and a.facility_id = fac.id and a.result not in ('ok', 'already')
                      group by a.result) y)
    ) order by fac.id), '[]'::jsonb)
    into v from fac;
  return jsonb_build_object(
    'generated_at', now(), 'id', v_c.id, 'name', v_c.name,
    'start', to_char(v_c.starts_at at time zone 'Asia/Tokyo', 'YYYY-MM-DD'),
    'end',   to_char(v_c.ends_at   at time zone 'Asia/Tokyo', 'YYYY-MM-DD'),
    'from', to_char(v_from, 'YYYY-MM-DD'), 'weeks', v_weeks,
    'facilities', v);
end;
$$;
revoke all on function public.admin_facility_report(text) from public, anon;
grant execute on function public.admin_facility_report(text) to authenticated;


-- ============ 2026-12-20 計測リンクの載せる場所（migrations/2026-12-20-link-sources.sql） ============
create table if not exists public.link_sources (
  code       text primary key check (code ~ '^[a-z0-9_-]{1,32}$'),
  label      text not null check (char_length(label) between 1 and 60),
  created_at timestamptz not null default now(),
  created_by uuid
);
alter table public.link_sources enable row level security;   -- ポリシーを作らない（読み書きは下の関数だけ）

create or replace function public.admin_link_sources()
returns jsonb
language sql
stable
security definer
set search_path = public
as $$
  select case when public.is_admin() then
    coalesce((select jsonb_agg(jsonb_build_object('code', code, 'label', label, 'created_at', created_at) order by created_at) from link_sources), '[]'::jsonb)
  end
$$;
revoke all on function public.admin_link_sources() from public, anon;
grant execute on function public.admin_link_sources() to authenticated;

-- 追加・名前の変更。p_code を省くと自動で作る（l + 英数字5文字）
create or replace function public.admin_save_link_source(p_label text, p_code text default null)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  v_label text := btrim(coalesce(p_label, ''));
  v_code  text := lower(btrim(coalesce(p_code, '')));
  v_try   integer := 0;
begin
  if not public.is_admin() then return jsonb_build_object('ok', false, 'code', 'not_admin'); end if;
  if char_length(v_label) not between 1 and 60 then return jsonb_build_object('ok', false, 'code', 'bad_label'); end if;
  if v_code = '' then
    loop
      v_code := 'l' || substr(md5(random()::text || clock_timestamp()::text), 1, 5);
      exit when not exists (select 1 from link_sources where code = v_code);
      v_try := v_try + 1; if v_try > 20 then return jsonb_build_object('ok', false, 'code', 'retry'); end if;
    end loop;
  elsif v_code !~ '^[a-z0-9_-]{1,32}$' then
    return jsonb_build_object('ok', false, 'code', 'bad_code');
  elsif v_code in ('qr', 'direct', 'other', 'unknown', 'web', 'search', 'referrer', 'inapp') then
    return jsonb_build_object('ok', false, 'code', 'reserved');   -- アプリが自動で付ける流入元と同じ目印は使わない
  end if;
  insert into link_sources (code, label, created_by) values (v_code, v_label, auth.uid())
  on conflict (code) do update set label = excluded.label;
  return jsonb_build_object('ok', true, 'code', v_code);
end;
$$;
revoke all on function public.admin_save_link_source(text, text) from public, anon;
grant execute on function public.admin_save_link_source(text, text) to authenticated;

create or replace function public.admin_delete_link_source(p_code text)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
begin
  if not public.is_admin() then return jsonb_build_object('ok', false, 'code', 'not_admin'); end if;
  delete from link_sources where code = p_code;
  return jsonb_build_object('ok', true);
end;
$$;
revoke all on function public.admin_delete_link_source(text) from public, anon;
grant execute on function public.admin_delete_link_source(text) to authenticated;

-- ============================================================
-- 2026-12-20 以下は本番に流し済みのマイグレーションを schema.sql にも反映（QAで不足に気づいたもの）
-- ============================================================

-- ---- migrations/2026-12-20-gas-notify.sql ----
-- Apps Script「スタンプラリー メール通知」から呼ぶための共通の土台と、新着お問い合わせ通知。
-- GAS は公開キー（publishable）＋共有トークンで RPC を呼ぶ。service_role 鍵は GAS に置かない。
-- トークンは private.app_secrets に入れる（private スキーマは anon/authenticated から見えない）。
--
-- トークンはこのSQLの中でランダムに作る（初回だけ。流し直しても変わらない）。
-- GAS のスクリプトプロパティ GAS_TOKEN に入れる値は、SQLエディタで次を実行してコピーする：
--   select value from private.app_secrets where key = 'gas_token';
-- 作り直すときは delete from private.app_secrets where key = 'gas_token'; のあとこのSQLを流し直し、GAS側も入れ替える。

create schema if not exists private;
revoke all on schema private from public, anon, authenticated;

create table if not exists private.app_secrets (
  key text primary key,
  value text not null,
  updated_at timestamptz not null default now()
);
revoke all on private.app_secrets from public, anon, authenticated;
insert into private.app_secrets (key, value)
  values ('gas_token', replace(gen_random_uuid()::text || gen_random_uuid()::text, '-', ''))
  on conflict (key) do nothing;

-- トークンの照合。登録がない・短い・違うときは false（エラーにはしない）
create or replace function private.check_gas_token(p_token text)
returns boolean
language sql
stable
security definer
set search_path = private, public
as $$
  select coalesce(
    (select length(value) >= 32 and value = p_token from private.app_secrets where key = 'gas_token'),
    false)
$$;
revoke all on function private.check_gas_token(text) from public, anon, authenticated;

-- お問い合わせ：通知済みの印
-- 列を初めて足すときだけ、それより前のお問い合わせを通知済みにする（まとめて送らない。流し直しても未通知分は消さない）
do $$
begin
  if not exists (select 1 from information_schema.columns where table_schema = 'public' and table_name = 'contacts' and column_name = 'notified_at') then
    alter table public.contacts add column notified_at timestamptz;
    update public.contacts set notified_at = now();
  end if;
end
$$;
create index if not exists contacts_unnotified_idx on public.contacts (created_at) where notified_at is null;

-- 未通知のお問い合わせ（古い順に最大50件）
create or replace function public.gas_contacts_pending(p_token text)
returns jsonb
language plpgsql
stable
security definer
set search_path = public, private
as $$
begin
  if not private.check_gas_token(p_token) then return jsonb_build_object('ok', false, 'code', 'forbidden'); end if;
  return jsonb_build_object('ok', true, 'items', coalesce((
    select jsonb_agg(jsonb_build_object(
      'id', c.id, 'name', c.name, 'email', c.email, 'category', c.category, 'body', c.body,
      'created_at', c.created_at, 'user_id', c.user_id) order by c.created_at)
    from (select * from contacts where notified_at is null order by created_at limit 50) c
  ), '[]'::jsonb));
end
$$;
revoke all on function public.gas_contacts_pending(text) from public, authenticated;
grant execute on function public.gas_contacts_pending(text) to anon;

-- メールを送れた分を通知済みにする
create or replace function public.gas_contacts_mark_notified(p_token text, p_ids bigint[])
returns jsonb
language plpgsql
security definer
set search_path = public, private
as $$
declare v_n int;
begin
  if not private.check_gas_token(p_token) then return jsonb_build_object('ok', false, 'code', 'forbidden'); end if;
  update contacts set notified_at = now() where id = any(p_ids) and notified_at is null;
  get diagnostics v_n = row_count;
  return jsonb_build_object('ok', true, 'updated', v_n);
end
$$;
revoke all on function public.gas_contacts_mark_notified(text, bigint[]) from public, authenticated;
grant execute on function public.gas_contacts_mark_notified(text, bigint[]) to anon;

-- ---- migrations/2026-12-20-win-notices.sql ----
-- 当選のお知らせを自動にする（2026-12-20 Kakeru依頼「当選の連絡と発送の手順を決める」「当選のお知らせを自動にする」）
--
--   1) prize_entries に win_notified_at（当選メールを送った日時）・ship_notified_at（発送のお知らせメールを送った日時）
--   2) Google Apps Script（sauna-rally/gas/）が5分ごとに呼ぶ RPC
--        gas_win_notices(p_token)            … まだ送っていない当選・発送のお知らせを取り出し、その場で「送った」にする（最大50件）
--        gas_notice_failed(p_token, p_ids, p_kind) … 送れなかった分を「まだ送っていない」に戻す（次の回でもう一度送る）
--      トークンの照合は private.check_gas_token(text)（お問い合わせ通知のマイグレーション 2026-12-20-contact-notify.sql で作る）。
--      → このファイルは、そのマイグレーションの「あと」に流す。
--   3) 抽選のやり直し（admin_reset_draw）は、当選メールを送ったあとは止める（送った人に「やっぱり落選」にならないように）
--   4) 当選者をまとめて「発送済み」にする admin_ship_all(p_campaign, p_tier)（BSから発送完了の連絡を受けたとき用）
--   5) 当選メールで返信をお願いすること（campaigns.config.winReply：特典の数ごと）。雲上整眠の30個（雲上整眠セット）はマットレスのサイズを聞く
--      （応募規約 terms.html 4章「返信が必要な場合、期限までに返信がないと無効」・画面の注記「サイズは当選後に選ぶ」に合わせる）
begin;

alter table public.prize_entries add column if not exists win_notified_at  timestamptz;
alter table public.prize_entries add column if not exists ship_notified_at timestamptz;

-- 2) GAS用：送るお知らせを取り出す（取り出した時点で送ったことにする。送れなかった分は gas_notice_failed で戻す）
create or replace function public.gas_win_notices(p_token text)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare v_out jsonb;
begin
  if not private.check_gas_token(p_token) then return jsonb_build_object('ok', false, 'code', 'bad_token'); end if;
  with pick as (
    -- 当選（won・shipped）でまだ当選メールを送っていないもの、または発送済みで発送のお知らせを送っていないもの
    select e.id,
           case when e.win_notified_at is null and e.drawn_at is not null and e.status in ('won','shipped') then 'win' else 'ship' end as nkind
      from prize_entries e
     where coalesce(trim(e.email), '') <> ''
       and ((e.win_notified_at is null and e.drawn_at is not null and e.status in ('won','shipped'))
         or (e.ship_notified_at is null and e.status = 'shipped'))
     order by e.id
     limit 50
     for update skip locked
  ), upd as (
    update prize_entries e
       set win_notified_at  = case when pick.nkind = 'win' then now() else e.win_notified_at end,
           -- 当選メールより先に発送済みになっていたら、当選メール1通で発送も知らせる
           ship_notified_at = case when e.status = 'shipped' then now() else e.ship_notified_at end
      from pick
     where e.id = pick.id
    returning e.*, pick.nkind
  )
  select coalesce(jsonb_agg(jsonb_build_object(
           'id', u.id, 'kind', u.nkind, 'shipped', u.status = 'shipped',
           'campaign_id', u.campaign_id, 'campaign', c.name,
           'tier_n', u.tier_n, 'tier', t.label, 'lottery', u.kind = 'lottery',
           'full_name', u.full_name, 'email', trim(u.email),
           'postal_code', u.postal_code, 'prefecture', u.prefecture, 'address', u.address, 'building', u.building,
           'ship_note', c.config->>'shipNote', 'share_to', c.config->>'shareTo',
           'reply_ask', c.config->'winReply'->>(u.tier_n::text)
         ) order by u.id), '[]'::jsonb)
    into v_out
    from upd u join campaigns c on c.id = u.campaign_id
    left join campaign_tiers t on t.campaign_id = u.campaign_id and t.n = u.tier_n;
  return jsonb_build_object('ok', true, 'items', v_out);
end;
$$;

-- GAS用：送れなかったお知らせを「まだ送っていない」に戻す。p_kind は 'win' か 'ship'
create or replace function public.gas_notice_failed(p_token text, p_ids bigint[], p_kind text)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare v_n integer;
begin
  if not private.check_gas_token(p_token) then return jsonb_build_object('ok', false, 'code', 'bad_token'); end if;
  if p_kind = 'win' then
    update prize_entries set win_notified_at = null,
           ship_notified_at = case when status = 'shipped' then null else ship_notified_at end
     where id = any(p_ids);
  else
    update prize_entries set ship_notified_at = null where id = any(p_ids);
  end if;
  get diagnostics v_n = row_count;
  return jsonb_build_object('ok', true, 'count', v_n);
end;
$$;

-- 3) 抽選のやり直し：当選メールを送ったあとは止める
create or replace function public.admin_reset_draw(p_campaign text, p_tier integer)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare v_n integer;
begin
  if not is_admin() then return jsonb_build_object('ok', false, 'code', 'not_admin'); end if;
  if exists (select 1 from prize_entries where campaign_id = p_campaign and tier_n = p_tier and win_notified_at is not null) then
    return jsonb_build_object('ok', false, 'code', 'notified');
  end if;
  update prize_entries set status = 'applied', drawn_at = null
   where campaign_id = p_campaign and tier_n = p_tier and status in ('won','lost');
  get diagnostics v_n = row_count;
  return jsonb_build_object('ok', true, 'code', 'reset', 'count', v_n);
end;
$$;

-- 4) 当選者（全員プレゼントは応募済み）をまとめて発送済みにする
create or replace function public.admin_ship_all(p_campaign text, p_tier integer)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare v_n integer;
begin
  if not is_admin() then return jsonb_build_object('ok', false, 'code', 'not_admin'); end if;
  update prize_entries set status = 'shipped', shipped_at = coalesce(shipped_at, now())
   where campaign_id = p_campaign and tier_n = p_tier
     and (status = 'won' or (kind = 'gift' and status = 'applied'));
  get diagnostics v_n = row_count;
  return jsonb_build_object('ok', true, 'count', v_n);
end;
$$;

revoke all on function public.gas_win_notices(text) from public, anon, authenticated;
revoke all on function public.gas_notice_failed(text, bigint[], text) from public, anon, authenticated;
-- GASは公開キー（anon）で呼ぶ。中でトークンを照合する
grant execute on function public.gas_win_notices(text) to anon;
grant execute on function public.gas_notice_failed(text, bigint[], text) to anon;
revoke all on function public.admin_ship_all(text, integer) from public;
grant execute on function public.admin_ship_all(text, integer) to authenticated;

-- 5) 雲上整眠：30個の当選者にマットレスのサイズを聞く
update public.campaigns
   set config = config || jsonb_build_object('winReply', coalesce(config->'winReply', '{}'::jsonb) || jsonb_build_object('30',
         'マットレスフロートのご希望のサイズを、このメールに返信してお知らせください。当選のご連絡から14日以内にお返事がない場合は、当選を無効にすることがあります。')),
       updated_at = now()
 where id = 'unjo-seimin-2027';

commit;

select (select count(*) from information_schema.columns where table_name = 'prize_entries' and column_name in ('win_notified_at','ship_notified_at')) as notice_cols,
       (select count(*) from pg_proc where proname in ('gas_win_notices','gas_notice_failed','admin_ship_all')) as funcs;

-- ---- migrations/2026-12-20-win-mail-manual.sql ----
-- 当選・発送メールは、設定ページのボタンを押したときだけ送る（2026-12-20 3:33 Kakeru指示「自動で送られないように。ボタンを明示的に押してから送る」）
--   2026-12-20-win-notices.sql のあとに流す。
--   1) prize_entries に win_mail_requested_at・ship_mail_requested_at（運営が「送る」を押した日時）
--   2) admin_request_mails(p_campaign, p_tier, p_kind)：その特典の、まだ送っていない当選（win）／発送（ship）メールを送る対象にする
--   3) gas_win_notices は「送る」を押した分だけ取り出す（抽選・発送済みにしただけでは送らない）
--   4) 抽選のやり直しは、当選メールの「送る」を押す前だけ
begin;

alter table public.prize_entries add column if not exists win_mail_requested_at  timestamptz;
alter table public.prize_entries add column if not exists ship_mail_requested_at timestamptz;

create or replace function public.admin_request_mails(p_campaign text, p_tier integer, p_kind text)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare v_n integer;
begin
  if not is_admin() then return jsonb_build_object('ok', false, 'code', 'not_admin'); end if;
  if p_kind = 'win' then
    update prize_entries set win_mail_requested_at = now()
     where campaign_id = p_campaign and tier_n = p_tier and drawn_at is not null and status in ('won','shipped')
       and win_mail_requested_at is null and win_notified_at is null and coalesce(trim(email), '') <> '';
  elsif p_kind = 'ship' then
    update prize_entries set ship_mail_requested_at = now()
     where campaign_id = p_campaign and tier_n = p_tier and status = 'shipped'
       and ship_mail_requested_at is null and ship_notified_at is null and coalesce(trim(email), '') <> '';
  else
    return jsonb_build_object('ok', false, 'code', 'bad_kind');
  end if;
  get diagnostics v_n = row_count;
  return jsonb_build_object('ok', true, 'count', v_n);
end;
$$;

create or replace function public.gas_win_notices(p_token text)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare v_out jsonb;
begin
  if not private.check_gas_token(p_token) then return jsonb_build_object('ok', false, 'code', 'bad_token'); end if;
  with pick as (
    select e.id,
           case when e.win_mail_requested_at is not null and e.win_notified_at is null then 'win' else 'ship' end as nkind
      from prize_entries e
     where coalesce(trim(e.email), '') <> ''
       and ((e.win_mail_requested_at is not null and e.win_notified_at is null and e.status in ('won','shipped'))
         or (e.ship_mail_requested_at is not null and e.ship_notified_at is null and e.status = 'shipped'))
     order by e.id
     limit 50
     for update skip locked
  ), upd as (
    update prize_entries e
       set win_notified_at  = case when pick.nkind = 'win' then now() else e.win_notified_at end,
           -- 発送メールも頼まれていれば、当選メール1通で発送も知らせる
           ship_notified_at = case when e.ship_mail_requested_at is not null and e.status = 'shipped' then now() else e.ship_notified_at end
      from pick
     where e.id = pick.id
    returning e.*, pick.nkind
  )
  select coalesce(jsonb_agg(jsonb_build_object(
           'id', u.id, 'kind', u.nkind, 'shipped', u.ship_notified_at is not null and u.status = 'shipped',
           'campaign_id', u.campaign_id, 'campaign', c.name,
           'tier_n', u.tier_n, 'tier', t.label, 'lottery', u.kind = 'lottery',
           'full_name', u.full_name, 'email', trim(u.email),
           'postal_code', u.postal_code, 'prefecture', u.prefecture, 'address', u.address, 'building', u.building,
           'ship_note', c.config->>'shipNote', 'share_to', c.config->>'shareTo',
           'reply_ask', c.config->'winReply'->>(u.tier_n::text)
         ) order by u.id), '[]'::jsonb)
    into v_out
    from upd u join campaigns c on c.id = u.campaign_id
    left join campaign_tiers t on t.campaign_id = u.campaign_id and t.n = u.tier_n;
  return jsonb_build_object('ok', true, 'items', v_out);
end;
$$;

create or replace function public.gas_notice_failed(p_token text, p_ids bigint[], p_kind text)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare v_n integer;
begin
  if not private.check_gas_token(p_token) then return jsonb_build_object('ok', false, 'code', 'bad_token'); end if;
  if p_kind = 'win' then
    update prize_entries set win_notified_at = null,
           ship_notified_at = case when ship_mail_requested_at is not null then null else ship_notified_at end
     where id = any(p_ids);
  else
    update prize_entries set ship_notified_at = null where id = any(p_ids);
  end if;
  get diagnostics v_n = row_count;
  return jsonb_build_object('ok', true, 'count', v_n);
end;
$$;

create or replace function public.admin_reset_draw(p_campaign text, p_tier integer)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare v_n integer;
begin
  if not is_admin() then return jsonb_build_object('ok', false, 'code', 'not_admin'); end if;
  if exists (select 1 from prize_entries where campaign_id = p_campaign and tier_n = p_tier
              and (win_mail_requested_at is not null or win_notified_at is not null)) then
    return jsonb_build_object('ok', false, 'code', 'notified');
  end if;
  update prize_entries set status = 'applied', drawn_at = null
   where campaign_id = p_campaign and tier_n = p_tier and status in ('won','lost');
  get diagnostics v_n = row_count;
  return jsonb_build_object('ok', true, 'code', 'reset', 'count', v_n);
end;
$$;

revoke all on function public.admin_request_mails(text, integer, text) from public, anon;
grant execute on function public.admin_request_mails(text, integer, text) to authenticated;
revoke all on function public.gas_win_notices(text) from public, anon, authenticated;
revoke all on function public.gas_notice_failed(text, bigint[], text) from public, anon, authenticated;
grant execute on function public.gas_win_notices(text) to anon;
grant execute on function public.gas_notice_failed(text, bigint[], text) to anon;

commit;

select (select count(*) from information_schema.columns where table_name = 'prize_entries' and column_name in ('win_mail_requested_at','ship_mail_requested_at')) as req_cols,
       (select count(*) from pg_proc where proname = 'admin_request_mails') as req_func;

-- ============ 下書きを外から読めないようにする（2026-12-22） ============
-- キャンペーンの表は直接読ませない。読むのは campaign_list() だけ（公開分だけを返し、下書きは担当の運営だけ）
drop policy if exists "campaigns readable" on public.campaigns;
drop policy if exists "campaign facilities readable" on public.campaign_facilities;
drop policy if exists "campaign tiers readable" on public.campaign_tiers;
revoke select on public.campaigns, public.campaign_facilities, public.campaign_tiers from anon, authenticated;

-- ============ 開始日時になったら自動で公開する（2026-12-22） ============
-- 設定ページの「公開」で「開始日時に自動で公開」を選ぶと config.autoPublish = true（published は false のまま）。開始日時を過ぎると campaign_list() が返すようになる
create or replace function public.campaign_list(p_all boolean default false)
returns jsonb
language sql
stable
security definer
set search_path = public
as $$
  select coalesce(jsonb_agg(
    c.config
    || jsonb_build_object(
      'id', c.id, 'name', c.name,
      'start', to_char(c.starts_at at time zone 'Asia/Tokyo', 'YYYY-MM-DD"T"HH24:MI:SS"+09:00"'),
      'end',   to_char(c.ends_at   at time zone 'Asia/Tokyo', 'YYYY-MM-DD"T"HH24:MI:SS"+09:00"'),
      'checkin', case when c.require_gps then 'qr+gps' else 'qr' end,
      'radius', c.radius_m,
      'apply', c.apply_open,
      'applyUntil', case when c.apply_until is null then null else to_char(c.apply_until at time zone 'Asia/Tokyo', 'YYYY-MM-DD"T"HH24:MI:SS"+09:00"') end,
      'published', c.published, 'sort', c.sort,
      'facilities', case when c.facilities_all then to_jsonb('all'::text)
                    else coalesce((select jsonb_agg(cf.facility_id order by cf.facility_id) from campaign_facilities cf where cf.campaign_id = c.id), '[]'::jsonb) end,
      'tiers', coalesce((select jsonb_agg(jsonb_strip_nulls(jsonb_build_object('n', t.n, 'label', t.label, 'kind', t.kind, 'winners', t.winners)) order by t.n)
                         from campaign_tiers t where t.campaign_id = c.id), '[]'::jsonb)
    ) order by c.sort, c.starts_at), '[]'::jsonb)
  from campaigns c
  -- 公開する条件：「公開する」にしてある、または「開始日時に自動で公開」で開始日時を過ぎている（時刻はそのつど見るので、当日の作業は要らない）
  -- p_all（設定ページ・QR印刷）：運営は担当のキャンペーンだけ（下書きも含む）。それ以外はアプリと同じ公開分
  where case when p_all and public.is_admin() then public.is_campaign_admin(c.id) else c.published or ((c.config->>'autoPublish') = 'true' and c.starts_at <= now()) end
$$;

-- ============ 公開日時を、スタンプの開始日時と別に決められるようにする（2026-12-23） ============
-- config.publishAt（日本時間、例 2027-01-14T10:00:00+09:00）を過ぎるとページが出る。スタンプ・応募は今までどおり starts_at から（stamp_checkin / apply_prize が見る）
create or replace function public.campaign_list(p_all boolean default false)
returns jsonb
language sql
stable
security definer
set search_path = public
as $$
  select coalesce(jsonb_agg(
    c.config
    || jsonb_build_object(
      'id', c.id, 'name', c.name,
      'start', to_char(c.starts_at at time zone 'Asia/Tokyo', 'YYYY-MM-DD"T"HH24:MI:SS"+09:00"'),
      'end',   to_char(c.ends_at   at time zone 'Asia/Tokyo', 'YYYY-MM-DD"T"HH24:MI:SS"+09:00"'),
      'checkin', case when c.require_gps then 'qr+gps' else 'qr' end,
      'radius', c.radius_m,
      'apply', c.apply_open,
      'applyUntil', case when c.apply_until is null then null else to_char(c.apply_until at time zone 'Asia/Tokyo', 'YYYY-MM-DD"T"HH24:MI:SS"+09:00"') end,
      'published', c.published, 'sort', c.sort,
      'facilities', case when c.facilities_all then to_jsonb('all'::text)
                    else coalesce((select jsonb_agg(cf.facility_id order by cf.facility_id) from campaign_facilities cf where cf.campaign_id = c.id), '[]'::jsonb) end,
      'tiers', coalesce((select jsonb_agg(jsonb_strip_nulls(jsonb_build_object('n', t.n, 'label', t.label, 'kind', t.kind, 'winners', t.winners)) order by t.n)
                         from campaign_tiers t where t.campaign_id = c.id), '[]'::jsonb)
    ) order by c.sort, c.starts_at), '[]'::jsonb)
  from campaigns c
  -- 公開する条件：「公開する」にしてある、または「日時を決めて自動で公開」で公開日時（publishAt。空なら開始日時）を過ぎている（時刻はそのつど見るので、当日の作業は要らない）
  -- p_all（設定ページ・QR印刷）：運営は担当のキャンペーンだけ（下書きも含む）。それ以外はアプリと同じ公開分
  where case when p_all and public.is_admin() then public.is_campaign_admin(c.id) else c.published or ((c.config->>'autoPublish') = 'true' and now() >=
      case when c.config->>'publishAt' ~ '^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}[+]09:00$' then (c.config->>'publishAt')::timestamptz else c.starts_at end) end
$$;

-- ============ 来店スタンプ：同じ施設で1日1回（2026-12-28） ============
-- visits＝施設に来た記録。はじめてのスタンプも2回目以降も、1日1行ずつ残す（キャンペーンのQRで押した分は campaign_id 付き）。
-- stamps（1施設1つ・キャンペーンごとに1施設1つ）はそのまま。施設の数で数える景品の条件は変わらない。
-- キャンペーンの数え方は config.countBy：'visits'＝来店の回数（1日1回）、なし＝今までどおり施設の数
create table if not exists public.visits (
  id          bigint generated always as identity primary key,
  user_id     uuid not null references auth.users(id) on delete cascade,
  facility_id text not null references public.facilities(id),
  campaign_id text,                       -- null＝ふだんのスタンプ
  visited_at  timestamptz not null default now(),
  visit_date  date not null default (now() at time zone 'Asia/Tokyo')::date,
  lat         double precision,
  lng         double precision,
  accuracy_m  double precision,
  distance_m  double precision
);
create unique index if not exists visits_daily on public.visits (user_id, facility_id, coalesce(campaign_id, ''), visit_date);
create index if not exists visits_campaign on public.visits (campaign_id, user_id);
alter table public.visits enable row level security;
drop policy if exists "own visits readable" on public.visits;
create policy "own visits readable" on public.visits for select using (auth.uid() = user_id);
revoke all on public.visits from anon, authenticated;
grant select on public.visits to authenticated;   -- 書き込みは stamp_checkin() だけ

-- これまでのスタンプを1回目の来店として写す
insert into public.visits (user_id, facility_id, campaign_id, visited_at, visit_date, lat, lng, accuracy_m, distance_m)
select user_id, facility_id, campaign_id, stamped_at, stamp_date, lat, lng, accuracy_m, distance_m from public.stamps
on conflict do nothing;

-- キャンペーンのスタンプの一覧（数え方に合わせて、施設の数なら stamps、来店の回数なら visits）。集計と特典の判定はこれを使う。
-- p_campaign を null にすると、全体の押した記録（ふだん・キャンペーン、2回目以降の来店も含む）
create or replace function public.camp_presses(p_campaign text)
returns table (id bigint, user_id uuid, facility_id text, campaign_id text, stamped_at timestamptz, stamp_date date,
               lat double precision, lng double precision, accuracy_m double precision, distance_m double precision)
language sql
stable
security definer
set search_path = public
as $$
  select s.id, s.user_id, s.facility_id, s.campaign_id, s.stamped_at, s.stamp_date, s.lat, s.lng, s.accuracy_m, s.distance_m
    from stamps s
   where s.campaign_id = p_campaign
     and not exists (select 1 from campaigns c where c.id = p_campaign and c.config->>'countBy' = 'visits')
  union all
  select v.id, v.user_id, v.facility_id, v.campaign_id, v.visited_at, v.visit_date, v.lat, v.lng, v.accuracy_m, v.distance_m
    from visits v
   where p_campaign is null
      or (v.campaign_id = p_campaign and exists (select 1 from campaigns c where c.id = p_campaign and c.config->>'countBy' = 'visits'))
$$;
revoke all on function public.camp_presses(text) from public, anon, authenticated;

-- 2回目以降の来店スタンプを押せる人：2026-12-30 から全員（それまでは運営メンバーだけ）
create or replace function public.visits_open()
returns boolean
language sql
stable
security definer
set search_path = public
as $$ select true $$;
revoke all on function public.visits_open() from public, anon, authenticated;

-- 押印：同じ施設でも日が変われば「来店」として残す。今日の分がもうあれば today
create or replace function public.stamp_checkin(p_facility text, p_campaign text, p_key text, p_lat double precision, p_lng double precision, p_accuracy double precision)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  c_max_accuracy  constant double precision := 500;  -- 館内・地下でも押せるように（150→500。2026-12-30）
  c_grace         constant double precision := 200;  -- 50→200（同上）
  c_daily_limit   constant integer := 5;   -- 2026-12-20 10→5
  c_max_speed_kmh constant double precision := 250;
  c_camp_max_acc  constant double precision := 1000; -- キャンペーン：館内・地下の粗い位置でも押せるように
  c_camp_grace    constant double precision := 500;
  v_radius double precision;
  v_maxacc double precision := c_max_accuracy;
  v_grace  double precision := c_grace;
  v_uid   uuid := auth.uid();
  v_f     facilities%rowtype;
  v_c     campaigns%rowtype;
  v_d     double precision;
  v_today date := (now() at time zone 'Asia/Tokyo')::date;
  v_last  visits%rowtype;
  v_had   boolean;   -- この施設（このキャンペーン）のスタンプをもう持っている＝今回は2回目以降の来店
  v_done  boolean;   -- 今日はもう押した
  v_km    double precision;
  v_h     double precision;
  v_res   text;
begin
  if v_uid is null then
    return jsonb_build_object('ok', false, 'code', 'not_signed_in');
  end if;

  v_had := exists (select 1 from stamps where user_id = v_uid and facility_id = p_facility and (p_campaign is null or campaign_id = p_campaign));
  v_done := v_had and exists (select 1 from visits where user_id = v_uid and facility_id = p_facility and visit_date = v_today
                                and (p_campaign is null or campaign_id = p_campaign));

  select * into v_f from facilities where id = p_facility and active;
  v_radius := v_f.radius_m;
  if p_campaign is not null then
    select * into v_c from campaigns where id = p_campaign;
    if found then v_radius := v_c.radius_m; v_maxacc := c_camp_max_acc; v_grace := c_camp_grace; end if;
  end if;

  if v_f.id is null then
    v_res := 'unknown_facility';
  elsif p_campaign is null and v_had and not public.visits_open() then
    v_res := 'already';
  elsif p_campaign is null and v_done then
    v_res := 'today';
  elsif p_campaign is not null and not exists (
      select 1 from campaigns c where c.id = p_campaign
        and (c.facilities_all or exists (select 1 from campaign_facilities cf where cf.campaign_id = c.id and cf.facility_id = p_facility))) then
    v_res := 'not_in_campaign';
  elsif p_campaign is not null and not public.is_campaign_admin(p_campaign) and (select now() < starts_at or now() > ends_at from campaigns where id = p_campaign) then
    -- そのキャンペーンの運営メンバー（is_campaign_admin）は期間外でもデモで押せる。開始前に押した分は admin_clear_test_stamps で消す
    v_res := 'out_of_period';
  elsif p_campaign is not null and coalesce((auth.jwt() ->> 'is_anonymous')::boolean, false) then
    -- 2026-12-20 キャンペーンのスタンプはログイン（LINE/Google）した人だけ。ふだんのスタンプはログインなしでも押せる
    v_res := 'login_required';
  elsif p_campaign is not null and v_had and not public.visits_open() and coalesce(v_c.config->>'countBy', '') <> 'visits' then
    v_res := 'already';
  elsif p_campaign is not null and v_done then
    v_res := 'today';
  elsif p_campaign is not null and (select require_qr from campaigns where id = p_campaign) and coalesce(p_key, '') = '' then
    v_res := 'need_qr';
  elsif p_campaign is not null and (select require_qr from campaigns where id = p_campaign)
        and not exists (select 1 from facility_keys where facility_id = p_facility and qr_key = p_key) then
    v_res := 'bad_qr';
  elsif p_campaign is not null and (public.is_campaign_admin(p_campaign) or not (select require_gps from campaigns where id = p_campaign)) then
    -- QRだけのキャンペーン、または運営メンバーのデモ：位置は見ない。1日の上限は一般の人だけ
    if not public.is_campaign_admin(p_campaign) and (select count(*) from visits where user_id = v_uid and visit_date = v_today) >= c_daily_limit then
      v_res := 'daily_limit';
    else
      v_res := 'ok';
    end if;
  elsif p_lat is null or p_lng is null or p_accuracy is null
        or p_lat = 'NaN' or p_lng = 'NaN' or p_accuracy = 'NaN'
        or p_lat not between -90 and 90 or p_lng not between -180 and 180 or p_accuracy < 0 then
    -- 位置が必要なのに、位置が空・正しくない（2026-12-20：空だと距離が null になり合格していた）
    v_res := 'no_location';
  elsif p_accuracy > v_maxacc then
    v_res := 'low_accuracy';
  else
    v_d := distance_m(p_lat, p_lng, v_f.lat, v_f.lng);
    if v_d - least(p_accuracy, v_grace) > v_radius then
      v_res := 'too_far';
    elsif (select count(*) from visits where user_id = v_uid and visit_date = v_today) >= c_daily_limit then
      v_res := 'daily_limit';
    else
      select * into v_last from visits where user_id = v_uid and lat is not null order by visited_at desc limit 1;  -- QRだけのスタンプは位置がないので除く
      if found then
        v_km := distance_m(v_last.lat, v_last.lng, p_lat, p_lng) / 1000;
        v_h  := greatest(extract(epoch from (now() - v_last.visited_at)) / 3600, 1.0 / 60);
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
    if not v_had then
      insert into stamps (user_id, facility_id, campaign_id, lat, lng, accuracy_m, distance_m)
      values (v_uid, p_facility, p_campaign, p_lat, p_lng, p_accuracy, v_d);
    end if;
    insert into visits (user_id, facility_id, campaign_id, lat, lng, accuracy_m, distance_m)
    values (v_uid, p_facility, p_campaign, p_lat, p_lng, p_accuracy, v_d)
    on conflict do nothing;
  end if;

  -- code：ok＝はじめてのスタンプ、visit＝2回目以降の来店
  return jsonb_build_object('ok', v_res = 'ok', 'code', case when v_res = 'ok' and v_had then 'visit' else v_res end, 'distance_m', round(coalesce(v_d, 0)));
end;
$$;

-- 手渡し特典・応募：キャンペーンの数え方で数える
create or replace function public.claim_perk(p_campaign text, p_tier integer)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  v_uid uuid := auth.uid();
  v_t   campaign_tiers%rowtype;
  v_n   integer;
  v_fac text;
  v_at  timestamptz;
begin
  if v_uid is null then return jsonb_build_object('ok', false, 'code', 'not_signed_in'); end if;
  select * into v_t from campaign_tiers where campaign_id = p_campaign and n = p_tier;
  if not found or v_t.kind <> 'handout' then return jsonb_build_object('ok', false, 'code', 'not_applicable'); end if;
  select received_at into v_at from perk_receipts where campaign_id = p_campaign and tier_n = p_tier and user_id = v_uid;
  if v_at is not null then return jsonb_build_object('ok', true, 'code', 'already', 'received_at', v_at); end if;
  select count(*) into v_n from camp_presses(p_campaign) where user_id = v_uid;
  if v_n < v_t.n then return jsonb_build_object('ok', false, 'code', 'not_enough', 'stamps', v_n); end if;
  select facility_id into v_fac from camp_presses(p_campaign) where user_id = v_uid order by stamped_at desc limit 1;
  insert into perk_receipts (campaign_id, tier_n, user_id, facility_id) values (p_campaign, p_tier, v_uid, v_fac)
  returning received_at into v_at;
  return jsonb_build_object('ok', true, 'code', 'received', 'received_at', v_at);
end;
$$;

create or replace function public.apply_prize(p_campaign text, p_tier integer, p_survey jsonb default null, p_consent boolean default null)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  v_uid uuid := auth.uid();
  v_c   campaigns%rowtype;
  v_t   campaign_tiers%rowtype;
  v_n   integer;
  v_p   jsonb;
  v_id  bigint;
  v_share text;
begin
  if v_uid is null or coalesce((auth.jwt() ->> 'is_anonymous')::boolean, false) then
    return jsonb_build_object('ok', false, 'code', 'need_login');
  end if;
  select * into v_c from campaigns where id = p_campaign;
  if not found then return jsonb_build_object('ok', false, 'code', 'unknown_campaign'); end if;
  select * into v_t from campaign_tiers where campaign_id = p_campaign and n = p_tier;
  if not found or v_t.kind not in ('gift','lottery') then return jsonb_build_object('ok', false, 'code', 'not_applicable'); end if;
  if not v_c.apply_open then return jsonb_build_object('ok', false, 'code', 'apply_closed'); end if;
  -- 2026-12-20 そのキャンペーンの運営メンバー（is_campaign_admin）は期間外でもデモで応募できる。開始前の応募は admin_clear_test_stamps で消す
  if (now() < v_c.starts_at or now() > coalesce(v_c.apply_until, v_c.ends_at)) and not public.is_campaign_admin(p_campaign) then
    return jsonb_build_object('ok', false, 'code', 'out_of_period');
  end if;
  if exists (select 1 from prize_entries where campaign_id = p_campaign and tier_n = p_tier and user_id = v_uid) then
    return jsonb_build_object('ok', false, 'code', 'already');
  end if;
  select count(*) into v_n from camp_presses(p_campaign) where user_id = v_uid;
  if v_n < v_t.n then return jsonb_build_object('ok', false, 'code', 'not_enough', 'stamps', v_n); end if;

  -- 応募者情報の提供先（キャンペーン設定の shareTo）があるときは、同意（p_consent=true）がないと応募できない。
  -- 同意した日時と、そのときの提供先を応募に残す（2026-12-20）
  v_share := nullif(trim(coalesce(v_c.config->>'shareTo', '')), '');
  if v_share is not null and p_consent is not true then
    return jsonb_build_object('ok', false, 'code', 'need_consent');
  end if;

  -- プロフィール（マイページの「プロフィール編集」で入力、上の「プロフィール」の節）。お名前・電話・郵便番号・都道府県・住所が必要
  select to_jsonb(p) into v_p from profiles p where p.user_id = v_uid;
  if v_p is null or coalesce(trim(v_p->>'full_name'), '') = '' or coalesce(trim(v_p->>'postal_code'), '') = ''
     or coalesce(trim(v_p->>'prefecture'), '') = ''
     or coalesce(trim(v_p->>'address'), '') = '' or coalesce(trim(v_p->>'phone'), '') = '' then
    return jsonb_build_object('ok', false, 'code', 'need_profile');
  end if;

  insert into prize_entries (campaign_id, tier_n, user_id, stamps_count, kind, full_name, full_name_kana, postal_code, prefecture, address, building, phone, email, survey, consent_share_to, consent_at)
  values (p_campaign, p_tier, v_uid, v_n, v_t.kind, trim(v_p->>'full_name'), nullif(trim(v_p->>'full_name_kana'), ''),
          trim(v_p->>'postal_code'), trim(v_p->>'prefecture'), trim(v_p->>'address'), nullif(trim(v_p->>'building'), ''), trim(v_p->>'phone'),
          coalesce(nullif(trim(v_p->>'email'), ''), (select email from auth.users where id = v_uid)),
          case when jsonb_typeof(p_survey) = 'object' and length(p_survey::text) <= 8000 then p_survey end,
          v_share, case when v_share is not null then now() end)
  returning id into v_id;
  return jsonb_build_object('ok', true, 'code', 'applied', 'id', v_id);
end;
$$;

-- ログインの引き継ぎ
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
  -- 来店の記録も移す（同じ日・同じ施設が両方にあれば1つにする）
  delete from visits a using visits t
   where a.user_id = v_anon and t.user_id = v_uid and a.facility_id = t.facility_id and a.visit_date = t.visit_date
     and coalesce(a.campaign_id, '') = coalesce(t.campaign_id, '');
  update visits set user_id = v_uid where user_id = v_anon;
  update checkin_attempts set user_id = v_uid where user_id = v_anon;
  -- 手渡し特典の受け取り記録も移す（両方にあればログイン先を残す）
  delete from perk_receipts a using perk_receipts t
   where a.user_id = v_anon and t.user_id = v_uid and a.campaign_id = t.campaign_id and a.tier_n = t.tier_n;
  update perk_receipts set user_id = v_uid where user_id = v_anon;
  -- 流入元の記録も移す（同じ日・同じ流入元が両方にあればログイン先を残す）
  delete from visit_sources a using visit_sources t
   where a.user_id = v_anon and t.user_id = v_uid and a.source = t.source and a.at_date = t.at_date
     and coalesce(a.campaign_id, '') = coalesce(t.campaign_id, '') and coalesce(a.facility_id, '') = coalesce(t.facility_id, '');
  update visit_sources set user_id = v_uid where user_id = v_anon;
  -- 施設の追加リクエストも移す（同じ名前が両方にあればログイン先を残す）
  delete from facility_requests a using facility_requests t
   where a.user_id = v_anon and t.user_id = v_uid and request_key(a.name) = request_key(t.name);
  update facility_requests set user_id = v_uid where user_id = v_anon;
  -- チェックインも移す（同じ施設・同じ日が両方にあれば1つにする）
  delete from checkins a using checkins t
   where a.user_id = v_anon and t.user_id = v_uid and request_key(a.name) = request_key(t.name)
     and a.pref = t.pref and a.city = t.city and a.visit_date = t.visit_date;
  update checkins set user_id = v_uid where user_id = v_anon;
  -- 匿名のうちに決めた表示名は、ログイン先にまだ表示名がなければ引き継ぐ
  insert into profiles (user_id, display_name)
    select v_uid, display_name from profiles where user_id = v_anon and display_name is not null
  on conflict (user_id) do update set display_name = excluded.display_name
    where profiles.display_name is null;
  delete from auth.users where id = v_anon and is_anonymous;  -- 空になった匿名ユーザーを消す
  return jsonb_build_object('ok', true, 'code', 'merged', 'moved', v_n);
end;
$$;

-- 運営の集計：キャンペーンの数え方に合わせる
create or replace function public.admin_campaign_stats(p_campaign text)
returns jsonb
language plpgsql
stable
security definer
set search_path = public
as $$
declare
  v_c     campaigns%rowtype;
  v_today date := (now() at time zone 'Asia/Tokyo')::date;
  v_from  date;
  v_to    date;
begin
  if not is_campaign_admin(p_campaign) then return null; end if;
  select * into v_c from campaigns where id = p_campaign;
  if not found then return jsonb_build_object('error', 'unknown_campaign'); end if;
  v_from := (v_c.starts_at at time zone 'Asia/Tokyo')::date;
  v_to   := least((v_c.ends_at at time zone 'Asia/Tokyo')::date, v_today);
  -- 開始前のときも、押印があれば（テスト等）その日から出す
  v_from := least(v_from, coalesce((select min(stamp_date) from camp_presses(p_campaign)), v_from));
  v_to   := greatest(v_to, coalesce((select max(stamp_date) from camp_presses(p_campaign)), v_to));
  if v_to < v_from then v_to := v_from; end if;
  if v_to - v_from > 400 then v_from := v_to - 400; end if;
  return jsonb_build_object(
    'generated_at', now(),
    'id', v_c.id, 'name', v_c.name, 'count_by', coalesce(v_c.config->>'countBy', 'facilities'),
    'start', to_char(v_c.starts_at at time zone 'Asia/Tokyo', 'YYYY-MM-DD'),
    'end',   to_char(v_c.ends_at   at time zone 'Asia/Tokyo', 'YYYY-MM-DD'),
    'totals', (select jsonb_build_object(
        'stamps', count(*),
        'participants', count(distinct s.user_id),
        'signed_in', count(distinct s.user_id) filter (where not coalesce(u.is_anonymous, true)),
        'stamped_facilities', count(distinct s.facility_id),
        'facilities', case when v_c.facilities_all then (select count(*) from facilities where active)
                      else (select count(*) from campaign_facilities cf where cf.campaign_id = v_c.id) end)
      from camp_presses(p_campaign) s left join auth.users u on u.id = s.user_id),
    'daily', (select coalesce(jsonb_agg(jsonb_build_object(
          'd', to_char(g.d, 'YYYY-MM-DD'),
          'stamps', coalesce(st.n, 0), 'participants', coalesce(st.u, 0), 'new_participants', coalesce(np.n, 0)) order by g.d), '[]'::jsonb)
      from generate_series(v_from, v_to, interval '1 day') g(d)
      left join (select stamp_date, count(*) n, count(distinct user_id) u from camp_presses(p_campaign) group by stamp_date) st on st.stamp_date = g.d::date
      left join (select f, count(*) n from (select min(stamp_date) f from camp_presses(p_campaign) group by user_id) x group by f) np on np.f = g.d::date),
    'facilities', (select coalesce(jsonb_agg(jsonb_build_object('id', f.id, 'name', f.name, 'pref', f.pref, 'city', f.city,
          'stamps', coalesce(x.n, 0), 'participants', coalesce(x.u, 0), 'perks', coalesce(pr.n, 0)) order by coalesce(x.n, 0) desc, f.id), '[]'::jsonb)
      from facilities f
      left join (select facility_id, count(*) n, count(distinct user_id) u from camp_presses(p_campaign) group by facility_id) x on x.facility_id = f.id
      left join (select facility_id, count(*) n from perk_receipts where campaign_id = p_campaign group by facility_id) pr on pr.facility_id = f.id
      where (v_c.facilities_all and f.active) or exists (select 1 from campaign_facilities cf where cf.campaign_id = v_c.id and cf.facility_id = f.id)
         or x.n is not null),
    'tiers', (select coalesce(jsonb_agg(jsonb_build_object('n', t.n, 'label', t.label, 'kind', t.kind,
          'reached', (select count(*) from (select user_id from camp_presses(p_campaign) group by user_id having count(*) >= t.n) r),
          'perks',   (select count(*) from perk_receipts p where p.campaign_id = p_campaign and p.tier_n = t.n),
          'entries', (select count(*) from prize_entries e where e.campaign_id = p_campaign and e.tier_n = t.n and e.status <> 'canceled'),
          'won',     (select count(*) from prize_entries e where e.campaign_id = p_campaign and e.tier_n = t.n and e.status in ('won','shipped'))) order by t.n), '[]'::jsonb)
      from campaign_tiers t where t.campaign_id = p_campaign)
  );
end;
$$;

create or replace function public.admin_facility_report(p_campaign text)
returns jsonb
language plpgsql
stable
security definer
set search_path = public
as $$
declare
  v_c     campaigns%rowtype;
  v_today date := (now() at time zone 'Asia/Tokyo')::date;
  v_from  date;
  v_to    date;
  v_weeks integer;
  v       jsonb;
begin
  if not is_campaign_admin(p_campaign) then return null; end if;
  select * into v_c from campaigns where id = p_campaign;
  if not found then return jsonb_build_object('error', 'unknown_campaign'); end if;
  v_from := (v_c.starts_at at time zone 'Asia/Tokyo')::date;
  v_to   := least((v_c.ends_at at time zone 'Asia/Tokyo')::date, v_today);
  v_from := least(v_from, coalesce((select min(stamp_date) from camp_presses(p_campaign)), v_from));
  v_to   := greatest(v_to, coalesce((select max(stamp_date) from camp_presses(p_campaign)), v_to));
  if v_to < v_from then v_to := v_from; end if;
  v_weeks := least((v_to - v_from) / 7 + 1, 60);
  with st as (
    select s.id, s.user_id, s.facility_id, s.stamped_at, s.stamp_date, (s.stamped_at at time zone 'Asia/Tokyo') as lt
      from camp_presses(p_campaign) s
  ), pu as (
    select user_id, count(*) n, min(stamped_at) t from st group by user_id
  ), firsts as (   -- その人のこのキャンペーンで最初のスタンプ
    select distinct on (user_id) user_id, facility_id from st order by user_id, stamped_at, id
  ), ft as (       -- その人が最初に来た流入元（最初の押印より前）
    select distinct on (v.user_id) v.user_id, v.source, v.facility_id
      from visit_sources v join pu on pu.user_id = v.user_id
     where v.at <= pu.t + interval '5 minutes'
     order by v.user_id, v.at, v.id
  ), fac as (
    select f.id, f.name, f.pref, f.city from facilities f
     where (v_c.facilities_all and f.active)
        or exists (select 1 from campaign_facilities cf where cf.campaign_id = v_c.id and cf.facility_id = f.id)
        or exists (select 1 from st where st.facility_id = f.id)
  )
  select coalesce(jsonb_agg(jsonb_build_object(
      'id', fac.id, 'name', fac.name, 'pref', fac.pref, 'city', fac.city,
      'stamps', (select count(*) from st where st.facility_id = fac.id),
      'perks', (select count(*) from perk_receipts p where p.campaign_id = p_campaign and p.facility_id = fac.id),
      'first_here', (select count(*) from firsts where firsts.facility_id = fac.id),
      'pop_start', (select count(*) from ft where ft.source = 'qr' and ft.facility_id = fac.id),
      'avg_cards', (select round(avg(pu.n), 1) from pu where exists (select 1 from st where st.user_id = pu.user_id and st.facility_id = fac.id)),
      'weekly', (select jsonb_agg(coalesce(q.c, 0) order by w) from generate_series(0, v_weeks - 1) w
                   left join (select (st.stamp_date - v_from) / 7 wk, count(*) c from st where st.facility_id = fac.id group by 1) q on q.wk = w),
      'dow', (select jsonb_agg(coalesce(q.c, 0) order by d) from generate_series(1, 7) d
                left join (select extract(isodow from lt)::int dw, count(*) c from st where st.facility_id = fac.id group by 1) q on q.dw = d),
      'hours', (select jsonb_agg(coalesce(q.c, 0) order by h) from generate_series(0, 23) h
                  left join (select extract(hour from lt)::int hr, count(*) c from st where st.facility_id = fac.id group by 1) q on q.hr = h),
      'attempts', (select coalesce(jsonb_object_agg(result, n), '{}'::jsonb) from (
                     select a.result, count(*) n from checkin_attempts a
                      where a.campaign_id = p_campaign and a.facility_id = fac.id and a.result not in ('ok', 'already', 'today')
                      group by a.result) y)
    ) order by fac.id), '[]'::jsonb)
    into v from fac;
  return jsonb_build_object(
    'generated_at', now(), 'id', v_c.id, 'name', v_c.name, 'count_by', coalesce(v_c.config->>'countBy', 'facilities'),
    'start', to_char(v_c.starts_at at time zone 'Asia/Tokyo', 'YYYY-MM-DD'),
    'end',   to_char(v_c.ends_at   at time zone 'Asia/Tokyo', 'YYYY-MM-DD'),
    'from', to_char(v_from, 'YYYY-MM-DD'), 'weeks', v_weeks,
    'facilities', v);
end;
$$;

create or replace function public.admin_suspicious(p_campaign text)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare v jsonb;
begin
  if not public.is_campaign_admin(p_campaign) then return jsonb_build_object('ok', false, 'code', 'not_admin'); end if;
  with st as (
    select s.*, f.name as fname,
           lag(s.stamped_at)  over w as prev_at,
           lag(s.facility_id) over w as prev_f,
           lag(s.lat) over w as prev_lat, lag(s.lng) over w as prev_lng
      from camp_presses(p_campaign) s join facilities f on f.id = s.facility_id
    window w as (partition by s.user_id order by s.stamped_at)
  ), su as (
    select user_id,
           count(*) as stamps,
           count(*) filter (where lat is not null and distance_m is not null and distance_m < 3) as exact_pos,
           count(*) filter (where accuracy_m is not null) as with_acc,
           count(distinct accuracy_m) filter (where accuracy_m is not null) as acc_kinds,
           count(*) filter (where prev_at is not null and prev_f <> facility_id and stamped_at - prev_at < interval '20 minutes') as rapid,
           count(distinct facility_id) as facs,   -- 同じ施設に通うと精度がそろいやすいので、3施設以上のときだけ見る
           max(stamped_at) as last_at
      from st group by user_id
  ), sd as (
    select user_id, max(n) as max_day from (select user_id, stamp_date, count(*) n from st group by 1, 2) x group by 1
  ), at as (
    select user_id,
           count(*) filter (where result = 'bad_qr') as bad_qr,
           count(*) filter (where result = 'no_location') as no_location,
           count(*) filter (where result = 'too_far') as too_far,
           count(*) filter (where result = 'too_fast') as too_fast,
           count(*) filter (where result = 'low_accuracy') as low_accuracy,
           count(*) filter (where result = 'daily_limit') as daily_limit
      from checkin_attempts where campaign_id = p_campaign and user_id is not null group by user_id
  ), u as (
    select coalesce(su.user_id, at.user_id) as user_id,
           coalesce(su.stamps, 0) stamps, coalesce(su.exact_pos, 0) exact_pos,
           (coalesce(su.with_acc, 0) >= 3 and su.acc_kinds = 1 and su.facs >= 3) as same_acc,
           coalesce(su.rapid, 0) rapid, coalesce(sd.max_day, 0) max_day, su.last_at,
           coalesce(at.bad_qr, 0) bad_qr, coalesce(at.no_location, 0) no_location, coalesce(at.too_far, 0) too_far,
           coalesce(at.too_fast, 0) too_fast, coalesce(at.low_accuracy, 0) low_accuracy, coalesce(at.daily_limit, 0) daily_limit
      from su full join at on at.user_id = su.user_id left join sd on sd.user_id = coalesce(su.user_id, at.user_id)
  ), flagged as (
    select u.*,
           (u.bad_qr * 3 + u.too_fast * 3 + u.exact_pos * 3 + case when u.same_acc then 3 else 0 end + u.rapid * 2
            + u.no_location + u.too_far + u.daily_limit) as score
      from u
     where u.bad_qr > 0 or u.too_fast > 0 or u.exact_pos > 0 or u.same_acc or u.rapid > 0
        or u.no_location > 0 or u.too_far >= 2 or u.daily_limit > 0
     order by score desc, stamps desc limit 300
  )
  select coalesce(jsonb_agg(jsonb_build_object(
           'user', left(fl.user_id::text, 8), 'user_id', fl.user_id, 'score', fl.score,
           'stamps', fl.stamps, 'exact_pos', fl.exact_pos, 'same_acc', fl.same_acc, 'rapid', fl.rapid, 'max_day', fl.max_day,
           'bad_qr', fl.bad_qr, 'no_location', fl.no_location, 'too_far', fl.too_far, 'too_fast', fl.too_fast,
           'low_accuracy', fl.low_accuracy, 'daily_limit', fl.daily_limit, 'last_at', fl.last_at,
           'anonymous', coalesce(au.is_anonymous, false),
           'staff', exists (select 1 from admins a where a.user_id = fl.user_id)
                    or exists (select 1 from admin_members m where m.email = lower(au.email) and au.email_confirmed_at is not null),
           'entries', (select coalesce(jsonb_agg(jsonb_build_object('id', e.id, 'tier', e.tier_n, 'status', e.status, 'name', e.full_name) order by e.id), '[]'::jsonb)
                         from prize_entries e where e.campaign_id = p_campaign and e.user_id = fl.user_id),
           'log', (select coalesce(jsonb_agg(x order by x->>'at' desc), '[]'::jsonb) from (
                     select jsonb_build_object('at', a.at, 'facility', coalesce(f.name, a.facility_id), 'result', a.result,
                                               'distance_m', round(a.distance_m::numeric), 'accuracy_m', round(a.accuracy_m::numeric)) x
                       from checkin_attempts a left join facilities f on f.id = a.facility_id
                      where a.campaign_id = p_campaign and a.user_id = fl.user_id
                      order by a.at desc limit 30) l)
         ) order by fl.score desc, fl.stamps desc), '[]'::jsonb)
    into v
    from flagged fl left join auth.users au on au.id = fl.user_id;
  return jsonb_build_object('ok', true, 'users', v);
end;
$$;

create or replace function public.admin_source_stats(p_campaign text default null)
returns jsonb
language plpgsql
stable
security definer
set search_path = public
as $$
declare
  v jsonb;
begin
  if p_campaign is null then
    if not is_full_admin() then return null; end if;
  elsif not is_campaign_admin(p_campaign) then
    return null;
  end if;
  with pop as (   -- 数える人：このキャンペーンの画面・QRに来た人と、このキャンペーンで押した人
    select user_id from visit_sources where p_campaign is null or campaign_id = p_campaign
    union
    select user_id from camp_presses(p_campaign)
  ), fs as (
    select user_id, min(stamped_at) t, count(*) n from camp_presses(p_campaign) group by user_id
  ), ft as (
    select distinct on (v.user_id) v.user_id, v.source, v.facility_id
      from visit_sources v join pop on pop.user_id = v.user_id left join fs on fs.user_id = v.user_id
     where fs.t is null or v.at <= fs.t + interval '5 minutes'
     order by v.user_id, v.at, v.id
  ), en as (
    select distinct user_id from prize_entries where (p_campaign is null or campaign_id = p_campaign) and status <> 'canceled'
  ), x as (
    select pop.user_id, coalesce(ft.source, 'unknown') as source, ft.facility_id,
           fs.user_id is not null as stamped, en.user_id is not null as entered, coalesce(fs.n, 0) as n
      from pop left join ft on ft.user_id = pop.user_id left join fs on fs.user_id = pop.user_id left join en on en.user_id = pop.user_id
  )
  select jsonb_build_object(
    'generated_at', now(), 'campaign', p_campaign,
    'totals', (select jsonb_build_object('people', count(*), 'stamped', count(*) filter (where stamped), 'entered', count(*) filter (where entered),
                                         'measured', count(*) filter (where source <> 'unknown')) from x),
    'sources', (select coalesce(jsonb_agg(r order by (r->>'people')::int desc), '[]'::jsonb) from (
        select jsonb_build_object('source', source, 'people', count(*), 'stamped', count(*) filter (where stamped),
                                  'entered', count(*) filter (where entered), 'stamps', sum(n)) r
          from x group by source) y),
    -- 施設のQR POPから始めた人（施設別）
    'qr_facilities', (select coalesce(jsonb_agg(r order by (r->>'people')::int desc), '[]'::jsonb) from (
        select jsonb_build_object('id', x.facility_id, 'name', coalesce(f.name, x.facility_id), 'people', count(*), 'stamped', count(*) filter (where stamped)) r
          from x left join facilities f on f.id = x.facility_id where x.source = 'qr' and x.facility_id is not null group by x.facility_id, f.name) y),
    -- 1回でもその流入元から来た人（最初でなくても数える。1人が複数に入る）
    'touches', (select coalesce(jsonb_object_agg(source, n), '{}'::jsonb) from (
        select v.source, count(distinct v.user_id) n from visit_sources v join pop on pop.user_id = v.user_id
         where p_campaign is null or v.campaign_id = p_campaign or v.campaign_id is null group by v.source) y),
    -- 計測リンクを使わずに来た人の参照元（上位15）
    'ref_hosts', (select coalesce(jsonb_agg(jsonb_build_object('host', ref_host, 'people', n) order by n desc), '[]'::jsonb) from (
        select v.ref_host, count(distinct v.user_id) n from visit_sources v join pop on pop.user_id = v.user_id
         where v.ref_host is not null and (p_campaign is null or v.campaign_id = p_campaign or v.campaign_id is null)
         group by v.ref_host order by n desc limit 15) y)
  ) into v;
  return v;
end;
$$;

-- ダッシュボード：押した数・人は、2回目以降の来店も含めて数える
create or replace function public.admin_dashboard(p_days integer default 30)
returns jsonb
language plpgsql
stable
security definer
set search_path = public
as $$
declare
  v_days  integer := least(greatest(coalesce(p_days, 30), 7), 366);
  v_today date    := (now() at time zone 'Asia/Tokyo')::date;
  v_from  date;
begin
  if not is_full_admin() then return null; end if;
  v_from := v_today - (v_days - 1);
  return jsonb_build_object(
    'generated_at', now(),
    'days', v_days,
    -- アカウント（アプリを開いて押そうとした人を含む。運営のアカウントも入る）
    'users', (select jsonb_build_object(
        'total',     count(*),
        'anonymous', count(*) filter (where u.is_anonymous),
        'signed_in', count(*) filter (where not u.is_anonymous),
        'new_today', count(*) filter (where (u.created_at at time zone 'Asia/Tokyo')::date = v_today),
        'new_7d',    count(*) filter (where (u.created_at at time zone 'Asia/Tokyo')::date > v_today - 7))
      from auth.users u),
    -- 参加者＝スタンプを1つ以上押した人
    'participants', (select jsonb_build_object(
        'total',     count(*),
        'signed_in', count(*) filter (where not coalesce(u.is_anonymous, true)),
        'active_7d', count(*) filter (where p.last_date > v_today - 7),
        'active_today', count(*) filter (where p.last_date = v_today))
      from (select s.user_id, max(s.stamp_date) as last_date from camp_presses(null) s group by s.user_id) p
      left join auth.users u on u.id = p.user_id),
    'stamps', (select jsonb_build_object(
        'total',    count(*),
        'regular',  count(*) filter (where s.campaign_id is null),
        'campaign', count(*) filter (where s.campaign_id is not null),
        'today',    count(*) filter (where s.stamp_date = v_today),
        'last_7d',  count(*) filter (where s.stamp_date > v_today - 7),
        'facilities', count(distinct s.facility_id))
      from camp_presses(null) s),
    -- 来店の記録（同じ人・同じ施設・同じ日は1回と数える）。repeat＝2回目以降
    'visits', (select jsonb_build_object(
        'total',    coalesce(sum(x.n), 0),
        'repeat',   coalesce(sum(x.n - 1), 0),
        'repeaters', count(distinct x.user_id) filter (where x.n > 1),
        'today',    coalesce(sum(x.t), 0),
        'last_7d',  coalesce(sum(x.w), 0))
      from (select user_id, facility_id, count(distinct visit_date) n,
                   count(distinct visit_date) filter (where visit_date = v_today) t,
                   count(distinct visit_date) filter (where visit_date > v_today - 7) w
              from visits group by user_id, facility_id) x),
    'facilities_total', (select count(*) from facilities where active),
    -- 日別（日本時間）：押印数・押した人・新しい参加者・新しいアカウント
    'daily', (select coalesce(jsonb_agg(jsonb_build_object(
          'd', to_char(g.d, 'YYYY-MM-DD'),
          'stamps',   coalesce(st.n, 0),
          'stampers', coalesce(st.u, 0),
          'new_participants', coalesce(np.n, 0),
          'new_users', coalesce(nu.n, 0)) order by g.d), '[]'::jsonb)
      from generate_series(v_from, v_today, interval '1 day') as g(d)
      left join (select stamp_date, count(*) n, count(distinct user_id) u from camp_presses(null) where stamp_date >= v_from group by stamp_date) st on st.stamp_date = g.d::date
      left join (select f, count(*) n from (select min(stamp_date) f from camp_presses(null) group by user_id) x where f >= v_from group by f) np on np.f = g.d::date
      left join (select (created_at at time zone 'Asia/Tokyo')::date c, count(*) n from auth.users where (created_at at time zone 'Asia/Tokyo')::date >= v_from group by 1) nu on nu.c = g.d::date),
    -- スタンプの数ごとの人数
    'buckets', (select jsonb_build_object(
        '1',    count(*) filter (where n = 1),
        '2-4',  count(*) filter (where n between 2 and 4),
        '5-9',  count(*) filter (where n between 5 and 9),
        '10+',  count(*) filter (where n >= 10))
      from (select count(*) n from camp_presses(null) group by user_id) x),
    'campaigns', (select coalesce(jsonb_agg(jsonb_build_object(
          'id', c.id, 'name', c.name, 'published', c.published,
          'start', to_char(c.starts_at at time zone 'Asia/Tokyo', 'YYYY-MM-DD'),
          'end',   to_char(c.ends_at   at time zone 'Asia/Tokyo', 'YYYY-MM-DD'),
          'facilities', case when c.facilities_all then (select count(*) from facilities where active)
                        else (select count(*) from campaign_facilities cf where cf.campaign_id = c.id) end,
          'participants', (select count(distinct s.user_id) from camp_presses(c.id) s),
          'stamps',       (select count(*) from camp_presses(c.id) s),
          'entries',      (select count(*) from prize_entries e where e.campaign_id = c.id and e.status <> 'canceled'),
          'won',          (select count(*) from prize_entries e where e.campaign_id = c.id and e.status in ('won','shipped'))
        ) order by c.sort, c.starts_at), '[]'::jsonb)
      from campaigns c),
    'top_facilities', (select coalesce(jsonb_agg(jsonb_build_object('id', t.id, 'name', t.name, 'pref', t.pref, 'stamps', t.n, 'users', t.u) order by t.n desc, t.id), '[]'::jsonb) from (
        select f.id, f.name, f.pref, count(*) n, count(distinct s.user_id) u
        from camp_presses(null) s join facilities f on f.id = s.facility_id
        group by f.id, f.name, f.pref order by n desc, f.id limit 20) t),
    'prefs', (select coalesce(jsonb_agg(jsonb_build_object('pref', p.pref, 'facilities', p.fac, 'stamped_facilities', p.sf, 'stamps', p.st, 'users', p.us)
          order by p.st desc, p.fac desc), '[]'::jsonb)
      from (select coalesce(f.pref, '不明') pref, count(distinct f.id) fac, count(distinct s.facility_id) sf, count(s.id) st, count(distinct s.user_id) us
            from facilities f left join camp_presses(null) s on s.facility_id = f.id
            where f.active group by 1) p),
    -- 押印の試行（不合格を含む）の結果別件数（期間内）
    'attempts', (select coalesce(jsonb_object_agg(result, n), '{}'::jsonb)
      from (select result, count(*) n from checkin_attempts where (at at time zone 'Asia/Tokyo')::date >= v_from group by result) a)
  );
end;
$$;

-- 開始前のテストを消すとき・削除できるかの確認にも、来店の記録を含める
create or replace function public.admin_clear_test_stamps(p_campaign text)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  v_start timestamptz;
  v_s integer; v_p integer; v_e integer;
begin
  if not is_campaign_admin(p_campaign) then return jsonb_build_object('ok', false, 'code', 'not_admin'); end if;
  select starts_at into v_start from campaigns where id = p_campaign;
  if v_start is null then return jsonb_build_object('ok', false, 'code', 'unknown_campaign'); end if;
  delete from stamps where campaign_id = p_campaign and stamped_at < v_start;
  get diagnostics v_s = row_count;
  delete from visits where campaign_id = p_campaign and visited_at < v_start;
  -- テストのあと、期間に入ってからも押した人は、期間中の最初の来店をスタンプとして残す
  insert into stamps (user_id, facility_id, campaign_id, stamped_at, stamp_date, lat, lng, accuracy_m, distance_m)
  select distinct on (user_id, facility_id) user_id, facility_id, campaign_id, visited_at, visit_date, lat, lng, accuracy_m, distance_m
    from visits where campaign_id = p_campaign order by user_id, facility_id, visited_at
  on conflict do nothing;
  delete from perk_receipts where campaign_id = p_campaign and received_at < v_start;
  get diagnostics v_p = row_count;
  delete from checkin_attempts where campaign_id = p_campaign and at < v_start;
  -- 2026-12-20 開始前に運営がデモで応募した分も消す
  delete from prize_entries where campaign_id = p_campaign and applied_at < v_start;
  get diagnostics v_e = row_count;
  return jsonb_build_object('ok', true, 'stamps', v_s, 'perks', v_p, 'entries', v_e);
end;
$$;

create or replace function public.admin_delete_campaign(p_id text)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
begin
  if not is_campaign_admin(p_id) then return jsonb_build_object('ok', false, 'code', 'not_admin'); end if;
  if exists (select 1 from stamps where campaign_id = p_id) or exists (select 1 from visits where campaign_id = p_id) or exists (select 1 from prize_entries where campaign_id = p_id) then
    return jsonb_build_object('ok', false, 'code', 'in_use');
  end if;
  delete from campaign_tiers where campaign_id = p_id;
  delete from campaign_facilities where campaign_id = p_id;
  delete from campaigns where id = p_id;
  return jsonb_build_object('ok', found, 'code', 'deleted');
end;
$$;

create or replace function public.admin_delete_facility(p_id text)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
begin
  if not is_full_admin() then return jsonb_build_object('ok', false, 'code', 'not_admin'); end if;
  if exists (select 1 from stamps where facility_id = p_id) or exists (select 1 from visits where facility_id = p_id) or exists (select 1 from campaign_facilities where facility_id = p_id)
     or exists (select 1 from checkin_attempts where facility_id = p_id) then
    return jsonb_build_object('ok', false, 'code', 'in_use');
  end if;
  delete from facility_keys where facility_id = p_id;
  delete from facilities where id = p_id;
  return jsonb_build_object('ok', found, 'code', case when found then 'deleted' else 'not_found' end);
end;
$$;

-- ============ 施設の追加リクエスト（2026-12-30） ============
-- 載っていないサウナを利用者が教える。書き込みは submit_facility_request() だけ、読むのは管理者だけ
create table if not exists public.facility_requests (
  id          bigint generated always as identity primary key,
  user_id     uuid references auth.users(id) on delete set null,
  name        text not null,
  area        text,
  status      text not null default 'new' check (status in ('new','done')),
  created_at  timestamptz not null default now()
);
create index if not exists facility_requests_user_idx on public.facility_requests (user_id, created_at desc);
alter table public.facility_requests enable row level security;
revoke all on public.facility_requests from anon, authenticated;

-- 同じ名前をまとめるための形（全角半角・大文字小文字・空白の違いを無視）
create or replace function public.request_key(p text)
returns text language sql immutable set search_path = public
as $$ select regexp_replace(lower(normalize(coalesce(p, ''), NFKC)), '\s', '', 'g') $$;
revoke all on function public.request_key(text) from public, anon, authenticated;

create or replace function public.submit_facility_request(p_name text, p_area text default null)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  v_uid  uuid := auth.uid();
  v_name text := trim(coalesce(p_name, ''));
  v_area text := nullif(trim(coalesce(p_area, '')), '');
begin
  if v_uid is null then return jsonb_build_object('ok', false, 'code', 'need_session'); end if;
  if length(v_name) < 2 or length(v_name) > 60 or length(coalesce(v_area, '')) > 60 then return jsonb_build_object('ok', false, 'code', 'bad_name'); end if;
  -- 同じ人の同じ名前は1件だけ数える
  if exists (select 1 from facility_requests where user_id = v_uid and request_key(name) = request_key(v_name)) then
    return jsonb_build_object('ok', true, 'code', 'already');
  end if;
  if (select count(*) from facility_requests where user_id = v_uid and created_at > now() - interval '1 day') >= 10 then
    return jsonb_build_object('ok', false, 'code', 'too_many');
  end if;
  insert into facility_requests (user_id, name, area) values (v_uid, v_name, v_area);
  return jsonb_build_object('ok', true, 'code', 'received');
end
$$;
revoke all on function public.submit_facility_request(text, text) from public, anon;
grant execute on function public.submit_facility_request(text, text) to authenticated;

-- 管理者：名前ごとにまとめて、多い順
create or replace function public.admin_facility_requests()
returns jsonb
language plpgsql
stable
security definer
set search_path = public
as $$
begin
  if not public.is_full_admin() then raise exception 'forbidden' using errcode = '42501'; end if;
  return (select coalesce(jsonb_agg(to_jsonb(x) order by x.n desc, x.last_at desc), '[]'::jsonb) from (
    select request_key(name) as key, min(name) as name, string_agg(distinct area, '、') as areas, count(*) as n, max(created_at) as last_at
      from facility_requests where status = 'new' group by request_key(name) order by count(*) desc, max(created_at) desc limit 300) x);
end
$$;
revoke all on function public.admin_facility_requests() from public, anon;
grant execute on function public.admin_facility_requests() to authenticated;

create or replace function public.admin_facility_request_done(p_key text)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
begin
  if not public.is_full_admin() then return jsonb_build_object('ok', false, 'code', 'forbidden'); end if;
  update facility_requests set status = 'done' where status = 'new' and request_key(name) = p_key;
  return jsonb_build_object('ok', found);
end
$$;
revoke all on function public.admin_facility_request_done(text) from public, anon;
grant execute on function public.admin_facility_request_done(text) to authenticated;

-- ============ チェックイン（スタンプ対象外施設に行った日の記録・2027-01-01） ============
-- どの施設でも残せる「記録」（2027-01-02 から対象施設も。place_id に f004 などの施設IDが入る）。位置は確かめず、後からでも入れられる本人の申告。
-- スタンプ・来店（stamps・visits）とは別の表に置き、施設の数・景品・1日5個の上限には一切数えない。
-- 書き込みは add_checkin()・delete_checkin() だけ
create table if not exists public.checkins (
  id          bigint generated always as identity primary key,
  user_id     uuid not null references auth.users(id) on delete cascade,
  name        text not null,
  pref        text not null default '',
  city        text not null default '',
  place_id    text,                       -- 候補の一覧（saunas-osm.json）から選んだときの番号。手入力なら null
  visit_date  date not null,
  created_at  timestamptz not null default now()
);
create unique index if not exists checkins_once on public.checkins (user_id, public.request_key(name), pref, city, visit_date);
create index if not exists checkins_user_idx on public.checkins (user_id, visit_date desc);
alter table public.checkins enable row level security;
drop policy if exists "own checkins readable" on public.checkins;
create policy "own checkins readable" on public.checkins for select using (auth.uid() = user_id);
revoke all on public.checkins from anon, authenticated;
grant select on public.checkins to authenticated;

create or replace function public.add_checkin(p_name text, p_date date, p_pref text default null, p_city text default null, p_place text default null)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  v_uid  uuid := auth.uid();
  v_name text := btrim(regexp_replace(coalesce(p_name, ''), '\s+', ' ', 'g'));
  v_row  checkins%rowtype;
begin
  if v_uid is null then return jsonb_build_object('ok', false, 'code', 'not_signed_in'); end if;
  if char_length(v_name) < 2 or char_length(v_name) > 60 or request_key(v_name) = '' then return jsonb_build_object('ok', false, 'code', 'bad_name'); end if;
  if p_date is null or p_date > (now() at time zone 'Asia/Tokyo')::date or p_date < date '2000-01-01' then
    return jsonb_build_object('ok', false, 'code', 'bad_date');
  end if;
  if char_length(coalesce(p_pref, '')) > 10 or char_length(coalesce(p_city, '')) > 30 or char_length(coalesce(p_place, '')) > 30 then
    return jsonb_build_object('ok', false, 'code', 'bad_place');
  end if;
  perform pg_advisory_xact_lock(hashtext('checkin:' || v_uid::text));
  if (select count(*) from checkins where user_id = v_uid and created_at > now() - interval '1 day') >= 50 then
    return jsonb_build_object('ok', false, 'code', 'too_many');
  end if;
  insert into checkins (user_id, name, pref, city, place_id, visit_date)
    values (v_uid, v_name, btrim(coalesce(p_pref, '')), btrim(coalesce(p_city, '')), nullif(p_place, ''), p_date)
    on conflict do nothing returning * into v_row;
  if v_row.id is null then return jsonb_build_object('ok', false, 'code', 'already'); end if;
  return jsonb_build_object('ok', true, 'code', 'saved', 'id', v_row.id);
end;
$$;
revoke all on function public.add_checkin(text, date, text, text, text) from public, anon;
grant execute on function public.add_checkin(text, date, text, text, text) to authenticated;

create or replace function public.delete_checkin(p_id bigint)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
begin
  delete from checkins where id = p_id and user_id = auth.uid();
  return jsonb_build_object('ok', found, 'code', case when found then 'deleted' else 'not_found' end);
end;
$$;
revoke all on function public.delete_checkin(bigint) from public, anon;
grant execute on function public.delete_checkin(bigint) to authenticated;
