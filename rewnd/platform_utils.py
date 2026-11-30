"""OS-specific bits: ffmpeg location, opening folders, keeping the machine awake."""

import shutil
import subprocess
import sys
from pathlib import Path

IS_WINDOWS = sys.platform.startswith("win")
IS_MAC = sys.platform == "darwin"
NO_WINDOW = 0x08000000 if IS_WINDOWS else 0  # CREATE_NO_WINDOW: no console flashing on Windows


def ffmpeg_exe():
    """Bundled ffmpeg from imageio-ffmpeg first (works out of the box on Windows), then PATH."""
    try:
        import imageio_ffmpeg
        return imageio_ffmpeg.get_ffmpeg_exe()
    except Exception:
        return shutil.which("ffmpeg")


def open_path(path):
    """Open a file or folder in the system's file manager / default app. True if it was handed over."""
    path = str(Path(path))
    try:
        if IS_WINDOWS:
            import os
            os.startfile(path)  # noqa: S606
        elif IS_MAC:
            subprocess.Popen(["open", path])
        else:
            subprocess.Popen(["xdg-open", path], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        return True
    except Exception:
        return False


def open_folder(path):
    """Open a folder, creating it first if it isn't there yet (the sessions folder doesn't exist
    until the first recording). False if it can't be created or opened."""
    try:
        Path(path).mkdir(parents=True, exist_ok=True)
    except OSError:
        return False
    return open_path(path)


def reveal(path):
    path = Path(path)
    if IS_WINDOWS and path.is_file():
        subprocess.Popen(["explorer", "/select,", str(path)])
    else:
        open_path(path if path.is_dir() else path.parent)


class KeepAwake:
    """Stop the system sleeping while a capture runs (the screen may still turn off)."""

    def __init__(self):
        self._proc = None
        self._active = False

    def start(self, reason="Recording a timelapse"):
        if self._active:
            return
        self._active = True
        try:
            if IS_WINDOWS:
                import ctypes
                ES_CONTINUOUS, ES_SYSTEM_REQUIRED = 0x80000000, 0x00000001
                ctypes.windll.kernel32.SetThreadExecutionState(ES_CONTINUOUS | ES_SYSTEM_REQUIRED)
            elif IS_MAC:
                self._proc = subprocess.Popen(["caffeinate", "-i"])
            elif shutil.which("systemd-inhibit"):
                self._proc = subprocess.Popen(
                    ["systemd-inhibit", "--what=idle:sleep", "--who=rewnd", f"--why={reason}",
                     "--mode=block", "sleep", "infinity"],
                    stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
                )
        except Exception:
            pass

    def stop(self):
        if not self._active:
            return
        self._active = False
        try:
            if IS_WINDOWS:
                import ctypes
                ctypes.windll.kernel32.SetThreadExecutionState(0x80000000)
            if self._proc:
                self._proc.terminate()
                self._proc = None
        except Exception:
            pass


def set_titlebar_colour(widget, background, text, dark=True):
    """Colour a window's title bar to match the app (Windows 11; older Windows just gets the
    dark/light switch). Other systems draw their own title bars, so this does nothing there."""
    if not IS_WINDOWS:
        return
    try:
        import ctypes

        def colorref(hex_):
            h = hex_.lstrip("#")
            return ctypes.c_int(int(h[4:6] + h[2:4] + h[0:2], 16))   # 0x00BBGGRR

        hwnd = int(widget.winId())
        dwm = ctypes.windll.dwmapi
        for attr, value in ((20, ctypes.c_int(1 if dark else 0)),    # DWMWA_USE_IMMERSIVE_DARK_MODE
                            (35, colorref(background)),              # DWMWA_CAPTION_COLOR
                            (36, colorref(text))):                   # DWMWA_TEXT_COLOR
            dwm.DwmSetWindowAttribute(hwnd, attr, ctypes.byref(value), ctypes.sizeof(value))
    except Exception:
        pass


def free_space(path):
    try:
        p = Path(path).expanduser()
        while not p.exists() and p != p.parent:
            p = p.parent
        return shutil.disk_usage(p).free
    except Exception:
        return None
