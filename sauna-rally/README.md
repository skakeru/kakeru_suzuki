# サウコレ！スタンプラリー（プロトタイプ）

サウナコレクション（サウコレ！）のスタンプラリー・プラットフォーム。エキタグのように、プラットフォームの上でいろいろなキャンペーンが走る形。

- **ふだん**：全国のサウナをめぐって、施設の近く（半径300m）にいれば**位置情報だけ**でスタンプを押せる。1施設1つ、スタンプ帳に集まる
- **キャンペーン**：対象施設・期間・特典を決めて走らせる。景品が関わるので、**施設のQRコード**で押す（2026-12-05 本人決定：位置情報は使わず、QRを読み取るだけで貯まる）。キャンペーンごとに1施設1つ。押したスタンプはスタンプ帳（コレクション）にも入る
- キャンペーンは設定ページ（`admin.html`）で追加する。最初のキャンペーンは「雲上整眠 サウナスタンプラリー」（ブレインスリープ、2027/1/25〜3/25）

キャンペーンの画面は `#camp/<キャンペーンID>`（例：`#camp/unjo-seimin-2027`）。リリースや告知にはこのURLを載せる。対象施設の地図と30枠のスタンプカード、特典が出る。

## 雲上整眠キャンペーン：12/2 MTGの要望と反映

| 要望（ブレインスリープ様） | 反映 |
|---|---|
| 参加施設を「行く前に」確認できる場所がほしい | キャンペーン画面に対象施設の地図。「検索」タブ（いちばん上で施設名・地名を検索）でキャンペーンを選ぶと一覧も。登録なしで見られる |
| 獲得数が分かり、溜まっている感がほしい（LINEショップカード、枠30個） | キャンペーン画面に30枠のカード。押した順に埋まり、特典の段階の枠に印 |
| 施設の位置は固定して丸を小さく（竹内さん案） | 「スタンプ帳」は施設の位置を固定した小さな丸の一覧。「押した順」にも切り替え可 |
| 1施設1スタンプ | キャンペーンごとに1施設1つ |
| 参加用QRと施設QRが分かれていて参加しづらかった | 登録なし。施設のQRを1回読めば押せる |
| 開始は1月25日、3月25日まで | `campaigns.json` の start / end。開始前は対象施設の確認だけ |

QR POPのURLは `?c=<キャンペーンID>&s=<施設ID>.<鍵>`、印刷用は `qr.html`（キャンペーンを選んでA4に6枚ずつ）。

JR東日本「エキタグ」を参考に、サウナ施設を巡ってデジタルスタンプを集めるWebアプリ。
デザインはサウコレ！（sauna-collection.vercel.app）の紺×水色・Noto Sans JPに合わせている。

- 公開URL：https://rally.hidane.ne.jp/ （旧URL https://skakeru.github.io/kakeru_suzuki/sauna-rally/ からは自動で転送）
- デモで試す：https://rally.hidane.ne.jp/?demo=1 （施設を選ぶとその場所にいることにできる）

## エキタグとの違い

| | エキタグ | このアプリ |
|---|---|---|
| 押し方 | 駅のNFCタグにスマホをタッチ | 施設の半径300m以内で現在地を取得して押す（タグ設置なし） |
| スタンプ | 駅ごとのデザイン | 施設ごとに自動生成（地方ごとにインク色が違う） |
| 集め方 | 路線・エリアごとのスタンプ帳 | 地方ごとのスタンプ帳、施設数で特典の段階 |

## 押せる条件（不正対策）

`index.html` の `RULES`・`campaigns.json` と `supabase/schema.sql` の `stamp_checkin()` で同じルールを持つ。

- キャンペーンのスタンプは、施設のQRを読み取ると、現在地を確かめて押される（`campaigns.json` の checkin："qr+gps"、radius：1000）。位置チェックは出回ったQRを遠くから使わせないためだけなので、半径1km・精度±1000mまで・誤差は最大500mまで考慮（2026-12-05 本人指示）。"qr"＝QRだけにもできる
- ふだんのスタンプ（位置情報だけ）は下の条件
- 施設から半径300m以内（位置の誤差は最大200mまで考慮。2026-12-05 本人指示で150m→300m、2026-12-30 館内でも押せるように誤差50→200m）
- 位置の精度が±500m以内（2026-12-30 に150→500。最初の位置が±100mより粗いときは5秒まで取り直しを続ける）、取得から2分以内
- 同じ施設は1つ（キャンペーンのスタンプはキャンペーンごとに1つ）
- キャンペーンは開催期間内だけ
- 1日5個まで（キャンペーンのスタンプも含む。2026-12-20 に10個から変更）
- 前回の押印地点から時速250kmを超える移動は無効

## ファイル

- `index.html` … アプリ本体（ビルド不要の1ファイル）
- `facilities.json` … 433施設（2026-12-05）。項目 `source`：`bs`（ブレインスリープ設置・99件）／`saucolle`（サウコレ！で紹介・369件、うち35件はBSと重複）。`geo`：座標の出どころ。`bs`＝ブレインスリープサウナMAPの座標（2026-11-21取得）、`addr`＝投稿の住所を国土地理院の住所検索APIで変換し番地まで一致（255件）、`area`＝町・字までしか一致しない、`checked`＝人の目で確かめた座標。`area` の施設は `pending: true` で、地図にピンを出さず、スタンプも押せない（一覧には「位置確認中」で出る）。位置を確かめたら座標を直し、`geo:"checked"` にして `pending` を外す。2026-12-05に当時の `area` 80件をすべて `checked` にした（Googleマップの施設ピン＝住所一致を確認、OSMに載る施設とは数十m以内で一致。本番は `supabase/migrations/2026-12-05-pin-fix-80.sql`）。BS座標と住所座標が300m以上ずれた6件（f013 f018 f043 f075 f082 f088）は、Googleマップの施設ピンがBS座標と一致したのでBSのまま
- トップはキャンペーンのバナー（カルーセル）。バナーは `campaigns.json` の `banner`（背景・文字色・アクセント・上の小見出し）から描く。星野リゾートサウナコレクション・京浜東北線サウナコレクションは過去・開催中のHIDANEのラリーを仮掲載（実際はLINEショップカードで実施）
- 地図は、現在地があれば半径5km（5施設未満なら5施設入るまで広げる）を最初に表示
- スタンプ帳は地方で絞り込み、都道府県ごとに表示（`facilities.json` の `pref`）。紹介投稿のURLは `ig`（Instagram API連携シートの投稿URL）
- `campaigns.json` … キャンペーン（名称・期間・押し方・対象施設 "all" か施設IDの配列・特典の段階）。雲上整眠はブレインスリープ設置の99施設（f001〜f099）だけが対象
- QRの鍵：Supabaseの `facility_keys` だけに置く（公開しない）。`qr-keys.json` は 2026-12-16 に削除し、本番の鍵は `supabase/migrations/2026-12-16-rotate-qr-keys.sql` で作り直した（確定版QRはそのあとに `qr.html` で出す。このSQLは流すたびに鍵が変わるので、確定後は流さない）
- `qr.html` … QR POPの印刷用ページ（A4に6枚）
- `terms.html` … キャンペーンの応募規約（`?c=<キャンペーンID>` でそのキャンペーンの期間・景品・提供先をDBから表示。共通の条文は直書き）
- `faq.html` … よくある質問（マイページ・キャンペーン画面の景品欄からリンク）
- `admin.html` … スタンプラリー設定ページ（キャンペーン・施設の編集・景品の応募・運営メンバー）。施設タブは `admin-facilities.js`
- `supabase/schema.sql` … サーバー側の押印判定（テーブル・RLS・`stamp_checkin` 関数）
- `supabase/seed.sql` … 施設データの投入
- `config.example.js` … Supabaseを使うときの設定例

## 2つの動き方

1. **config.js なし（いまの状態）**：判定も記録もブラウザ内。動きとデザインを確かめるためのモード。
2. **config.js あり**：Supabaseの匿名ログインでユーザーを作り、押印の判定と記録をサーバー（`stamp_checkin`）で行う。
   Supabaseで `schema.sql` → `seed.sql`（施設・QRの鍵・キャンペーン）を実行し、Authentication で Anonymous sign-ins を有効にしてから、
   `config.example.js` を `config.js` にコピーしてURLとanon keyを入れる。

## ログイン（LINE / Google）

最初はログインなし（Supabaseの匿名ユーザー）で押せる。スタンプを残したいとき・景品の抽選に応募するときに、LINEかGoogleでログインすると、それまでのスタンプが引き継がれる。

- 画面：「あそびかた」タブのアカウント欄、スタンプ帳の上（匿名でスタンプがあるとき）、キャンペーンで抽選の段階に届いたとき
- 引き継ぎの流れ（`index.html` の `SERVER.login` / `afterRedirect`、`schema.sql` の `begin_merge` / `finish_merge`）
  1. 匿名のまま `linkIdentity`：そのLINE/Googleがまだ使われていなければ、同じユーザーのまま本登録になる（スタンプはそのまま）
  2. すでに別の端末で使ったLINE/Googleなら、そのアカウントでログインし直し、匿名のうちに発行した合言葉（1時間有効）で匿名のスタンプを移す。同じ施設のスタンプが両方にあれば先に押した方を残す。空になった匿名ユーザーは消す
- ログアウトすると新しい匿名ユーザーになる（同じLINE/Googleでログインし直せば戻る）
- 押印（`stamp_checkin`）は匿名でもできる。ログイン必須にはしていない

### いまの設定（2026-12-05）

- Supabase：プロジェクト `sauna-rally`（東京、HIDANE's Org・無料プラン）。`config.js` に URL と publishable key（公開してよい鍵）
- Google：Google Cloud プロジェクト `sauna-collection-rally` の OAuth クライアント（ウェブ）。同意画面は「本番環境」に公開済み（2026-12-05）。ブランディングにホームページ・プライバシーポリシー（`privacy.html`）・承認済みドメイン `hidane.ne.jp` を登録（2026-12 に rally.hidane.ne.jp へ移行）。基本スコープ（openid・email・profile）だけなので審査は不要
- LINE：LINE Developers のプロバイダー「サウナコレクション」（ID 2005319829、公式アカウントと同じ）の LINEログインチャネル「サウナコレクション」（チャネルID 2013011337）。Supabase には Custom OAuth2（手動設定）`custom:line` で登録（OIDC自動検出はLINEのIDトークンがHS256のため失敗する。Issuer `https://access.line.me`、scope `openid, profile`、メールなしユーザーを許可）。コールバックURLは `https://honchcusqpeeqljikcxd.supabase.co/auth/v1/callback`。チャネルは「公開済み」（2026-12-05）

### 設定手順（Supabase・LINE・Google）

1. Supabase：SQL Editorで `schema.sql` を流し直す（`merge_tokens`・`begin_merge`・`finish_merge` が増える）
2. Supabase → Authentication → Sign In / Providers：**Allow anonymous sign-ins** と **Allow manual linking** をオン
3. Supabase → Authentication → URL Configuration：Site URL を `https://rally.hidane.ne.jp/`、Redirect URLs に `https://rally.hidane.ne.jp/**` を追加
4. Google：Google Cloud Console → APIの認証情報 → OAuthクライアントID（ウェブアプリ）を作り、承認済みのリダイレクトURIに `https://<プロジェクト>.supabase.co/auth/v1/callback` を入れる。クライアントIDとシークレットを Supabase の Providers → Google に入れて有効化。OAuth同意画面は「本番環境」に公開する
5. LINE：LINE Developers で「LINEログイン」チャネル（ウェブアプリ）を作り、OpenID Connect の「メールアドレス取得権限」を申請（任意）。チャネルを「公開済み」にする
6. Supabase → Authentication → Providers → New Provider（Custom OAuth/OIDC）：識別子 `custom:line`、Auto-discovery（OIDC）、Issuer URL `https://access.line.me`、LINEのチャネルIDとチャネルシークレット、スコープ `openid profile`（メール権限があれば `email` も）。表示される Callback URL を LINE のチャネルの「コールバックURL」に入れる
7. `config.example.js` を `config.js` にコピーして URL・anon key を入れる（`lineProvider` は 6 の識別子）

LINEのIDトークンの検証でうまくいかないときは、6を Auto-discovery ではなく OAuth2 の手動設定（authorization `https://access.line.me/oauth2/v2.1/authorize`、token `https://api.line.me/oauth2/v2.1/token`、userinfo `https://api.line.me/oauth2/v2.1/userinfo`）に切り替える。

## 景品の応募（全員プレゼント・抽選）

キャンペーンの特典（`campaigns.json` の `tiers`）は3種類。`kind`：

- `handout` … 施設の受付で手渡し（応募なし。画面を見せる）
- `gift` … 条件の数に届いて応募した**全員**に発送
- `lottery` … 条件の数に届いて応募した人から**抽選**（`winners`＝当選数の目安、運営ページの初期値）

キャンペーンごとに `applyUntil`（応募の締め切り。なければ `end`）と `apply`（`false` ならこのアプリでは応募を受け付けない。星野リゾート・京浜東北線の仮掲載はfalse）。値は `supabase/seed.sql` の `campaign_tiers`・`campaigns.apply_open / apply_until` と同じにする。

- **応募する人**：キャンペーン画面の「景品の応募」で「応募する」。LINEかGoogleでのログインと、プロフィール（マイページ → プロフィール編集、`#my/profile`）のお名前・電話・郵便番号・都道府県・住所が必要。応募した時点のプロフィールを `prize_entries` に写して残す。抽選前なら取り消せる。結果（当選・落選・発送済み）はキャンペーン画面に出る
- **サーバー**：`apply_prize()` がログイン・期間・スタンプ数・プロフィールを確かめて登録（同じ特典は1人1回）。`prize_entries` は本人と運営（`admins`）だけが読める（RLS）
- **運営ページ** `admin.html`（https://rally.hidane.ne.jp/admin.html ）：応募の一覧、状態ごとの件数、抽選（未抽選の応募から指定数を無作為に当選、残りは落選。やり直し可）、発送済み・取り消し・メモ、CSVダウンロード（Excelで開けるBOM付きUTF-8）
- **運営メンバー**：運営ページの「運営メンバー」に会社のメンバーの**Googleアカウントのメール**を追加すると、その人がGoogleでログインして運営ページを使える。権限は「管理者」（メンバーの追加・削除もできる）と「メンバー」（応募の確認・抽選・CSV）。外すとすぐ使えなくなる。メールは確認済みのもの（Googleログイン）だけ照合する
- **最初の管理者**：SQL Editor で `insert into public.admin_members (email, role) values ('<Googleのメール>', 'owner');`。メールのないLINEアカウントは `insert into public.admins (user_id) values ('<ユーザーID>');`（運営ページを開くとIDが出る）
- Googleログインが「テスト中」の間は、Google Cloud のOAuth同意画面の「テストユーザー」に追加した人だけがログインできる。メンバーを増やすときはテストユーザーにも追加するか、同意画面を公開する
- 本番DBへの反映：`supabase/migrations/2026-12-05-prize-entries.sql` を SQL Editor で1回実行（プロフィールの `2026-12-05-profiles.sql` の後）

## 公開URL（rally.hidane.ne.jp）

- 編集するのはこれまでどおりこのフォルダ（`skakeru/kakeru_suzuki` の `sauna-rally/`）。master にマージすると、GitHub Actions（`.github/workflows/deploy-sauna-rally.yml`）が中身を公開用リポジトリ `skakeru/sauna-rally` の main にコピーし、GitHub Pages が https://rally.hidane.ne.jp/ で配信する
- 公開用リポジトリを分けた理由：`kakeru_suzuki` の GitHub Pages はホームページ（skakeru.github.io/kakeru_suzuki/）で、独自ドメインはリポジトリ単位でしか付けられないため。URLを `/sauna-rally/` なしの短い形にしてQRも細かくしない
- `CNAME`（rally.hidane.ne.jp）と `.nojekyll` はこのフォルダに置き、公開用リポジトリにもそのままコピーされる
- コピーに使う鍵：`skakeru/sauna-rally` → Settings → Deploy keys に書き込み可の公開鍵、`skakeru/kakeru_suzuki` → Settings → Secrets and variables → Actions に `SAUNA_RALLY_DEPLOY_KEY`（その秘密鍵）
- `skakeru/sauna-rally` → Settings → Pages：Source は「Deploy from a branch」main / (root)、Custom domain は rally.hidane.ne.jp、Enforce HTTPS をオン
- DNS（hidane.ne.jp はエックスサーバーのネームサーバー）：`rally` の CNAME を `skakeru.github.io` に向ける
- 旧URL（skakeru.github.io/kakeru_suzuki/sauna-rally/…）を開くと、各ページ先頭のスクリプトが同じパス・クエリ（`?c=&s=` のQRも）のまま rally.hidane.ne.jp へ転送する
- ブラウザの保存領域（匿名ユーザーのログイン状態・デモの記録）はドメインごとに別。旧URLで匿名のまま押したスタンプは新URLには引き継がれない（LINE/Googleでログインしていれば、新URLで同じアカウントにログインすれば戻る）
- ログインの戻り先：Supabase の URL Configuration（Site URL・Redirect URLs）。Google・LINE のコールバックは Supabase の URL なので変更不要。Google の同意画面のホームページ・プライバシーポリシーURL・承認済みドメインは新URLに合わせる

## 本番とステージング（2026-12-22）

| | 本番 | ステージング（公開前の確認用） |
|---|---|---|
| URL | https://rally.hidane.ne.jp/ | https://rally.hidane.ne.jp/staging/ （設定ページは `/staging/admin.html`） |
| コード | master | master に `staging` ブランチを重ねたもの |
| データ | Supabase の `public` スキーマ | 同じプロジェクトの `staging` スキーマ（スタンプ・応募・設定は別） |
| 見える人 | 誰でも。下書きのキャンペーンは出ない | 合言葉付きのリンク（`?v=…`）で開いた人。合言葉ごとに見えるキャンペーンを決められる |

- 先にステージングだけで試すコードは `staging` ブランチへ、本番にも出すコードは master へ。どちらも `deploy-sauna-rally.yml` が公開する。`config.staging.js` がステージングの `config.js` になる
- ステージングのDBを本番の設定から作り直す：`supabase/staging/build.sql`（ステージングのスタンプ・編集は消える。合言葉は残る）。本番は読むだけ
- 本番DBを変えるSQLは、先にステージングで試す。`public.` → `staging.` と `search_path = public` → `search_path = staging` の**両方**を読み替える（片方だけだと、ステージングの関数が本番の表を書き換える）：`sed -E 's/search_path = public/search_path = staging/; s/\bpublic\./staging./g'`
- 合言葉は `staging_private.view_codes`（SQL Editor で見る・足す・消す）。このリポジトリには書かない
- ステージングで直したキャンペーンを本番へ写す：`supabase/staging/promote-campaign.sql`（公開／下書きとQRの鍵は変えない）
- 公開する日：設定ページの「公開」を「日時を決めて自動で公開」にしておくと、「自動で公開する日時」（日本時間。空なら開始日時）に自動で出る（`config.autoPublish`・`publishAt`、判定は `campaign_list()`）。ページが出ても、スタンプと応募は開始日時から。前もって出すときは「公開する」にして保存する。施設に配ったQRは本番のURLなので、公開後にそのまま使える（公開前に読むと「対象ではありません」と出る）
- 本番でのテスト（公開前）：「日時を決めて自動で公開」にしたキャンペーンは、公開前でも、担当の運営メンバーがGoogleでログインすると本番のTOP・キャンペーンに「公開前・運営だけに表示」の印付きで出る（一般の人・ログアウト中は出ない。ただの下書きは運営にも出ない）。スタンプ（QR、または施設の画面の「テスト：QRなしで押す」）・受け取り・応募を試せる。本番に記録されるので、公開前に設定ページの「開始前に押したテストのスタンプ・応募を消す」を押す。応募規約（`terms.html`）のキャンペーン別の表は、公開されるまで出ない
- ステージングでQRを試すときは、`/staging/qr.html` のQRか、`/staging/` の画面のカメラで施設のQRを読む（鍵は本番の写し）
- ログインの仕組みと利用者の一覧（auth）、画像の置き場（Storage）は共通。設定ページの「アカウント数」にはステージングで開いた端末も入る
- 当選・お問い合わせの自動メール（GAS）は本番だけ
- `campaigns.json` は空にした（ここに書くと、下書きでも誰でも読めるため）。キャンペーンはサーバーだけに置く

## コレクション・スタンプカード・記録（2027-01-02 本人の決定）

| 呼び方 | できる施設 | 回数 | 確かめ方 | 置き場所 |
|---|---|---|---|---|
| コレクション | スタンプ対象施設 | 1施設1回（はじめてのスタンプ） | 位置情報（キャンペーンはQR） | `stamps`・`visits` |
| スタンプカード | 許可をもらった施設だけ（`config.js`・`config.staging.js` の `facilityCards`。2027-01-02 から JIKON SAUNA TOKYO＝f001） | 2回目以降も1日1回 | 位置情報 | `visits` |
| 記録 | すべての施設（対象・対象外） | 何回でも（同じ施設・同じ日は1回） | 本人の申告。位置もQRも不要、過去の日もよい | `checkins` |

- **行動データとして使うとき**：位置やQRで確かめた来店は `visits`、本人の申告は `checkins`。表が別なので混ざらない。対象施設の申告は `checkins.place_id` に施設ID（f004 など）が入る。施設の削除（`admin_delete_facility()`）は `checkins` を見ないので、記録だけがある施設を消して同じ番号を使い回さない（次にDBを変えるときに、使用中の確認へ足す）
- スタンプを押した日は、自動で記録にも入る。別に書き込まず、`allCheckins()` が3つの表から出す（同じ施設・同じ日は1回）
- 2回目以降をスタンプカードの施設だけにするのは画面側（`pressState()`）。サーバーの `visits_open()` は全施設で受け付けるまま（古い画面を開いたままの人が押しても、来店の記録になるだけで、コレクション・景品の数は変わらない）。1/2 より前に押した2回目以降は消さず、記録として出す（`stampMark()`）
- スタンプの色が来店ごとに変わるのも、スタンプカードの施設だけ（`gradeOf()`。2回目から水色・青緑・緑・黄緑・オレンジ・赤・ピンク・紫、10回目から金色）。カードは10個で1枚（`facCardHTML()`）
- 「スタンプを押す」は、2分以内の現在地で近いと分かったときだけ押せる見た目になる（`pushBtnHTML()`）。マイページに「サウナの記録」（新しい順。スタンプの絵や印は付けない）と「サウナコレクションカレンダー」（●＝スタンプも押した日、○＝記録だけ）。「サ活」はサウナイキタイの言い方と重なるので使わない（2027-01-01 本人の判断）
- キャンペーンは今までどおり。ふだんのスタンプが済んだ施設でも押せて、施設の数で数えるキャンペーンでは1施設1個
- **1施設に通って貯めるキャンペーン**：設定ページの「スタンプの数え方」を「来店の回数（1日1回）」にする（`config.countBy = "visits"`）。特典の個数・受付での手渡し・応募・集計はすべて `camp_presses()` が数え方に合わせて返す
- 「1日」は日本時間の日付。1日5個までの上限には、スタンプカードの2回目以降も入る（記録は入らない）
- DB：`supabase/migrations/2026-12-28-visits.sql`（サーバーに `visits` がないときは、画面は今までどおり1施設1つで動く）
- ステージングとデモだけ「テスト：次の日にする」ボタンが出る（`supabase/staging/test-next-day.sql`。自分の記録を1日前にずらす）
- 本番の `visits` ができる前に `staging/build.sql` を流すと、ステージングの来店スタンプも消える。そのときは migrations のSQL（staging に読み替え）と `test-next-day.sql` を流し直す

## スタンプ対象外施設の記録（2027-01-01）

- 対象外施設は「記録する」だけ（スタンプの絵もシェア画像もない）。検索タブの分類は「すべての施設・スタンプ対象施設・スタンプ対象外施設・取得済みの施設」（`mapKind()`）。地図の灰色の点が対象外施設（`drawOthers()`）。感想は書けない（本人の判断。サウナイキタイと重なるため）。コードとDBでは checkin と呼ぶ
- 候補の一覧は3つ。`saunas-more.json`（公式サイト・自治体の営業許可一覧などから足した施設。ホテル・貸切・キャンプ場のサウナなど）、`saunas-overture.json`（Overture Maps。「サウナ」と名の付く施設・温泉・銭湯。サウナと分かるものが先）と `saunas-osm.json`（OpenStreetMap の公衆浴場）。作り方は `tools/README.md`。同じ施設の重なりは `tools/saunas-same.txt` でまとめ、前の番号の記録は `saunas-same.json` でまとめ先に引き継ぐ（画面で読み替えるだけで、DBは変えない）。サウナのない施設や閉店した施設も混ざる。サウナイキタイのデータは規約で使えない。一覧にない施設は、名前と都道府県を手で入れる
- 出典とライセンスは `data-licenses.txt`。画面の出典表示を消さない。スタンプの施設（`facilities.json`）とは混ぜない（位置の正確さを確かめていないため）
- スタンプはスタンプ帳、記録はマイページの「サウナの記録」と分ける（2027-01-02 本人の指示）。記録の一覧とカレンダーの行に、スタンプの絵や「コレクション」の印は付けない。施設数・スタンプ数・都道府県数の3つは、TOPとマイページの両方に出す（`myNumbers()`）。施設数と都道府県数は記録の全体（同じ施設は1つ）、スタンプ数は押したスタンプの数（記録だけの日は数えない）。スタンプ帳にはスタンプ数とコレクションした施設の数を出す。表示だけで、景品の判定には使わない
- DB：`supabase/migrations/2027-01-01-checkins.sql`（表がないサーバーでは、「記録する」の入口が出ない）

## 現在地の自動取得（2026-12-30）

- 位置情報を一度許可した人は、トップ・検索を開いたとき・戻ってきたときに自動で現在地を取り、そのまま1タップで押せる（`autoLocate()`）。はじめての人には自動で許可を求めない。現在地は起動の通信を待たずに取り始める（`earlyLocate()`）。取れなかったときは理由を出す。iPhoneのSafariは、サイトの設定が「確認」のままだと開くたびに確認画面を出す（サイト側では消せない。「許可」にしてもらう）
- 検索の地図は、現在地が分かるとそのまわり半径5km（少ない所は近い5施設が入るまで、50kmまで）に寄せる。地図に触ったあとは動かさない。「現在地のまわり」ボタンで寄せ直せる。取得済み・キャンペーンは全体を見せる（`mapHere()`・`fitNear()`）

## 施設の追加リクエスト（画面の入口は廃止）とシェア

- 「追加をリクエスト」の入口は 2027-01-01 に外した（本人指示。載っていない施設は「記録する」で名前を入れて残せる）。それまでに届いた分と、表・関数・設定ページの一覧は残している。`facility_requests`、1人1日10件まで。設定ページの「お問い合わせ」タブの下に、同じ名前をまとめて多い順に出る（管理者だけ）
- スタンプを押した画面とスタンプ帳の詳細に「スタンプをシェアする」。押すとシェアする画像を見せ（`openShare()`）、「この画像をシェアする」で共有メニューを開く。端末の中で 1080×1920 の画像を作って共有メニューに渡す（`stampImage()`。見出しは「今日のスタンプ」（前の日の分は「サウナのスタンプ」）。施設名と都道府県・市区町村だけで、日付はスタンプの中にだけ出る。時刻や位置は入れない）。リンクは `?from=share`
- 「写真に重ねてシェアする」は、背景が透明なPNGを作る（`overlayImage()`・`openOverlay()`）。スタンプ・施設名・都道府県と市区町村だけ（「サウナコレクションスタンプラリー」の文字は入れない）。コピーしてストーリーズに貼り付けるか、保存して使う
- URLを送ったときに出る画像は `img/ogp.jpg`（1200×630）

## スタンプラリー設定ページ（admin.html）

https://rally.hidane.ne.jp/admin.html 。運営メンバーがGoogle（またはLINE）でログインして使う。タブは4つ。

- **キャンペーン**：一覧と編集。名称・説明・主催・期間（日本時間）・公開／下書き・表示順・押し方（QR＋位置情報／QRだけ、範囲m）・カード枠数・対象施設（全施設／施設を選ぶ、BS設置施設を一括選択）・特典（必要な数・名前・受付で手渡し／全員に発送／抽選・当選数）・応募の受付と締め切り・バナー（画像をアップロードすると1200px幅のJPEGにして Supabase Storage `campaign-images` に置く）。保存するとアプリにすぐ出る。スタンプや応募があるキャンペーンは消せない（下書きにする）
- **施設**：一覧（検索・都道府県・非公開／位置確認中／スタンプなしで絞り込み）と追加・編集。施設名・表示名・都道府県・市区町村・住所・位置（住所から国土地理院APIで出し、地図のピンをドラッグ／クリック、またはGoogleマップの「緯度, 経度」を貼って合わせる）・押せる範囲・紹介投稿URL・BS設置・スタンプ画像・公開／非公開・位置確認中。新しい施設のIDは f436 から順に自動で振る。300m以内か同じ名前の施設があると注意を出す。スタンプ画像は、ロゴを選ぶと空の吹き出し（`img/stamp-blank.png`）に入れて320×182のWebPにし、Supabase Storage `facility-stamps` に置く（できあがった画像をそのまま使うこともできる）。スタンプ・キャンペーン・押印の記録がある施設は消せない（非公開にする）
- **景品の応募**：一覧・抽選・発送済み・CSV
- **運営メンバー**：Googleのメールで追加・削除（管理者のみ）

2026-12-28 追加の設定（ブレインスリープさんの修正希望）：説明の下のリンク `summaryLink {label,url}`、景品の詳細に出す商品の説明とリンク `tierProducts {個数:{text,url}}`、景品一覧の下のお知らせバナー `promo {head,title,image,text,url,buttonSub,button,note}`。リンクは https だけ。名称はページの中では「ブレインスリープ 雲上整眠 スタンプラリー」、KV・リリース・SNSは末尾に「by サウナコレクション」。

キャンペーンの正本は Supabase（`campaigns`・`campaign_facilities`・`campaign_tiers`、画面用の項目は `campaigns.config`）。アプリと `qr.html` は `campaign_list()` で読む。`campaigns.json` はサーバーにつながらないとき（お試し版）の予備で、設定ページの変更は反映されない。QRの鍵は保存時に、鍵のない対象施設へ自動で作る。`qr.html` は設定ページと同じブラウザで運営としてログインしていれば、サーバーの設定と鍵で印刷する。本番DBへの反映は `supabase/migrations/2026-12-05-campaign-settings.sql`。

施設の正本も Supabase（`facilities`。`stamp`・`published` 列を追加）。アプリ・`qr.html`・設定ページは `facility_list()` で読む（`facilities.json` と同じ形。非公開の施設は運営にだけ返す）。`facilities.json` はサーバーにつながらないときの予備で、設定ページで足した施設は入らない。本番DBへの反映は `supabase/migrations/2026-12-05-facility-settings.sql`（435施設のスタンプ画像のパスもDBに入れる）。

## 次の候補・未確定

- 参加施設（12/18確定・最大100）に `facilities.json` と鍵を差し替え、`qr.html` でQR POPを印刷
- 特典の段階と内容（いまは例：3個ステッカー手渡し／10・20・30個は抽選）、当選数、応募の締め切り（いまは終了日と同じ3/25）
- キャンペーンの名称（仮称）
- Supabaseに以前の schema.sql を入れていたら、stamps テーブルを作り直す（列と一意制約が変わった）
- ~~本番公開前に `qr-keys.json` を公開ページから外し、鍵はSupabaseだけに置く~~（2026-12-16 済み）
- 利用者からの施設追加の申請、試行ログの確認画面

## 施設の追加（サウコレ！紹介施設）

サウコレ！で紹介した施設は、スタンプラリーにも載る（紹介されることが、施設にとっての掲載メリットになる）。

1. Instagram API連携シート「投稿一覧_API」のキャプションから施設名・住所を取り出す（作業用シート「スタンプラリー施設候補」）
2. 住所を国土地理院の住所検索API（`https://msearch.gsi.go.jp/address-search/AddressSearch?q=`）で緯度経度にする。番地まで一致すれば `geo:"addr"`、町・字までなら `geo:"area"`＋`pending:true`
3. 2026-12-05 以降は、設定ページの「施設」タブで追加する（DBが正本。重複の注意も出る）。`facilities.json` には足さなくてよい
4. `pending` の施設は地理院地図の航空写真で建物の位置にピンを直し、公開する

サウナイキタイのデータは利用規約（第10条(9)）でアプリへの利用が禁止されているため使わない。

## キャンペーンのキービジュアル（`img/kv/`、1200×600）

- `unjo-seimin-2027.jpg`：Drive「雲上整眠_リサイズ-01.png」（ブレインスリープ×TOTONOW のビジュアル）から題字・イラストを組み直し
- `hoshino-sauna-collection.jpg`：Drive「【星野リゾート】星野リゾートサウナコレクション.jpg」（プレスリリース画像）を2:1に切り抜き
- `keihin-tohoku-sauna-collection.jpg`：Drive「横型」（京浜東北線サウナコレクションのポスター・概要）からロゴ・日付・写真を組み直し

### 2026-12-15 ブレインスリープ公開前の対応（景品写真・参加施設一覧・ステッカー受け取り・アンケート・キャンペーン別集計）
- 特典の写真：設定ページの特典の行で写真を選ぶ（Storage `campaign-images/tier/`）。保存先は `campaigns.config.tierImages`（{必要な数: URL}）。アプリのキャンペーン画面に「もらえる景品」として写真付きで出る。
- 参加方法の案内：キャンペーン画面の上部に出る（設定ページの「参加方法の案内」、空欄なら標準文）。`config.howto`。
- 参加施設の一覧：キャンペーン画面の地図の下に、都道府県・施設名で絞り込める一覧。
- 対象施設のCSV一括選択：設定ページの「CSVで選ぶ」。どの列でも、施設ID（f001）か施設名に一致するセルを拾う。Shift_JIS のCSVも読める。
- 手渡し特典（ステッカー等）：参加者の画面に「未受取／受取済み」を大きく出し、受付スタッフが「受け渡し済みにする」を押すとサーバー（`perk_receipts`、RPC `claim_perk`）に記録。匿名でも記録でき、ログイン時の引き継ぎ（`finish_merge`）で移る。本番にテーブルがまだないときは端末内の記録に戻る。
- 応募時のアンケート：設定ページで設問（1つ選ぶ・いくつでも・自由記述、必須）を設定（`config.survey`）。各応募者の最初の応募のときだけ聞き、`prize_entries.survey` に入る。「景品の応募」タブで集計とCSV。
- キャンペーン別の内訳：ダッシュボード上部でキャンペーンを選ぶ（RPC `admin_campaign_stats`）。日別・施設別・特典の到達/受け取り/応募、日別CSV・施設別CSV・受け取りCSV（個人情報なし）。
- 位置確認をOFFにしてテストするとき：キャンペーンの「押し方」を「QRコードだけ」にする（既存機能）。
- 本番DBへの反映：`supabase/migrations/2026-12-15-bs-feedback.sql` を SQL Editor で1回実行（何度流しても同じ）。実行前でもアプリと設定ページは動く（新機能だけが使えない）。
- 開始前のテスト（2026-12-16）：運営メンバー（設定ページの「運営メンバー」のGoogleアカウント）でアプリにログインすると、開始前でもキャンペーンのスタンプを押せる（`stamp_checkin` が `is_admin()` なら開始前を許す）。テスト分は設定ページのキャンペーン編集「開始前に押したテストのスタンプを消す」（`admin_clear_test_stamps`）で消す。QRを読み取った直後の画面では、ふだんのスタンプ（位置情報）の判定を出さない。本番DBは `supabase/migrations/2026-12-16-campaign-test-before-start.sql`。

## 流入元の計測と施設ごとの結果レポート（2026-12-20）

- アプリを開いたとき、どこから来たかを1回だけ記録する（`record_visit`、テーブル `visit_sources`。個人情報なし）。判定の順番：計測リンクの `?from=instagram`（`utm_source` も可）→ 施設のQR POP（`?s=`）→ 参照元のドメイン → Instagram・LINEのアプリ内ブラウザ → 直接。
- 計測リンクは設定ページ → ダッシュボード → キャンペーンを選ぶ → 「計測リンクを作る」で作る（リンクのコピー・QRのPNG保存）。載せる場所ごとにリンクを分ける。「＋ 載せる場所を追加する…」で場所を名前つきで追加できる（`link_sources`、運営メンバーで共有、名前は集計にも出る。本番SQL `supabase/migrations/2026-12-20-link-sources.sql`）。
- 集計は同じ画面の「流入元」（`admin_source_stats`）。1人を「最初に来た流入元」1つで数える。計測を始める前から使っている人は「計測を始める前から使っている人」に入る。
- 「施設ごとの結果レポート」ボタン（`admin_facility_report`）：全体のまとめ＋1施設1ページ（A4）。「印刷・PDFに保存」でPDFにして、ブレインスリープさんや各施設に渡す。施設別CSVも出せる。
- 本番SQL：`supabase/migrations/2026-12-20-sources-facility-report.sql`（finish_merge も更新：ログイン時に流入元の記録も引き継ぐ）。
