"""チェックインの候補一覧 saunas-osm.json を OpenStreetMap から作る。使い方は README.md の「チェックインの候補一覧」。

python3 build_saunas_osm.py <作業フォルダ>
  1. Overpass API から日本の amenity=public_bath（名前つき）を取る（作業フォルダの bath.json があればそれを使う）
  2. 足湯・閉業・名前が「温泉」だけのものなどを除く
  3. 国土地理院の逆ジオコーダで都道府県・市区町村を付ける（geo.json に途中経過を残す。約5,000件で10分ほど）
  4. スタンプのある施設（facilities.json）と同じ場所・似た名前のものを除いて書き出す
"""
import json, math, os, re, sys, time, unicodedata, urllib.parse, urllib.request
from concurrent.futures import ThreadPoolExecutor

HERE = os.path.dirname(os.path.abspath(__file__))
OVERPASS = "https://overpass.kumi.systems/api/interpreter"
QUERY = '[out:json][timeout:180];area["ISO3166-1"="JP"][admin_level=2]->.j;nwr(area.j)["amenity"="public_bath"]["name"];out center tags;'
REVERSE = "https://mreversegeocoder.gsi.go.jp/reverse-geocoder/LonLatToAddress?lat=%s&lon=%s"
GENERIC = {"温泉", "露天風呂", "大浴場", "浴場", "共同浴場", "公衆浴場", "銭湯", "浴室", "風呂", "お風呂", "男湯", "女湯", "混浴", "内湯", "外湯", "サウナ",
           "家族風呂", "貸切風呂", "野天風呂", "sauna", "onsen", "publicbath", "男性浴場", "女性浴場"}
NG = "足湯|(?<![大山])手湯|あし湯|廃業|閉業|閉店|閉館|跡$|跡地|廃墟|ペット|愛犬|犬用|ワンちゃん"
COMMON = "天然温泉|日帰り温泉|温泉|サウナ|sauna|スーパー銭湯|ホテル|旅館|の湯"


def key(s):
    return re.sub(r"\s", "", unicodedata.normalize("NFKC", s)).lower()


def get(url, data=None):
    return urllib.request.urlopen(url, data=data, timeout=200).read().decode("utf-8")


def clean(elements):
    out = []
    for x in elements:
        t = x["tags"]
        name = re.sub(r"\s*[;；]\s*", " ", unicodedata.normalize("NFC", t["name"])).strip()
        k = key(name)
        if t.get("bath:type") in ("foot_bath", "hand_bath") or re.search(NG, name) or k in GENERIC or not 2 <= len(k) or len(name) > 60:
            continue
        if t.get("access") in ("private", "no") or any(a.startswith(("disused", "abandoned", "was:")) for a in t):
            continue
        c = x.get("center", x)
        out.append({"id": x["type"][0] + str(x["id"]), "n": name, "lat": c["lat"], "lng": c["lon"]})
    return out


def reverse(places, path):
    geo = json.load(open(path)) if os.path.exists(path) else {}

    def one(p):
        if p["id"] in geo:
            return
        for i in range(3):
            try:
                geo[p["id"]] = (json.loads(get(REVERSE % (p["lat"], p["lng"]))).get("results") or {}).get("muniCd", "")
                return
            except Exception:
                time.sleep(1 + i)

    with ThreadPoolExecutor(6) as ex:
        for i in range(0, len(places), 500):
            list(ex.map(one, places[i:i + 500]))
            json.dump(geo, open(path, "w"))
    return geo


def dist(a, b):
    return math.hypot((a["lat"] - b["lat"]) * 111320, (a["lng"] - b["lng"]) * 111320 * math.cos(math.radians(a["lat"])))


def similar(a, b):
    """同じ施設の書き方違いか。「温泉」「サウナ」などのよくある言葉を除いて、片方がもう片方を含むとき"""
    a, b = key(a), key(b)
    if a == b:
        return True
    a, b = re.sub(COMMON, "", a), re.sub(COMMON, "", b)
    return min(len(a), len(b)) >= 2 and (a in b or b in a)


def lines(name):
    return [l.rstrip("\n").split("\t") for l in open(os.path.join(HERE, name), encoding="utf-8") if l.strip() and not l.startswith("#")]


def same_rows():
    """saunas-same.txt：{番号: (まとめ先の番号, まとめ先の名前)}"""
    return {c[0]: (c[4], c[5]) for c in lines("saunas-same.txt")}


def excluded():
    """一覧に入れない番号：saunas-exclude.txt（スタンプのある施設の書き方違いなど）。
    saunas-same.txt の分はここでは外さない（OSM から先に消すと、それと重なる Overture の行が別の番号で戻ってくる）。最後に apply_same.py が消す"""
    return {c[0] for c in lines("saunas-exclude.txt")}


def main(work):
    os.makedirs(work, exist_ok=True)
    raw = os.path.join(work, "bath.json")
    if not os.path.exists(raw):
        text = get(OVERPASS, urllib.parse.urlencode({"data": QUERY}).encode())
        json.loads(text)
        open(raw, "w").write(text)
    src = json.load(open(raw))
    if src.get("remark") or len(src["elements"]) < 4000:   # Overpass は時間切れでも200で途中までの結果を返す
        os.rename(raw, raw + ".ng")
        sys.exit("Overpass の結果が途中で切れています。少し待ってやり直してください：%s（%d件）" % (src.get("remark"), len(src["elements"])))
    places = clean(src["elements"])
    ids = {p["id"] for p in places}
    places += [{"id": c[0], "n": c[1], "lat": float(c[2]), "lng": float(c[3])} for c in lines("saunas-osm-add.txt") if c[0] not in ids]
    geo = reverse(places, os.path.join(work, "geo.json"))
    muni = {int(m[0]): m[1].split(",") for m in re.findall(r'MUNI_ARRAY\["(\d+)"\] = \'([^\']*)\'', get("https://maps.gsi.go.jp/js/muni.js"))}
    own = [f for f in json.load(open(os.path.join(HERE, "..", "facilities.json"))) if f.get("lat")]
    rows, seen, skipped, ex = [], set(), {"own": 0, "dup": 0, "nogeo": 0}, excluded()
    for p in places:
        if p["id"] in ex:
            continue
        m = muni.get(int(geo.get(p["id"]) or 0))
        if not m:
            skipped["nogeo"] += 1
            continue
        pref, city = int(m[0]), m[3].replace("\u3000", "")
        if any(abs(f["lat"] - p["lat"]) < .003 and dist(f, p) < 200 and (similar(f["name"], p["n"]) or similar(f["short"], p["n"])) for f in own):
            skipped["own"] += 1
            print("スタンプのある施設として除外：", p["n"])
            continue
        if (key(p["n"]), pref, city) in seen:
            skipped["dup"] += 1
            continue
        seen.add((key(p["n"]), pref, city))
        rows.append([p["id"], p["n"], pref, city, round(p["lat"], 4), round(p["lng"], 4)])
    rows.sort(key=lambda r: (r[2], r[3], r[1]))
    head = {"source": "© OpenStreetMap contributors", "license": "ODbL 1.0 https://opendatacommons.org/licenses/odbl/1-0/",
            "date": src["osm3s"]["timestamp_osm_base"][:10], "columns": ["id", "name", "prefecture(1-47)", "city", "lat", "lng"]}
    with open(os.path.join(HERE, "..", "saunas-osm.json"), "w", encoding="utf-8") as f:
        f.write(json.dumps(head, ensure_ascii=False)[:-1] + ', "rows": [\n' + ",\n".join(json.dumps(r, ensure_ascii=False, separators=(",", ":")) for r in rows) + "\n]}\n")
    print(len(rows), "件", skipped)


if __name__ == "__main__":
    main(sys.argv[1])
