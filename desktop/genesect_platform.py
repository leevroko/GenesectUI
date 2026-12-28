"""Единая точка детекции платформы и всех отличий Windows/Linux.

Windows-выражения переносятся 1-в-1: поведение Windows не меняется.
Все новые platform-проверки в кодовой базе - только через этот модуль; прямые выражения в genesect_models.py и genesect_prompt.py заменяются на этапе 3-4, когда эти файлы всё равно правятся.
"""
import os
import subprocess
import sys
from pathlib import Path

IS_WINDOWS = sys.platform == "win32"
IS_LINUX = sys.platform.startswith("linux")


def python_executable(comfy_home):
    """Интерпретатор для воркеров: Windows - встроенный, Linux - текущий (venv)."""
    if IS_WINDOWS:
        return Path(comfy_home).parent / "python_embeded" / "python.exe"
    return Path(sys.executable)


def engine_flags():
    """Дополнительные флаги ComfyUI по платформе."""
    return ["--windows-standalone-build"] if IS_WINDOWS else []


def creation_flags():
    """Флаги создания подпроцесса: CREATE_NO_WINDOW только на Windows."""
    return getattr(subprocess, "CREATE_NO_WINDOW", 0) if IS_WINDOWS else 0


def open_path(path):
    """Открыть файл или папку в системе по умолчанию."""
    if IS_WINDOWS:
        os.startfile(str(path))
    else:
        subprocess.Popen(["open" if sys.platform == "darwin" else "xdg-open", str(path)])


def llama_exe(control_runtime):
    """Путь к бинарю llama-completion: Windows - зафиксированная папка, Linux - установленный релиз с максимальным номером тега.

    Не бросает исключение: Assistant создаётся на импорте genesect_server, а на Linux без
    установленного llama.cpp возвращает опорный путь; проверка исполняемости - на момент вызова."""
    control_runtime = Path(control_runtime)
    if IS_WINDOWS:
        return control_runtime / "llama-b13504" / "llama-completion.exe"
    candidates = [p for p in control_runtime.glob("llama-*/llama-completion")
                  if p.is_file() and os.access(p, os.X_OK)]
    if not candidates:
        return control_runtime / "llama-b13504" / "llama-completion"

    def tag(path):
        name = path.parent.name  # llama-bNNNNN
        digits = name[7:] if name.startswith("llama-b") else ""
        return int(digits) if digits.isdigit() else 0

    return max(candidates, key=tag)


def protects_keys():
    """Есть ли системное хранилище ключей (Windows DPAPI всегда; Linux - Secret Service)."""
    return IS_WINDOWS or keyring_available()


KEYRING_SERVICE = "local.genesect.studio"


def _secretstorage():
    """Модуль secretstorage или None: чистый Python, системные пакеты не нужны."""
    try:
        import secretstorage
    except ImportError:
        return None
    return secretstorage


def keyring_available():
    """Доступно ли системное хранилище (Secret Service): dbus-соединение закрывается в finally."""
    secretstorage = _secretstorage()
    if secretstorage is None:
        return False
    try:
        conn = secretstorage.dbus_init()
        try:
            secretstorage.get_default_collection(conn)
        finally:
            conn.close()
    except Exception:
        return False
    return True


def _keyring_call(account, op):
    """Одна операция над keyring: соединение dbus закрывается в finally."""
    secretstorage = _secretstorage()
    if secretstorage is None:
        return None
    conn = secretstorage.dbus_init()
    try:
        collection = secretstorage.get_default_collection(conn)
        return op(collection, account)
    finally:
        conn.close()


def keyring_get(account):
    """Прочитать ключ из Secret Service; None если нет или демон недоступен (идемпотентно к отсутствию)."""
    def read(collection, account):
        items = list(collection.search_items({"service": KEYRING_SERVICE, "account": account}))
        return items[0].get_secret().decode("utf8") if items else None
    try:
        return _keyring_call(account, read)
    except Exception:
        return None


def keyring_set(account, value):
    """Сохранить ключ в Secret Service (замена существующего)."""
    def write(collection, account):
        collection.create_item("Genesect " + account,
                               {"service": KEYRING_SERVICE, "account": account},
                               value.encode("utf8"), replace=True)
    return _keyring_call(account, write)


def keyring_del(account):
    """Удалить ключ из Secret Service."""
    def erase(collection, account):
        for item in list(collection.search_items({"service": KEYRING_SERVICE, "account": account})):
            item.delete()
    return _keyring_call(account, erase)