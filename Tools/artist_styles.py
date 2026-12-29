"""Rebuild the offline index from Wikidata (CC0), without querying any listener data."""
import collections
import csv
import io
import json
from pathlib import Path
import re
import sqlite3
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
        # The query service can return a timeout as an HTTP 200 followed by a partial CSV.
        if not data.endswith(b"\n") or (b"Exception" in data and b"org.eclipse.jetty" in data):
            raise RuntimeError(f"Query failed before the end of {name}")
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


# Independent names for the local model. Read only the requested rows at runtime.
def names(prop):
    available = collections.defaultdict(set)
    partitions = ["01", "23", "4", "5", "6", "7"] if prop == "P1902" else [""]
    for prefix in partitions:
        query = f'SELECT ?id ?name WHERE {{ ?item wdt:{prop} ?id; rdfs:label ?name. FILTER(LANG(?name)="en") }}'
        if prefix:
            query = f"""
                SELECT ?id ?name WITH {{
                  SELECT ?item ?id WHERE {{ ?item wdt:{prop} ?id. FILTER(REGEX(?id, "^[{prefix}]")) }}
                }} AS %ids WHERE {{
                  INCLUDE %ids
                  ?item rdfs:label ?name. FILTER(LANG(?name)="en")
                }}
            """
        batch = rows(f"{prop}-{prefix or 'all'}.csv", query)
        for row in batch:
            name = " ".join(row["name"].split())
            if re.fullmatch(r"[a-zA-Z0-9]{22}", row["id"]) and 0 < len(name) <= 120:
                available[row["id"]].add(name)
    if not available:
        raise RuntimeError(f"No labels for {prop}")
    return [(key, next(iter(values))) for key, values in sorted(available.items()) if len(values) == 1]


temp = CACHE / "MusicNames.sqlite"
temp.unlink(missing_ok=True)
with sqlite3.connect(temp) as db:
    for table, prop in [("artists", "P1902"), ("tracks", "P2207")]:
        pairs = names(prop)
        db.execute(f"CREATE TABLE {table} (id TEXT PRIMARY KEY, name TEXT NOT NULL) WITHOUT ROWID")
        db.executemany(f"INSERT INTO {table} VALUES (?,?)", pairs)
        print(len(pairs), table, flush=True)
db.execute("VACUUM")
db.close()
temp.replace(out.with_name("MusicNames.sqlite"))
