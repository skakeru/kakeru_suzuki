-- ============ 2026-12-20 運営メンバーの権限をキャンペーン単位に ============
-- 担当キャンペーンが決まっている運営メンバー（admin_members.campaigns が null でない staff）は、設定ページでも担当キャンペーンだけを扱える：
--   キャンペーンの一覧・編集・削除、景品の応募（個人情報）・抽選・CSV、手渡し特典の受け取り、キャンペーン別の集計、QRの鍵、テストのスタンプの削除。
-- 全体のダッシュボード・施設の編集・運営メンバーの一覧・新しいキャンペーンの作成は「全体の運営」（管理者 owner と、担当が null＝すべての staff）だけ。
-- Supabase の SQL Editor に全部貼って1回実行する（何度流しても同じ結果になる）。schema.sql の最後の節と同じ内容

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
  v_s integer; v_p integer;
begin
  if not is_campaign_admin(p_campaign) then return jsonb_build_object('ok', false, 'code', 'not_admin'); end if;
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
