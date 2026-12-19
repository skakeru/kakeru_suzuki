-- 雲上整眠：ステッカーは、雲上整眠のスタンプを押した施設ごとに毎回もらえる（2026-12-20 Kakeru指示）
-- 受付スタッフは、その施設の雲上整眠のスタンプのページ（押した日時つき）で確かめる。
-- config.tierEach に「施設ごとに毎回渡す手渡し特典」の必要数を入れる（設定ページでは「受付で手渡し（押した施設ごとに毎回）」）。
-- 期間（ends_at・apply_until）など、キャンペーンのほかの値には触らない。
update public.campaigns
   set config = config || jsonb_build_object(
         'tierEach', jsonb_build_array(1),
         'tiersNote', 'ステッカーは、雲上整眠のスタンプを押した施設の受付で、施設ごとにプレゼントします（なくなり次第終了）。受付では、その施設のスタンプをタップして出るページを見せてください。5個以上の特典は抽選で、条件の数に届くとこの画面から応募できます（LINEかGoogleでのログインと、プロフィールへのお届け先の登録が必要です）。雲上整眠セットのマットレスはサイズを選べます。スタンプは1施設につき1個です。'),
       updated_at = now()
 where id = 'unjo-seimin-2027';
select config->'tierEach' as tier_each, config->>'tiersNote' as note, ends_at from public.campaigns where id = 'unjo-seimin-2027';
