import json, random, sqlite3, sys, time, urllib.request, urllib.parse, unicodedata, re
random.seed(7)
isrc = {int(k): v for k, v in json.load(open("graph_isrc.json")).items()}
con = sqlite3.connect("file:rec_catalog.sqlite?mode=ro", uri=True)
meta = {r: (t, a) for r, t, a in con.execute("SELECT r.row_id, r.title, a.name FROM recordings r JOIN rec_artists a USING(rec_artist_id)")}
def norm(s):
    s = unicodedata.normalize("NFKD", s).lower()
    s = "".join(c for c in s if not unicodedata.combining(c))
    return re.sub(r"\s+", " ", re.sub(r"[^\w\s]", " ", s)).strip()
def base(t):
    t = re.sub(r"[\(\[].*?[\)\]]", " ", t)
    t = re.sub(r"\s[-–]\s.*$", "", t)
    return norm(t)
rows = sorted(isrc)
sample = random.sample(rows, 400) + random.sample([r for r in rows if r < 5000], 400)
def fetch(codes):
    url = "https://api.reccobeats.com/v1/track?" + urllib.parse.urlencode({"ids": ",".join(codes)})
    for _ in range(3):
        try:
            return json.load(urllib.request.urlopen(urllib.request.Request(url, headers={"User-Agent": "Shaudi-research/1.0"}), timeout=20)).get("content", [])
        except Exception as e:
            time.sleep(2)
    return []
out = {"uniform": [0, 0, 0, 0], "top5000": [0, 0, 0, 0]}  # recordings, found at ReccoBeats, title+artist agree, disagree
bad = []
for label, group in (("uniform", sample[:400]), ("top5000", sample[400:])):
    for i in range(0, len(group), 13):
        chunk = group[i:i + 13]
        codes = [c for r in chunk for c in isrc[r][:2]]
        found = {}
        for j in range(0, len(codes), 40):
            for row in fetch(codes[j:j + 40]):
                found.setdefault(row.get("isrc", "").upper(), []).append(row)
            time.sleep(0.5)
        for r in chunk:
            out[label][0] += 1
            entries = [e for c in isrc[r][:2] for e in found.get(c, [])]
            if not entries: continue
            out[label][1] += 1
            title, artist = meta[r]
            ok = any(base(e.get("trackTitle", "")) == base(title) and any(norm(a.get("name", "")) == norm(artist) or norm(artist) in norm(a.get("name", "")) for a in e.get("artists", [])) for e in entries)
            out[label][2 if ok else 3] += 1
            if not ok: bad.append((artist, title, [(e.get("trackTitle"), [a.get("name") for a in e.get("artists", [])]) for e in entries][:2]))
print(json.dumps(out)); print(len(bad)); [print(b) for b in bad[:25]]
