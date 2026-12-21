-- 2026-12-21 雲上整眠：第1弾の参加確定施設（竹内さん 12/21 一覧・38施設）を対象にし、QRの鍵を作り直す
-- 第2弾は同じ鍵のまま、追加施設を設定ページで対象に足して、その分だけ qr.html で出す（この鍵の作り直しはもう流さない）。
-- 実行すると、これまでに出したQR（12/20 デモ用99施設PDFを含む）はすべて使えなくなる。
-- 12/21 19:4x（JST）Kakeruの了承（決定カード）でChromeのSQL Editorから実行済み：targets 38 / keys 437 / facilities 437。

-- 1) 施設データに無かった2施設を追加（座標は Google マップの施設ピン）
insert into public.facilities (id, name, short, region, lat, lng, radius_m, active, source, geo, addr, pref, city, published, created_at, updated_at)
values
  ('f436', '北海道アヴァント', '北海道アヴァント', public.pref_region('北海道'), 43.1587586, 142.9093562, 300, true, '{bs}', 'checked',
   '北海道上川郡新得町屈足808-1', '北海道', '新得町', true, now(), now()),
  ('f437', '天然温泉 湯屋天神', '湯屋天神', public.pref_region('島根県'), 35.4642591, 133.0560643, 300, true, '{bs}', 'checked',
   '島根県松江市天神町129', '島根県', '松江市', true, now(), now())
on conflict (id) do nothing;

-- 2) 対象施設を第1弾の38施設にする（仮の f001〜f100 は外れる）
delete from public.campaign_facilities where campaign_id = 'unjo-seimin-2027';
insert into public.campaign_facilities (campaign_id, facility_id)
select 'unjo-seimin-2027', f from unnest(array[
  'f436','f095','f036','f011','f010','f056','f027','f039','f066','f018','f002','f048','f016','f017','f053','f040','f041','f022','f025',
  'f043','f098','f437','f051','f064','f026','f034','f030','f031','f233','f241','f240','f232','f055','f004','f057','f001','f021','f044'
]) f;
update public.campaigns set updated_at = now() where id = 'unjo-seimin-2027';

-- 3) 鍵の無い施設に鍵を作り、そのあと全施設の鍵を作り直す
insert into public.facility_keys (facility_id, qr_key)
select f.id, 'x' from public.facilities f on conflict (facility_id) do nothing;
update public.facility_keys
   set qr_key = substr(translate(encode(extensions.gen_random_bytes(12), 'base64'), '+/=', 'xyz'), 1, 8);

-- 確認：38 / 鍵の数 = 施設数
select (select count(*) from public.campaign_facilities where campaign_id = 'unjo-seimin-2027') as targets,
       (select count(*) from public.facility_keys) as keys, (select count(*) from public.facilities) as facilities;
