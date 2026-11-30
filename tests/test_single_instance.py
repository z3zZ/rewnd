"""A second launch must wake the first instance instead of opening another window."""
import os
import subprocess
import sys
import time
import uuid

import pytest

os.environ.setdefault("QT_QPA_PLATFORM", "offscreen")
pytest.importorskip("PySide6")

SECOND_LAUNCH = """
import sys
from PySide6.QtCore import QCoreApplication
from rewnd import single_instance
app = QCoreApplication([])
sys.exit(0 if single_instance.notify_running(sys.argv[1]) else 3)
"""


def second_launch(name):
    return subprocess.Popen([sys.executable, "-c", SECOND_LAUNCH, name])


def pump(app, proc, secs=10):
    end = time.time() + secs
    while time.time() < end and proc.poll() is None:
        app.processEvents()
        time.sleep(0.01)
    app.processEvents()
    return proc.poll()


def test_second_launch_activates_first_and_exits():
    from PySide6.QtCore import Qt
    from PySide6.QtWidgets import QApplication, QWidget
    from rewnd import single_instance
    app = QApplication.instance() or QApplication([])
    name = f"rewnd-test-{uuid.uuid4().hex}"

    win = QWidget()
    win.showMinimized()
    first = single_instance.SingleInstance(name)
    assert first.listen()
    hits = []
    first.activated.connect(lambda: (hits.append(1), single_instance.bring_to_front(win)))

    assert pump(app, second_launch(name)) == 0
    assert hits == [1]
    assert not (win.windowState() & Qt.WindowState.WindowMinimized)
    first.server.close()


def test_launch_with_nothing_running_starts_normally():
    from PySide6.QtWidgets import QApplication
    app = QApplication.instance() or QApplication([])
    assert pump(app, second_launch(f"rewnd-test-{uuid.uuid4().hex}")) == 3
