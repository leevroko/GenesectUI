#!/usr/bin/env bash
# Зеркало build.cmd для Linux: npm run build и копирование бинаря в ../Genesect.
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")"
source ./env.sh
npm run build
if [ "${1:-}" = "--stage" ]; then
    exit 0
fi
cp -f src-tauri/target/release/genesect ../Genesect
echo "Genesect собран успешно."