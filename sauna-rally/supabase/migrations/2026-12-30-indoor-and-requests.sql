-- 館内でも押せるように位置の誤差の上限をゆるめる（150→500m、差し引く誤差 50→200m）＋施設の追加リクエスト。schema.sql と同じ内容。
-- ステージングで試すとき：sed -E 's/search_path = public/search_path = staging/; s/\bpublic\./staging./g'
begin;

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

-- ログインしたときの引き継ぎに、施設の追加リクエストを足す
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
  -- 匿名のうちに決めた表示名は、ログイン先にまだ表示名がなければ引き継ぐ
  insert into profiles (user_id, display_name)
    select v_uid, display_name from profiles where user_id = v_anon and display_name is not null
  on conflict (user_id) do update set display_name = excluded.display_name
    where profiles.display_name is null;
  delete from auth.users where id = v_anon and is_anonymous;  -- 空になった匿名ユーザーを消す
  return jsonb_build_object('ok', true, 'code', 'merged', 'moved', v_n);
end;
$$;

notify pgrst, 'reload schema';
commit;
