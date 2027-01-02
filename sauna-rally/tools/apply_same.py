"""同じ施設の重なりを1つにまとめる（saunas-same.txt を一覧に反映する）。使い方は README.md の「重なりをまとめる」。

python3 apply_same.py          まとめ先でない行と saunas-exclude.txt の番号を3つの一覧から消し、まとめ先の名前を直し、saunas-same.json を書き出す（何度流しても同じ結果）
python3 apply_same.py --check  まだ表にない、重なりかもしれない組を出す（自動では消さない。1組ずつ見て saunas-same.txt に足す）
"""
import collections, difflib, json, os, re, sys, unicodedata
from build_saunas_osm import HERE, dist, excluded, lines, same_rows

ROOT = os.path.join(HERE, "..")
FILES = ["saunas-more.json", "saunas-overture.json", "saunas-osm.json"]
GENERAL = re.compile("天然温泉|日帰り|すーぱー銭ゆ|温泉|銭ゆ|公衆浴場|共同浴場|浴場|さうな|旅館|ほてる|sauna|onsen|spa|本店|店$|せんたー|健康らんど|の?ゆ$")


def fold(s):
    """書き方の違い（の・乃・ノ、湯・ゆ、カタカナ、旧字、空白や記号）をならす"""
    s = "".join(chr(ord(c) - 96) if "ァ" <= c <= "ヶ" else c for c in unicodedata.normalize("NFKC", s).lower())
    s = re.sub("[乃之]", "の", s.translate(str.maketrans("藏溫澤瀧國嶋", "蔵温沢滝国島"))).replace("湯", "ゆ")
    return re.sub(r"[^0-9a-z\u3041-\u3096\u3400-\u9fff]", "", s)


def key(s):
    """画面の検索（index.html の searchKey）と同じならし方"""
    return re.sub(r"\s+", "", "".join(chr(ord(c) + 96) if "ぁ" <= c <= "ゖ" else c for c in unicodedata.normalize("NFKC", s).lower()))


def write(path, head, rows):
    head = {k: v for k, v in head.items() if k != "rows"}
    with open(path, "w", encoding="utf-8") as f:
        f.write(json.dumps(head, ensure_ascii=False)[:-1] + ', "rows": [\n' + ",\n".join(json.dumps(r, ensure_ascii=False, separators=(",", ":")) for r in rows) + "\n]}\n")


def load():
    return {n: json.load(open(os.path.join(ROOT, n), encoding="utf-8")) for n in FILES}


def main():
    same, data, ex = same_rows(), load(), excluded()
    own = {f["id"]: f for f in json.load(open(os.path.join(ROOT, "facilities.json"), encoding="utf-8"))}
    prefs = re.search(r'const PREFS="([^"]*)"', open(os.path.join(ROOT, "index.html"), encoding="utf-8").read())[1].split()
    place = {r[0]: (r[2], r[3]) for d in data.values() for r in d["rows"]}
    place.update({k: (prefs.index(f["pref"]) + 1, f.get("city") or "") for k, f in own.items()})
    for c in lines("saunas-same.txt"):   # まとめ先が一覧から外した温泉地の名前でも、前の番号の記録は引き継ぐ
        if c[4] in ex:
            place.setdefault(c[4], (int(c[2]), c[3]))
    out, alias = {}, collections.defaultdict(list)
    for i, (keep, name) in same.items():
        if keep not in place:
            sys.exit("まとめ先が見つかりません：%s → %s %s" % (i, keep, name))
        if same.get(keep, (keep,))[0] != keep:
            sys.exit("まとめ先が、さらに別の施設へまとめられています：%s" % i)
        out[i] = [keep, own[keep]["name"] if keep in own else name, *place[keep]]
    for c in lines("saunas-same.txt"):   # まとめ先の名前に入っていない元の名前は、検索で当たるように行の最後に付ける
        name = out[c[0]][1]
        if key(c[1]) not in key(name) and c[1] not in alias[c[4]]:
            alias[c[4]].append(c[1])
    sauna = {out[r[0]][0] for d in data.values() for r in d["rows"] if r[0] in out and r[6:7] == [1]}   # サウナと分かっている印（7列目の1）は、消す行に付いていてもまとめ先に残す
    for d in data.values():
        for r in d["rows"]:
            if r[0] in sauna and not isinstance((r[6:7] or [""])[0], int):
                r.insert(6, 1)
            elif r[0] in sauna and r[6] == 0:
                r[6] = 1
    for n, d in data.items():
        rows = [[r[0], out[r[0]][1] if r[0] in out else r[1], *[x for x in r[2:] if not isinstance(x, str) or x == r[3]], *([" ".join(alias[r[0]])] if alias.get(r[0]) else [])] for r in d["rows"] if r[0] not in ex and (r[0] not in out or out[r[0]][0] == r[0])]
        print(n, len(d["rows"]), "→", len(rows))
        if n == "saunas-osm.json":   # スタンプのある施設にまとめた分の元の名前（検索用）
            d["own"] = {k: " ".join(v) for k, v in sorted(alias.items()) if k in own}
        write(os.path.join(ROOT, n), d, rows)
    with open(os.path.join(ROOT, "saunas-same.json"), "w", encoding="utf-8") as f:
        f.write("{\n" + ",\n".join(json.dumps(k) + ":" + json.dumps(v, ensure_ascii=False, separators=(",", ":")) for k, v in sorted(out.items())) + "\n}\n")


def check():
    """同じ名前は同じ市区町村なら8kmまで（Overture の位置は数kmずれることがある）、片方がもう片方を含む名前は400mまで、よくある言葉を除いて似ているものは120mまで、
    表記違い（冨士乃湯と富士乃湯など）は500mまで。場所がほぼ同じ（40m以内）なら、名前が違っても出す（以前の名前・英語の名前のことがある）"""
    ps = [(r[0], [r[1]], r[3], {"lat": r[4], "lng": r[5]}) for d in load().values() for r in d["rows"]]
    ps += [(f["id"], [f["name"], f["short"]], f.get("city") or "", f) for f in json.load(open(os.path.join(ROOT, "facilities.json"), encoding="utf-8")) if f.get("lat")]
    grid = collections.defaultdict(list)
    for i, p in enumerate(ps):
        full = {fold(n) for n in p[1]}
        grid[int(p[3]["lat"] * 10), int(p[3]["lng"] * 10)].append((i, p, full, {GENERAL.sub("", n) for n in full}))
    found = []
    for (a, b), cell in grid.items():
        around = [q for i in (-1, 0, 1) for j in (-1, 0, 1) for q in grid.get((a + i, b + j), [])]
        for i, p, full, core in cell:
            for j, q, full2, core2 in around:
                if j <= i or p[0][0] == q[0][0] == "f":
                    continue
                inc = lambda A, B, n: any(min(len(x), len(y)) >= n and (x in y or y in x) for x in A for y in B)
                city = p[2] == q[2] or p[2] and q[2] and (p[2].startswith(q[2]) or q[2].startswith(p[2]))
                d = dist(p[3], q[3])
                near = lambda A, B: max((difflib.SequenceMatcher(None, x, y).ratio() for x in A for y in B if x and y), default=0)
                if d < 40 or d < 500 and (near(full, full2) >= .72 or near(core, core2) >= .67):
                    found.append((round(d), p[0], q[0], p[1][0], q[1][0], p[2]))
                    continue
                if not (full & full2 or inc(full, full2, 4) or inc(core, core2, 2)):
                    continue
                if d < 120 or d < 400 and inc(full, full2, 4) or city and d < 8000 and (full & full2 or inc(full, full2, 5) and not any(x.endswith("温泉") for x in (min(full, key=len), min(full2, key=len)))):
                    found.append((round(d), p[0], q[0], p[1][0], q[1][0], p[2]))
    for x in sorted(found):
        print(*x, sep="\t")
    print(len(found), "組")


if __name__ == "__main__":
    check() if "--check" in sys.argv else main()
