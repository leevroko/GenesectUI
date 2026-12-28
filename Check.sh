#!/usr/bin/env bash
# Зеркало Check.cmd для Linux. Запуск из корня репозитория: bash Check.sh
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/desktop" || exit 1

for tool in prettier tsc pyright; do
    if [ ! -x "node_modules/.bin/$tool" ]; then
        npm ci --no-audit --no-fund || exit 1
        break
    fi
done

# PYTHON из окружения имеет приоритет (зеркало выбора встроенного python в Check.cmd);
# дефолт python3: в активированном venv его python3 и так первый в PATH.
PYTHON="${PYTHON:-python3}"
RUFF=ruff
command -v ruff >/dev/null 2>&1 || { echo "ruff не найден: pip install ruff==0.14.10" >&2; exit 1; }

"$RUFF" check --no-cache --select E9,F *.py tests genesect ../installer ../*.py || exit 1
"$RUFF" format --no-cache --check --line-length 110 \
    genesect_storage.py genesect_queue.py genesect_contracts.py genesect_diagnostics.py genesect_gallery.py || exit 1
node_modules/.bin/pyright --pythonpath "$PYTHON" --pythonversion 3.12 \
    genesect_queue.py genesect_storage.py genesect_gallery.py genesect_diagnostics.py genesect_contracts.py || exit 1
npm run format:check || exit 1
npm run types || exit 1
npm run assets || exit 1
"$PYTHON" -B -X utf8 tests/unit.py desktop || exit 1
"$PYTHON" -B -X utf8 tests/unit.py installer || exit 1
"$PYTHON" -B -X utf8 tests/ui_host.py --dev || exit 1
"$PYTHON" -B -X utf8 tests/ui_host.py || exit 1
cargo check --locked --manifest-path src-tauri/Cargo.toml || exit 1
echo "All checks passed."