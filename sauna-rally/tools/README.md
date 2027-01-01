# 施設スタンプ画像の作り方

施設スタンプは、サウコレ！紹介投稿のカバー（1080×1920）にある「吹き出し＋施設ロゴ」を切り抜いたもの（`img/stamps/<施設ID>.webp`、facilities.json の `stamp`）。`stamp` が無い施設は従来の文字スタンプになる。

1. カバー画像URLは「サウナコレクション 投稿一覧」シートの「カバー画像」タブ（Apps Script `CoverSync.gs` の `syncCovers` が Instagram API から書く）。CSVは `.../gviz/tq?tqx=out:csv&sheet=カバー画像`
2. facilities.json の `ig`（投稿URL）のショートコードで照合し、画像URLから取得
3. `python3 stamp_crop.py カバー.jpg 出力.png` で切り抜き（白い吹き出しを y=560〜1340 から探し、黒い縁を足して背景を透過）→ 幅320のWebPにする
4. 吹き出しの無いカバー（古いデザイン・5選など）は切り抜けないので、文字スタンプのまま

2026-12-05：345施設で作成。切り抜けず文字スタンプのまま：カバーに吹き出しが無い16件、APIに投稿が無い5件、ロゴではない投稿2件（f339・f346）。

# チェックインの候補一覧（saunas-osm.json）の作り方

スタンプのない施設へのチェックインで、検索の候補に出す一覧。OpenStreetMap の温浴施設（`amenity=public_bath`）から作る。

1. `python3 tools/build_saunas_osm.py /tmp/osm`（Overpass API → 掃除 → 国土地理院の逆ジオコーダで都道府県・市区町村 → `saunas-osm.json`）。10分ほどかかる。途中で止まっても `/tmp/osm` を残せば続きから動く
2. 更新するときは `/tmp/osm/bath.json` を消してから流す。Overpass は混むと 429・504 を返すので、少し待ってやり直す
3. ライセンスは ODbL。ファイルの先頭に出典とライセンスを入れ、アプリの検索結果にも「© OpenStreetMap contributors」を出す
