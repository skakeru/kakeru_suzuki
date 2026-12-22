-- 開始日時になったら、キャンペーンが本番に自動で出るようにする（2026-12-22 Kakeru）。それまでは外から読めないまま
begin;

-- ============ 開始日時になったら自動で公開する（2026-12-22） ============
-- 設定ページの「公開」で「開始日時に自動で公開」を選ぶと config.autoPublish = true（published は false のまま）。開始日時を過ぎると campaign_list() が返すようになる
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
  -- 公開する条件：「公開する」にしてある、または「開始日時に自動で公開」で開始日時を過ぎている（時刻はそのつど見るので、当日の作業は要らない）
  -- p_all（設定ページ・QR印刷）：運営は担当のキャンペーンだけ（下書きも含む）。それ以外はアプリと同じ公開分
  where case when p_all and public.is_admin() then public.is_campaign_admin(c.id) else c.published or ((c.config->>'autoPublish') = 'true' and c.starts_at <= now()) end
$$;

-- 雲上整眠：下書きのまま、2027/1/25 0:00（開始日時）に自動で公開
update public.campaigns set config = config || '{"autoPublish":true}'::jsonb, updated_at = now() where id = 'unjo-seimin-2027' and not published;

commit;

select id, published, config->>'autoPublish' as auto_publish, starts_at at time zone 'Asia/Tokyo' as starts_jst, jsonb_array_length(public.campaign_list()) as public_now from public.campaigns order by id;
