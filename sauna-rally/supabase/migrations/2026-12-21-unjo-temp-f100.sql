-- 2026-12-21 雲上整眠：参加施設が確定するまでの仮で f100（Tiny resort misawa）を足して100施設にした（Kakeru依頼「いったんどこでもいいので追加」）。
-- 12/21 にChromeのSQL Editorで実行済み。施設が確定したら設定ページで対象施設を保存し直す（f100 は確定一覧に無ければ外れる）。
insert into public.campaign_facilities (campaign_id, facility_id) values ('unjo-seimin-2027','f100') on conflict do nothing;
update public.campaigns set updated_at = now() where id = 'unjo-seimin-2027';
-- 設定ページの保存と同じく、鍵がない施設にだけQRの鍵を作る（既存の鍵は変えない）
insert into public.facility_keys (facility_id, qr_key)
select 'f100', substr(translate(encode(extensions.gen_random_bytes(12), 'base64'), '+/=', 'xyz'), 1, 8)
on conflict (facility_id) do nothing;
