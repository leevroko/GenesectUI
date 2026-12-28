"""Platform branch tests: every Windows/Linux branch of genesect_platform is pinned."""
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

import genesect_platform as platform


class PythonExecutableTests(unittest.TestCase):
    def test_windows_uses_embedded_interpreter(self):
        with patch.object(platform, "IS_WINDOWS", True):
            home = Path("/tmp/Backend/ComfyUI")
            self.assertEqual(platform.python_executable(home),
                             Path("/tmp/Backend/python_embeded/python.exe"))

    def test_linux_uses_current_interpreter(self):
        with patch.object(platform, "IS_LINUX", True), patch.object(platform, "IS_WINDOWS", False):
            self.assertEqual(platform.python_executable(Path("/tmp/Backend/ComfyUI")),
                             Path(sys.executable))


class EngineFlagTests(unittest.TestCase):
    def test_windows_standalone_flag(self):
        with patch.object(platform, "IS_WINDOWS", True):
            self.assertEqual(platform.engine_flags(), ["--windows-standalone-build"])

    def test_linux_no_extra_flags(self):
        with patch.object(platform, "IS_LINUX", True), patch.object(platform, "IS_WINDOWS", False):
            self.assertEqual(platform.engine_flags(), [])


class CreationFlagTests(unittest.TestCase):
    def test_windows_no_window_flag(self):
        # CREATE_NO_WINDOW существует только на Windows; пиним значение, которое ветка обязана вернуть там.
        with patch.object(platform, "IS_WINDOWS", True), \
                patch.object(subprocess, "CREATE_NO_WINDOW", 0x08000000, create=True):
            self.assertEqual(platform.creation_flags(), 0x08000000)

    def test_linux_zero_flags(self):
        with patch.object(platform, "IS_LINUX", True), patch.object(platform, "IS_WINDOWS", False):
            self.assertEqual(platform.creation_flags(), 0)


class OpenPathTests(unittest.TestCase):
    def test_windows_startfile(self):
        with patch.object(platform, "IS_WINDOWS", True), \
                patch.object(platform.os, "startfile", create=True) as startfile:
            platform.open_path("/tmp/dir")
            startfile.assert_called_once_with("/tmp/dir")

    def test_linux_xdg_open(self):
        with patch.object(platform, "IS_LINUX", True), patch.object(platform, "IS_WINDOWS", False), \
                patch.object(platform.subprocess, "Popen") as popen:
            platform.open_path("/tmp/dir")
            popen.assert_called_once_with(["xdg-open", "/tmp/dir"])


class LlamaExeTests(unittest.TestCase):
    def test_windows_pinned_folder(self):
        with patch.object(platform, "IS_WINDOWS", True):
            self.assertEqual(platform.llama_exe(Path("/tmp/control_runtime")),
                             Path("/tmp/control_runtime/llama-b13504/llama-completion.exe"))

    def test_linux_installed_release(self):
        with tempfile.TemporaryDirectory() as tmp:
            exe = Path(tmp) / "llama-b13504" / "llama-completion"
            exe.parent.mkdir(parents=True)
            exe.write_text("#!/bin/sh\n")
            exe.chmod(0o755)
            with patch.object(platform, "IS_LINUX", True), patch.object(platform, "IS_WINDOWS", False):
                self.assertEqual(platform.llama_exe(Path(tmp)), exe)

    def test_linux_picks_max_numeric_tag_and_skips_non_executable(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            for tag, mode in (("llama-b9999", 0o755), ("llama-b13504", 0o755), ("llama-b99999", 0o644)):
                exe = root / tag / "llama-completion"
                exe.parent.mkdir(parents=True)
                exe.write_text("#!/bin/sh\n")
                exe.chmod(mode)
            with patch.object(platform, "IS_LINUX", True), patch.object(platform, "IS_WINDOWS", False):
                # b99999 не исполняемый и имеет наибольший тег - игнорируется X_OK-фильтром;
                # среди исполняемых b9999 и b13504 лекс-сортировка дала бы b9999, числовая - b13504.
                self.assertEqual(platform.llama_exe(root), root / "llama-b13504" / "llama-completion")

    def test_linux_missing_release_returns_pinned_fallback(self):
        # Assistant создаётся на импорте genesect_server: llama_exe не имеет права бросать
        # на Linux без установленного llama.cpp, иначе сервер не поднимется.
        with tempfile.TemporaryDirectory() as tmp:
            with patch.object(platform, "IS_LINUX", True), patch.object(platform, "IS_WINDOWS", False):
                self.assertEqual(platform.llama_exe(Path(tmp)),
                                 Path(tmp) / "llama-b13504" / "llama-completion")


class ProtectsKeysTests(unittest.TestCase):
    def test_windows_always_true(self):
        with patch.object(platform, "IS_WINDOWS", True):
            self.assertTrue(platform.protects_keys())

    def test_linux_without_secretstorage_false(self):
        with patch.object(platform, "IS_LINUX", True), patch.object(platform, "IS_WINDOWS", False), \
                patch.dict(sys.modules, {"secretstorage": None}):
            # None in sys.modules makes "import secretstorage" raise ImportError.
            self.assertFalse(platform.protects_keys())

    def test_linux_with_keyring_true(self):
        fake = type(sys)("secretstorage")
        fake.dbus_init = lambda: type("Conn", (), {"close": lambda self: None})()
        fake.get_default_collection = lambda conn: object()
        with patch.object(platform, "IS_LINUX", True), patch.object(platform, "IS_WINDOWS", False), \
                patch.dict(sys.modules, {"secretstorage": fake}):
            self.assertTrue(platform.protects_keys())

    def test_linux_without_keyring_daemon_false(self):
        fake = type(sys)("secretstorage")
        fake.dbus_init = lambda: object()
        fake.get_default_collection = lambda conn: (_ for _ in ()).throw(OSError("no daemon"))
        with patch.object(platform, "IS_LINUX", True), patch.object(platform, "IS_WINDOWS", False), \
                patch.dict(sys.modules, {"secretstorage": fake}):
            self.assertFalse(platform.protects_keys())


class _FakeKeyring:
    """Фейковый Secret Service: dict-хранилище и dbus-соединение с флагом close."""

    def __init__(self, fail=False):
        self.items = {}
        self.closed = False
        self.fail = fail

    def dbus_init(self):
        if self.fail:
            raise OSError("no bus")
        outer = self

        class Conn:
            def close(self):
                outer.closed = True

        return Conn()

    def get_default_collection(self, conn):
        outer = self

        class Item:
            def __init__(self, key, entry):
                self._key, self._entry = key, entry

            def get_secret(self):
                return self._entry[1]

            def delete(self):
                outer.items.pop(self._key, None)

        class Collection:
            def search_items(self, attrs):
                return iter([Item(key, item) for key, item in outer.items.items()
                             if all(item[0].get(k) == v for k, v in attrs.items())])

            def create_item(self, label, attrs, value, replace=True):
                outer.items[(attrs["service"], attrs["account"])] = (attrs, value)

        return Collection()


class KeyringHelperTests(unittest.TestCase):
    def _patch(self, fake):
        fake_module = type(sys)("secretstorage")
        fake_module.dbus_init = fake.dbus_init
        fake_module.get_default_collection = fake.get_default_collection
        return patch.dict(sys.modules, {"secretstorage": fake_module})

    def test_available_true_and_connection_closed(self):
        fake = _FakeKeyring()
        with self._patch(fake):
            self.assertTrue(platform.keyring_available())
            self.assertTrue(fake.closed)

    def test_available_false_without_module(self):
        with patch.dict(sys.modules, {"secretstorage": None}):
            self.assertFalse(platform.keyring_available())

    def test_available_false_when_bus_fails(self):
        fake = _FakeKeyring(fail=True)
        with self._patch(fake):
            self.assertFalse(platform.keyring_available())

    def test_set_get_del_roundtrip(self):
        fake = _FakeKeyring()
        with self._patch(fake):
            platform.keyring_set("hf", "token123")
            self.assertEqual(platform.keyring_get("hf"), "token123")
            platform.keyring_del("hf")
            self.assertIsNone(platform.keyring_get("hf"))

    def test_get_returns_none_when_daemon_died(self):
        # available() был True на старте, демон Secret Service умер: get идемпотентен к отсутствию.
        fake = _FakeKeyring()
        with self._patch(fake):
            self.assertTrue(platform.keyring_available())
        fake.fail = True
        with self._patch(fake):
            self.assertIsNone(platform.keyring_get("hf"))

    def test_protects_keys_uses_keyring_on_linux(self):
        fake = _FakeKeyring()
        with patch.object(platform, "IS_WINDOWS", False), \
                patch.object(platform, "IS_LINUX", True), self._patch(fake):
            self.assertTrue(platform.protects_keys())


if __name__ == "__main__":
    unittest.main()