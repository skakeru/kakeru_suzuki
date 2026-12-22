-- ステージングで直したキャンペーン1件の設定を、本番へ写す（下の v_id を書き換えて流す）。
-- 名称・期間・対象施設・特典・設定を写す。公開／下書きは本番のまま変えない（公開は設定ページで切り替える）。
-- QRの鍵は写さない：本番にある鍵はそのまま。鍵がない施設の分だけ本番で新しく作る
begin;
do $$
declare v_id text := 'unjo-seimin-2027'; v_bad text;
begin
  if not exists (select 1 from staging.campaigns where id = v_id) then raise exception 'ステージングに % がありません', v_id; end if;
  select string_agg(facility_id, ',') into v_bad from staging.campaign_facilities s where campaign_id = v_id and not exists (select 1 from public.facilities f where f.id = s.facility_id);
  if v_bad is not null then raise exception '本番にない施設があります（先に本番の設定ページで追加）：%', v_bad; end if;
  if exists (select 1 from public.prize_entries e where e.campaign_id = v_id and not exists (select 1 from staging.campaign_tiers t where t.campaign_id = v_id and t.n = e.tier_n)) then
    raise exception '本番で応募がある特典が、ステージングにありません';
  end if;
  insert into public.campaigns (id, name, starts_at, ends_at, require_qr, require_gps, radius_m, facilities_all, apply_open, apply_until, config, published, sort, updated_at)
  select id, name, starts_at, ends_at, require_qr, require_gps, radius_m, facilities_all, apply_open, apply_until, config, false, sort, now() from staging.campaigns where id = v_id
  on conflict (id) do update set name = excluded.name, starts_at = excluded.starts_at, ends_at = excluded.ends_at, require_qr = excluded.require_qr,
    require_gps = excluded.require_gps, radius_m = excluded.radius_m, facilities_all = excluded.facilities_all, apply_open = excluded.apply_open,
    apply_until = excluded.apply_until, config = excluded.config, sort = excluded.sort, updated_at = now();
  delete from public.campaign_facilities where campaign_id = v_id;
  insert into public.campaign_facilities (campaign_id, facility_id) select campaign_id, facility_id from staging.campaign_facilities where campaign_id = v_id;
  insert into public.facility_keys (facility_id, qr_key)
    select f.id, substr(translate(encode(extensions.gen_random_bytes(12), 'base64'), '+/=', 'xyz'), 1, 8) from public.facilities f
     where exists (select 1 from public.campaigns c where c.id = v_id and c.facilities_all) or exists (select 1 from public.campaign_facilities cf where cf.campaign_id = v_id and cf.facility_id = f.id)
    on conflict (facility_id) do nothing;
  delete from public.campaign_tiers t where t.campaign_id = v_id and not exists (select 1 from staging.campaign_tiers s where s.campaign_id = v_id and s.n = t.n);
  insert into public.campaign_tiers (campaign_id, n, label, kind, winners) select campaign_id, n, label, kind, winners from staging.campaign_tiers where campaign_id = v_id
  on conflict (campaign_id, n) do update set label = excluded.label, kind = excluded.kind, winners = excluded.winners;
end $$;
commit;
