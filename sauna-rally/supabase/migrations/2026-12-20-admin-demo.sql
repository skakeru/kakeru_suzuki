-- 2026-12-20 キャンペーンごとの運営メンバーと、運営メンバーのデモ
-- 1) 運営メンバー（admin_members）に担当キャンペーン（campaigns）を持たせる。null＝すべてのキャンペーン。管理者（owner）はいつもすべて。
-- 2) そのキャンペーンの運営メンバー（Googleでアプリにログインした人）は、キャンペーンのスタンプを
--    期間外でも・位置情報なしで（QRは必要）・1日の上限なしで押せる。一般の人は今までどおり（期間内・キャンペーンの押し方どおり）。
-- 設定ページ自体は今までどおり運営メンバー全員が使える（担当で分けるのはアプリのデモ権限だけ）。
-- Supabase の SQL Editor に全部貼って1回実行する（何度流しても同じ結果になる）。

alter table public.admin_members add column if not exists campaigns text[];  -- null＝すべてのキャンペーン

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
  elsif p_accuracy is null or p_accuracy > v_maxacc then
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
