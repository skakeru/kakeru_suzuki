-- 来店スタンプ（同じ施設で1日1回）と、キャンペーンの「来店の回数」で数える設定。schema.sql の同じ節と同じ内容。
-- 本番に流す前に、ステージングで試す。「public.」と「search_path = public」の両方を読み替える（片方だけだと、ステージングの関数が本番の表を書き換える）：
--   sed -E 's/search_path = public/search_path = staging/; s/\bpublic\./staging./g'
begin;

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

-- 2回目以降の来店スタンプを押せる人（2026-12-30）：まず運営メンバーだけ。一般の人は今までどおり1施設1つ（already）。
-- 全員に開くときは、中身を select true に変え、index.html の repeatOK() と、プライバシーポリシー・利用規約・FAQ の追加文も一緒に出す。
-- ステージングは staging.visits_open() が true を返す（build.sql）
create or replace function public.visits_open()
returns boolean
language sql
stable
security definer
set search_path = public
as $$ select public.is_admin() $$;
revoke all on function public.visits_open() from public, anon, authenticated;

-- 押印：同じ施設でも日が変われば「来店」として残す。今日の分がもうあれば today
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

notify pgrst, 'reload schema';
commit;
