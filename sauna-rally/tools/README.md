# 施設スタンプ画像の作り方

施設スタンプは、サウコレ！紹介投稿のカバー（1080×1920）にある「吹き出し＋施設ロゴ」を切り抜いたもの（`img/stamps/<施設ID>.webp`、facilities.json の `stamp`）。`stamp` が無い施設は従来の文字スタンプになる。

1. カバー画像URLは「サウナコレクション 投稿一覧」シートの「カバー画像」タブ（Apps Script `CoverSync.gs` の `syncCovers` が Instagram API から書く）。CSVは `.../gviz/tq?tqx=out:csv&sheet=カバー画像`
2. facilities.json の `ig`（投稿URL）のショートコードで照合し、画像URLから取得
3. `python3 stamp_crop.py カバー.jpg 出力.png` で切り抜き（白い吹き出しを y=560〜1340 から探し、黒い縁を足して背景を透過）→ 幅320のWebPにする
4. 吹き出しの無いカバー（古いデザイン・5選など）は切り抜けないので、文字スタンプのまま

2026-12-05：345施設で作成。切り抜けず文字スタンプのまま：カバーに吹き出しが無い16件、APIに投稿が無い5件、ロゴではない投稿2件（f339・f346）。

# スタンプ対象外施設の候補一覧の作り方

スタンプ対象外施設として、検索の候補に出す一覧。`saunas-osm.json`・`saunas-overture.json`・`saunas-more.json` の3つ。OSM を先に、Overture をあとに作る（Overture は OSM と重なる施設を除くため）。

1. `python3 tools/build_saunas_osm.py /tmp/osm` → `saunas-osm.json`。OpenStreetMap の公衆浴場（`amenity=public_bath`）。Overpass は混むと 429・504 を返すので、少し待ってやり直す
2. `pip install duckdb` のあと `python3 tools/build_saunas_overture.py /tmp/ov 2026-12-16.0` → `saunas-overture.json`。リリース名は毎月変わり、古いものは約2か月で消える（https://docs.overturemaps.org/release/latest/ ）
3. 作り直したときに出る「近い：」の行を見て、スタンプのある施設と同じもの（英語名・以前の名前・中の部屋）は番号を `tools/saunas-exclude.txt` に足し、もう一度流す
4. `python3 tools/apply_same.py` で、同じ施設の重なりをまとめる（下の「重なりをまとめる」）。1〜3 のどれかを流したら、毎回最後に流す
5. どちらも国土地理院の逆ジオコーダで都道府県・市区町村を付けるので、それぞれ10分ほどかかる。止まっても作業フォルダを残せば続きから動く。データを更新するときは `bath.json`・`places.json` を消してから流す
6. 出典とライセンスは `data-licenses.txt`（OSM は ODbL、Overture は CDLA-Permissive-2.0 と Apache-2.0）

## 足りない施設を足す

ホテルのサウナ、貸切サウナ、キャンプ場のサウナなどは、地図のデータで「サウナ・温泉・銭湯」に分類されていないことが多く、1・2 では入らない。`tools/saunas-more.tsv` に1行ずつ足す。

- **サウナイキタイからは写さない・突き合わせない**（規約 第10条(9)。アプリでの利用は、許可なしではできない）。名前は、施設の公式サイトか、CC BY などで公開されている自治体の営業許可一覧から取る。一覧は、使ってよいと書いてあるか先に確かめる（2027-01-02 時点で、愛知県・福岡県・岐阜市の一覧は利用条件が確かめられず使っていない）
- 番号は最後の `m` の番号の次を使う。位置が町名までしか分からないときは、最後の列を「町名まで」にする（地図の点と距離を出さない）。一度使った番号は変えない・使い回さない（記録に残るため）。施設が閉店しても、番号は詰めない
- 都道府県・市区町村を空にして `python3 tools/build_saunas_more.py` を流すと、緯度・経度から調べて埋め、`saunas-more.json` を書き出す。続けて `apply_same.py --check` で重なりを見て、最後に `apply_same.py` を流す
- ホテルの大浴場は「〇〇の湯」の名前で別に入っていることがある。同じものは `saunas-same.txt` でホテルの方にまとめる
- OSM にあるが公衆浴場になっていないサウナは `tools/saunas-osm-add.txt` に書く（ライセンスが違うので `saunas-more.tsv` に混ぜない）

## 重なりをまとめる

同じ施設が別の名前で2つ以上入っていることがある（例：「美しの湯」と「高井戸天然温泉 美しの湯」）。`tools/saunas-same.txt` に、消す番号とまとめ先を書いておく。

- `python3 tools/apply_same.py --check` で、まだ表にない「重なりかもしれない組」を距離つきで出す。自動では消さない。1組ずつ見て、同じ施設だけ表に足す
- 隣り合う別の施設（外湯どうし、第一と第二、宿と温泉地の名前、隣の区の「松の湯」など）はまとめない。Overture の位置は数kmずれることがあるので、特徴のある名前なら離れていても同じ施設のことがある
- まとめ先は、スタンプのある施設 → OSM（位置が正確）→ Overture の順に選ぶ。名前は分かりやすい方にする（位置は OSM、名前は Overture でもよい）
- `python3 tools/apply_same.py` で3つの一覧に反映し、`saunas-same.json` を書き出す。前の番号で残した記録を、画面がまとめ先の施設として出すために使う。**一度書いた行は消さない**（消すと、前の番号の記録がまとまらなくなる）
