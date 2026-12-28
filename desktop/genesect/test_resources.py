import unittest
from unittest.mock import Mock, patch

import genesect_resources as resources


class ResourceTest(unittest.TestCase):
    def test_cpu_uses_total_machine_time_and_ignores_reused_pids(self):
        before = (10, 20, {(42, 1): 3, (20, 1): 1})
        after = (14, 26, {(42, 1): 4, (20, 2): 5})
        self.assertEqual(resources._cpu(before, after), dict(own=10, total=40, capacity=100))
        self.assertIsNone(resources._cpu(after, after))

    def test_only_genesect_parent_and_descendants(self):
        host, window, worker = Mock(), Mock(), Mock()
        host.parent.return_value = window
        window.name.return_value = "Genesect.exe"
        window.children.return_value = [host, worker]
        with patch.object(resources.psutil, "Process", return_value=host):
            self.assertEqual(resources._processes(), [window, host, worker])
            window.children.assert_called_once_with(recursive=True)
            window.name.return_value = "cmd.exe"
            host.children.return_value = [worker]
            self.assertEqual(resources._processes(), [host, worker])

    def test_gpu_keeps_engines_and_adapters_separate(self):
        device = "luid_0x00000000_0x000124e8"
        key = device + "_phys_0"
        engines = {f"pid_12_{key}_eng_0_engtype_3d": 32,
                   f"pid_12_{key}_eng_1_engtype_compute": 65,
                   f"pid_22_{key}_eng_1_engtype_compute": 20,
                   "pid_22_luid_0x0_0x5_phys_0_eng_0_engtype_3d": 100}
        memory = {key: 900, "luid_0x0_0x5_phys_0": 1000}
        processes = {f"pid_12_{key}": 300, f"pid_13_{key}": 50, f"pid_22_{key}": 480}
        result = resources._gpu({device: 1600}, engines, memory, processes, {12, 13})
        self.assertEqual(result["gpu"], dict(own=65, total=85, capacity=100))
        self.assertEqual(result["vram"], dict(own=350, total=900, capacity=1600))
        self.assertEqual(resources._gpu({}, {}, {}, {}, {12}), {})

    def test_unknown_ownership_is_not_zero(self):
        result = resources._gpu({"luid_a": 100}, {}, {"luid_a_phys_0": 30}, {}, set())
        self.assertIsNone(result["vram"]["own"])
        self.assertEqual(resources._metric(105, 110), dict(own=100, total=100, capacity=100))


class LinuxProviderTest(unittest.TestCase):
    def _card(self, root, name, busy, total, used):
        device = root / name / "device"
        device.mkdir(parents=True)
        (device / "gpu_busy_percent").write_text(str(busy))
        (device / "mem_info_vram_total").write_text(str(total))
        (device / "mem_info_vram_used").write_text(str(used))

    def test_amdgpu_picks_largest_vram_and_skips_broken_cards(self):
        import tempfile
        from pathlib import Path
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            self._card(root, "card0", 10, 1 << 30, 2 << 29)
            self._card(root, "card1", 50, 4 << 30, 1 << 30)
            (root / "card2" / "device").mkdir(parents=True)  # без файлов - пропускается
            self.assertEqual(resources._linux_amdgpu(root), (50, 4 << 30, 1 << 30))

    def test_amdgpu_without_sysfs_returns_none(self):
        self.assertIsNone(resources._linux_amdgpu("/nonexistent-drm-root"))

    def test_nvml_without_library_returns_none(self):
        with patch.object(resources, "_nvml_library", return_value=None):
            self.assertIsNone(resources._linux_nvml())

    def test_linux_sample_prefers_nvml_then_amdgpu(self):
        with patch.object(resources, "_linux_nvml", return_value=(7, 2 << 30, 1 << 29)), \
                patch.object(resources, "_linux_amdgpu", return_value=None):
            result = resources._linux_sample()
            self.assertEqual(result["gpu"], dict(own=None, total=7, capacity=100))
            self.assertEqual(result["vram"], dict(own=1 << 29, total=2 << 30, capacity=2 << 30))
        with patch.object(resources, "_linux_nvml", return_value=None), \
                patch.object(resources, "_linux_amdgpu", return_value=(3, 1 << 28, 1 << 27)):
            self.assertIn("vram", resources._linux_sample())
        with patch.object(resources, "_linux_nvml", return_value=None), \
                patch.object(resources, "_linux_amdgpu", return_value=None):
            self.assertEqual(resources._linux_sample(), {})

    def test_linux_sample_swallows_oserror(self):
        with patch.object(resources, "_linux_nvml", side_effect=OSError("driver restarting")), \
                patch.object(resources, "_linux_amdgpu", return_value=None):
            self.assertEqual(resources._linux_sample(), {})


class FakeNvml:
    """Фейковая NVML-библиотека: devices - список словарей, None означает битый handle."""

    def __init__(self, devices):
        self.devices = devices

    def nvmlDeviceGetCount_v2(self, ref):
        resources.ct.cast(ref, resources.ct.POINTER(resources.ct.c_uint)).contents.value = len(self.devices)
        return 0

    def nvmlDeviceGetHandleByIndex_v2(self, index, ref):
        if self.devices[index] is None:
            return 1
        resources.ct.cast(ref, resources.ct.POINTER(resources.ct.c_void_p)).contents.value = index + 1
        return 0

    def nvmlDeviceGetUtilizationRates(self, handle, ref):
        resources.ct.cast(ref, resources.ct.POINTER(resources._NvmlUtil)).contents.gpu = \
            self.devices[handle.value - 1]["util"]
        return 0

    def nvmlDeviceGetMemoryInfo(self, handle, ref):
        dst = resources.ct.cast(ref, resources.ct.POINTER(resources._NvmlMemory)).contents
        dev = self.devices[handle.value - 1]
        dst.total, dst.free, dst.used = dev["total"], 0, dev["used"]
        return 0


class NvmlLoopTest(unittest.TestCase):
    def test_device_loop_picks_max_vram_and_skips_broken_handles(self):
        # Мутация mem.total > best[1] на < обязана краснеть: выбор сменился бы на минимум.
        fake = FakeNvml([None, {"util": 5, "total": 1 << 30, "used": 1},
                         {"util": 9, "total": 4 << 30, "used": 2}])
        with patch.object(resources, "_nvml_library", return_value=fake):
            self.assertEqual(resources._linux_nvml(), (9, 4 << 30, 2))


class MonitorLinuxIntegrationTest(unittest.TestCase):
    def test_linux_provider_feeds_monitor_when_counters_unavailable(self):
        # Мутация удаления elif IS_LINUX в Monitor.sample обязана краснеть: сентинел исчез бы.
        sentinel = {"gpu": dict(own=None, total=7, capacity=100),
                    "vram": dict(own=1, total=2, capacity=2)}
        with patch.object(resources.platform, "IS_LINUX", True), \
                patch.object(resources.platform, "IS_WINDOWS", False), \
                patch.object(resources, "_Counters", side_effect=OSError), \
                patch.object(resources, "_linux_sample", return_value=sentinel):
            monitor = resources.Monitor()
            monitor.sample()  # холодный сэмпл: gpu удалён (существующая warm-логика)
            monitor.last -= 1.0  # следующий сэмпл прогревается без ожидания 0.5 с
            result = monitor.sample()
        self.assertEqual(result["gpu"], sentinel["gpu"])
        self.assertEqual(result["vram"], sentinel["vram"])
