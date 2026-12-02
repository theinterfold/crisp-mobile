#!/usr/bin/env bash
# Build the web bundle and copy it into the Flutter app's assets (app/assets/web).
set -euo pipefail
cd "$(dirname "$0")/../web"
[ -d node_modules ] || npm install --no-audit --no-fund
npx vite build
rm -rf ../app/assets/web
mkdir -p ../app/assets/web
cp -R dist/. ../app/assets/web/
