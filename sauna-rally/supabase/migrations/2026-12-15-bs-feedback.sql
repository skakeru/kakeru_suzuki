-- 2026-12-15 ブレインスリープ（雲上整眠）公開前フィードバック対応
-- Supabase の SQL Editor に全部貼って1回実行する（何度流しても同じ結果になる）。
--  1) 受付で手渡しする特典（ステッカー等）の受け取り記録 perk_receipts と RPC（claim_perk / my_perks / admin_perk_list）
--  2) 景品応募時のアンケート回答（prize_entries.survey）。apply_prize に p_survey を足す
--  3) 設定ページのダッシュボード：キャンペーンを選んだときの日別・施設別の内訳 admin_campaign_stats（件数だけ）
-- 特典の写真・アンケートの設問は campaigns.config（tierImages / survey）に入るので、テーブルの変更は要らない。

-- ============ 1) 手渡し特典の受け取り記録 ============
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

-- ============ 2) 応募時のアンケート ============
alter table public.prize_entries add column if not exists survey jsonb;   -- {"設問ID": "答え" または ["答え", ...]}
drop function if exists public.apply_prize(text, integer);
create or replace function public.apply_prize(p_campaign text, p_tier integer, p_survey jsonb default null)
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

  -- プロフィール（マイページの「プロフィール編集」で入力、上の「プロフィール」の節）。お名前・電話・郵便番号・都道府県・住所が必要
  select to_jsonb(p) into v_p from profiles p where p.user_id = v_uid;
  if v_p is null or coalesce(trim(v_p->>'full_name'), '') = '' or coalesce(trim(v_p->>'postal_code'), '') = ''
     or coalesce(trim(v_p->>'prefecture'), '') = ''
     or coalesce(trim(v_p->>'address'), '') = '' or coalesce(trim(v_p->>'phone'), '') = '' then
    return jsonb_build_object('ok', false, 'code', 'need_profile');
  end if;

  insert into prize_entries (campaign_id, tier_n, user_id, stamps_count, kind, full_name, full_name_kana, postal_code, prefecture, address, building, phone, email, survey)
  values (p_campaign, p_tier, v_uid, v_n, v_t.kind, trim(v_p->>'full_name'), nullif(trim(v_p->>'full_name_kana'), ''),
          trim(v_p->>'postal_code'), trim(v_p->>'prefecture'), trim(v_p->>'address'), nullif(trim(v_p->>'building'), ''), trim(v_p->>'phone'),
          coalesce(nullif(trim(v_p->>'email'), ''), (select email from auth.users where id = v_uid)),
          case when jsonb_typeof(p_survey) = 'object' and length(p_survey::text) <= 8000 then p_survey end)
  returning id into v_id;
  return jsonb_build_object('ok', true, 'code', 'applied', 'id', v_id);
end;
$$;
revoke all on function public.apply_prize(text, integer, jsonb) from public;
grant execute on function public.apply_prize(text, integer, jsonb) to authenticated;

-- ログインしたときに匿名の受け取り記録も引き継ぐ（finish_merge に perk_receipts を足した版）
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
