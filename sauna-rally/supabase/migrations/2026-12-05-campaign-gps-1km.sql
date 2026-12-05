-- 2026-12-05 キャンペーンの押印を「QR＋位置情報（半径1km）」に変える＋京浜東北線を動作確認のため12/31まで延ばす
-- Supabase の SQL Editor に全部貼って1回実行する（何度流しても同じ結果になる）。
-- 位置チェックは、出回ったQRを遠くから使わせないためだけ：半径1km、精度±1000mまで、誤差は最大500mまで考慮。
-- ふだんのスタンプ（位置情報だけ・300m）は変えない。index.html の RULES・campaigns.json と同じ値。

-- 1) キャンペーンに判定半径を足し、3キャンペーンとも QR＋位置情報にする
alter table public.campaigns add column if not exists radius_m integer not null default 1000;
update public.campaigns set require_gps = true, radius_m = 1000
 where id in ('unjo-seimin-2027','hoshino-sauna-collection','keihin-tohoku-sauna-collection');

-- 2) 京浜東北線サウナコレクション：期間を12/31まで、品川サウナ・おふろの王様 大井町店を対象に足す
update public.campaigns set ends_at = '2026-12-31 23:59:59+09' where id = 'keihin-tohoku-sauna-collection';
insert into public.campaign_facilities (campaign_id, facility_id) values
  ('keihin-tohoku-sauna-collection','f004'),
  ('keihin-tohoku-sauna-collection','f374')
on conflict do nothing;
insert into public.facility_keys (facility_id, qr_key) values ('f374','nBrpuPQ4')
on conflict (facility_id) do update set qr_key = excluded.qr_key;

-- 3) 押印の判定（schema.sql と同じ）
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

-- 確認：3行出て、require_gps=true・radius_m=1000、京浜東北線は ends_at が 12/31・対象5施設なら成功
select c.id, c.ends_at, c.require_gps, c.radius_m, count(cf.*) as facilities
  from public.campaigns c left join public.campaign_facilities cf on cf.campaign_id = c.id
 group by 1,2,3,4 order by 1;
