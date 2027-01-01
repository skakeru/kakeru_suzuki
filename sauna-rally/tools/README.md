# 施設スタンプ画像の作り方

施設スタンプは、サウコレ！紹介投稿のカバー（1080×1920）にある「吹き出し＋施設ロゴ」を切り抜いたもの（`img/stamps/<施設ID>.webp`、facilities.json の `stamp`）。`stamp` が無い施設は従来の文字スタンプになる。

1. カバー画像URLは「サウナコレクション 投稿一覧」シートの「カバー画像」タブ（Apps Script `CoverSync.gs` の `syncCovers` が Instagram API から書く）。CSVは `.../gviz/tq?tqx=out:csv&sheet=カバー画像`
2. facilities.json の `ig`（投稿URL）のショートコードで照合し、画像URLから取得
3. `python3 stamp_crop.py カバー.jpg 出力.png` で切り抜き（白い吹き出しを y=560〜1340 から探し、黒い縁を足して背景を透過）→ 幅320のWebPにする
4. 吹き出しの無いカバー（古いデザイン・5選など）は切り抜けないので、文字スタンプのまま

2026-12-05：345施設で作成。切り抜けず文字スタンプのまま：カバーに吹き出しが無い16件、APIに投稿が無い5件、ロゴではない投稿2件（f339・f346）。

# チェックインの候補一覧の作り方

チェックイン（まだ紹介していない施設で押すサウコレ！のロゴのスタンプ）で、検索の候補に出す一覧。OSM を先に、Overture をあとに作る（Overture は OSM と重なる施設を除くため）。

1. `python3 tools/build_saunas_osm.py /tmp/osm` → `saunas-osm.json`。OpenStreetMap の公衆浴場（`amenity=public_bath`）。Overpass は混むと 429・504 を返すので、少し待ってやり直す
2. `pip install duckdb` のあと `python3 tools/build_saunas_overture.py /tmp/ov 2026-12-16.0` → `saunas-overture.json`。リリース名は毎月変わり、古いものは約2か月で消える（https://docs.overturemaps.org/release/latest/ ）
3. 作り直したときに出る「近い：」の行を見て、スタンプのある施設と同じもの（英語名・以前の名前・中の部屋）は番号を `tools/saunas-exclude.txt` に足し、もう一度流す
4. どちらも国土地理院の逆ジオコーダで都道府県・市区町村を付けるので、それぞれ10分ほどかかる。止まっても作業フォルダを残せば続きから動く。データを更新するときは `bath.json`・`places.json` を消してから流す
5. 出典とライセンスは `data-licenses.txt`（OSM は ODbL、Overture は CDLA-Permissive-2.0 と Apache-2.0）
