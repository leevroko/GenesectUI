#!/usr/bin/env bash
# Установка Genesect на Linux (Ubuntu 24.04 x64). Дизайн: tmp/probe/DESIGN_STAGE5.md (этап 5).
# Windows-инсталлятор не затрагивается. Root не требуется; apt-пакеты печатаются подсказкой.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_DIR="$(cd "$SCRIPT_DIR/../.." && pwd)"
DIR="$REPO_DIR"
MODELS=0
ASSISTANT_MODEL=""
FORCE_CPU=0

usage() {
    cat <<'EOF'
Использование: install.sh [--dir КАТАЛОГ] [--models] [--assistant-model q4|q35] [--cpu] [--help]
  --dir КАТАЛОГ            каталог установки (по умолчанию корень репозитория)
  --models                 скачать модели из installer/catalog.json (несколько десятков ГБ)
  --assistant-model q4|q35 скачать GGUF локального ассистента (q4 около 5 ГБ, q35 около 13.7 ГБ)
  --cpu                    принудительно без GPU-ускорения
  --help                   эта справка
EOF
}

while [ $# -gt 0 ]; do
    case "$1" in
        --dir) [ $# -ge 2 ] || { echo "--dir требует значение" >&2; exit 2; }; DIR="$2"; shift 2 ;;
        --models) MODELS=1; shift ;;
        --assistant-model) [ $# -ge 2 ] || { echo "--assistant-model требует значение (q4|q35)" >&2; exit 2; }; ASSISTANT_MODEL="$2"; shift 2 ;;
        --cpu) FORCE_CPU=1; shift ;;
        --help) usage; exit 0 ;;
        *) echo "Неизвестный аргумент: $1" >&2; usage; exit 2 ;;
    esac
done

# Лок от двух одновременных запусков (файловый дескриптор, не goto).
mkdir -p "$DIR"
exec 9>"$DIR/.install.lock"
if ! flock -n 9; then
    echo "install.sh уже выполняется (лок $DIR/.install.lock)." >&2
    exit 1
fi

TMPROOT="$(mktemp -d "${TMPDIR:-/tmp}/genesect-install-XXXXXX")"
cleanup() { rm -rf "$TMPROOT" 2>/dev/null || true; }
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

fail() { echo "ОШИБКА: $*" >&2; exit 1; }
note() { echo "[install] $*"; }

# --- 2. Проверки окружения (без side effects) ---------------------------------
BASH_V="${BASH_VERSINFO[0]}${BASH_VERSINFO[1]}"
[ "$BASH_V" -ge 50 ] || fail "нужен bash 5.0+, сейчас $BASH_V"

command -v python3 >/dev/null 2>&1 || fail "python3 не найден. Установите: sudo apt-get install -y python3 python3-venv"
PYVER="$(python3 -c 'import sys; print(f"{sys.version_info[0]}{sys.version_info[1]}")')"
[ "$PYVER" -ge 312 ] || fail "нужен Python 3.12+, сейчас $(python3 -V). Установите: sudo apt-get install -y python3.12 python3.12-venv"
python3 -c 'import venv, ensurepip' >/dev/null 2>&1 \
    || fail "модуль venv/ensurepip недоступен. Установите: sudo apt-get install -y python3.12-venv"

FETCH=""
command -v curl >/dev/null 2>&1 && FETCH=curl
[ -z "$FETCH" ] && command -v wget >/dev/null 2>&1 && FETCH=wget
[ -n "$FETCH" ] || fail "нужен curl или wget"

download() { # download URL OUT
    if [ "$FETCH" = curl ]; then
        timeout 900 curl -sfL --max-time 600 --retry 2 --retry-delay 5 -o "$2" "$1"
    else
        timeout 900 wget -q -O "$2" "$1"
    fi
}

check_sha() { # check_sha FILE SHA
    local want="$2" got
    got="$(sha256sum "$1" | cut -d' ' -f1)"
    [ "$got" = "$want" ] || fail "контрольная сумма не совпала: $(basename "$1") (ожидалось $want, получено $got)"
}

AVAIL_KB="$(df -kP "$DIR" | tail -1 | awk '{print $4}')"
NEED_KB=$(( MODELS ? 40*1024*1024 : 12*1024*1024 ))
[ "$AVAIL_KB" -ge "$NEED_KB" ] || fail "мало места: нужно $(( NEED_KB/1024/1024 )) ГБ, свободно $(( AVAIL_KB/1024/1024 )) ГБ"

json() { # json ФАЙЛ ВЫРАЖЕНИЕ_python -> печатает значение
    python3 -c "import json,sys; d=json.load(open(sys.argv[1])); print(eval(sys.argv[2]))" "$1" "$2"
}

CATALOG="$SCRIPT_DIR/catalog.json"
[ -f "$CATALOG" ] || fail "каталог не найден: $CATALOG"
WIN_CATALOG="$REPO_DIR/installer/catalog.json"
[ -f "$WIN_CATALOG" ] || fail "каталог моделей не найден: $WIN_CATALOG"

# --- 3. Бинарь GUI: есть - используем, нет - инструкция и продолжаем -----------
BIN="$DIR/Genesect"
BIN_OK=0
if [ -x "$BIN" ] && [ -f "$BIN" ]; then
    BIN_OK=1
    note "бинарь найден: $BIN"
else
    cat >&2 <<EOF
[install] Бинарь GUI $BIN не найден. Backend-установка продолжится, GUI будет
[install] недоступен до появления бинаря. Сборка:
[install]   sudo apt-get install -y libwebkit2gtk-4.1-dev libssl-dev patchelf \\
[install]       librsvg2-dev build-essential libxdo-dev libayatana-appindicator3-dev
[install]   bash desktop/build.sh        # или: cd desktop/src-tauri && cargo tauri build --no-bundle
[install] Результат положить в $BIN (рядом с каталогом desktop/ - контракт root_dir()).
EOF
fi

# --- 4. Детекция GPU (решение 05) ----------------------------------------------
GPU=nvidia AMD_GFX="" HSA_OVERRIDE="" LLAMA_BUILD=cuda DRIVER_BRANCH=""
if [ "$FORCE_CPU" = 1 ]; then
    GPU=cpu; DRIVER_BRANCH="force-cpu: флаг --cpu"
elif command -v nvidia-smi >/dev/null 2>&1 && nvidia-smi --query-gpu=driver_version --format=csv,noheader >/dev/null 2>&1; then
    DRV="$(nvidia-smi --query-gpu=driver_version --format=csv,noheader | head -1 | cut -d. -f1)"
    if [ "$DRV" -ge 570 ]; then GPU=cu128; DRIVER_BRANCH="nvidia driver $DRV >= 570 => cu128"
    elif [ "$DRV" -ge 560 ]; then GPU=cu126; LLAMA_BUILD=vulkan; DRIVER_BRANCH="nvidia driver $DRV 560-569 => cu126 (упрощение матрицы: llama vulkan)"
    else GPU=cpu; LLAMA_BUILD=vulkan; DRIVER_BRANCH="nvidia driver $DRV < 560 => cpu + llama vulkan (упрощение матрицы решения 05)"; fi
elif [ -e /dev/kfd ] || ls /sys/class/drm/card*/device/gpu_busy_percent >/dev/null 2>&1; then
    GPU=rocm6.4; LLAMA_BUILD=vulkan
    DRIVER_BRANCH="amdgpu (/dev/kfd или sysfs); gfx-цель не определена автоматически (нужен rocm-smi)," \
                   " hsa_override=null; для неподдерживаемых gfx (680M и т.п.) пропишите hsa_override" \
                   " вручную в _editor/install-info.json (10.3.0 для gfx1031-1034, 11.0.0 для gfx1103)"
else
    GPU=cpu; DRIVER_BRANCH="gpu не обнаружен => cpu"
fi
note "режим GPU: $GPU ($DRIVER_BRANCH)"

# --- 5. venv (идемпотентно) ------------------------------------------------------
VENV="$DIR/Backend/venv"
VPY="$VENV/bin/python"
if [ -x "$VPY" ]; then
    note "venv уже есть: $VENV"
else
    note "создаю venv: $VENV"
    python3 -m venv "$VENV"
fi
"$VPY" -m pip install --quiet --upgrade pip

# --- 6. torch (шаг всегда выполняется, пропуск только по маркеру) ----------------
INFO="$DIR/_editor/install-info.json"
mkdir -p "$DIR/_editor"
MARKER_VARIANT=""
[ -f "$INFO" ] && MARKER_VARIANT="$(json "$INFO" "d.get('variant','')" 2>/dev/null || true)"
if [ "$GPU" != "$MARKER_VARIANT" ] || ! "$VPY" -c 'import torch' >/dev/null 2>&1; then
    note "устанавливаю torch ($GPU)"
    if [ "$GPU" = cpu ]; then
        TORCH_URL="$(json "$CATALOG" "d['gpu']['cpu']['torch']['url']")"
        TORCH_SHA="$(json "$CATALOG" "d['gpu']['cpu']['torch']['sha']")"
        TV_URL="$(json "$CATALOG" "d['gpu']['cpu']['torchvision']['url']")"
        TV_SHA="$(json "$CATALOG" "d['gpu']['cpu']['torchvision']['sha']")"
    elif [ "$GPU" = rocm6.4 ]; then
        TORCH_URL="$(json "$CATALOG" "d['gpu']['amd']['rocm6.4']['torch']['url']")"
        TORCH_SHA="$(json "$CATALOG" "d['gpu']['amd']['rocm6.4']['torch']['sha']")"
        TV_URL="$(json "$CATALOG" "d['gpu']['amd']['rocm6.4']['torchvision']['url']")"
        TV_SHA="$(json "$CATALOG" "d['gpu']['amd']['rocm6.4']['torchvision']['sha']")"
    else
        TORCH_URL="$(json "$CATALOG" "d['gpu']['nvidia']['$GPU']['torch']['url']")"
        TORCH_SHA="$(json "$CATALOG" "d['gpu']['nvidia']['$GPU']['torch']['sha']")"
        TV_URL="$(json "$CATALOG" "d['gpu']['nvidia']['$GPU']['torchvision']['url']")"
        TV_SHA="$(json "$CATALOG" "d['gpu']['nvidia']['$GPU']['torchvision']['sha']")"
    fi
    TORCH_FILE="$(basename "${TORCH_URL%%\?*}")"; TORCH_FILE="${TORCH_FILE//%2B/+}"
    TV_FILE="$(basename "${TV_URL%%\?*}")"; TV_FILE="${TV_FILE//%2B/+}"
    download "$TORCH_URL" "$TMPROOT/$TORCH_FILE"; check_sha "$TMPROOT/$TORCH_FILE" "$TORCH_SHA"
    download "$TV_URL" "$TMPROOT/$TV_FILE"; check_sha "$TMPROOT/$TV_FILE" "$TV_SHA"
    "$VPY" -m pip install --quiet "$TMPROOT/$TORCH_FILE" "$TMPROOT/$TV_FILE"
else
    note "torch уже установлен ($GPU), шаг пропущен"
fi

# --- 7. ComfyUI (pin из каталога, решение 06) ------------------------------------
COMFY_REPO="$(json "$CATALOG" "d['comfy']['repo']")"
COMFY_PIN="$(json "$CATALOG" "d['comfy']['pin']")"
COMFY_DIR="$DIR/Backend/ComfyUI"
if [ -f "$COMFY_DIR/main.py" ] && [ -f "$COMFY_DIR/.genesect-pin" ] \
        && [ "$(cat "$COMFY_DIR/.genesect-pin")" = "$COMFY_PIN" ]; then
    note "ComfyUI уже установлен ($COMFY_PIN), шаг пропущен"
else
    note "клонирую ComfyUI $COMFY_PIN"
    rm -rf "$COMFY_DIR"
    timeout 600 git clone --depth 1 --branch "$COMFY_PIN" "$COMFY_REPO" "$COMFY_DIR"
    echo "$COMFY_PIN" > "$COMFY_DIR/.genesect-pin"
    "$VPY" -m pip install --quiet -r "$COMFY_DIR/requirements.txt"
fi

# --- 8. secretstorage+jeepney (решение 02) ---------------------------------------
"$VPY" -m pip install --quiet secretstorage jeepney

# --- 9. llama.cpp b13504 (решение 04) ---------------------------------------------
LLAMA_TAG="$(json "$CATALOG" "d['llama']['tag']")"
LLAMA_DIR="$DIR/control_runtime/llama-$LLAMA_TAG"
LLAMA_MARKER="$LLAMA_DIR/.genesect-variant"
if [ -x "$LLAMA_DIR/llama-completion" ] && [ -f "$LLAMA_MARKER" ] \
        && [ "$(cat "$LLAMA_MARKER")" = "$LLAMA_BUILD" ]; then
    note "llama.cpp уже установлен ($LLAMA_BUILD), шаг пропущен"
else
    note "устанавливаю llama.cpp $LLAMA_TAG ($LLAMA_BUILD)"
    BASE="$(json "$CATALOG" "d['llama']['base_url']")"
    TARBALL="$(json "$CATALOG" "d['llama'][\"$LLAMA_BUILD\"]['tarball']")"
    download "$BASE/$TARBALL" "$TMPROOT/llama.tar.gz"
    check_sha "$TMPROOT/llama.tar.gz" "$(json "$CATALOG" "d['llama'][\"$LLAMA_BUILD\"]['sha']")"
    if [ "$LLAMA_BUILD" = cuda ]; then
        CUDART="$(json "$CATALOG" "d['llama']['cuda']['cudart']")"
        download "$BASE/$CUDART" "$TMPROOT/cudart.tar.gz"
        check_sha "$TMPROOT/cudart.tar.gz" "$(json "$CATALOG" "d['llama']['cuda']['cudart_sha']")"
        rm -rf "$TMPROOT/llama.tmp" && mkdir -p "$TMPROOT/llama.tmp"
        tar -xzf "$TMPROOT/llama.tar.gz" -C "$TMPROOT/llama.tmp"
        tar -xzf "$TMPROOT/cudart.tar.gz" -C "$TMPROOT/llama.tmp"
    else
        rm -rf "$TMPROOT/llama.tmp" && mkdir -p "$TMPROOT/llama.tmp"
        tar -xzf "$TMPROOT/llama.tar.gz" -C "$TMPROOT/llama.tmp"
    fi
    mkdir -p "$DIR/control_runtime"
    rm -rf "$LLAMA_DIR.tmp" "$LLAMA_DIR"
    mv "$TMPROOT/llama.tmp" "$LLAMA_DIR"
    # tarball распаковывает каталог llama-b13504-bin-...; нормализуем в llama-b13504/
    INNER="$(find "$LLAMA_DIR" -mindepth 1 -maxdepth 1 -type d -name 'llama-b*' | head -1)"
    if [ -n "$INNER" ] && [ "$INNER" != "$LLAMA_DIR" ]; then
        mkdir -p "$LLAMA_DIR.tmp"
        cp -a "$INNER/." "$LLAMA_DIR.tmp/"
        rm -rf "$LLAMA_DIR"
        mv "$LLAMA_DIR.tmp" "$LLAMA_DIR"
    fi
    echo "$LLAMA_BUILD" > "$LLAMA_MARKER"
fi

# --- 10-11. Модели и GGUF (только opt-in) ------------------------------------------
install_entries() { # install_entries JSON_файл ПУТЬ_к_разделу [ключи]
    python3 - "$1" "$2" "$3" <<'PY'
import json, sys
cat = json.load(open(sys.argv[1]))
section = cat[sys.argv[2]]
keys = sys.argv[3].split(",") if sys.argv[3] else sorted(section)
if isinstance(section, dict):
    for k in keys:
        e = section[k]
        if isinstance(e, dict) and "url" in e:
            print(e.get("path", ""), e["url"], e.get("sha", ""), sep="\t")
else:
    for e in section:
        if isinstance(e, dict) and "url" in e:
            print(e.get("path", ""), e["url"], e.get("sha", ""), sep="\t")
PY
}

install_file() { # install_file REL_PATH URL SHA
    local rel="$1" url="$2" sha="$3" dest="$DIR/$1"
    [ -n "$rel" ] || { note "пропуск записи без path"; return 0; }
    if [ -f "$dest" ] && [ -n "$sha" ]; then
        local got; got="$(sha256sum "$dest" | cut -d' ' -f1)"
        [ "$got" = "$sha" ] && { note "уже есть: $rel"; return 0; }
        note "сумма не совпала, перекачиваю: $rel"
    fi
    mkdir -p "$(dirname "$dest")"
    download "$url" "$dest.tmp"
    [ -z "$sha" ] || check_sha "$dest.tmp" "$sha"
    mv "$dest.tmp" "$dest"
    note "скачано: $rel"
}

if [ "$MODELS" = 1 ]; then
    note "скачиваю модели (--models)"
    while IFS=$'\t' read -r rel url sha; do
        install_file "$rel" "$url" "$sha"
    done < <(install_entries "$WIN_CATALOG" models "")
    while IFS=$'\t' read -r rel url sha; do
        install_file "$rel" "$url" "$sha"
    done < <(install_entries "$WIN_CATALOG" files "")
fi

if [ -n "$ASSISTANT_MODEL" ]; then
    KEY=""
    case "$ASSISTANT_MODEL" in
        q4) KEY=q4 ;; q35) KEY=q35 ;;
        *) fail "--assistant-model принимает q4 или q35" ;;
    esac
    note "скачиваю GGUF ассистента ($KEY)"
    while IFS=$'\t' read -r rel url sha; do
        [ "$rel" = "$(json "$WIN_CATALOG" "d['files']['$KEY']['path']")" ] \
            && install_file "$rel" "$url" "$sha"
    done < <(install_entries "$WIN_CATALOG" files "")
fi

# --- install-info.json (контракт с host.py, HSA_OVERRIDE) --------------------------
python3 - "$INFO" "$GPU" "$DRIVER_BRANCH" "$HSA_OVERRIDE" "$COMFY_PIN" "$LLAMA_TAG" "$LLAMA_BUILD" "$BIN_OK" <<'PY'
import json, sys
info = {
    "gpu": sys.argv[2],
    "driver_branch": sys.argv[3],
    "hsa_override": sys.argv[4] or None,
    "variant": sys.argv[2],
    "comfy_pin": sys.argv[5],
    "llama_tag": sys.argv[6],
    "llama_build": sys.argv[7],
    "gui_binary": bool(int(sys.argv[8])),
}
json.dump(info, open(sys.argv[1], "w"), ensure_ascii=False, indent=1)
PY

# --- 12. .desktop (без root, только при наличии бинаря) ----------------------------
if [ "$BIN_OK" = 1 ]; then
    DESKTOP_DIR="$HOME/.local/share/applications"
    mkdir -p "$DESKTOP_DIR"
    cat > "$DESKTOP_DIR/local.genesect.studio.desktop" <<EOF
[Desktop Entry]
Type=Application
Name=Genesect
Exec=$BIN
Icon=$DIR/desktop/src-tauri/icons/icon.png
Categories=Graphics;
Terminal=false
EOF
    note ".desktop создан: $DESKTOP_DIR/local.genesect.studio.desktop"
else
    note ".desktop не создан: нет бинаря $BIN"
fi

# --- 13. Верификация -----------------------------------------------------------------
note "верификация"
"$VPY" -c "import torch; print('torch', torch.__version__, 'cuda:', torch.cuda.is_available())"
"$VPY" -c "import secretstorage, jeepney; print('keyring: ok')" || note "secretstorage недоступен (без keyring сохранение ключей отключено - это ожидаемо в контейнере)"
[ -f "$COMFY_DIR/main.py" ] && echo "ComfyUI: ok"
[ -x "$LLAMA_DIR/llama-completion" ] && "$LLAMA_DIR/llama-completion" --version 2>/dev/null | head -1 || note "llama-completion не исполняем (проверьте вывод выше)"
note "установка завершена. Режим: $GPU, llama: $LLAMA_BUILD, бинарь GUI: $([ "$BIN_OK" = 1 ] && echo да || echo нет)"