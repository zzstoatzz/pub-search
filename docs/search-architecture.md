# search architecture

current state, rationale, and future options.

## current: SQLite FTS5

keyword search uses SQLite's FTS5 on a local read replica built from Turso (the source of truth). the replica is an immutable snapshot, rebuilt offline and adopted atomically after verification — see [snapshot-pipeline.md](snapshot-pipeline.md) for the pipeline, its scaling properties, and how production edits propagate.

since 2026-08-13 the frozen snapshot is paired with a **live overlay**
(`/data/overlay.db`) that carries documents newer than the adopted snapshot's
watermark, merged at read time — so freshness is minutes, independent of
snapshot cadence, and common-word queries run a **bounded candidate pass**
(bm25 top-K inside the FTS index before any table probes). serving sits behind
a CF edge cache (`/api/*`, 60s + stale-while-revalidate). see
[overlay-serving.md](overlay-serving.md) for the full design, measurements,
and flags.

### candidate reads

the offline builder writes an optional `search_rank` table after VACUUM. its
integer primary key matches the document and FTS rowid. it holds the date,
platform, policy flags, publication URI and document URI needed for ranking.
this keeps the ranking pass off pages shared with article bodies. publication
matches use the publication URI index and materialize the top rowids before
loading document fields. author-scoped searches still start with the DID index.

the server checks for the table once per opened snapshot. older v5 files use
`documents` directly, so no backfill runs on the serving machine. the table
and its index share the existing warmup budget with FTS. the tradeoff is a
larger snapshot and potentially less room for FTS segment data in that budget.

the offline builder also replaces repeated document URIs in tag pairs with
integer document IDs. it keeps the original pairs in a temporary table until
after VACUUM, resolves the final rowids, and refuses a count mismatch. the
`document_tags` view preserves URI reads. `/tags` and dashboard counts group
the compact table directly to avoid looking up a document for every tag.
the live overlay and Turso keep their existing formats.

the keyword plan test compares both paths on fresh SQLite connections with
mmap disabled. its cache misses measure pages requested from the OS, which
may already have them in memory. after adoption, compare the durations of
`search.iterate.docs_fts`, `search.iterate.base_path` and `http.search` in
Logfire across comparable query mixes and snapshot ages.

### why FTS5 works for now

- **scale**: ~18k documents. FTS5 handles this trivially.
- **latency**: keyword p50 ~9ms (local SQLite replica), semantic p50 ~345ms (voyage + turbopuffer), hybrid p50 ~360ms.
- **cost**: $0. included with Turso free tier.
- **ops**: zero. no separate service to run.
- **simplicity**: Turso as source of truth, immutable local SQLite snapshot for FTS queries (no live writers on the serving file — ever).

### how it works

```
user query: "crypto-casino"
     ↓
buildFtsQuery(): "crypto OR casino*"
     ↓
FTS5 MATCH query scored by weighted BM25 (on local SQLite replica)
     ↓
candidates by rowid; snippet built in Zig from the document text
```

key decisions (see [search-syntax.md](search-syntax.md) for the user-facing reference):
- **OR between terms** for better recall (deliberate, see commit 35ad4b5)
- **quoted phrases** passed through to FTS5 for exact matching
- **prefix match on last word** for type-ahead feel (bare words only, not phrases)
- **unicode61 tokenizer** splits on non-alphanumeric. buildFtsQuery splits on ASCII and common Unicode punctuation and leaves every other character to the tokenizer
- **one relevance score**: `docScore()` in `search.zig` is
  `bm25(<fts table>, 0, 2, 1)`, a title match counting twice a body match.
  every text query over document content orders by it, on the replica, the
  overlay and turso. age is not in it: adding a point per 30 days put a
  document from 2020 below any passing mention from this month, and in a
  graded test of short topical queries no milder age term beat leaving it out.
  `scripts/known-item` checks that documents are still found by their titles
- **publication matches** (name, description, subdomain) order by the
  publication's own BM25, then newest document first

### local-first routing (2026-08-04)

`searchKeyword` tries the local replica first (`searchLocal`) and falls back to
Turso only on error or when the replica isn't ready. Served locally:

- **FTS text queries** (with any of platform/since/author): the document score
- **tag browse** (tag, no text): ranked `months_old − RECOMMEND_LIFT·ln(1+recommenders)`
  — the replica carries `document_tags` and `recommends`, so one recommend
  outranks ~2 months of freshness while unrecommended docs stay newest-first
- **text within a tag**: the document score restricted to the tag's documents.
  ⚠️ the tag restriction is an `IN` subquery, NOT a join — a join let SQLite
  drive from the tag index and probe FTS per row (~8s on the real corpus).
  An `EXPLAIN QUERY PLAN` test asserts the FTS index drives; keep it passing.

Author-only browse still goes to Turso. Before 2026-08-04 every tag query did
too (2–8s per request); local serving is double-digit ms.

### what's coupled to FTS5

all in `backend/src/server/search.zig`:

| component | FTS5-specific |
|-----------|---------------|
| query definitions | `MATCH`, `bm25()`, `rank`; `snippet()` only in the tag path |
| `buildFtsQuery()` | constructs FTS5 syntax |
| schema | `documents_fts`, `publications_fts` virtual tables |

### what's already decoupled

- result types (`SearchResultJson`, `Doc`, `Pub`)
- similarity search (uses voyage-4-lite embeddings + turbopuffer ANN, not FTS5)
- hybrid mode (merges keyword + semantic via reciprocal rank fusion, k=60)
- search-time dedup by `(did, title)` — collapses cross-platform duplicates
- ingestion-time dedup by content hash — prevents duplicates at write time
- caching logic
- HTTP layer (server/mod.zig just calls `search()`)

### known limitations

- **no typo tolerance**: "leafet" won't find "leaflet"
- **no relevance tuning**: can't boost title vs content
- **single writer**: SQLite write lock
- **no horizontal scaling**: single database

these aren't problems at current scale.

## future: if we need to scale

### when to consider switching

- search latency consistently >100ms
- write contention from indexing
- need typo tolerance or better relevance
- millions of documents

### recommended: Elasticsearch

Elasticsearch is the battle-tested choice for production search:

- proven at massive scale (Wikipedia, GitHub, Stack Overflow)
- rich query DSL, analyzers, aggregations
- typo tolerance via fuzzy matching
- horizontal scaling built-in
- extensive tooling and community

trade-offs:
- operational complexity (JVM, cluster management)
- resource hungry (~2GB+ RAM minimum)
- cost: $50-500/month depending on scale

### alternatives considered

**Meilisearch/Typesense**: simpler, lighter, great defaults. good for straightforward search but less proven at scale. would work fine for this use case but Elasticsearch has more headroom.

**Algolia**: fully managed, excellent but expensive. makes sense if you want zero ops.

**PostgreSQL full-text**: if already on Postgres. not as good as FTS5 or Elasticsearch but one less system.

### migration path

1. keep Turso as source of truth
2. add Elasticsearch as search index
3. sync documents to ES on write (async)
4. point `/search` at Elasticsearch
5. keep `/similar` on turbopuffer (vector search)

the `search()` function would change from SQL queries to ES client calls. result types stay the same. HTTP layer unchanged.

estimated effort: 1-2 days to swap search backend.

### vector search scaling

similarity search currently uses voyage-4-lite embeddings (1024 dims) with turbopuffer ANN index. this handles ~18k docs well. at larger scale:

- **Elasticsearch**: has vector search (dense_vector + kNN)
- **dedicated vector DB**: Qdrant, Pinecone, Weaviate
- **pgvector**: if on Postgres

could consolidate text + vector in Elasticsearch, or keep them separate. turbopuffer scales well so may not need to change.

## summary

| scale | recommendation |
|-------|----------------|
| <10k docs | keep FTS5 (current) |
| 10k-100k docs | still probably fine, monitor latency |
| 100k+ docs | consider Elasticsearch |
| millions + sub-ms latency | Elasticsearch cluster + caching layer |

we're in the "keep FTS5" zone. the code is structured to swap later if needed.
