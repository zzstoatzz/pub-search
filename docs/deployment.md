# deployment

Backend changes under `backend/**` deploy through GitHub Actions on main. Push
both Tangled origin and the GitHub mirror. Run Fly commands from `backend/`:
`--app` changes the destination name but still reads config from the current directory.

## frontend

`site/deploy.sh` rebuilds the Workbox precache manifest and deploys to the main
Cloudflare Pages branch. Do not invoke Wrangler directly for this publication.
The script publishes Atlas datasets from disk, so refresh them from production
before deploying. Run from the repository root and stop if any download fails:

```sh
rm -f site/atlas.json.gz
for f in atlas-view.json.gz atlas-authors.json atlas-mini.json atlas-avatar-cache.json atlas-theme-cache.json atlas-summaries.json.gz atlas-summaries-lite.json; do
  curl -fsSo "site/$f" "https://pub-search.waow.tech/$f" || exit 1
done
gzip -t site/atlas-{view,summaries}.json.gz || exit 1
grep -q '"authors"' site/atlas-authors.json || exit 1
rm -f site/atlas-summaries.json
site/deploy.sh
```

The published map is `atlas-view.json.gz`. `atlas.json.gz` is a build input kept in
the HeavyPad archive; it is not published, and its URL returns the SPA HTML fallback.
Verify the published site and Atlas after deployment.

Atlas generator changes are picked up by the next scheduled
`pub-search-atlas/pub-search-atlas` run on HeavyPad. Use that run for routine
releases to avoid an extra vector export. Verify the evidence watermark in the
run log, successful Pages publication, and a matching build timestamp in the
public summary sidecar. See [snapshot pipeline](snapshot-pipeline.md) for the
local handoff.

For an urgent summary-only release, run the existing Atlas deployment from
the `my-prefect-server` operator checkout. This reuses the published map from
the HeavyPad archive and skips the embedding export.

```sh
just prefect --no-prompt deployment run pub-search-atlas/pub-search-atlas \
  --param reuse_published_map=true --watch
```

## MCP packaging

The installable project is `pub-search-mcp/server/`. This nesting works around a
Horizon builder issue where a single-segment project path is treated as a PyPI
package name. Before flattening it, verify the fix for prefecthq/horizon#3814
against the deployed builder. Tests run with `uv run pytest` from that directory.
