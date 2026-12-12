"""The recording bar: its wording on its own, then the real window offscreen with the demo camera."""
import os
import time

import pytest

os.environ.setdefault("QT_QPA_PLATFORM", "offscreen")
pytest.importorskip("PySide6")

from rewnd.ui import recording_bar as rb  # noqa: E402


def test_recording_with_countdown():
    d = rb.describe(rb.RECORDING, elapsed=247, frames=12, next_in=3.6, interval=10)
    assert d["title"] == "recording" and not d["warn"] and d["detail"] == ""
    assert d["elapsed"] == "4:07"
    assert d["frames"] == "12 frames"
    assert d["next"] == "next shot in 4s"
    assert d["progress"] == pytest.approx(0.64)


def test_shot_due_now_and_singular_frame():
    d = rb.describe(rb.RECORDING, elapsed=5, frames=1, next_in=0.3, interval=5)
    assert d["next"] == "next shot now"
    assert d["frames"] == "1 frame"
    assert d["progress"] == pytest.approx(0.94)
    # no countdown known yet: nothing claimed, no progress line
    d = rb.describe(rb.RECORDING, frames=0, next_in=None)
    assert d["next"] == "" and d["progress"] is None and d["frames"] == "0 frames"


def test_long_intervals_count_down_in_minutes():
    assert rb.describe(rb.RECORDING, next_in=125, interval=300)["next"] == "next shot in 2m 05s"
    assert rb.fmt_wait(59.4) == "59s"


def test_reconnecting_stops_promising_shots():
    d = rb.describe(rb.RECONNECTING, elapsed=60, frames=40, next_in=0.0, interval=10)
    assert d["warn"]
    assert d["title"] == "camera dropped"
    assert "reconnecting" in d["detail"] and "shots resume" in d["detail"]
    assert d["next"] == "" and d["progress"] is None
    assert d["frames"] == "40 frames" and d["elapsed"] == "1:00"


def test_any_status_but_live_is_trouble():
    assert rb.state_for("live") == rb.RECORDING
    for s in ("reconnecting", "connecting", "no-camera", "idle"):
        assert rb.state_for(s) == rb.RECONNECTING


def test_long_elapsed_formatting():
    assert rb.fmt_elapsed(0) == "0:00"
    assert rb.fmt_elapsed(59.9) == "0:59"
    assert rb.fmt_elapsed(3600) == "1:00:00"
    assert rb.fmt_elapsed(3723) == "1:02:03"
    assert rb.fmt_elapsed(26 * 3600 + 5) == "26:00:05"
    assert rb.fmt_elapsed(-3) == "0:00"


def test_bar_follows_the_session(tmp_path, monkeypatch):
    monkeypatch.setenv("XDG_CONFIG_HOME", str(tmp_path / "cfg"))
    monkeypatch.setenv("REWND_NO_UPDATE_CHECK", "1")
    from rewnd import APP_NAME, camera, config
    monkeypatch.setattr(camera, "FAKE", True)
    monkeypatch.setattr(config, "CONFIG_PATH", tmp_path / "cfg" / "config.json")
    from PySide6.QtWidgets import QApplication, QDialog
    app = QApplication.instance() or QApplication([])
    from rewnd.ui import main_window, theme
    theme.apply("black", theme.DEFAULT_ACCENT)
    theme.load_fonts()
    app.setStyleSheet(theme.stylesheet())

    cfg = config.defaults()
    cfg["capture"]["output_root"] = str(tmp_path / "out")
    cfg["capture"]["interval"] = 0.5
    cfg["capture"]["auto_export"] = False
    cfg["ui"]["check_updates"] = False
    w = main_window.MainWindow(cfg)
    w.show()

    def wait(cond, secs):
        end = time.time() + secs
        while time.time() < end and not cond():
            app.processEvents()
            time.sleep(0.02)
        return cond()

    bar = w.rec_bar
    try:
        assert wait(lambda: w.engine.status == "live", 10)
        assert not bar.isVisible() and w.windowTitle() == APP_NAME

        w.start_recording()
        app.processEvents()
        assert w.windowTitle() == f"{APP_NAME} · recording"
        assert not bar.isVisible(), "the record page already shows all of this"
        assert not bar.timer.isActive(), "no polling while the bar is hidden"

        w.go(1)
        app.processEvents()
        assert bar.isVisible() and bar.timer.isActive()
        assert bar.title.text() == "recording" and bar.objectName() == "RecordingBar"
        assert wait(lambda: w.engine.shot_count >= 2, 10)
        assert wait(lambda: bar.frames.text() == f"{w.engine.shot_count} frames", 2)
        assert bar.next.text().startswith("next shot")
        n = w.engine.shot_count
        assert wait(lambda: w.engine.shot_count > n, 5)
        assert wait(lambda: bar.frames.text() == f"{w.engine.shot_count} frames", 2)

        # the library marks the live session and won't delete or rename it
        assert w.library.flow.count() == 1
        card = w.library.flow.itemAt(0).widget()
        assert card.live and card.live_badge.text().endswith("recording")
        assert not card.delete_action.isEnabled() and not card.rename_action.isEnabled()

        # camera trouble: warning state, no countdown
        bar.set_state(rb.state_for("reconnecting"), 30, 4, 0.0, 0.5)
        assert bar.objectName() == "RecordingBarWarn" and bar.title.text() == "camera dropped"
        assert bar.next.isHidden() and bar.progress.isHidden() and not bar.detail.isHidden()
        bar.refresh()   # the engine is live, so the next poll puts it back
        assert bar.objectName() == "RecordingBar" and not bar.next.isHidden()

        # "back to live view" goes to the record page and the bar steps aside
        bar.back_btn.click()
        app.processEvents()
        assert w.stack.currentIndex() == 0 and not bar.isVisible() and not bar.timer.isActive()

        # an export dialog opened mid-recording says so, and capture carries on behind it
        seen = {}

        class FakeExec(main_window.ExportDialog):
            def exec(self):
                seen["title"] = self.windowTitle()
                self.setModal(True)
                self.show()
                seen["modal"] = QApplication.activeModalWidget() is self
                before = w.engine.shot_count
                seen["advanced"] = wait(lambda: w.engine.shot_count >= before + 2, 10)
                self.reject()
                return QDialog.Rejected
        monkeypatch.setattr(main_window, "ExportDialog", FakeExec)
        w.open_export(w.session)
        assert seen["title"].endswith(" · still recording")
        assert seen["modal"] and seen["advanced"]
        assert w._export_dlg is None

        # stop from the bar ends the session through the usual path
        w.go(1)
        app.processEvents()
        assert bar.isVisible()
        path = w.session.path
        bar.stop_btn.click()
        app.processEvents()
        assert w.session is None and not w.engine.recording()
        assert not bar.isVisible()
        assert w.windowTitle() == APP_NAME
        from rewnd.session import Session
        assert Session.open(path).meta["ended"]
        # library rebuilt: badge gone, delete back, final frame count shown
        assert w.library.live is None
        card = w.library.flow.itemAt(0).widget()
        assert not card.live and not hasattr(card, "live_badge")
        assert card.delete_action.isEnabled()
    finally:
        if w.session is not None:
            w.stop_recording()
        w.close()


def test_export_title_clears_when_recording_stops(tmp_path, monkeypatch):
    """Auto-stop can end the recording while the export dialog is open; its title shouldn't lie."""
    from PySide6.QtWidgets import QApplication, QDialog
    app = QApplication.instance() or QApplication([])  # noqa: F841
    from rewnd.ui.main_window import MainWindow
    d = QDialog()
    d.setWindowTitle("rewnd · export · x")

    class Stub:
        STILL_RECORDING = MainWindow.STILL_RECORDING
        session = object()
    MainWindow._title_export(Stub, d)
    MainWindow._title_export(Stub, d)
    assert d.windowTitle() == "rewnd · export · x · still recording"
    Stub.session = None
    MainWindow._title_export(Stub, d)
    assert d.windowTitle() == "rewnd · export · x"
