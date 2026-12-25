"""Non-blocking Windows laptop screen backlight controller (MX Player style)."""

from __future__ import annotations

import subprocess
import threading

from PySide6.QtCore import QObject, Signal

NO_WINDOW = getattr(subprocess, "CREATE_NO_WINDOW", 0)

_PS_LOOP = (
    "$ErrorActionPreference='SilentlyContinue'; "
    "$m = Get-CimInstance -Namespace root/WMI -ClassName WmiMonitorBrightnessMethods; "
    "$b = Get-CimInstance -Namespace root/WMI -ClassName WmiMonitorBrightness; "
    "if ($null -eq $m -or $null -eq $b) { Write-Output 'UNSUPPORTED'; [Console]::Out.Flush(); exit 0 }; "
    "Write-Output ('INIT:' + [int]$b.CurrentBrightness); [Console]::Out.Flush(); "
    "while ($null -ne ($line = [Console]::In.ReadLine())) { "
    "  if ($line -eq 'QUIT') { break }; "
    "  if ($line -match '^\\d+$') { "
    "    Invoke-CimMethod -InputObject $m -MethodName WmiSetBrightness -Arguments @{Timeout=1; Brightness=[int]$line} | Out-Null; "
    "    Write-Output 'OK'; [Console]::Out.Flush() "
    "  } "
    "}"
)


class ScreenBrightnessController(QObject):
    """Coalesced async controller for Windows WMI hardware screen brightness."""

    initialized = Signal(bool, int)  # (supported, current_pct)

    def __init__(self, parent=None) -> None:
        super().__init__(parent)
        self._lock = threading.Lock()
        self._cond = threading.Condition(self._lock)
        self._pending: int | None = None
        self._stop = False
        self._supported = False
        self._proc: subprocess.Popen | None = None
        self._thread = threading.Thread(target=self._run, daemon=True)
        self._thread.start()

    @property
    def is_supported(self) -> bool:
        return self._supported

    def set_brightness(self, pct: int) -> None:
        """Queue latest screen brightness (0-100); coalesces rapid slider/scroll events."""
        val = max(0, min(100, int(pct)))
        with self._cond:
            self._pending = val
            self._cond.notify()

    def stop(self) -> None:
        with self._cond:
            self._stop = True
            self._cond.notify_all()
        if self._proc and self._proc.poll() is None:
            try:
                if self._proc.stdin:
                    self._proc.stdin.write("QUIT\n")
                    self._proc.stdin.flush()
            except Exception:
                pass
            try:
                self._proc.terminate()
            except Exception:
                pass

    def _run(self) -> None:
        try:
            self._proc = subprocess.Popen(
                ["powershell", "-NoProfile", "-NoLogo", "-Command", _PS_LOOP],
                stdin=subprocess.PIPE,
                stdout=subprocess.PIPE,
                stderr=subprocess.DEVNULL,
                text=True,
                creationflags=NO_WINDOW,
            )
            init_line = self._proc.stdout.readline().strip() if self._proc.stdout else ""
            if init_line.startswith("INIT:"):
                cur = max(0, min(100, int(init_line.split(":", 1)[1])))
                self._supported = True
                self.initialized.emit(True, cur)
            else:
                self._supported = False
                self.initialized.emit(False, 50)
                return

            while True:
                with self._cond:
                    while self._pending is None and not self._stop:
                        self._cond.wait()
                    if self._stop:
                        break
                    target = self._pending
                    self._pending = None

                if self._proc.poll() is not None:
                    break
                try:
                    self._proc.stdin.write(f"{target}\n")
                    self._proc.stdin.flush()
                    self._proc.stdout.readline()
                except Exception:
                    break
        except Exception:
            self._supported = False
            self.initialized.emit(False, 50)
