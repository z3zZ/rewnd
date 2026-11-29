"""Build a standalone rewnd app (a folder you can zip and share) with PyInstaller.

    pip install pyinstaller
    python build.py
    python build.py --installer     (Windows: also builds the setup wizard; needs Inno Setup 6)

Output: dist/rewnd/  (run rewnd.exe on Windows, ./rewnd on Linux)
        dist/rewnd-setup.exe  (with --installer)
"""

import os
import re
import shutil
import subprocess
import sys


def find_iscc():
    """The Inno Setup compiler: on PATH, or in one of the places its installer puts it."""
    found = shutil.which("iscc")
    if found:
        return found
    for base in (os.environ.get("LOCALAPPDATA", ""), os.environ.get("ProgramFiles(x86)", ""),
                 os.environ.get("ProgramFiles", "")):
        for sub in (("Programs", "Inno Setup 6"), ("Inno Setup 6",)):
            path = os.path.join(base, *sub, "ISCC.exe")
            if base and os.path.isfile(path):
                return path
    return None


def build_installer():
    """Wrap dist/rewnd/ in a setup wizard: dist/rewnd-setup.exe."""
    if os.name != "nt":
        print("--installer is Windows only")
        return 1
    iscc = find_iscc()
    if not iscc:
        print("Inno Setup 6 not found. Install it (winget install JRSoftware.InnoSetup) and run again.")
        return 1
    with open(os.path.join("rewnd", "__init__.py"), encoding="utf-8") as f:
        version = re.search(r'__version__\s*=\s*"([^"]+)"', f.read()).group(1)
    return subprocess.call([iscc, f"/DAppVersion={version}", os.path.join("installer", "rewnd.iss")])


installer = "--installer" in sys.argv[1:]
sep = ";" if os.name == "nt" else ":"
UNUSED_QT = ["QtWebEngineCore", "QtWebEngineWidgets", "QtWebEngineQuick", "QtWebChannel", "QtWebSockets",
             "QtQuick", "QtQuick3D", "QtQuickWidgets", "QtQml", "Qt3DCore", "Qt3DRender", "Qt3DExtras",
             "QtCharts", "QtDataVisualization", "QtGraphs", "QtMultimedia", "QtMultimediaWidgets", "QtPdf",
             "QtPdfWidgets", "QtBluetooth", "QtNfc", "QtPositioning", "QtLocation", "QtSensors",
             "QtSerialPort", "QtSql", "QtTest", "QtDesigner", "QtHelp", "QtOpenGL", "QtOpenGLWidgets",
             "QtRemoteObjects", "QtScxml", "QtSpatialAudio", "QtTextToSpeech", "QtHttpServer"]
args = [
    sys.executable, "-m", "PyInstaller", "--noconfirm", "--clean", "--windowed",
    "--name", "rewnd",
    "--add-data", f"rewnd/assets{sep}rewnd/assets",
    "--collect-binaries", "imageio_ffmpeg",
    "--collect-data", "tzdata",              # offline city list for sunrise/sunset scheduling
    *(["--collect-submodules", "jeepney"] if sys.platform.startswith("linux") else []),
    "--icon", "rewnd/assets/rewnd.ico",
    "--exclude-module", "tkinter",
    *[x for m in UNUSED_QT for x in ("--exclude-module", f"PySide6.{m}")],
    "rewnd/__main__.py",
]
code = subprocess.call(args)
if code == 0:
    # MIT requires the licence notice to travel with copies of the app.
    shutil.copy("LICENSE", os.path.join("dist", "rewnd", "LICENSE.txt"))
    if installer:
        code = build_installer()
sys.exit(code)
