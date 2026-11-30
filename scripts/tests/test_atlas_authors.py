from datetime import datetime, timezone
from pathlib import Path
import sys

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
import atlas_authors


def tid(when: datetime) -> str:
    value = int(when.timestamp() * 1_000_000) << 10
    return "".join(atlas_authors.TID_ALPHABET[(value >> shift) & 31] for shift in range(60, -1, -5))


RECENT = tid(datetime(2026, 9, 20, tzinfo=timezone.utc))
RECENT_LATER = tid(datetime(2026, 9, 25, tzinfo=timezone.utc))
OLD = tid(datetime(2026, 1, 1, tzinfo=timezone.utc))


def point(did: str, rkey: str, fine: int) -> dict:
    return {"uri": f"at://{did}/site.standard.document/{rkey}", "clusterFine": fine}


def atlas(points: list[dict]) -> dict:
    return {
        "points": points,
        "clusters": {"fine": [{"id": 3, "label": "home cooking"}, {"id": 7, "label": "game reviews"}]},
        "meta": {"generatedAt": "2026-10-01T00:00:00Z"},
    }


def topics(points: list[dict]) -> dict[str, str]:
    encoded = atlas_authors.encode(atlas(points))
    return {did: encoded["topics"][i] for did, i in encoded["authors"].items()}


def test_tid_time_reads_the_timestamp_and_rejects_other_keys():
    when = datetime(2026, 9, 20, 12, 30, tzinfo=timezone.utc)
    assert atlas_authors.tid_time(tid(when)) == when
    assert atlas_authors.tid_time("my-first-post") is None
    assert atlas_authors.tid_time("z" * 13) is None


def test_recent_author_gets_the_cluster_holding_most_of_their_documents():
    assert topics([
        point("did:plc:a", RECENT, 7),
        point("did:plc:a", RECENT_LATER, 7),
        point("did:plc:a", "slug", 3),
    ]) == {"did:plc:a": "game reviews"}


def test_author_whose_first_record_is_old_is_left_out():
    assert topics([point("did:plc:a", OLD, 7), point("did:plc:a", RECENT, 7)]) == {}


def test_author_with_no_timestamped_key_is_left_out():
    assert topics([point("did:plc:a", "slug", 7)]) == {}


def test_author_spread_too_thin_gets_no_topic():
    assert topics([
        point("did:plc:a", RECENT, 7),
        point("did:plc:a", "b", -1),
        point("did:plc:a", "c", -1),
        point("did:plc:a", "d", -1),
    ]) == {}


def test_tie_goes_to_the_lower_cluster_id():
    assert topics([point("did:plc:a", RECENT, 7), point("did:plc:a", RECENT_LATER, 3)]) == {"did:plc:a": "home cooking"}


def test_labels_are_stored_once():
    encoded = atlas_authors.encode(atlas([point("did:plc:a", RECENT, 7), point("did:plc:b", RECENT, 7)]))
    assert encoded["topics"] == ["game reviews"]
    assert encoded["authors"] == {"did:plc:a": 0, "did:plc:b": 0}
