"""Lightweight process & system resource monitor for 8 GB Apple Silicon machines."""

from __future__ import annotations

import json
import os
import shutil
import threading
import time
from dataclasses import dataclass, field
from pathlib import Path
from typing import Any

import psutil


def dir_size_bytes(path: Path) -> int:
    if not path.exists():
        return 0
    total = 0
    for root, _dirs, files in os.walk(path):
        for fname in files:
            fpath = os.path.join(root, fname)
            try:
                if not os.path.islink(fpath):
                    total += os.path.getsize(fpath)
            except OSError:
                pass
    return total


@dataclass
class StageStats:
    name: str
    started_at: float
    ended_at: float = 0.0
    duration_s: float = 0.0
    peak_rss_mb: float = 0.0
    end_rss_mb: float = 0.0
    peak_sys_mem_used_pct: float = 0.0
    peak_cpu_pct: float = 0.0
    avg_cpu_pct: float = 0.0
    peak_work_dir_mb: float = 0.0
    end_work_dir_mb: float = 0.0
    min_disk_free_gb: float = 0.0
    extra: dict[str, Any] = field(default_factory=dict)

    def to_dict(self) -> dict[str, Any]:
        return {
            "stage": self.name,
            "duration_s": round(self.duration_s, 2),
            "peak_rss_mb": round(self.peak_rss_mb, 1),
            "end_rss_mb": round(self.end_rss_mb, 1),
            "peak_sys_mem_used_pct": round(self.peak_sys_mem_used_pct, 1),
            "peak_cpu_pct": round(self.peak_cpu_pct, 1),
            "avg_cpu_pct": round(self.avg_cpu_pct, 1),
            "peak_work_dir_mb": round(self.peak_work_dir_mb, 1),
            "end_work_dir_mb": round(self.end_work_dir_mb, 1),
            "min_disk_free_gb": round(self.min_disk_free_gb, 2),
            "extra": self.extra,
        }


class StageMonitor:
    """Context manager sampling process + child RSS, CPU %, and disk usage."""

    def __init__(self, name: str, work_dir: Path, sample_interval_s: float = 0.5) -> None:
        self.name = name
        self.work_dir = work_dir
        self.sample_interval_s = sample_interval_s
        self._proc = psutil.Process(os.getpid())
        self._stop = threading.Event()
        self._thread: threading.Thread | None = None
        self._cpu_samples: list[float] = []
        self.stats = StageStats(name=name, started_at=time.time())

    def _sample_once(self) -> None:
        try:
            rss = self._proc.memory_info().rss
            cpu = self._proc.cpu_percent(interval=None)
            for child in self._proc.children(recursive=True):
                try:
                    rss += child.memory_info().rss
                    cpu += child.cpu_percent(interval=None)
                except (psutil.NoSuchProcess, psutil.AccessDenied):
                    pass
            rss_mb = rss / (1024 * 1024)
            vm = psutil.virtual_memory()
            disk = shutil.disk_usage(self.work_dir if self.work_dir.exists() else "/")
            free_gb = disk.free / (1024 ** 3)
            work_mb = dir_size_bytes(self.work_dir) / (1024 * 1024)

            self.stats.peak_rss_mb = max(self.stats.peak_rss_mb, rss_mb)
            self.stats.end_rss_mb = rss_mb
            self.stats.peak_sys_mem_used_pct = max(self.stats.peak_sys_mem_used_pct, vm.percent)
            self.stats.peak_cpu_pct = max(self.stats.peak_cpu_pct, cpu)
            self._cpu_samples.append(cpu)
            self.stats.peak_work_dir_mb = max(self.stats.peak_work_dir_mb, work_mb)
            self.stats.end_work_dir_mb = work_mb
            if self.stats.min_disk_free_gb == 0.0:
                self.stats.min_disk_free_gb = free_gb
            else:
                self.stats.min_disk_free_gb = min(self.stats.min_disk_free_gb, free_gb)
        except Exception:
            pass

    def _run(self) -> None:
        # Prime cpu_percent baseline
        try:
            self._proc.cpu_percent(interval=None)
        except Exception:
            pass
        while not self._stop.is_set():
            self._sample_once()
            self._stop.wait(self.sample_interval_s)

    def __enter__(self) -> StageMonitor:
        self.stats.started_at = time.time()
        self._sample_once()
        self._thread = threading.Thread(target=self._run, daemon=True)
        self._thread.start()
        return self

    def __exit__(self, exc_type, exc, tb) -> None:
        self._stop.set()
        if self._thread is not None:
            self._thread.join(timeout=2.0)
        self._sample_once()
        self.stats.ended_at = time.time()
        self.stats.duration_s = self.stats.ended_at - self.stats.started_at
        if self._cpu_samples:
            self.stats.avg_cpu_pct = sum(self._cpu_samples) / len(self._cpu_samples)


def append_telemetry(telemetry_path: Path, stage_stats: StageStats) -> None:
    telemetry_path.parent.mkdir(parents=True, exist_ok=True)
    existing: dict[str, Any] = {}
    if telemetry_path.exists():
        try:
            existing = json.loads(telemetry_path.read_text())
        except Exception:
            existing = {}
    stages = existing.get("stages", [])
    stages = [s for s in stages if s.get("stage") != stage_stats.name]
    stages.append(stage_stats.to_dict())
    existing["host"] = {
        "ram_gb": round(psutil.virtual_memory().total / (1024 ** 3), 2),
        "cpu_logical": psutil.cpu_count(logical=True),
        "cpu_physical": psutil.cpu_count(logical=False),
    }
    existing["stages"] = stages
    telemetry_path.write_text(json.dumps(existing, indent=2) + "\n")
