#!/usr/bin/env bash
# Builds the Aztec engine (web/) and copies it into the Flutter app's assets (app/assets/web).
# The bundle is generated (about 70 MB), so it is not committed: run this before `flutter run`, `flutter test` or `flutter build`.
set -euo pipefail
cd "$(dirname "$0")/../web"
if [ ! -d node_modules ]; then npm ci --no-audit --no-fund; fi
npm run typecheck
npm run build
node ../scripts/check-worker-idb.mjs
rm -rf ../app/assets/web
mkdir -p ../app/assets/web
cp -R dist/. ../app/assets/web/
echo "engine bundle: $(du -sh ../app/assets/web | cut -f1) in app/assets/web"
