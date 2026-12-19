-- 2026-12-20 流入元の計測と、施設ごとの結果レポート
--  1) visit_sources：どこから来たか（?from=ig などの計測リンク・施設のQR POP・参照元・アプリ内ブラウザ）。個人情報は持たない。
--     書き込みは record_visit() だけ（端末からは読めない）。同じ人・同じ流入元・同じ日は1行。
--     「直接」（流入元が分からない）は、その人の最初の1回だけ・まだスタンプが無いときだけ残す。
--  2) finish_merge：ログイン時に匿名の流入元の記録もログイン先へ移す（ほかは今までと同じ）
--  3) admin_source_stats(p_campaign)：流入元ごとの「来た人・押した人・応募した人」（最初に来た流入元で数える）
--  4) admin_facility_report(p_campaign)：施設ごとの週別・曜日・時間帯・この施設から始めた人・POPから来た人・押せなかった試行
-- 何度流しても同じ結果になる。schema.sql と同じ内容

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
