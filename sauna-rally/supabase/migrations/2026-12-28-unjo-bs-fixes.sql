-- 雲上整眠：ブレインスリープさんの修正希望（2026-12-24 修正モック）を反映する
-- 名称・紹介文とリンク・1個目の景品名・商品の説明とリンク・LINEガチャのバナー。期間・対象施設・公開日時・景品の写真には触れない
-- 名称：ページの中は「ブレインスリープ 雲上整眠 スタンプラリー」。KV・リリース・SNSは末尾に「by サウナコレクション」（正式名称、2026-12-28 Kakeru確定）
begin;
update public.campaigns
   set name = 'ブレインスリープ 雲上整眠 スタンプラリー',
       config = config || $j${
  "nameNote": "",
  "summary": "雲上整眠は、ブレインスリープのピローとマットレスで、雲の上にいるような心地よさでクールダウンするサウナ体験です。体験できるサウナをめぐってスタンプを集めると、数に応じて景品がもらえたり、抽選に応募できたりします。",
  "summaryLink": {"label": "雲上整眠をくわしく", "url": "https://brain-sleep.com/pages/sauna_special#sauna-benefits"},
  "tierProducts": {
    "10": {"text": "外気浴用のミニ枕「サ枕」。ふだんはピロー購入者限定の商品です。", "url": "https://brain-sleep.com/pages/sauna_special"},
    "20": {"text": "90%以上が空気層で、サウナ後の熱を素早く逃がすピロー。サウナ施設でも多数導入されています。", "url": "https://brain-sleep.com/pages/sauna_special"},
    "30": {"text": "サウナ施設でも多数導入されている、ピローとマットレス フロートのセット。どちらも90%以上が空気層です。", "url": "https://brain-sleep.com/pages/sauna_special"}
  },
  "promo": {
    "head": "スタンプラリーと一緒に楽しめるダブルチャンス！",
    "title": "ブレインスリープ\nピローが当たる\nガチャに毎日挑戦",
    "image": "img/promo/unjo-seimin-2027-gacha.png",
    "text": "ブレインスリープ公式LINEを友だち追加して、メニューからガチャへ",
    "url": "https://lin.ee/42Mrce1",
    "buttonSub": "ブレインスリープ公式を",
    "button": "友だち追加してガチャに挑戦",
    "note": "※スタンプラリーの景品とは別の企画です。ページ上部の「LINEでログイン」だけでは友だち追加になりません。"
  }
}$j$::jsonb,
       updated_at = now()
 where id = 'unjo-seimin-2027';
update public.campaign_tiers set label = 'TOTONOW×雲上整眠コラボステッカー' where campaign_id = 'unjo-seimin-2027' and n = 1;
commit;
select name, config->>'nameNote' as name_note, published, config->>'publishAt' as publish_at, config->'summaryLink' as link, config->'promo'->>'url' as promo,
       (select label from public.campaign_tiers t where t.campaign_id = c.id and n = 1) as tier1
  from public.campaigns c where id = 'unjo-seimin-2027';
