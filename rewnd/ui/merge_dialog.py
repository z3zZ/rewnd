"""Merge dialog: review the sessions, copy them into one, then ask about the originals.

Three steps in one window. Review shows what will happen and what to expect in the video. Working
copies on a worker thread (the ExportJob pattern), so recording carries on. Done asks whether to move
the originals to the Recycle Bin / Trash; keeping them is the default, Enter and Escape both keep them,
and the button that moves them only wakes up after a three-second countdown.
"""

import threading
from datetime import datetime

from PySide6.QtCore import QObject, Qt, QThread, QTimer, Signal
from PySide6.QtWidgets import (QDialog, QFrame, QGridLayout, QHBoxLayout, QLineEdit, QProgressBar, QPushButton,
                               QScrollArea, QStackedLayout, QVBoxLayout, QWidget)

from rewnd import merge
from rewnd.ui import theme
from rewnd.ui.export_dialog import Relay
from rewnd.ui.widgets import GlassBackdrop, hline, label

COUNTDOWN = 3   # seconds the "move originals" button stays asleep


class MergeJob(QObject):
    progress = Signal(int, int)
    done = Signal(str)
    failed = Signal(str)

    def __init__(self, sessions, root, title):
        super().__init__()
        self.sessions, self.root, self.title = list(sessions), root, title
        self.result = None
        self.cancel = threading.Event()
        self.thread = QThread()
        self.moveToThread(self.thread)
        self.thread.started.connect(self.run)

    def start(self):
        self.thread.start()

    def run(self):
        try:
            merge.cleanup_stale(self.root)   # leftovers of a merge that crashed, a day or more ago
            self.result = merge.merge_sessions(self.sessions, self.root, title=self.title,
                                               progress=lambda d, t: self.progress.emit(d, t), cancel=self.cancel)
            self.done.emit(str(self.result.path))
        except merge.MergeCancelled:
            self.failed.emit("cancelled")
        except Exception as e:  # surfaced to the user
            self.failed.emit(str(e) or e.__class__.__name__)
        finally:
            self.thread.quit()


class SlowButton(QPushButton):
    """Never pressed by Enter or Return, whatever has focus: those always mean the default button."""

    def keyPressEvent(self, e):
        if e.key() in (Qt.Key_Return, Qt.Key_Enter):
            e.ignore()
            return
        super().keyPressEvent(e)


def when(first, last):
    """'tue 14 nov 22:14–23:40', or both days when it crosses midnight."""
    if first is None:
        return "—"
    a = datetime.fromtimestamp(first)
    b = datetime.fromtimestamp(last if last is not None else first)
    if a.date() == b.date():
        return f"{a:%a %d %b %H:%M}–{b:%H:%M}".lower()
    return f"{a:%a %d %b %H:%M} – {b:%a %d %b %H:%M}".lower()


def plural(n, word):
    return f"{n:,} {word}{'' if n == 1 else 's'}"


class MergeDialog(QDialog):
    merged = Signal(object)

    def __init__(self, sessions, root, is_live=None, parent=None):
        super().__init__(parent)
        self.setWindowTitle("rewnd · merge sessions")
        theme.style_titlebar(self)
        self.root = root
        self.is_live = is_live
        if is_live is not None:
            sessions = [s for s in sessions if not is_live(s)]   # never a source while it records
        self.plan = merge.plan_merge(sessions, root)
        self.sources = [r["session"] for r in self.plan["sessions"]]
        self.job = None
        self.result = None
        self.state = "review"
        self._left = 0
        self.setMinimumWidth(600)

        outer = QVBoxLayout(self)
        outer.setContentsMargins(0, 0, 0, 0)
        self.backdrop = GlassBackdrop()
        outer.addWidget(self.backdrop)
        body = QVBoxLayout(self.backdrop)
        body.setContentsMargins(22, 20, 22, 20)
        self.stack = QStackedLayout()
        body.addLayout(self.stack)
        self.stack.addWidget(self._review_page())
        self.stack.addWidget(self._working_page())
        self.stack.addWidget(self._done_page())

        self._timer = QTimer(self)
        self._timer.setInterval(1000)
        self._timer.timeout.connect(self._tick)
        self.merge_btn.setFocus()

    # ---------- review ----------

    def _review_page(self):
        p = self.plan
        page = QWidget()
        v = QVBoxLayout(page)
        v.setContentsMargins(0, 0, 0, 0)
        v.setSpacing(12)
        v.addWidget(label("merge sessions", "H1"))
        intro = label("joins these into one new session, in the order they were shot.", "Muted")
        v.addWidget(intro)

        box = QFrame()
        box.setObjectName("Glass")
        grid = QGridLayout(box)
        grid.setContentsMargins(14, 12, 14, 12)
        grid.setHorizontalSpacing(16)
        grid.setVerticalSpacing(8)
        for i, r in enumerate(p["sessions"]):
            name = label(r["session"].title.lower(), "H2")
            name.setToolTip(str(r["session"].path))
            grid.addWidget(name, i, 0)
            grid.addWidget(label(plural(r["frames"], "frame"), "Mono"), i, 1, Qt.AlignRight)
            grid.addWidget(label(when(r["first"], r["last"]), "Mono"), i, 2)
            grid.addWidget(label(merge.human_bytes(r["size"]), "Mono"), i, 3, Qt.AlignRight)
        n = len(p["sessions"])
        grid.addWidget(hline(), n, 0, 1, 4)
        grid.addWidget(label("together", "FieldLabel"), n + 1, 0)
        grid.addWidget(label(plural(p["frames"], "frame"), "Mono"), n + 1, 1, Qt.AlignRight)
        grid.addWidget(label(when(p["first"], p["last"]), "Mono"), n + 1, 2)
        grid.addWidget(label(merge.human_bytes(p["frame_bytes"]), "Mono"), n + 1, 3, Qt.AlignRight)
        grid.setColumnStretch(0, 1)
        if n > 6:   # a long list scrolls instead of growing the dialog off the screen
            scroll = QScrollArea()
            scroll.setWidgetResizable(True)
            scroll.setFrameShape(QFrame.NoFrame)
            scroll.setWidget(box)
            scroll.setFixedHeight(300)
            v.addWidget(scroll)
        else:
            v.addWidget(box)

        row = QHBoxLayout()
        row.addWidget(label("name", "FieldLabel"))
        self.name_edit = QLineEdit()
        first_title = (self.sources[0].meta.get("title") or "").strip()
        self.name_edit.setText(first_title)
        self.name_edit.setPlaceholderText("leave empty to name it by date")
        row.addWidget(self.name_edit, 1)
        v.addLayout(row)

        for w in p["warnings"]:
            lab = label(w, "Warn")
            lab.setWordWrap(True)
            v.addWidget(lab)

        free = p["free"]
        space = f"this needs {merge.human_bytes(p['bytes_needed'])} of free space"
        space += f" ({merge.human_bytes(free)} free)." if free is not None else "."
        self.copy_note = label(f"your original sessions are copied, not changed. {space}", "Muted")
        self.copy_note.setWordWrap(True)
        v.addWidget(self.copy_note)
        if p["videos"]:
            what = "the exported video inside them isn't" if p["videos"] == 1 else \
                f"the {p['videos']:,} exported videos inside them aren't"
            vid = label(f"{what} copied. export the merged session when it's done.", "Muted")
            vid.setWordWrap(True)
            v.addWidget(vid)
        self.review_status = label("", "Warn")
        self.review_status.setWordWrap(True)
        self.review_status.hide()
        v.addWidget(self.review_status)
        v.addStretch(1)

        buttons = QHBoxLayout()
        buttons.addStretch(1)
        self.review_cancel = QPushButton("cancel")
        self.review_cancel.setAutoDefault(False)
        self.review_cancel.clicked.connect(self.reject)
        buttons.addWidget(self.review_cancel)
        self.merge_btn = QPushButton("merge")
        self.merge_btn.setObjectName("Primary")
        self.merge_btn.setDefault(True)
        self.merge_btn.setEnabled(p["enough_space"])
        self.merge_btn.clicked.connect(self.start)
        buttons.addWidget(self.merge_btn)
        v.addLayout(buttons)
        return page

    # ---------- working ----------

    def _working_page(self):
        page = QWidget()
        v = QVBoxLayout(page)
        v.setContentsMargins(0, 0, 0, 0)
        v.setSpacing(12)
        v.addWidget(label("merging…", "H1"))
        self.work_label = label("", "Mono")
        v.addWidget(self.work_label)
        self.bar = QProgressBar()
        self.bar.setRange(0, 1000)
        self.bar.setFixedHeight(6)
        v.addWidget(self.bar)
        note = label("your original sessions are only read. you can keep recording while this runs.", "Muted")
        note.setWordWrap(True)
        v.addWidget(note)
        v.addStretch(1)
        row = QHBoxLayout()
        row.addStretch(1)
        self.work_cancel = QPushButton("cancel")
        self.work_cancel.clicked.connect(self.cancel_job)
        row.addWidget(self.work_cancel)
        v.addLayout(row)
        return page

    def start(self):
        if self.job is not None or not self.plan["enough_space"]:
            return
        self.state = "working"
        self.stack.setCurrentIndex(1)
        self.work_label.setText(f"copying {plural(self.plan['frames'], 'frame')}…")
        self.bar.setValue(0)
        self.work_cancel.setEnabled(True)
        self.work_cancel.setFocus()
        self.job = MergeJob(self.sources, self.root, self.name_edit.text())
        self.relay = Relay(self.job, on_progress=self._progress, on_done=self._done,
                           on_failed=self._failed, parent=self)
        self.job.start()

    def _progress(self, d, t):
        self.bar.setValue(int(1000 * d / max(1, t)))
        self.work_label.setText(f"copying frame {d:,} of {t:,}")

    def cancel_job(self):
        if self.job is not None:
            self.job.cancel.set()
            self.work_label.setText("cancelling…")
            self.work_cancel.setEnabled(False)

    def _stop_job(self):
        """Cancel a running merge and wait for it to clean up its half-made copy."""
        if self.job is not None and self.job.thread.isRunning():
            self.job.cancel.set()
            self.job.thread.wait(15000)

    def _failed(self, msg):
        self.job = None
        self.state = "review"
        self.stack.setCurrentIndex(0)
        if msg == "cancelled":
            text = "merge cancelled. nothing was changed."
        else:
            text = f"the merge didn't finish: {msg} nothing was changed, and your sessions are as they were."
        self.review_status.setText(text)
        self.review_status.show()
        self.merge_btn.setFocus()

    # ---------- done ----------

    def _done_page(self):
        page = QWidget()
        v = QVBoxLayout(page)
        v.setContentsMargins(0, 0, 0, 0)
        v.setSpacing(12)
        self.done_title = label("", "H1")
        self.done_title.setWordWrap(True)
        v.addWidget(self.done_title)
        self.done_notes = label("", "Muted")
        self.done_notes.setWordWrap(True)
        v.addWidget(self.done_notes)
        v.addWidget(hline())
        self.question = label("", "")
        self.question.setWordWrap(True)
        v.addWidget(self.question)
        self.result_label = label("", "Muted")
        self.result_label.setWordWrap(True)
        self.result_label.hide()
        v.addWidget(self.result_label)
        v.addStretch(1)
        row = QHBoxLayout()
        row.addStretch(1)
        self.trash_btn = SlowButton("")
        self.trash_btn.setObjectName("Danger")
        self.trash_btn.setAutoDefault(False)
        self.trash_btn.setDefault(False)
        self.trash_btn.clicked.connect(self.remove)
        row.addWidget(self.trash_btn)
        self.keep_btn = QPushButton("keep the originals")
        self.keep_btn.setObjectName("Primary")
        self.keep_btn.setDefault(True)
        self.keep_btn.clicked.connect(self.accept)
        row.addWidget(self.keep_btn)
        self.close_btn = QPushButton("done")
        self.close_btn.setObjectName("Primary")
        self.close_btn.clicked.connect(self.accept)
        self.close_btn.hide()
        row.addWidget(self.close_btn)
        v.addLayout(row)
        return page

    def _done(self, _path):
        self.result = self.job.result
        self.job = None
        self.state = "done"
        m = self.result
        n = len(m.frames())
        self.done_title.setText(f"merged {n:,} frames into {m.title.lower()}")
        notes = list(getattr(m, "notes", []))
        if self.plan["skipped"]:
            notes.append(f"{plural(len(self.plan['skipped']), 'session')} with no frames "
                         f"{'was' if len(self.plan['skipped']) == 1 else 'were'} skipped.")
        self.done_notes.setText(" ".join(notes))
        self.done_notes.setVisible(bool(notes))
        k = len(self.sources)
        frames = sum(r["frames"] for r in self.plan["sessions"])
        vids = self.plan["videos"]
        bin_ = merge.TRASH_NAME
        text = (f"remove the originals? this moves {plural(k, 'session')} to the {bin_}: "
                f"their {plural(frames, 'frame')}")
        if vids:
            text += f" and the {plural(vids, 'exported video')} inside them"
        text += ". the merged session keeps all the frames"
        text += ", but exported videos aren't copied into it." if vids else "."
        text += f" until you empty the {bin_}, you can get them back from there."
        self.question.setText(text)
        self.stack.setCurrentIndex(2)
        self.keep_btn.setDefault(True)
        self.keep_btn.setFocus()
        self._arm()
        self.merged.emit(m)

    def _trash_text(self, left=0):
        t = f"move originals to the {merge.TRASH_NAME}"
        return f"{t} ({left})" if left else t

    def _arm(self):
        """Start (or restart) the countdown: the button sleeps for COUNTDOWN seconds."""
        self._left = COUNTDOWN
        self.trash_btn.setEnabled(False)
        self.trash_btn.setText(self._trash_text(self._left))
        self._timer.start()

    def _tick(self):
        self._left = max(0, self._left - 1)
        self.trash_btn.setText(self._trash_text(self._left))
        if self._left == 0:
            self._timer.stop()
            self.trash_btn.setEnabled(True)

    def showEvent(self, e):
        super().showEvent(e)
        if self.state == "done":
            self._arm()
            self.keep_btn.setFocus()

    def hideEvent(self, e):
        self._timer.stop()
        if self.state == "done":
            self.trash_btn.setEnabled(False)
        super().hideEvent(e)

    def remove(self):
        if self.state != "done" or self._left or not self.trash_btn.isEnabled() or self.result is None:
            return
        self._timer.stop()
        ok, stays = merge.still_safe_to_remove(self.result, self.sources, self.is_live)
        moved, failed = merge.remove_originals(ok) if ok else ([], [])
        stays = stays + list(failed)
        lines = []
        if moved:
            lines.append(f"moved {plural(len(moved), 'session')} to the {merge.TRASH_NAME}.")
        for s, why in stays:
            lines.append(f"couldn't move “{s.title.lower()}”: {why}. it's left in place.")
        self.result_label.setText("\n".join(lines))
        self.result_label.show()
        self.question.hide()
        self.state = "removed"
        self.trash_btn.hide()
        self.keep_btn.hide()
        self.close_btn.show()
        self.close_btn.setDefault(True)
        self.close_btn.setFocus()

    # ---------- closing ----------

    def done(self, r):
        # Escape, the close button and both answers end here. Closing never moves anything: in the
        # done step it means "keep the originals".
        self._timer.stop()
        self._stop_job()
        super().done(r)

    def closeEvent(self, e):
        self._timer.stop()
        self._stop_job()
        super().closeEvent(e)
