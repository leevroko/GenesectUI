#!/usr/bin/env bash
# Зеркало env.cmd для Linux: проверка инструмента и зависимостей node.
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")"
command -v cargo >/dev/null 2>&1 || { echo "cargo не найден. Установите Rust: https://rustup.rs" >&2; exit 1; }
command -v node >/dev/null 2>&1 || { echo "node не найден. Установите Node 22." >&2; exit 1; }
if [ ! -x node_modules/.bin/tauri ]; then
    npm ci --no-audit --no-fund
fi