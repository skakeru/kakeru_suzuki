-- 2026-12-20 キャンペーンのスタンプはログイン必須にする（Kakeru依頼）
-- 匿名（ログインしていない）ユーザーがキャンペーンのスタンプを押そうとすると 'login_required' で断る。
-- ふだんのスタンプ（キャンペーンなし）は今までどおりログインなしで押せる。
-- 同じ日の 2026-12-20-checkin-location-daily5.sql（位置が空なら断る・1日5個）の内容をそのまま含む。
-- そちらをまだ流していなくても、このファイルだけ流せば両方入る（何度流しても同じ結果になる）。
-- Supabase の SQL Editor に全部貼って1回実行する。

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
