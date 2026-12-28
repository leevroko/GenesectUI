# GenesectUI на Linux

Порт Windows-версии на Linux: portable-установка скриптом `installer/linux/install.sh`,
GPU-детекция при установке, фолбэк на CPU. Базовая среда: Ubuntu 24.04 LTS, Python 3.12,
x86_64. Windows-версия остаётся отдельной веткой поставки и не затрагивается этим документом.

## Что установлено

Скрипт установки кладёт всё в выбранный каталог (`--dir`, по умолчанию каталог репозитория):

- `Backend/venv` - виртуальное окружение Python 3.12;
- PyTorch 2.9.1 и torchvision 0.24.1 из каталога `installer/linux/catalog.json`
  (вариант cu128 / cu126 / rocm6.4 / cpu определяется по драйверу, sha256 каждого колеса сверяется);
- `Backend/ComfyUI` - ComfyUI v0.49.0 (Comfy-Org/ComfyUI, upstream, не форк), requirements ставятся в venv;
- `Backend/venv` дополнительно: secretstorage и jeepney (хранилище ключей через Secret Service);
- `control_runtime/llama-b13504` - llama.cpp b13504 (cuda-12.8 при драйвере >= 570, иначе vulkan);
- `_editor/install-info.json` - запись о режиме установки (см. раздел про HSA override);
- модели и GGUF - только по флагам `--models` и `--assistant-model q4|q35`, по умолчанию не ставятся.

Идемпотентность: повторный запуск пропускает уже выполненные шаги (маркеры в `install-info.json`,
`.genesect-pin` у ComfyUI, `.genesect-variant` у llama.cpp). Прерванный запуск дописывает остаток.

## Системные требования

- Ubuntu 24.04 (или другой дистрибутив с Python 3.12 и glibc >= 2.28);
- Python 3.12 с модулями venv и ensurepip (`sudo apt-get install -y python3.12-venv`);
- curl или wget;
- свободно на диске: 12 ГБ без моделей, 40 ГБ с моделями;
- для сборки GUI-бинаря: Rust (cargo), Node.js 22 и пакеты Tauri
  (`libwebkit2gtk-4.1-dev libssl-dev patchelf librsvg2-dev build-essential libxdo-dev libayatana-appindicator3-dev`).

## Матрица драйверов и GPU

install.sh определяет железо при установке и выбирает колёса PyTorch и сборку llama.cpp
(матрица по решению 05, журнал решений tmp/agent_system/decisions/2026-12-28/05_linux_driver_compatibility.md):

| Железо | Условие | torch | llama.cpp |
| --- | --- | --- | --- |
| NVIDIA | драйвер >= 570 | cu128 | cuda-12.8 |
| NVIDIA | драйвер 560-569 | cu126 | vulkan |
| NVIDIA | драйвер < 560 | cpu | vulkan |
| AMD (amdgpu) | /dev/kfd или sysfs gpu_busy_percent | rocm6.4 | vulkan |
| Прочее | - | cpu | cpu |

Флаг `--cpu` принудительно выбирает CPU-вариант. Выбор записывается в `_editor/install-info.json`
(поля `gpu`, `driver_branch`, `hsa_override`, `variant`, `comfy_pin`, `llama_tag`, `llama_build`, `gui_binary`).

CUDA-колёса PyTorch несут CUDA runtime внутри себя, поэтому важен только мажорный номер
kernel-драйвера: cu128 требует драйвер >= 570, cu126 - >= 560. Сборка PyTorch не должна быть
новее, чем версия CUDA, отображённая драйвером (`nvidia-smi`).

## HSA override для неподдерживаемых чипов AMD

Ряд чипов AMD не входит в официальную поддержку ROCm и требует обходного пути:

- gfx1031-1034 (например Radeon 680M): `hsa_override` = `10.3.0`;
- gfx1103 (например Radeon 780M): `hsa_override` = `11.0.0`.

install.sh не определяет gfx-цель автоматически (нужен rocm-smi) и пишет `hsa_override: null`.
Для неподдерживаемого чипа откройте `_editor/install-info.json` после установки, пропишите
нужное значение в поле `hsa_override` и перезапустите Genesect: host.py подхватит его и передаст
как `HSA_OVERRIDE_GFX_VERSION` в процесс ComfyUI. Значение `null` или отсутствие поля оставляют
поведение прежним.

RDNA1 (gfx1010) и Vega (gfx906) рабочего override не имеют: для них используйте флаг `--cpu`
или более старый ROCm.

## GUI-бинарь и .desktop

install.sh не собирает Tauri-бинарь. Если исполняемый файл `Genesect` рядом с каталогом `desktop/`
(контракт `root_dir()` в main.rs: бинарь и `desktop/host.py` в одном каталоге) уже есть, скрипт
создаёт `.desktop` в `~/.local/share/applications`. Иначе печатает инструкцию и продолжает
установку backend без GUI:

```
sudo apt-get install -y libwebkit2gtk-4.1-dev libssl-dev patchelf librsvg2-dev build-essential libxdo-dev libayatana-appindicator3-dev
bash desktop/build.sh        # или: cd desktop/src-tauri && cargo tauri build --no-bundle
```

Результат положить в `<каталог установки>/Genesect`. Релизный бинарь для Linux появится в CI-релизе
(этап 6+); пока его нет, GUI собирается локально командой выше.

## Ключи API

Хранение ключей на Linux - freedesktop Secret Service (secretstorage + jeepney), сервис
`local.genesect.studio`. Альтернатива без хранилища - переменные окружения:

- `CIVITAI_API_KEY` - Civitai;
- `HF_TOKEN` - Hugging Face;
- `OPENAI_API_KEY` - OpenAI-совместимые провайдеры.

Без запущенного keyring-демона сохранение ключа возвращает понятную ошибку с именем нужной
переменной окружения; чтение ключа из окружения работает всегда. В bare-сессиях (SSH, контейнер)
Secret Service обычно недоступен - используйте переменные окружения.

## Метрики GPU в боковой панели

- NVIDIA: NVML через ctypes (`libnvidia-ml.so.1`), инициализация один раз на процесс;
- AMD: sysfs-счётчики amdgpu (`gpu_busy_percent`, `mem_info_vram_used`), без ROCm и привилегий;
- ни того, ни другого: данные GPU отсутствуют, приложение работает корректно без них.

## Обновления

Самообновление на Linux отключено по дизайну: подпись релизов (ReleaseSignature.exe) и
`python_embeded` - Windows-механика. На Linux обновление выполняется повторным запуском
install.sh в тот же каталог (идемпотентно) или переустановкой пакета, когда появится.

## Внешний ComfyUI

Если ComfyUI уже запущен на порту 8188 или нужна внешняя редакция, установите
`GENESECT_EXTERNAL_COMFY=1`: Genesect подключится к работающему серверу и не будет запускать
свой экземпляр. Переменная окружения ведёт себя так же, как в Windows-версии.

## Известные ограничения

- Vega и RDNA1: рабочего HSA override нет, только CPU-режим;
- 680M и 780M: требуется ручной `hsa_override` в install-info.json;
- ui_host-тесты (Playwright) требуют Microsoft Edge (канал `msedge`): шаг Check.sh
  падает на хосте без Edge; верификация ui_host выполняется в CI;
- нет подписанных автообновлений;
- tray-иконка в GNOME требует расширений appindicator.
- backend-установка install.sh не самодостаточна для запуска: Python-модули приложения
  (comfy_backend, genesect_server и т.д.) и бинарь GUI даёт релизный артефакт; до его
  появления запуск возможен из dev-раскладки репозитория;

## Проверка установки

```
bash Check.sh
```

Зеркало Windows-проверок: ruff, pyright, prettier, tsc, assets, юнит-тесты desktop и installer,
ui_host, cargo check. На Linux юнит-тесты Windows-only публикации релизов пропускаются.