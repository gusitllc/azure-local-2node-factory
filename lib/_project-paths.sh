# shared: per-project output paths + projects.json upsert for the Live Deployment Console.
# Source AFTER PAGES_DIR + config are set. Provides: PROJECT_SLUG, WPAGES, PDIR_WIN, upsert_project().
# Each deployment is one project (slug from PROJECT_SLUG or CLUSTER_NAME); data lives under
# <PAGES_DIR>/projects/<slug>/ so the console can switch between multiple clusters.
slugify(){ echo "$1" | tr 'A-Z' 'a-z' | sed -E 's/[^a-z0-9._-]+/-/g; s/^-+//; s/-+$//'; }
PROJECT_SLUG="${PROJECT_SLUG:-$(slugify "${CLUSTER_NAME:-default}")}"
WPAGES=$(echo "$PAGES_DIR" | sed -E 's#^/([a-zA-Z])/#\1:/#')
mkdir -p "$PAGES_DIR/projects/$PROJECT_SLUG" 2>/dev/null || true
PDIR_WIN="$WPAGES/projects/$PROJECT_SLUG"
HEREW=$(echo "$HERE" | sed -E 's#^/([a-zA-Z])/#\1:/#')   # windows path so node can resolve the script
# upsert_project <patchJson> — merge name/location/state into projects.json (keyed by slug)
upsert_project(){ local patch="${1:-}"; [ -z "$patch" ] && patch='{}'; node "$HEREW/lib/upsert-project.js" "$WPAGES" "$PROJECT_SLUG" "$patch"; }