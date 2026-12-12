"""The recording bar: a strip under the top bar that says rewnd is still recording while you're
off the record page (in the library, say). The record page shows all of this itself, so the bar
only appears elsewhere.

What it shows is worked out by describe(), which has no Qt in it, so the wording is testable on
its own. States are plain strings with one entry point, RecordingBar.set_state(), so a "paused"
state (iOS pauses the camera when the app goes to the background; desktop has no pause yet) can be
added later as one more constant and one more branch.
"""

import time

from PySide6.QtCore import Qt, QTimer, Signal
from PySide6.QtWidgets import QFrame, QHBoxLayout, QProgressBar, QPushButton

from rewnd.ui import theme
from rewnd.ui.widgets import label

RECORDING = "recording"         # camera live, shots landing on schedule
RECONNECTING = "reconnecting"   # session still open but the camera dropped; shots resume when it's back
STATES = (RECORDING, RECONNECTING)

TICK_MS = 200      # smooth enough for the progress line; the dot blinks every BLINK_TICKS of these
BLINK_TICKS = 3    # 600 ms, the same rhythm as the record page's "rec" pill


def state_for(engine_status):
    """Bar state for a CaptureEngine status while a session is open. Anything but "live"
    (reconnecting, connecting between retries, no-camera) means no shots are being taken."""
    return RECORDING if engine_status == "live" else RECONNECTING


def fmt_elapsed(sec):
    """'4:07' under an hour, '1:02:03' after, '26:00:00' for a day-long session."""
    sec = int(max(0, sec))
    h, rem = divmod(sec, 3600)
    m, s = divmod(rem, 60)
    return f"{h}:{m:02d}:{s:02d}" if h else f"{m}:{s:02d}"


def fmt_wait(sec):
    """Countdown to the next shot: '4s', or '2m 05s' for long intervals."""
    sec = int(round(max(0.0, sec)))
    if sec < 60:
        return f"{sec}s"
    m, s = divmod(sec, 60)
    return f"{m}m {s:02d}s"


def describe(state, elapsed=0.0, frames=0, next_in=None, interval=1.0):
    """Everything the bar shows, as plain values.

    Returns a dict: title, detail (the warning line, empty when all is well), elapsed, frames,
    next (countdown text, empty when no shot is coming), progress (0..1 toward the next shot, or
    None to hide the line) and warn (draw in the warning colour).
    """
    out = dict(title="recording", detail="", elapsed=fmt_elapsed(elapsed),
               frames=f"{frames} frame{'' if frames == 1 else 's'}", next="", progress=None, warn=False)
    if state == RECONNECTING:
        # Same words as the record page and the "camera dropped" toast. No countdown: the engine
        # keeps pushing next_shot forward while the camera is gone, and nothing will land.
        out.update(title="camera dropped", detail="reconnecting · shots resume as soon as it's back",
                   warn=True)
        return out
    if next_in is not None:
        out["next"] = "next shot now" if next_in < 1 else f"next shot in {fmt_wait(next_in)}"
        out["progress"] = 1.0 - min(1.0, max(0.0, next_in) / max(0.1, float(interval)))
    return out


class RecordingBar(QFrame):
    """Owned by MainWindow, between the top bar and the pages. MainWindow decides when it is
    shown; while shown, it polls the engine itself, and its timer only runs while it is visible."""

    open_live = Signal()      # "back to live view", or a click anywhere else on the bar
    stop_clicked = Signal()

    def __init__(self, engine, parent=None):
        super().__init__(parent)
        self.engine = engine
        self.state = RECORDING
        self.setObjectName("RecordingBar")
        self.setFixedHeight(40)
        self.setCursor(Qt.PointingHandCursor)
        self.setToolTip("rewnd is still recording. Click to go back to the live view.")
        h = QHBoxLayout(self)
        h.setContentsMargins(20, 0, 20, 0)
        h.setSpacing(12)
        self.dot = label("●")
        h.addWidget(self.dot)
        self.title = label("recording", "RecBarTitle")
        h.addWidget(self.title)
        self.elapsed = label("", "Mono")
        self.frames = label("", "Mono")
        self.next = label("", "Mono")
        self.detail = label("", "RecBarWarn")
        self.progress = QProgressBar()
        self.progress.setObjectName("RecBarProgress")
        self.progress.setRange(0, 1000)
        self.progress.setFixedSize(90, 3)
        self.progress.setTextVisible(False)
        self.seps = []
        for w in (self.elapsed, self.frames, self.next):
            sep = label("·", "RecBarSep")
            self.seps.append(sep)
            h.addWidget(sep)
            h.addWidget(w)
        h.addWidget(self.progress)
        h.addWidget(self.detail)
        h.addStretch(1)
        self.back_btn = QPushButton("back to live view")
        self.back_btn.setObjectName("RecBarButton")
        self.back_btn.clicked.connect(self.open_live)
        h.addWidget(self.back_btn)
        self.stop_btn = QPushButton("stop")
        self.stop_btn.setObjectName("RecBarButton")
        self.stop_btn.setToolTip("Stop recording. Same as the record button: the frames are kept, "
                                 "and the video is made if that's switched on.")
        self.stop_btn.clicked.connect(self.stop_clicked)
        h.addWidget(self.stop_btn)
        for b in (self.back_btn, self.stop_btn):
            b.setCursor(Qt.PointingHandCursor)

        self._ticks = 0
        self._dot_on = True
        self.timer = QTimer(self)
        self.timer.timeout.connect(self.refresh)
        self.hide()

    # ---------- state ----------

    def set_state(self, state, elapsed=0.0, frames=0, next_in=None, interval=1.0):
        """The one way in: show `state` (one of STATES) with these numbers."""
        self.state = state if state in STATES else RECONNECTING
        d = describe(self.state, elapsed, frames, next_in, interval)
        self._restyle(self, "RecordingBarWarn" if d["warn"] else "RecordingBar")
        self._restyle(self.title, "RecBarTitleWarn" if d["warn"] else "RecBarTitle")
        self.title.setText(d["title"])
        self.elapsed.setText(d["elapsed"])
        self.frames.setText(d["frames"])
        self.next.setText(d["next"])
        self.next.setVisible(bool(d["next"]))
        self.seps[2].setVisible(bool(d["next"]))
        self.progress.setVisible(d["progress"] is not None)
        if d["progress"] is not None:
            self.progress.setValue(int(d["progress"] * 1000))
        self.detail.setText(d["detail"])
        self.detail.setVisible(bool(d["detail"]))
        self._paint_dot()

    def refresh(self):
        """Read the engine and show what it's doing. Called by the timer and on shots/status."""
        s = self.engine.session
        if s is None:
            return
        self._ticks += 1
        if self._ticks % BLINK_TICKS == 0:
            self._dot_on = not self._dot_on
        started = self.engine.run_started or time.time()   # this run, not the session: see continue
        self.set_state(state_for(self.engine.status), time.time() - started, self.engine.shot_count,
                       self.engine.seconds_to_next(), self.engine.interval)

    def retheme(self):
        self._paint_dot()

    def _paint_dot(self):
        colour = theme.WARN if self.state == RECONNECTING else theme.ACCENT
        self.dot.setStyleSheet(f"color: {colour if self._dot_on else 'transparent'}; font-size: 9px;")

    @staticmethod
    def _restyle(w, name):
        if w.objectName() != name:
            w.setObjectName(name)
            w.style().unpolish(w)
            w.style().polish(w)

    # ---------- Qt ----------

    def showEvent(self, e):
        super().showEvent(e)
        self._dot_on = True
        self.refresh()
        self.timer.start(TICK_MS)

    def hideEvent(self, e):
        super().hideEvent(e)
        self.timer.stop()

    def mouseReleaseEvent(self, e):
        # The buttons take their own clicks; a click anywhere else on the bar goes to the live view.
        if e.button() == Qt.LeftButton and self.rect().contains(e.position().toPoint()):
            self.open_live.emit()
        super().mouseReleaseEvent(e)
