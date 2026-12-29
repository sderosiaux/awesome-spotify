"""Rebuild the offline index from Wikidata (CC0), without querying any listener data."""
import collections
import csv
import io
import json
from pathlib import Path
import re
import subprocess

ROOT = Path(__file__).resolve().parents[1]
CACHE = ROOT / ".build" / "wikidata"
CACHE.mkdir(parents=True, exist_ok=True)


def rows(name, query):
    path = CACHE / name
    if not path.exists():
        data = subprocess.check_output([
            "curl", "-fSsLG", "--compressed", "--max-time", "75",
            "-A", "Cadence/1.0 (https://github.com/sderosiaux/awesome-spotify)",
            "-H", "Accept: text/csv", "--data-urlencode", "query=" + query,
            "https://query.wikidata.org/sparql",
        ])
        path.write_bytes(data)
    return csv.DictReader(io.StringIO(path.read_text()))


# P1902 identifies the artist, P136 the genre. Fetch labels in batches to avoid
# a multiway join that regularly times out on the public query service.
artists = list(rows("artists.csv", "SELECT ?artist ?genre WHERE { ?a wdt:P1902 ?artist; wdt:P136 ?genre. }"))
counts = collections.Counter(r["genre"].split("/")[-1] for r in artists)
ids = [g for g, _ in counts.most_common() if re.fullmatch(r"Q\d+", g)]
labels = {}
for start in range(0, len(ids), 480):
    batch = " ".join("wd:" + g for g in ids[start:start+480])
    for row in rows(f"labels{start}.csv", 'SELECT ?genre ?label WHERE { VALUES ?genre { ' + batch
                    + ' } ?genre rdfs:label ?label. FILTER(LANG(?label)="en") }'):
        label = row["label"].lower().removesuffix(" music").strip()
        if label and len(label) <= 48 and re.fullmatch(r"[\w &+.'’/-]+", label):
            labels[row["genre"].split("/")[-1]] = label

styles = collections.defaultdict(set)
for row in artists:
    item = row["genre"].split("/")[-1]
    if item in labels and re.fullmatch(r"[a-zA-Z0-9]{22}", row["artist"]):
        styles[row["artist"]].add(item)
# Put specific styles before umbrella genres. Keep labels as hints, never as track attributes.
index = {key: list(dict.fromkeys(labels[i] for i in sorted(values, key=lambda i: (counts[i], i))))[:3]
         for key, values in styles.items()}
if not index:
    raise RuntimeError("Empty Wikidata response")
out = ROOT / "Sources" / "Spotify" / "ArtistStyles.json"
out.write_text(json.dumps(index, sort_keys=True, ensure_ascii=False, separators=(",", ":")) + "\n")
print(len(index), "artists,", len(set(v for values in index.values() for v in values)), "styles")
