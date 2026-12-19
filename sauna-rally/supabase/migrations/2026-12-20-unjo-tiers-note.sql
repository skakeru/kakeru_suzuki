-- 雲上整眠：キャンペーン画面の景品の注記を今の仕様に（お届け先は応募時に入力・ステッカーは1人1回）
update public.campaigns
   set config = jsonb_set(config, '{tiersNote}', to_jsonb('ステッカーは1個目のスタンプで、施設の受付にてプレゼントします（お一人様1回・なくなり次第終了）。5個以上の景品は抽選で、条件の数に届くとこの画面から応募できます（LINEかGoogleでのログインが必要です）。雲上整眠セットのマットレスのサイズは、当選後にお選びいただけます。スタンプは1施設につき1個です。'::text))
 where id = 'unjo-seimin-2027';
select config->>'tiersNote' from public.campaigns where id = 'unjo-seimin-2027';
