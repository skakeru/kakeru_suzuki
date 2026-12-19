-- 2026-12-20 本番前のセキュリティ対応（続き）
--  1) 提供同意の記録：prize_entries に consent_share_to（提供先）・consent_at（同意日時）。
--     apply_prize に p_consent を足し、キャンペーンに shareTo があるときは同意がないと need_consent で断る
--  2) 怪しい押し方のチェック：admin_suspicious(p_campaign)（担当キャンペーンの運営メンバーだけ）
-- 何度流しても同じ結果になる。schema.sql と同じ内容

alter table public.prize_entries add column if not exists consent_share_to text;
alter table public.prize_entries add column if not exists consent_at       timestamptz;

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
  if now() < v_c.starts_at or now() > coalesce(v_c.apply_until, v_c.ends_at) then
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

revoke all on function public.apply_prize(text, integer, jsonb, boolean) from public;
grant execute on function public.apply_prize(text, integer, jsonb, boolean) to authenticated;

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

-- 確認
select (select count(*) from information_schema.columns where table_name='prize_entries' and column_name in ('consent_share_to','consent_at')) as consent_cols,
       (select pg_get_function_identity_arguments('public.apply_prize'::regproc)) as apply_args,
       (select count(*) from pg_proc where proname='admin_suspicious') as suspicious_fn;
