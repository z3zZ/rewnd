"""Main window: top bar, Record/Library pages, the capture engine and background exports."""

import threading
import time
from pathlib import Path

from PySide6.QtCore import QObject, Qt, QTimer, QUrl, Signal
from PySide6.QtGui import QDesktopServices, QImageReader, QKeySequence, QShortcut
from PySide6.QtWidgets import (QButtonGroup, QFrame, QHBoxLayout, QMainWindow, QMessageBox, QPushButton,
                               QStackedWidget, QVBoxLayout, QWidget)

from rewnd import APP_NAME, REPO, __version__, config, updates
from rewnd.camera import CaptureEngine, find_camera, list_cameras
from rewnd.platform_utils import KeepAwake, open_path, reveal
from rewnd.session import Session, list_sessions
from rewnd.ui.export_dialog import ExportDialog, ExportJob, Relay
from rewnd.ui.library_page import LibraryPage
from rewnd.ui.record_page import RecordPage
from rewnd.ui.recording_bar import RecordingBar
from rewnd.ui import theme
from rewnd.ui.colour import ColourButton
from rewnd.ui.widgets import GlassBackdrop, Logo, Segmented, Toast, Wordmark, label


class EngineBridge(QObject):
    """Engine callbacks fire on the capture thread; these signals hop them onto the UI thread."""
    status = Signal(str, str)
    shot = Signal(int, str)
    info = Signal(dict)
    error = Signal(str)
    update = Signal(object)   # updates.Release, from the update-check thread


class MainWindow(QMainWindow):
    def __init__(self, cfg):
        super().__init__()
        self.cfg = cfg
        self.accent = cfg["ui"]["accent"]
        self.setWindowTitle(APP_NAME)
        theme.style_titlebar(self)
        self.resize(1360, 860)
        self.setMinimumSize(1080, 680)
        self.keep_awake = KeepAwake()
        self.session = None
        self.resumed = False          # the recording carries on into an earlier session
        self._checked_unfinished = False
        self.jobs = []
        self._export_dlg = None

        self.bridge = EngineBridge()
        self.engine = CaptureEngine(
            on_status=lambda s, m: self.bridge.status.emit(s, m),
            on_shot=lambda i, p: self.bridge.shot.emit(i, str(p)),
            on_info=lambda d: self.bridge.info.emit(d),
            on_error=lambda m: self.bridge.error.emit(m),
        )

        root = GlassBackdrop()
        self.backdrop = root
        v = QVBoxLayout(root)
        v.setContentsMargins(0, 0, 0, 0)
        v.setSpacing(0)
        v.addWidget(self._top_bar())
        # Shown only while recording and off the record page; hidden it takes no space.
        self.rec_bar = RecordingBar(self.engine)
        self.rec_bar.open_live.connect(lambda: self.go(0))
        self.rec_bar.stop_clicked.connect(self.stop_recording)
        v.addWidget(self.rec_bar)

        self.record = RecordPage(cfg, self.engine)
        self.library = LibraryPage(cfg)
        self.stack = QStackedWidget()
        self.stack.addWidget(self.record)
        self.stack.addWidget(self.library)
        v.addWidget(self.stack, 1)
        self.setCentralWidget(root)
        self.toast = Toast(root)

        self.bridge.status.connect(self._on_status)
        self.bridge.shot.connect(self._on_shot)
        self.bridge.info.connect(self.record.set_info)
        self.bridge.error.connect(self._on_error)
        self.record.record_clicked.connect(self.toggle_recording)
        self.record.settings_changed.connect(self._schedule_save)
        self.record.camera_changed.connect(self._configure_engine)
        self.record.controls_changed.connect(lambda: self.engine.apply_controls(self.cfg["camera"]))
        self.record.refresh_cameras.connect(self._load_cameras)
        self.record.driver_settings.connect(self.engine.open_driver_settings)
        self.record.schedule_changed.connect(
            lambda: self.engine.set_exposure_schedule(self.cfg["exposure_schedule"]))
        self.library.export_requested.connect(self.open_export)
        self.library.folder_chosen.connect(self._set_sessions_folder)
        self.library.continue_requested.connect(self._continue_from_library)
        self.library.continue_blocked = self._continue_blocked
        self.record.ambient_changed.connect(self.backdrop.set_ambient)

        self._save_timer = QTimer(self)
        self._save_timer.setSingleShot(True)
        self._save_timer.timeout.connect(lambda: config.save(self.cfg))
        self._housekeeping = QTimer(self)
        self._housekeeping.timeout.connect(self._tick)
        self._housekeeping.start(1000)

        QShortcut(QKeySequence(Qt.Key_Space), self, activated=self._space)
        QShortcut(QKeySequence("Ctrl+1"), self, activated=lambda: self.go(0))
        QShortcut(QKeySequence("Ctrl+2"), self, activated=lambda: self.go(1))

        self.release = None
        self._announced = None
        self.bridge.update.connect(self._on_update)
        if self.cfg["ui"].get("check_updates", True):
            QTimer.singleShot(4000, self.check_for_updates)
            self._update_timer = QTimer(self)
            self._update_timer.timeout.connect(self.check_for_updates)
            self._update_timer.start(6 * 60 * 60 * 1000)   # long sessions still hear about releases

        self.engine.set_exposure_schedule(self.cfg["exposure_schedule"])
        self.engine.start()
        self._load_cameras()
        self.record.refresh_disk()

    # ---------- chrome ----------

    def _top_bar(self):
        bar = QFrame()
        bar.setObjectName("TopBar")
        bar.setFixedHeight(52)
        h = QHBoxLayout(bar)
        h.setContentsMargins(20, 0, 20, 0)
        h.setSpacing(10)
        self.logo = Logo(18)
        h.addWidget(self.logo)
        self.wordmark = Wordmark(15)
        h.addWidget(self.wordmark)
        h.addSpacing(10)
        self.tagline = label(theme.tagline_html(), "Tagline")
        self.tagline.setTextFormat(Qt.RichText)
        h.addWidget(self.tagline)
        h.addStretch(1)
        self.tabs = QButtonGroup(self)
        for i, text in enumerate(("record", "library")):
            b = QPushButton(text)
            b.setObjectName("Tab")
            b.setCheckable(True)
            b.setCursor(Qt.PointingHandCursor)
            self.tabs.addButton(b, i)
            h.addWidget(b)
        self.tabs.button(0).setChecked(True)
        self.tabs.idClicked.connect(self.go)
        h.addStretch(1)
        self.theme_switch = Segmented([("black", "black"), ("light", "light"), ("aero", "aero")],
                                      self.cfg["ui"].get("theme", "black"))
        self.theme_switch.setFixedSize(180, 30)
        self.theme_switch.setToolTip("App theme")
        self.theme_switch.changed.connect(self.set_theme)
        h.addWidget(self.theme_switch)
        self.accent_btn = ColourButton(self.cfg["ui"].get("accent", theme.DEFAULT_ACCENT))
        self.accent_btn.setToolTip("App accent colour")
        self.accent_btn.changed.connect(self.set_accent)
        h.addWidget(self.accent_btn)
        h.addSpacing(10)
        self.clock = label("", "Mono")
        h.addWidget(self.clock)
        h.addSpacing(8)
        h.addWidget(label(f"v{__version__}", "Faint"))
        self.update_btn = QPushButton()
        self.update_btn.setObjectName("Primary")
        self.update_btn.setCursor(Qt.PointingHandCursor)
        self.update_btn.clicked.connect(self._open_update)
        self.update_btn.hide()
        h.addWidget(self.update_btn)
        self._update_clock()
        return bar

    def set_theme(self, name):
        self.cfg["ui"]["theme"] = name
        self.retheme()

    def set_accent(self, hx):
        self.cfg["ui"]["accent"] = hx
        self.retheme()

    def retheme(self):
        """Apply the theme/accent live: new stylesheet, then refresh the few hand-styled pieces."""
        from PySide6.QtWidgets import QApplication
        theme.apply(self.cfg["ui"].get("theme", "black"), self.cfg["ui"].get("accent", theme.DEFAULT_ACCENT))
        QApplication.instance().setStyleSheet(theme.stylesheet())
        theme.style_titlebar(self)
        self.wordmark.retheme()
        self.logo.update()
        self.record.retheme()
        self.tagline.setText(theme.tagline_html())
        self.backdrop.retheme()
        self.record.set_status(self.engine.status)
        self.rec_bar.retheme()
        for w in self.findChildren(QWidget):
            w.update()
        self._schedule_save()

    def _update_clock(self):
        self.clock.setText(time.strftime("%H:%M"))

    def _set_sessions_folder(self, folder):
        """The sessions folder was changed from the library: same setting as "save sessions to"."""
        self.record.set_output_root(folder)   # updates the config and the record tab, and saves
        self.library.refresh()

    def go(self, i):
        self.tabs.button(i).setChecked(True)
        self.stack.setCurrentIndex(i)
        if i == 1:
            self.library.refresh()
        self._sync_recording_ui()

    def _space(self):
        if self.stack.currentIndex() == 0:
            self.toggle_recording()

    def resizeEvent(self, e):
        super().resizeEvent(e)
        if self.toast.isVisible():
            self.toast.reposition()

    # ---------- camera ----------

    def _load_cameras(self):
        cams = list_cameras()
        saved = self.cfg["capture"].get("camera")
        cam = find_camera(cams, saved) or (cams[0] if cams else None)
        self.record.set_cameras(cams, cam.id if cam else None)
        if cam:
            self.cfg["capture"]["camera"] = cam.id
        self._configure_engine()

    def _configure_engine(self):
        cam = self.record.selected_camera()
        self.engine.configure(cam, self.cfg["capture"].get("resolution"), self.cfg["camera"])

    def _on_error(self, msg):
        self.toast.show_message("heads up", msg, timeout=6000)

    def _on_status(self, state, msg):
        self.record.set_status(state, msg)
        if self.rec_bar.isVisible():
            self.rec_bar.refresh()
        if state == "reconnecting" and self.session is not None and msg:
            self.toast.show_message("camera dropped", "Still recording. Shots resume as soon as it's back.",
                                    timeout=5000)
        if state == "live" and not self._checked_unfinished:
            self._checked_unfinished = True
            self.check_unfinished()

    # ---------- updates ----------

    def check_for_updates(self):
        skip = self.cfg["ui"].get("skip_version", "")

        def run():
            rel = updates.check(REPO, __version__, skip)
            if rel is not None:
                self.bridge.update.emit(rel)
        threading.Thread(target=run, daemon=True, name="rewnd-update-check").start()

    def _on_update(self, rel):
        self.release = rel
        self.update_btn.setText(f"update to {rel.version}")
        self.update_btn.setToolTip(f"{rel.name} is out. Opens the download page.")
        self.update_btn.show()
        if rel.version != self._announced:
            self._announce(rel, 0)

    def _announce(self, rel, tries):
        if self.release is not rel:
            return
        if self.toast.isVisible() and tries < 20:
            # don't cover an export or camera message; the top-bar button is already showing
            QTimer.singleShot(15000, lambda: self._announce(rel, tries + 1))
            return
        self._announced = rel.version
        self.toast.show_message(
            f"rewnd {rel.version} is out",
            rel.summary or "A new version is ready to download.",
            actions=[("get it", self._open_update), ("skip this version", lambda: self._skip_update(rel))],
        )

    def _open_update(self):
        if self.release is not None:
            QDesktopServices.openUrl(QUrl(self.release.url))
        self.toast.hide()

    def _skip_update(self, rel):
        self.cfg["ui"]["skip_version"] = rel.version
        self._schedule_save()
        self.update_btn.hide()
        self.toast.hide()

    # ---------- recording ----------

    def toggle_recording(self):
        if self.session is None:
            self.start_recording()
        else:
            self.stop_recording()

    def start_recording(self):
        if self.engine.status != "live":
            self.toast.show_message("no camera yet", "Wait for the preview to show up, then hit record.",
                                    timeout=4000)
            return
        try:
            self.session = Session.create(self.cfg["capture"]["output_root"], self.cfg)
        except OSError as e:
            QMessageBox.critical(self, "Can't create session", f"Couldn't create the session folder:\n{e}")
            return
        config.save(self.cfg)
        self.resumed = False
        self.engine.start_recording(self.session, self.cfg["capture"]["interval"],
                                    self.cfg["capture"].get("jpeg_quality", 95))
        if self.cfg["capture"].get("keep_awake", True):
            self.keep_awake.start()
        self.record.set_recording(self.session)
        self.record.on_shot(0)
        self.toast.hide()
        self._sync_recording_ui()

    def _continue_blocked(self):
        """Why no session can be carried on into right now, or None. The library asks this."""
        if self.session is not None:
            return "Stop the recording first."
        if self.engine.status != "live":
            return "Wait for the camera to come up first."
        return None

    def _continue_from_library(self, session):
        if self.continue_recording(session):
            self.go(0)

    def continue_recording(self, session_or_path):
        """Carry on recording into an earlier session: same folder, frames numbered on from its
        last one, at its own interval so both parts play at the same speed. True if it started."""
        if self.session is not None:
            self.toast.show_message("already recording", "Stop this recording first, then carry on the other one.",
                                    timeout=4000)
            return False
        if self.engine.status != "live":
            self.toast.show_message("no camera yet", "Wait for the preview to show up, then try again.",
                                    timeout=4000)
            return False
        path = Path(getattr(session_or_path, "path", session_or_path))
        if not path.is_dir():
            self.toast.show_message("session's gone", "Its folder isn't there any more. It may have been moved "
                                    "or deleted.", timeout=5000)
            return False
        s = Session.open(path)   # fresh: the library's copy can be older than session.json
        try:
            first, cleared = s.begin_part()
        except OSError as e:
            self.toast.show_message("can't carry on", f"Couldn't write to the session folder: {e}", timeout=6000)
            return False
        try:
            interval = float(s.meta.get("interval") or self.cfg["capture"]["interval"])
        except (TypeError, ValueError):
            interval = float(self.cfg["capture"]["interval"])
        self.session = s
        self.resumed = True
        self.engine.start_recording(s, interval, self.cfg["capture"].get("jpeg_quality", 95))
        if self.cfg["capture"].get("keep_awake", True):
            self.keep_awake.start()
        self.record.set_recording(s, interval)
        self.record.on_shot(first - 1)
        notes = [f"Back into {s.title.lower()}: new shots start at frame {first}, one every {interval:g}s."]
        if cleared:
            notes.append("Its trim end is cleared so they make it into the video. Cuts are kept.")
        if self._size_differs(s):
            notes.append("The camera size has changed since, so the video will scale the two parts to match.")
        self.toast.show_message("carrying on", " ".join(notes), timeout=8000 if len(notes) > 1 else 4000)
        self._sync_recording_ui()
        return True

    def _size_differs(self, s):
        """Is the camera shooting at a different size from the session's settings or its last frame?"""
        size = self.engine.actual_size
        if not size:
            return False
        now = f"{size[0]}x{size[1]}"
        saved = s.meta.get("resolution")
        if saved and str(saved) != now:
            return True
        frames = s.frames()
        if frames:
            last = QImageReader(str(frames[-1])).size()   # reads the header only
            if last.isValid() and (last.width(), last.height()) != tuple(size):
                return True
        return False

    UNFINISHED_HOURS = 12

    def check_unfinished(self):
        """After a crash: offer to carry on the most recent session that never got its "ended", if
        it has frames and the last one is recent. Asks once per launch, never continues by itself."""
        if self.session is not None:
            return
        cutoff = time.time() - self.UNFINISHED_HOURS * 3600
        best, best_t = None, None
        try:
            sessions = list_sessions(self.cfg["capture"]["output_root"])
        except OSError:
            return
        for s in sessions:
            if s.meta.get("ended") is not None or not s.meta:
                continue
            log = s.path / "frames.jsonl"
            try:   # the log is appended to on every shot, so its age is cheap to check first
                if log.exists() and log.stat().st_mtime < cutoff:
                    continue
            except OSError:
                continue
            t = s.last_shot()
            if t is not None and t >= cutoff and (best_t is None or t > best_t):
                best, best_t = s, t
        if best is None:
            return
        n = len(best.frames())
        if not n:
            return
        self.toast.show_message(
            "last session didn't finish",
            f"{n} frame{'s' if n != 1 else ''} from {best.title.lower()}. Carry on into it?",
            actions=[("continue it", lambda: self._continue_unfinished(best)),
                     ("leave it", lambda: self._leave_unfinished(best))])

    def _continue_unfinished(self, s):
        self.toast.hide()
        if self.continue_recording(s.path):
            self.go(0)

    def _leave_unfinished(self, s):
        """Mark it finished, at its last shot, so it isn't offered again."""
        self.toast.hide()
        if not s.path.is_dir():
            return
        s = Session.open(s.path)
        if s.meta.get("ended") is None:
            s.update_meta(ended=s.last_shot() or time.time())
        if self.stack.currentIndex() == 1:
            self.library.refresh()

    def stop_recording(self):
        s = self.engine.stop_recording()
        resumed, self.resumed = self.resumed, False
        self.keep_awake.stop()
        self.record.set_recording(None)
        self.session = None
        if s is None:
            self._sync_recording_ui()
            return
        if resumed:
            # A session carried on into keeps the look, overlay and export it already had, and
            # anything else written meanwhile (a trim from the export dialog): only "ended" changes.
            s.update_meta(ended=time.time())
        else:
            s.meta["ended"] = time.time()
            # Framing and overlay choices made during the recording belong to this session.
            s.meta.update(look=self.cfg["look"], overlay=self.cfg["overlay"], export=self.cfg["export"])
            s.save_meta()
        self._sync_recording_ui()   # after the save, so a visible library rebuilds from the final session.json
        n = len(s.frames())
        if n == 0:
            self.toast.show_message("nothing captured", "The session stopped before the first shot.", timeout=5000)
            return
        if self.cfg["capture"].get("auto_export", True):
            self.run_export(s)
        else:
            self.toast.show_message(f"saved {n} frames", "Export it whenever you like from the library.",
                                    actions=[("export…", lambda: self.open_export(s))])

    def _on_shot(self, idx, _path):
        self.record.on_shot(idx)
        if self.rec_bar.isVisible():
            self.rec_bar.refresh()

    def _sync_recording_ui(self):
        """Everything outside the record page that says a session is recording: the bar (only
        off the record page, which shows all of it already), the window title (so the taskbar and
        alt-tab show it), the library's live card and an open export dialog's title."""
        rec = self.session is not None
        self.rec_bar.setVisible(rec and self.stack.currentIndex() != 0)
        self.setWindowTitle(f"{APP_NAME} · recording" if rec else APP_NAME)
        live = self.session.path if rec else None
        if live != self.library.live:
            self.library.set_live_session(live)
        if self._export_dlg is not None:
            self._title_export(self._export_dlg)

    STILL_RECORDING = " · still recording"

    def _title_export(self, dlg):
        """The export dialog is modal and covers the bar, so its title carries the news instead."""
        t = dlg.windowTitle()
        if t.endswith(self.STILL_RECORDING):
            t = t[:-len(self.STILL_RECORDING)]
        dlg.setWindowTitle(t + (self.STILL_RECORDING if self.session is not None else ""))

    def _tick(self):
        self._update_clock()
        if self.session is not None:
            # Counted from when this run began, so carrying on into an old session doesn't stop at once.
            mins = int(self.cfg["capture"].get("auto_stop_minutes", 0) or 0)
            began = self.engine.run_started or time.time()
            if mins and time.time() - began >= mins * 60:
                self.stop_recording()
        if int(time.time()) % 30 == 0:
            self.record.refresh_disk()

    # ---------- exporting ----------

    def run_export(self, session):
        job = ExportJob(session, session.meta.get("look", self.cfg["look"]),
                        session.meta.get("export", self.cfg["export"]),
                        session.meta.get("overlay", self.cfg["overlay"]))
        n = len(session.frames())
        self.toast.show_message("making your video…", f"{n} frames", progress=0.0)

        def finished():
            if job in self.jobs:
                self.jobs.remove(job)
        job.relay = Relay(
            job,
            on_progress=lambda d, t: self.toast.show_message("making your video…", f"{n} frames",
                                                             progress=d / max(1, t)),
            on_done=self._export_done,
            on_failed=lambda m: self.toast.show_message(
                "export failed", m, actions=[("try again…", lambda: self.open_export(session))]),
            on_finished=finished, parent=self)
        self.jobs.append(job)
        job.start()

    def _export_done(self, path):
        self.toast.show_message("video ready", path.replace("\\", "/").rsplit("/", 1)[-1],
                                actions=[("play", lambda: open_path(path)), ("show in folder", lambda: reveal(path))],
                                timeout=15000)
        if self.stack.currentIndex() == 1:
            self.library.refresh()

    def open_export(self, session):
        dlg = ExportDialog(session, self.cfg, self.accent, self)
        dlg.saved_defaults.connect(self._save_defaults)
        # Capture runs on the engine thread and its callbacks are queued signals, which the
        # dialog's own event loop delivers, so a recording carries on behind it.
        self._export_dlg = dlg
        self._title_export(dlg)
        try:
            dlg.exec()
        finally:
            self._export_dlg = None
        self.library.refresh()

    def _save_defaults(self, look, exp, ov):
        self.cfg["look"].update(look)
        self.cfg["export"].update(exp)
        self.cfg["overlay"].update(ov)
        config.save(self.cfg)

    # ---------- persistence ----------

    def _schedule_save(self):
        self._save_timer.start(500)

    def closeEvent(self, e):
        if self.session is not None:
            r = QMessageBox.question(self, "Recording in progress",
                                     "Stop recording and quit? The frames so far are kept.")
            if r != QMessageBox.Yes:
                e.ignore()
                return
            s = self.engine.stop_recording()
            if s and self.resumed:
                s.update_meta(ended=time.time())
            elif s:
                s.meta["ended"] = time.time()
                s.save_meta()
        for job in list(self.jobs):
            job.cancel.set()
            job.thread.wait(3000)
        self.keep_awake.stop()
        self.engine.shutdown()
        self.engine.join(timeout=2)
        config.save(self.cfg)
        super().closeEvent(e)
