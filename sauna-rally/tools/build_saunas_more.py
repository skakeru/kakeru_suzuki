"""saunas-more.tsv（公式サイト・自治体の営業許可一覧などから1件ずつ足した施設）を saunas-more.json にする。使い方は README.md の「足りない施設を足す」。

python3 build_saunas_more.py          saunas-more.json を書き出す（都道府県・市区町村が空の行は、国土地理院の逆ジオコーダで調べて表に書き足す）
"""
import json, os, re, sys, tempfile
from build_saunas_osm import HERE, get, key, lines, reverse

TSV = "saunas-more.tsv"


def main():
    path = os.path.join(HERE, TSV)
    head = [l for l in open(path, encoding="utf-8") if l.startswith("#")]
    rows = [(c + [""] * 9)[:9] for c in lines(TSV)]   # 番号 名前 都道府県 市区町村 緯度 経度 出どころ 参照先 位置の出どころ
    todo = [{"id": c[0], "lat": float(c[4]), "lng": float(c[5])} for c in rows if not c[2]]
    if todo:
        with tempfile.TemporaryDirectory() as tmp:
            geo = reverse(todo, os.path.join(tmp, "geo.json"))
        muni = {int(m[0]): m[1].split(",") for m in re.findall(r'MUNI_ARRAY\["(\d+)"\] = \'([^\']*)\'', get("https://maps.gsi.go.jp/js/muni.js"))}
        for c in rows:
            m = not c[2] and muni.get(int(geo.get(c[0]) or 0))
            if m:
                c[2], c[3] = m[0], m[3].replace("\u3000", "")
        with open(path, "w", encoding="utf-8") as f:
            f.write("".join(head) + "".join("\t".join(c).rstrip("\t") + "\n" for c in rows))
    bad = [c[0] for c in rows if not c[2]]
    ids, names = [c[0] for c in rows], [(key(c[1]), c[2], c[3]) for c in rows]
    bad += [i for i in set(ids) if ids.count(i) > 1] + [n[0] for n in set(names) if names.count(n) > 1]
    if bad:
        sys.exit("市区町村が分からない、または番号・名前が重なっています：%s" % bad)
    out = {"source": "各施設の公式サイト、自治体の公衆浴場の営業許可一覧、Overture Maps Foundation（くわしくは data-licenses.txt）",
           "license": "data-licenses.txt", "columns": ["id", "name", "prefecture(1-47)", "city", "lat", "lng", "1=サウナ・2=サウナで位置は町名まで・0=サウナがあるか未確認の銭湯"]}
    with open(os.path.join(HERE, "..", "saunas-more.json"), "w", encoding="utf-8") as f:
        f.write(json.dumps(out, ensure_ascii=False)[:-1] + ', "rows": [\n' + ",\n".join(json.dumps([c[0], c[1], int(c[2]), c[3], round(float(c[4]), 4), round(float(c[5]), 4), 2 if c[8] == "町名まで" else 0 if c[6] == "Overture" and not re.search("サウナ|sauna", c[1], re.I) else 1], ensure_ascii=False, separators=(",", ":")) for c in rows) + "\n]}\n")
    print(len(rows), "件")


if __name__ == "__main__":
    main()
