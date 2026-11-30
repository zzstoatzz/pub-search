"""The /new page's topic labels: recent authors → the fine cluster they mostly write in.

Derived from atlas.json.gz. An author is listed when their earliest record key
in the map is younger than RECENT_DAYS and one fine cluster holds at least
MIN_SHARE of their documents. /new covers 90 days, so RECENT_DAYS leaves
slack for a map older than the page's data. Labels are stored, not cluster
ids, because ids change with every build.
"""
from __future__ import annotations

import argparse
from collections import Counter, defaultdict
from datetime import datetime, timedelta, timezone
import gzip
import json
from pathlib import Path

VERSION = 1
NAME = "atlas-authors.json"
RECENT_DAYS = 100
MIN_SHARE = 1 / 3
TID_ALPHABET = "234567abcdefghijklmnopqrstuvwxyz"


def tid_time(rkey: str) -> datetime | None:
    """When a TID record key was minted; None for any other key."""
    if len(rkey) != 13 or any(c not in TID_ALPHABET for c in rkey) or TID_ALPHABET.index(rkey[0]) >= 16:
        return None
    value = 0
    for c in rkey:
        value = (value << 5) | TID_ALPHABET.index(c)
    try:
        return datetime.fromtimestamp((value >> 10) / 1_000_000, tz=timezone.utc)
    except (OverflowError, OSError, ValueError):
        return None


def encode(atlas: dict) -> dict:
    generated = datetime.strptime(atlas["meta"]["generatedAt"], "%Y-%m-%dT%H:%M:%SZ").replace(tzinfo=timezone.utc)
    cutoff = generated - timedelta(days=RECENT_DAYS)
    labels = {cluster["id"]: cluster["label"] for cluster in atlas["clusters"]["fine"]}

    first: dict[str, datetime] = {}
    clusters: dict[str, list[int]] = defaultdict(list)
    for point in atlas["points"]:
        did, _, rkey = point["uri"][5:].split("/", 2)
        clusters[did].append(point["clusterFine"])
        minted = tid_time(rkey)
        if minted and (did not in first or minted < first[did]):
            first[did] = minted

    topics: list[str] = []
    position: dict[str, int] = {}
    authors: dict[str, int] = {}
    for did in sorted(first):
        if first[did] < cutoff:
            continue
        assigned = Counter(cid for cid in clusters[did] if cid >= 0)
        if not assigned:
            continue
        # most documents wins; a tie goes to the lower cluster id
        cid, count = min(assigned.items(), key=lambda item: (-item[1], item[0]))
        label = labels.get(cid, "")
        if not label or count / len(clusters[did]) < MIN_SHARE:
            continue
        if label not in position:
            position[label] = len(topics)
            topics.append(label)
        authors[did] = position[label]
    return {"version": VERSION, "generatedAt": atlas["meta"]["generatedAt"], "topics": topics, "authors": authors}


def write(atlas_path: Path) -> Path:
    atlas = json.loads(gzip.decompress(atlas_path.read_bytes()))
    output = atlas_path.with_name(NAME)
    output.write_text(json.dumps(encode(atlas), ensure_ascii=False, separators=(",", ":")))
    return output


if __name__ == "__main__":
    parser = argparse.ArgumentParser()
    parser.add_argument("atlas", type=Path)
    path = write(parser.parse_args().atlas)
    print(f"{path.name}: {path.stat().st_size / 1024:.0f} KB")
