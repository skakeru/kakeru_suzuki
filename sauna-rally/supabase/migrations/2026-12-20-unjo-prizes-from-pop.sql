-- 雲上整眠：景品（特典）の段階と写真を、最新のPOP（2612_スタンプラリーPOP.ai）に合わせる（2026-12-20 Kakeru依頼）
--   1個  雲上整眠ステッカー（受付で手渡し・なくなり次第終了）
--   5個  TOTONOW×雲上整眠 コラボTシャツ（抽選20名・Lサイズ）
--   10個 サ枕（抽選10名・単品）
--   20個 ブレインスリープピロー（抽選5名・STANDARD／アクティブエア ホワイト）
--   30個 雲上整眠セット（抽選1名・ブレインスリープピロー＆マットレスフロート、サイズは選べる）
-- 写真は sauna-rally/img/tiers/ に置いたもの（POPから商品部分を切り出した正方形のJPEG）。
begin;

insert into public.campaign_tiers (campaign_id, n, label, kind, winners) values
  ('unjo-seimin-2027', 1, '雲上整眠ステッカー', 'handout', null),
  ('unjo-seimin-2027', 5, 'TOTONOW×雲上整眠 コラボTシャツ（Lサイズ）', 'lottery', 20),
  ('unjo-seimin-2027', 10, 'サ枕（単品）', 'lottery', 10),
  ('unjo-seimin-2027', 20, 'ブレインスリープピロー（STANDARD／アクティブエア ホワイト）', 'lottery', 5),
  ('unjo-seimin-2027', 30, '雲上整眠セット（ブレインスリープピロー＆マットレスフロート）', 'lottery', 1)
on conflict (campaign_id, n) do update set label = excluded.label, kind = excluded.kind, winners = excluded.winners;

-- 古い段階（3個のステッカー）を外す。応募が入っている段階は消さない（手渡しなので通常は無い）
delete from public.perk_receipts where campaign_id = 'unjo-seimin-2027' and tier_n not in (1, 5, 10, 20, 30);
delete from public.campaign_tiers t
 where t.campaign_id = 'unjo-seimin-2027' and t.n not in (1, 5, 10, 20, 30)
   and not exists (select 1 from public.prize_entries e where e.campaign_id = t.campaign_id and e.tier_n = t.n);

update public.campaigns
   set config = config || '{"tiersNote": "ステッカーは1個目のスタンプで、施設の受付にてプレゼントします（なくなり次第終了）。5個以上の特典は抽選で、条件の数に届くとこの画面から応募できます（LINEかGoogleでのログインと、プロフィールへのお届け先の登録が必要です）。雲上整眠セットのマットレスはサイズを選べます。スタンプは1施設につき1個です。", "tierImages": {"1": "img/tiers/unjo-seimin-2027-1.jpg", "5": "img/tiers/unjo-seimin-2027-5.jpg", "10": "img/tiers/unjo-seimin-2027-10.jpg", "20": "img/tiers/unjo-seimin-2027-20.jpg", "30": "img/tiers/unjo-seimin-2027-30.jpg"}}'::jsonb,
       updated_at = now()
 where id = 'unjo-seimin-2027';

commit;

select n, label, kind, winners from public.campaign_tiers where campaign_id = 'unjo-seimin-2027' order by n;
