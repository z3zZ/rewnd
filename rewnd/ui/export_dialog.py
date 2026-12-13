"""Export dialog: scrub through a session with the final look, tweak, render."""

import copy
import threading

import cv2
from PySide6.QtCore import QObject, Qt, QThread, QTimer, Signal, Slot
from PySide6.QtWidgets import (QAbstractSpinBox, QApplication, QComboBox, QDialog, QFrame, QHBoxLayout,
                               QLineEdit, QProgressBar, QPushButton, QScrollArea, QSlider, QVBoxLayout,
                               QWidget)

from rewnd import edit as frame_edit
from rewnd import exporter, imaging
from rewnd.platform_utils import open_path, reveal
from rewnd.session import FRAME_RE, frame_number
from rewnd.ui import forms, theme
from rewnd.ui.edit_panel import EditSection, TrimPreview, TrimStrip
from rewnd.ui.widgets import GlassBackdrop, cv_to_qimage, label


class ExportJob(QObject):
    progress = Signal(int, int)
    done = Signal(str)
    failed = Signal(str)

    def __init__(self, session, look, exp, ov):
        super().__init__()
        self.session = session
        self.look, self.exp, self.ov = copy.deepcopy(look), copy.deepcopy(exp), copy.deepcopy(ov)
        self.cancel = threading.Event()
        self.thread = QThread()
        self.moveToThread(self.thread)
        self.thread.started.connect(self.run)

    def start(self):
        self.thread.start()

    def run(self):
        try:
            out = exporter.export(self.session, self.look, self.exp, self.ov,
                                  progress=lambda d, t: self.progress.emit(d, t), cancel=self.cancel)
            self.done.emit(str(out))
        except exporter.ExportCancelled:
            self.failed.emit("cancelled")
        except Exception as e:  # surfaced to the user
            self.failed.emit(str(e))
        finally:
            self.thread.quit()


_LIVE = set()   # jobs whose worker thread may still be running; see _hold


def _hold(job):
    """Keep a job, and the QThread it owns, alive until that thread has really ended.

    A job announces "done" from inside its thread a moment before the thread stops. The window that
    was waiting usually lets go of the job right then, and if that was the last reference Qt destroys
    a QThread that is still running, which aborts the whole app ("QThread: Destroyed while thread is
    still running"). Holding the job here until its thread has finished closes that gap, whatever the
    window does with its own reference.
    """
    for j in [j for j in _LIVE if j.thread.isFinished()]:
        _LIVE.discard(j)
    _LIVE.add(job)


class Relay(QObject):
    """Lives on the UI thread. Job signals connected to its slots are queued onto the UI thread,
    so handlers can safely touch widgets (plain lambdas would run on the worker thread)."""

    def __init__(self, job, on_progress=None, on_done=None, on_failed=None, on_finished=None, parent=None):
        super().__init__(parent)
        self._p, self._d, self._f, self._fin = on_progress, on_done, on_failed, on_finished
        self._job = job
        _hold(job)
        job.progress.connect(self.progress)
        job.done.connect(self.done)
        job.failed.connect(self.failed)
        job.thread.finished.connect(self.finished)

    @Slot(int, int)
    def progress(self, d, t):
        if self._p:
            self._p(d, t)

    @Slot(str)
    def done(self, path):
        if self._d:
            self._d(path)

    @Slot(str)
    def failed(self, msg):
        if self._f:
            self._f(msg)

    @Slot()
    def finished(self):
        job, self._job = self._job, None
        if job is not None:
            job.thread.wait(5000)   # "finished" is announced just before the thread has fully ended
            _LIVE.discard(job)
        if self._fin:
            self._fin()


class ExportDialog(QDialog):
    saved_defaults = Signal(dict, dict, dict)

    def __init__(self, session, defaults, accent, parent=None):
        super().__init__(parent)
        self.setWindowTitle(f"rewnd · export · {session.title.lower()}")
        self.resize(1180, 760)
        theme.style_titlebar(self)
        self.session = session
        self.accent = accent
        m = session.meta
        self.look = copy.deepcopy(m.get("look") or defaults["look"])
        self.exp = copy.deepcopy(m.get("export") or defaults["export"])
        self.ov = copy.deepcopy(m.get("overlay") or defaults["overlay"])
        self.frames = session.frames()   # a snapshot: a session can still be recording
        self.stamps = session.timestamps()
        self.evs = session.frame_ev()
        self.t0 = min(self.stamps.values()) if self.stamps else None
        self.job = None
        self._raw_cache = {}
        # Trim and cuts (rewnd/edit.py). Per session: saved into session.json, never into defaults.
        self.numbers = [frame_number(p) for p in self.frames]
        known = [n for n in self.numbers if n is not None]
        self.first_num, self.last_num = (known[0], known[-1]) if known else (None, None)
        self.edit = session.edit()
        self._saved_edit = copy.deepcopy(self.edit)
        self.mark = None          # frame number where a cut is waiting for its end
        self.mask = [True] * len(self.frames)
        self.kept = len(self.frames)

        outer = QVBoxLayout(self)
        outer.setContentsMargins(0, 0, 0, 0)
        self.backdrop = GlassBackdrop()
        outer.addWidget(self.backdrop)
        root = QHBoxLayout(self.backdrop)
        root.setContentsMargins(22, 20, 18, 20)
        root.setSpacing(16)

        left = QVBoxLayout()
        left.setSpacing(10)
        left.addWidget(label(session.title.lower(), "H1"))
        self.meta_label = label("", "Mono")
        left.addWidget(self.meta_label)
        self.preview = TrimPreview()
        self.preview.set_message("no frames in this session")
        left.addWidget(self.preview, 1)
        scrub = QHBoxLayout()
        track = QVBoxLayout()
        track.setSpacing(2)
        self.scrub = QSlider(Qt.Horizontal)
        self.scrub.setRange(0, max(0, len(self.frames) - 1))
        self.scrub.setValue(max(0, len(self.frames) - 1))
        self.scrub.valueChanged.connect(self._scrubbed)
        self.strip = TrimStrip()
        self.strip.seek.connect(self.scrub.setValue)
        track.addWidget(self.scrub)
        track.addWidget(self.strip)
        self.frame_label = label("", "Mono")
        scrub.addLayout(track, 1)
        scrub.addWidget(self.frame_label)
        left.addLayout(scrub)

        foot = QFrame()
        foot.setObjectName("Glass")
        fl = QVBoxLayout(foot)
        fl.setContentsMargins(16, 12, 16, 12)
        fl.setSpacing(10)
        row = QHBoxLayout()
        self.summary = label("", "Mono")
        row.addWidget(self.summary, 1)
        self.defaults_btn = QPushButton("use as my defaults")
        self.defaults_btn.setObjectName("Ghost")
        self.defaults_btn.clicked.connect(self._save_defaults)
        row.addWidget(self.defaults_btn)
        self.export_btn = QPushButton("export video")
        self.export_btn.setObjectName("Primary")
        self.export_btn.clicked.connect(self._export)
        row.addWidget(self.export_btn)
        fl.addLayout(row)
        self.bar = QProgressBar()
        self.bar.setRange(0, 1000)
        self.bar.setFixedHeight(6)
        self.bar.hide()
        fl.addWidget(self.bar)
        self.result_row = QHBoxLayout()
        self.result_label = label("", "Mono")
        self.result_label.hide()
        self.result_row.addWidget(self.result_label, 1)
        self.play_btn = QPushButton("play")
        self.show_btn = QPushButton("show in folder")
        self.play_btn.hide()
        self.show_btn.hide()
        self.result_row.addWidget(self.play_btn)
        self.result_row.addWidget(self.show_btn)
        fl.addLayout(self.result_row)
        left.addWidget(foot)
        root.addLayout(left, 1)

        scroll = QScrollArea()
        scroll.setWidgetResizable(True)
        scroll.setFrameShape(QFrame.NoFrame)
        panel = QWidget()
        panel.setObjectName("Panel")
        pl = QVBoxLayout(panel)
        pl.setContentsMargins(18, 2, 14, 18)
        pl.setSpacing(0)
        pl.addWidget(forms.framing_section(self.exp, self._changed, accent))
        self.edit_section = EditSection(expanded=False)
        es = self.edit_section
        es.start_here.connect(self.start_here)
        es.end_here.connect(self.end_here)
        es.cut_from.connect(self.cut_from_here)
        es.cut_to.connect(self.cut_to_here)
        es.cuts_typed.connect(lambda cuts: self._set_edit(frame_edit.with_cuts(self.edit, cuts)))
        es.clear_start.connect(lambda: self._set_edit(frame_edit.with_start(self.edit, None)))
        es.clear_end.connect(lambda: self._set_edit(frame_edit.with_end(self.edit, None)))
        es.remove_cut.connect(lambda i: self._set_edit(frame_edit.without_cut(self.edit, i)))
        es.restore.connect(self.restore_all)
        es.seek_frame.connect(self.seek_frame)
        pl.addWidget(es)
        pl.addWidget(forms.overlay_section(self.ov, self._changed, accent, expanded=False))
        pl.addWidget(forms.look_section(self.look, self._changed, accent, expanded=False))
        pl.addStretch(1)
        scroll.setWidget(panel)
        side = QFrame()
        side.setObjectName("SidePanel")
        side.setFixedWidth(368)
        sl = QVBoxLayout(side)
        sl.setContentsMargins(0, 0, 0, 0)
        sl.addWidget(scroll)
        root.addWidget(side)

        self._debounce = QTimer(self)
        self._debounce.setSingleShot(True)
        self._debounce.timeout.connect(self._render)
        self._set_edit(self.edit, render=False)
        self.scrub.setFocus()   # so the arrow keys step through frames straight away
        from rewnd.ui.library_page import human_duration
        self.meta_label.setText(f"{len(self.frames)} frames · {human_duration(session.recorded_seconds())} recorded")
        self.meta_label.setToolTip(str(session.path))

    def _changed(self):
        self.summary.setText(exporter.describe(self.kept, self.exp, removed=len(self.frames) - self.kept))
        self._debounce.start(60)

    # ---------- trim and cuts ----------

    def _num(self, i=None):
        """Frame number at a list index (the scrubber's by default)."""
        i = self.scrub.value() if i is None else i
        return self.numbers[i] if 0 <= i < len(self.numbers) else None

    def _set_edit(self, edit, render=True):
        """Take a new edit and bring everything that shows it up to date. Cheap even at 10,000+
        frames: one pass over the snapshot's numbers, no folder listing, no per-frame widgets."""
        self.edit = frame_edit.normalise(edit)
        self.mask = frame_edit.kept_mask(self.numbers, self.edit)
        self.kept = sum(self.mask)
        # The exported stopwatch counts from the first kept frame, so the preview's does too.
        kept_stamps = (self.stamps.get(n) for n, k in zip(self.numbers, self.mask) if k and n is not None)
        self.t0 = next((t for t in kept_stamps if t is not None), None)
        if self.t0 is None and self.stamps:
            self.t0 = min(self.stamps.values())
        self._sync_edit()
        self._changed()
        if render:
            self._render()

    def _sync_edit(self):
        from rewnd.ui.library_page import human_duration
        total = len(self.frames)
        if not total:
            readout = "no frames yet"
        elif self.kept == total:
            readout = f"keeping all {total:,} frames"
        else:
            secs = frame_edit.kept_seconds(self.numbers, self.stamps, self.mask)
            readout = f"keeping {self.kept:,} of {total:,} frames · {human_duration(secs)} recorded"
        warn = "every frame is removed. put some back to export." if total and not self.kept else ""
        self.edit_section.refresh(self.edit, readout, warn, self.mark, self.last_num)
        self.strip.set_state(total, frame_edit.runs(self.mask), self.scrub.value(), self._mark_index())
        if self.job is None:
            self.export_btn.setEnabled(self.kept > 0)

    def _mark_index(self):
        if self.mark is None:
            return None
        try:
            return self.numbers.index(self.mark)
        except ValueError:
            return None

    def _scrubbed(self, _):
        self.strip.set_state(len(self.frames), self.strip.removed, self.scrub.value(), self._mark_index())
        self._render()

    def start_here(self):
        n = self._num()
        if n is not None:
            self._set_edit(frame_edit.with_start(self.edit, None if n == self.first_num else n))

    def end_here(self):
        # The last frame means "through the end", so a session that is still recording keeps
        # the frames it captures after this dialog opened.
        n = self._num()
        if n is not None:
            self._set_edit(frame_edit.with_end(self.edit, None if n == self.last_num else n))

    def cut_from_here(self):
        self.mark = self._num()
        self._sync_edit()

    def cut_to_here(self):
        n = self._num()
        if self.mark is None or n is None:
            return
        a, b = sorted((self.mark, n))
        self.mark = None
        self._set_edit(frame_edit.with_cut(self.edit, a, b))

    def toggle_cut_mark(self):
        if self.mark is None:
            self.cut_from_here()
        else:
            self.cut_to_here()

    def restore_all(self):
        self.mark = None
        self._set_edit(frame_edit.empty())

    def seek_frame(self, n):
        """Scrub to frame number n, or the nearest frame after it."""
        from bisect import bisect_left
        known = [(m, i) for i, m in enumerate(self.numbers) if m is not None]
        j = min(bisect_left([m for m, _ in known], n), len(known) - 1)
        if known:
            self.scrub.setValue(known[j][1])

    def step(self, d):
        self.scrub.setValue(max(0, min(self.scrub.maximum(), self.scrub.value() + d)))

    def keyPressEvent(self, e):
        # Typing in a field or spin box keeps its keys; they never reach here as shortcuts.
        if isinstance(QApplication.focusWidget(), (QLineEdit, QAbstractSpinBox, QComboBox)) or e.modifiers() & (
                Qt.ControlModifier | Qt.AltModifier | Qt.MetaModifier):
            super().keyPressEvent(e)
            return
        act = {Qt.Key_I: self.start_here, Qt.Key_O: self.end_here, Qt.Key_X: self.toggle_cut_mark,
               Qt.Key_Left: lambda: self.step(-1), Qt.Key_Right: lambda: self.step(1)}.get(e.key())
        if act is None or not self.frames:
            super().keyPressEvent(e)
            return
        act()
        e.accept()

    def _save_edit(self):
        """Write the edit into session.json if it changed since it was last saved. Only the edit key
        is written, over what's on disk, so a recording session's other details are left alone."""
        if self.edit == self._saved_edit:
            return
        try:
            self.session.update_meta(edit=copy.deepcopy(self.edit))
            self._saved_edit = copy.deepcopy(self.edit)
        except Exception:
            pass

    def _raw(self, i):
        if i not in self._raw_cache:
            img = cv2.imread(str(self.frames[i]))
            if img is not None:
                h, w = img.shape[:2]
                k = 1080 / min(w, h)
                if k < 1:
                    img = cv2.resize(img, (int(w * k), int(h * k)), interpolation=cv2.INTER_AREA)
            if len(self._raw_cache) > 24:
                self._raw_cache.pop(next(iter(self._raw_cache)))
            self._raw_cache[i] = img
        return self._raw_cache[i]

    def _render(self):
        if not self.frames:
            return
        i = self.scrub.value()
        raw = self._raw(i)
        if raw is None:
            return
        m = FRAME_RE.search(self.frames[i].name)
        ts = self.stamps.get(int(m.group(1))) if m else None
        elapsed = max(0.0, ts - self.t0) if (ts and self.t0) else 0.0
        ev = self.evs.get(int(m.group(1)), 0.0) if m else 0.0
        img = imaging.render(raw, self.look, self.exp, self.ov, elapsed=elapsed,
                             wall=imaging.wall_time(ts), size=self._preview_size(), ev=ev)
        self.preview.set_image(cv_to_qimage(img))
        self.preview.set_removed(not self.mask[i])
        n = self._num(i)
        if n is not None and self.last_num is not None:
            self.frame_label.setText(f"{n} / {self.last_num}")
        else:
            self.frame_label.setText(f"{i + 1} / {len(self.frames)}")

    def _preview_size(self):
        dpr = self.preview.devicePixelRatioF() or 1.0
        short = min(self.preview.width(), self.preview.height()) * dpr
        return int(max(360, min(1080, short)))

    def resizeEvent(self, e):
        super().resizeEvent(e)
        self._debounce.start(60)

    def _save_defaults(self):
        self.saved_defaults.emit(copy.deepcopy(self.look), copy.deepcopy(self.exp), copy.deepcopy(self.ov))
        self.defaults_btn.setText("saved as defaults ✓")
        QTimer.singleShot(1800, lambda: self.defaults_btn.setText("use as my defaults"))

    def _export(self):
        if self.job is not None:
            self.job.cancel.set()
            return
        if self.frames and not self.kept:
            self.result_label.setText("every frame is removed. put some back to export.")
            self.result_label.show()
            return
        keys = dict(look=copy.deepcopy(self.look), export=copy.deepcopy(self.exp), overlay=copy.deepcopy(self.ov))
        if self.edit != self._saved_edit or not frame_edit.is_empty(self.edit) or "edit" in self.session.meta:
            keys["edit"] = copy.deepcopy(self.edit)
        try:
            self.session.update_meta(**keys)   # only the keys this dialog owns; the rest stay as on disk
            self._saved_edit = copy.deepcopy(self.edit)
        except Exception:
            self.session.meta.update(keys)    # the export still uses them, even if the disk said no
        self.job = ExportJob(self.session, self.look, self.exp, self.ov)
        self.relay = Relay(self.job, on_progress=lambda d, t: self.bar.setValue(int(1000 * d / max(1, t))),
                           on_done=self._done, on_failed=self._failed, parent=self)
        self.bar.setValue(0)
        self.bar.show()
        self.play_btn.hide()
        self.show_btn.hide()
        self.result_label.setText("rendering…")
        self.result_label.show()
        self.export_btn.setText("cancel")
        self.export_btn.setObjectName("")
        self.export_btn.setStyle(self.export_btn.style())
        self.job.start()

    def _reset_button(self):
        self.job = None
        self.export_btn.setText("export video")
        self.export_btn.setObjectName("Primary")
        self.export_btn.setStyle(self.export_btn.style())
        self.export_btn.setEnabled(self.kept > 0)

    def _done(self, path):
        self._reset_button()
        self.bar.setValue(1000)
        self.result_label.setText(f"saved {path.rsplit('/', 1)[-1].rsplit(chr(92), 1)[-1]}")
        for b in (self.play_btn, self.show_btn):
            try:
                b.clicked.disconnect()
            except Exception:
                pass
        self.play_btn.clicked.connect(lambda: open_path(path))
        self.show_btn.clicked.connect(lambda: reveal(path))
        self.play_btn.show()
        self.show_btn.show()

    def _failed(self, msg):
        self._reset_button()
        self.bar.hide()
        self.result_label.setText("export cancelled." if msg == "cancelled" else f"export failed: {msg}")

    def done(self, r):
        # Escape and the window's close button both end here (closeEvent alone misses Escape).
        self._save_edit()
        super().done(r)

    def closeEvent(self, e):
        if self.job is not None:
            self.job.cancel.set()
            self.job.thread.wait(3000)
        self._save_edit()
        super().closeEvent(e)
