-- 雲上整眠：ページは 2027/1/14 10:00 に自動で公開、スタンプは 1/25 0:00 から（2026-12-23 Kakeru）
begin;

-- ============ 公開日時を、スタンプの開始日時と別に決められるようにする（2026-12-23） ============
-- config.publishAt（日本時間、例 2027-01-14T10:00:00+09:00）を過ぎるとページが出る。スタンプ・応募は今までどおり starts_at から（stamp_checkin / apply_prize が見る）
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
  -- 公開する条件：「公開する」にしてある、または「日時を決めて自動で公開」で公開日時（publishAt。空なら開始日時）を過ぎている（時刻はそのつど見るので、当日の作業は要らない）
  -- p_all（設定ページ・QR印刷）：運営は担当のキャンペーンだけ（下書きも含む）。それ以外はアプリと同じ公開分
  where case when p_all and public.is_admin() then public.is_campaign_admin(c.id) else c.published or ((c.config->>'autoPublish') = 'true' and now() >=
      case when c.config->>'publishAt' ~ '^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}[+]09:00$' then (c.config->>'publishAt')::timestamptz else c.starts_at end) end
$$;

update public.campaigns set config = config || '{"autoPublish":true,"publishAt":"2027-01-14T10:00:00+09:00"}'::jsonb, updated_at = now()
 where id = 'unjo-seimin-2027' and not published;

commit;

select id, published, config->>'autoPublish' as auto_publish, config->>'publishAt' as publish_at, starts_at at time zone 'Asia/Tokyo' as starts_jst, jsonb_array_length(public.campaign_list()) as public_now from public.campaigns order by id;
