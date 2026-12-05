-- 2026-12-05 設定ページの「ダッシュボード」：参加人数・押印数・日別推移・キャンペーン別・施設別・都道府県別の集計
-- Supabase の SQL Editor に全部貼って1回実行する（何度流しても同じ結果になる）。
-- 運営（is_admin()）だけが呼べる。返すのは件数だけで、名前・メール・位置などの個人情報は返さない。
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
