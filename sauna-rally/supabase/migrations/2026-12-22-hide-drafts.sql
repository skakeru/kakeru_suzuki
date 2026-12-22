-- 下書きのキャンペーンを外から読めないようにし、雲上整眠を公開まで下書きに戻す（2026-12-22 Kakeru：本番はまだキャンペーンがない状態に）
-- 流すのは、ステージング（supabase/staging/build.sql）で確認できるようになってから
begin;

-- 1. 下書きでも表を直接読めば中身が見えていた。アプリ・設定ページ・応募規約は campaign_list() で読むので、直接の読み取りを止める
drop policy if exists "campaigns readable" on public.campaigns;
drop policy if exists "campaign facilities readable" on public.campaign_facilities;
drop policy if exists "campaign tiers readable" on public.campaign_tiers;
revoke select on public.campaigns, public.campaign_facilities, public.campaign_tiers from anon, authenticated;

-- 2. 専用スタンプの絵柄は campaigns.json にしかなかった。JSON からキャンペーンを外すので、サーバーの設定に移す
update public.campaigns
   set config = config || '{"stampArt":{"image":"img/campaign-stamps/unjo-seimin-2027.png?v=2","ink":"#23262C","x":34,"y":20,"w":132,"h":112,"arc":false}}'::jsonb
 where id = 'unjo-seimin-2027' and not config ? 'stampArt';

-- 3. 雲上整眠を下書きに戻す。対象施設・特典・QRの鍵はそのまま。公開するときは設定ページで「アプリに公開する」を入れる
update public.campaigns set published = false, updated_at = now() where id = 'unjo-seimin-2027';

commit;

select id, published, config ? 'stampArt' as stamp_art, (select count(*) from public.campaign_facilities f where f.campaign_id = c.id) as facilities,
       has_table_privilege('anon', 'public.campaigns', 'select') as anon_can_read
  from public.campaigns c order by id;
