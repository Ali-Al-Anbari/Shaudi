"""Streams the MusicBrainz core dump once and keeps ISRCs for the graph's recordings only (CC0 data)."""
import bz2, sqlite3, sys, tarfile, urllib.request, json, time

DUMP = "https://data.metabrainz.org/pub/musicbrainz/data/fullexport/20261216-002810/mbdump.tar.bz2"
CATALOG = sys.argv[1]
OUT = sys.argv[2]

con = sqlite3.connect(f"file:{CATALOG}?mode=ro", uri=True)
ours = {m: r for r, m in con.execute("SELECT row_id, mbid FROM recordings")}
print("graph recordings", len(ours), flush=True)

req = urllib.request.Request(DUMP, headers={"User-Agent": "Shaudi-research/1.0"})
resp = urllib.request.urlopen(req, timeout=60)
tar = tarfile.open(fileobj=resp, mode="r|bz2")
id_to_row = {}      # recording internal id -> graph row (from `recording`)
isrc_rows = []      # (recording internal id, isrc)
seen = set()
t0 = time.time()
for member in tar:
    name = member.name
    if name not in ("mbdump/recording", "mbdump/isrc"):
        continue
    print("reading", name, member.size, round(time.time() - t0), "s", flush=True)
    f = tar.extractfile(member)
    for line in f:
        parts = line.decode("utf-8", "replace").rstrip("\n").split("\t")
        if name == "mbdump/recording":
            # id, gid, name, artist_credit, length, comment, edits_pending, last_updated, video
            if parts[1] in ours:
                id_to_row[int(parts[0])] = ours[parts[1]]
        else:
            # id, recording, isrc, source, edits_pending, created
            isrc_rows.append((int(parts[1]), parts[2]))
    seen.add(name)
    if len(seen) == 2:
        break
out = {}
for rec_id, code in isrc_rows:
    row = id_to_row.get(rec_id)
    if row is not None:
        out.setdefault(row, set()).add(code)
json.dump({str(k): sorted(v) for k, v in out.items()}, open(OUT, "w"))
print("recordings with ISRC", len(out), "of", len(ours), "elapsed", round(time.time() - t0), flush=True)
