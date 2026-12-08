#!/usr/bin/env bash
# Builds the static demo site: the page, the real schema, and PostgreSQL for the browser (PGlite).
set -euo pipefail
out="${1:-_site}"
work="$(mktemp -d)"
rm -rf "$out" && mkdir -p "$out/vendor/pglite/contrib"
cp demo/index.html demo/app.js demo/seed.sql db/001_schema.sql tests/supabase_stub.sql "$out/"
npm install --silent --prefix "$work" @electric-sql/pglite@0.6.2
dist="$work/node_modules/@electric-sql/pglite/dist"
cp "$dist"/index.js "$dist"/chunk-*.js "$dist"/*.wasm "$dist"/*.data "$dist"/btree_gist.tar.gz "$out/vendor/pglite/"
cp "$dist"/contrib/btree_gist.js "$out/vendor/pglite/contrib/"
rm -rf "$work"
echo "built $out"
