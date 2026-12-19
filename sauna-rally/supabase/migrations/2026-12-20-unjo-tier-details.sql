-- 雲上整眠：景品の下の注意書きを、各景品の詳細（景品を押すと出るシート）へ移す
-- tiersNote と tierDetails だけを書き換える（期間など他の設定には触れない）
update public.campaigns
   set config = config
     || jsonb_build_object('tiersNote', '')
     || jsonb_build_object('tierDetails', jsonb_build_object(
          '1',  '1個目のスタンプで、施設の受付にてプレゼントします（お一人様1回・なくなり次第終了）。',
          '5',  'スタンプが5個たまると、この画面から応募できます（LINEかGoogleでのログインが必要です）。',
          '10', 'スタンプが10個たまると、この画面から応募できます（LINEかGoogleでのログインが必要です）。',
          '20', 'スタンプが20個たまると、この画面から応募できます（LINEかGoogleでのログインが必要です）。',
          '30', 'スタンプが30個たまると、この画面から応募できます（LINEかGoogleでのログインが必要です）。マットレスのサイズは、当選後にお選びいただけます。'
        ))
 where id = 'unjo-seimin-2027';
select config->>'start' as start_at, config->>'end' as end_at, config->>'tiersNote' as tiers_note, config->'tierDetails' as tier_details
  from public.campaigns where id = 'unjo-seimin-2027';
