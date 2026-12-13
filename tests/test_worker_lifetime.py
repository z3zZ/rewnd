"""A worker job must outlive its thread, even when the window drops it the moment it reports done.

Letting go of the last reference while the QThread was still winding down made Qt abort the whole
process ("QThread: Destroyed while thread is still running"). It showed up as a rare crash in the
Windows test run, right after a merge finished.
"""
import gc
import os
import time

os.environ.setdefault("QT_QPA_PLATFORM", "offscreen")

from PySide6.QtCore import QObject, QThread, Signal
from PySide6.QtWidgets import QApplication

from rewnd.ui import export_dialog
from rewnd.ui.export_dialog import Relay


class Job(QObject):
    """The same shape as ExportJob and MergeJob."""
    progress = Signal(int, int)
    done = Signal(str)
    failed = Signal(str)

    def __init__(self, linger=0.0):
        super().__init__()
        self.linger = linger
        self.thread = QThread()
        self.moveToThread(self.thread)
        self.thread.started.connect(self.run)

    def start(self):
        self.thread.start()

    def run(self):
        try:
            self.done.emit("ok")
            time.sleep(self.linger)    # still inside the thread after "done" went out
        finally:
            self.thread.quit()


def pump(app, cond, secs=10):
    end = time.time() + secs
    while time.time() < end and not cond():
        app.processEvents()
        time.sleep(0.002)
    return cond()


def test_job_is_held_until_its_thread_has_ended():
    app = QApplication.instance() or QApplication([])
    got = []
    job = Job(linger=0.3)
    thread = job.thread
    relay = Relay(job, on_done=got.append)
    job.start()
    assert pump(app, lambda: got)
    del job                      # what a dialog does in its done handler
    gc.collect()
    assert thread.isRunning()    # "done" arrived while the thread was still going
    assert any(j.thread is thread for j in export_dialog._LIVE)
    assert pump(app, lambda: not any(j.thread is thread for j in export_dialog._LIVE))
    assert thread.isFinished()
    del relay


def test_dropping_everything_at_done_many_times_does_not_crash():
    app = QApplication.instance() or QApplication([])
    count = [0]
    for _ in range(60):
        job = Job(linger=0.002)
        relay = Relay(job, on_done=lambda _p: count.__setitem__(0, count[0] + 1))
        n = count[0]
        job.start()
        assert pump(app, lambda: count[0] > n)
        del job, relay           # the window and its relay both go away at once
        gc.collect()
    export_dialog._hold(Job())   # the next job tidies away the finished ones
    time.sleep(0.2)
    export_dialog._hold(Job())
    assert len([j for j in export_dialog._LIVE if j.thread.isRunning()]) == 0
    assert count[0] == 60
