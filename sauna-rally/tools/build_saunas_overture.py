"""チェックインの候補一覧 saunas-overture.json を Overture Maps の places から作る。使い方は README.md の「チェックインの候補一覧」。

python3 build_saunas_overture.py <作業フォルダ> <リリース 例 2026-12-16.0>     （pip install duckdb が要る）
  1. 公開のS3（認証なし）から、日本の「サウナ」と名の付く場所・サウナ・温泉・公衆浴場・湯の付くスパを取る（places.json に残す）
  2. 美容のスパ・足湯・販売店などを除く
  3. スタンプのある施設・OpenStreetMap の一覧（saunas-osm.json を先に作る）・一覧の中での重なりを消す
  4. 国土地理院の逆ジオコーダで都道府県・市区町村を付けて書き出す。名前や分類で「サウナ」と分かるものを先に並べる
"""
import collections, json, os, re, sys
from build_saunas_osm import GENERIC, HERE, NG, dist, excluded, get, key, reverse, similar

SAUNA = re.compile(r"サウナ|ｻｳﾅ|sauna", re.I)
BATH = re.compile(r"湯|温泉|風呂|銭湯|浴場|ゆ$|健康ランド|ケンコーランド|スパリゾート|スパワールド|カプセル")
DROP = re.compile(NG + r"|観光協会|観光案内|旅館組合|温泉組合|飲泉|温泉スタンド|給水スタンド|給湯|湯沸|酵素|岩盤|嵐の湯|溶岩浴|砂風呂|ソープ|ヘルス|(?<!ク)ラブ|エステ|ヘッドスパ|よもぎ|整体|整骨|鍼灸|マッサージ|もみ|ほぐし|リフレクソロジー|サロン|脱毛|ネイル|痩身|腸温|腸活"
                  r"|販売|工務|建設|設備|製作|製造|レンタル|出張|サウナカー|サウナハット|ショールーム|株式会社|有限会社|\(株\)|合同会社|協会|研究所|番台|駐車場|バス停|駅$|トイレ|郵便局|交番|診療所|病院|クリニック|薬局|歯科|食堂|ラーメン|蕎麦|寿司|土産|直売所|売店|神社|公園$|スキー場|キャンプ場$|温泉街|温泉郷$|温泉通り|源泉$|地獄$|ジム$|guide|massage|nail|shop|store", re.I)


def fetch(work, release):
    import duckdb
    for k in ("AWS_ACCESS_KEY_ID", "AWS_SECRET_ACCESS_KEY", "AWS_SESSION_TOKEN"):
        os.environ.pop(k, None)   # 公開データなので認証なしで読む
    c = duckdb.connect()
    c.execute("install httpfs; load httpfs; set s3_region='us-west-2'")
    if os.environ.get("HTTPS_PROXY"):
        c.execute("set http_proxy='%s'" % os.environ["HTTPS_PROXY"].split("://")[-1].split("@")[-1].rstrip("/"))
    rows = c.execute("""select id, names.primary, taxonomy.primary, confidence, operating_status, bbox.ymin, bbox.xmin, list_distinct([s.dataset for s in sources])
      from read_parquet('s3://overturemaps-us-west-2/release/%s/theme=places/type=place/*')
      where bbox.xmin between 122.9 and 146 and bbox.ymin between 24 and 45.6 and addresses[1].country = 'JP'
        and (names.primary ~ '(?i)サウナ|sauna|ｻｳﾅ' or taxonomy.primary in ('sauna', 'onsen', 'hot_springs', 'public_bath_house', 'spa', 'day_spa', 'health_spa'))
      order by id""" % release).fetchall()
    return [dict(zip(("id", "n", "cat", "conf", "st", "lat", "lng", "src"), r)) for r in rows]


def clean(rows):
    out = []
    for r in rows:
        n = re.sub(r"\s+", " ", r["n"] or "").strip()
        k, sauna = key(n), bool(SAUNA.search(n or "")) or r["cat"] == "sauna"
        if not 2 <= len(k) or len(n) > 60 or k in GENERIC or k in ("サウナ室", "天然温泉", "大浴場温泉") or DROP.search(n) or r["conf"] < .5 or (r["st"] or "open") != "open":
            continue
        if re.search(r"[\uac00-\ud7a3]", n) or not (sauna or re.search(r"[\u3040-\u30ff\u4e00-\u9fff]", n)):   # ハングルや英語だけの名前
            continue
        if re.match(r"^(大浴場|露天風呂|貸切風呂|温泉大浴場)", n) or re.search(r"[（(]?(大浴場|露天風呂)[）)]$", n):   # 宿の中の設備
            continue
        if not sauna and r["cat"] in ("spa", "day_spa", "health_spa") and not BATH.search(n):
            continue
        out.append({**r, "n": n, "sauna": sauna})
    return sorted(out, key=lambda r: (not r["sauna"], -r["conf"], r["id"]))


class Near:
    """近くにある似た名前の施設を探す"""
    def __init__(self):
        self.g = collections.defaultdict(list)

    def add(self, p):
        self.g[int(p["lat"] * 200), int(p["lng"] * 200)].append(p)

    def hit(self, p, m):
        a, b = int(p["lat"] * 200), int(p["lng"] * 200)
        return any(dist(q, p) < m and similar(q["n"], p["n"]) for i in (-1, 0, 1) for j in (-1, 0, 1) for q in self.g[a + i, b + j])


def main(work, release):
    os.makedirs(work, exist_ok=True)
    raw = os.path.join(work, "places.json")
    if not os.path.exists(raw):
        json.dump(fetch(work, release), open(raw, "w"), ensure_ascii=False)
    rows = json.load(open(raw))
    if len(rows) < 15000:
        sys.exit("取れた件数が少なすぎます：%d" % len(rows))
    places = clean(rows)
    root = os.path.join(HERE, "..")
    own, osm, me = Near(), Near(), Near()
    for f in json.load(open(os.path.join(root, "facilities.json"))):
        for n in {f["name"], f["short"]}:
            own.add({"n": n, "lat": f["lat"], "lng": f["lng"]})
    osmrows = json.load(open(os.path.join(root, "saunas-osm.json")))["rows"]
    for r in osmrows:
        osm.add({"n": r[1], "lat": r[4], "lng": r[5]})
    stat, keep = collections.Counter(), []
    for p in places:
        why = "own" if own.hit(p, 300) else "osm" if osm.hit(p, 400) else "dup" if me.hit(p, 400) else ""
        if why:
            stat[why] += 1
            continue
        me.add(p)
        keep.append(p)
    print("取得", len(rows), "掃除後", len(places), dict(stat), "残り", len(keep), "うちサウナ", sum(p["sauna"] for p in keep), flush=True)
    geo = reverse(keep, os.path.join(work, "geo.json"))
    muni = {int(m[0]): m[1].split(",") for m in re.findall(r'MUNI_ARRAY\["(\d+)"\] = \'([^\']*)\'', get("https://maps.gsi.go.jp/js/muni.js"))}
    seen, out, ex = {(key(r[1]), r[2], r[3]) for r in osmrows}, [], excluded()
    for p in keep:
        if "v" + p["id"][:16] in ex:
            continue
        m = muni.get(int(geo.get(p["id"]) or 0))
        if not m:
            continue
        pref, city = int(m[0]), m[3].replace("\u3000", "")
        if (key(p["n"]), pref, city) in seen:
            continue
        seen.add((key(p["n"]), pref, city))
        out.append(["v" + p["id"][:16], p["n"], pref, city, round(p["lat"], 4), round(p["lng"], 4)] + ([1] if p["sauna"] else []))
    head = {"source": "Overture Maps Foundation (Meta, Microsoft, Foursquare and others)", "license": "CDLA-Permissive-2.0, Apache-2.0 (Foursquare). See data-licenses.txt",
            "release": release, "columns": ["id", "name", "prefecture(1-47)", "city", "lat", "lng", "1=sauna"]}
    with open(os.path.join(root, "saunas-overture.json"), "w", encoding="utf-8") as f:
        f.write(json.dumps(head, ensure_ascii=False)[:-1] + ', "rows": [\n' + ",\n".join(json.dumps(r, ensure_ascii=False, separators=(",", ":")) for r in out) + "\n]}\n")
    stamps = json.load(open(os.path.join(root, "facilities.json")))
    for r in osmrows + out:   # 名前では気づけない重なり（英語名・以前の名前）を目で見て、同じ施設なら saunas-exclude.txt に足す
        for f in stamps:
            if dist({"lat": r[4], "lng": r[5]}, f) < 130:
                print("近い：", r[0], r[1], "|", f["name"])
    print(len(out), "件、うちサウナ", sum(len(r) > 6 for r in out))


if __name__ == "__main__":
    main(*sys.argv[1:3])
