"""Library: every past session as a card, with export, play, rename and delete."""

from pathlib import Path

import cv2
from PySide6.QtCore import QSize, Qt, Signal
from PySide6.QtGui import QPainter, QPainterPath
from PySide6.QtCore import QRectF
from PySide6.QtWidgets import (QFileDialog, QFrame, QHBoxLayout, QInputDialog, QMenu, QMessageBox,
                               QPushButton, QScrollArea, QSizePolicy, QVBoxLayout, QWidget)

from rewnd import imaging
from rewnd.platform_utils import open_folder, open_path
from rewnd.session import list_sessions
from rewnd.ui import theme
from rewnd.ui.merge_select import MergeSelection
from rewnd.ui.widgets import FlowLayout, cv_to_qimage, label


class Thumb(QWidget):
    def __init__(self, qimg=None):
        super().__init__()
        self.img = qimg
        self.setMinimumHeight(150)
        self.setSizePolicy(QSizePolicy.Expanding, QSizePolicy.Fixed)

    def hasHeightForWidth(self):
        return True

    def heightForWidth(self, w):
        return int(w * 9 / 16)

    def resizeEvent(self, e):
        self.setFixedHeight(self.heightForWidth(self.width()))

    def paintEvent(self, _):
        p = QPainter(self)
        p.setRenderHint(QPainter.Antialiasing)
        p.setRenderHint(QPainter.SmoothPixmapTransform)
        r = QRectF(self.rect())
        path = QPainterPath()
        path.addRoundedRect(r, 6, 6)
        p.setClipPath(path)
        p.fillRect(r, theme.qcolor(theme.RAISED))
        if self.img is not None:
            iw, ih = self.img.width(), self.img.height()
            k = max(r.width() / iw, r.height() / ih)
            w, h = iw * k, ih * k
            p.drawImage(QRectF((r.width() - w) / 2, (r.height() - h) / 2, w, h), self.img)
        else:
            p.setPen(theme.qcolor(theme.TEXT_3))
            p.drawText(r, Qt.AlignCenter, "no frames")


def human_duration(sec):
    sec = int(sec)
    h, rem = divmod(sec, 3600)
    m = rem // 60
    if h:
        return f"{h}h {m:02d}m"
    if m:
        return f"{m}m"
    return f"{sec}s"


class SessionCard(QFrame):
    export_clicked = Signal(object)
    continue_requested = Signal(object)
    changed = Signal()

    def __init__(self, session, live=False):
        super().__init__()
        self.setObjectName("Card")
        self.session = session
        self.live = live   # being recorded right now
        self.setSizePolicy(QSizePolicy.Expanding, QSizePolicy.Fixed)
        v = QVBoxLayout(self)
        v.setContentsMargins(12, 12, 12, 12)
        v.setSpacing(10)

        frames = session.frames()
        self.n_frames = len(frames)   # for the merge selection, so it needn't list the folder again
        qimg = None
        if frames:
            raw = cv2.imread(str(frames[-1]))
            if raw is not None:
                h, w = raw.shape[:2]
                k = 360 / min(w, h)
                if k < 1:
                    raw = cv2.resize(raw, (int(w * k), int(h * k)), interpolation=cv2.INTER_AREA)
                look = session.meta.get("look") or {}
                raw = imaging.adjust(imaging.orient(raw, look), look)
                qimg = cv_to_qimage(raw)
        self.thumb = Thumb(qimg)
        v.addWidget(self.thumb)

        title_row = QHBoxLayout()
        self.title = label(session.title.lower(), "H2")
        title_row.addWidget(self.title, 1)
        videos = session.videos()
        if live:
            self.live_badge = label("● recording", "LiveBadge")
            self.live_badge.setToolTip("This session is recording right now.")
            title_row.addWidget(self.live_badge)
        if videos:
            badge = label(f"{len(videos)} video{'s' if len(videos) > 1 else ''}", "Mono")
            title_row.addWidget(badge)
        v.addLayout(title_row)

        interval = session.meta.get("interval")
        bits = [f"{len(frames)} frames", human_duration(session.recorded_seconds())]
        if interval:
            bits.append(f"every {interval:g}s")
        v.addWidget(label(" · ".join(bits), "Mono"))

        actions = QHBoxLayout()
        actions.setSpacing(6)
        exp = QPushButton("export…")
        exp.setObjectName("Primary")
        exp.setEnabled(bool(frames))
        exp.clicked.connect(lambda: self.export_clicked.emit(self.session))
        actions.addWidget(exp)
        if videos:
            play = QPushButton("play")
            play.clicked.connect(lambda: open_path(videos[0]))
            actions.addWidget(play)
        actions.addStretch(1)
        more = QPushButton("•••")
        more.setObjectName("Ghost")
        menu = QMenu(more)
        menu.addAction("open folder", lambda: open_path(session.path))
        self.continue_action = menu.addAction("continue recording",
                                              lambda: self.continue_requested.emit(self.session))
        self.continue_blocked = lambda: None   # the library sets this: why nothing can carry on now
        menu.aboutToShow.connect(self.sync_continue)
        self.rename_action = menu.addAction("rename…", self._rename)
        menu.addSeparator()
        self.delete_action = menu.addAction("delete session…", self._delete)
        # While it records: deleting would pull the folder out from under the capture, and a rename
        # would be overwritten when the recording stops and writes its own session.json.
        self.rename_action.setEnabled(not live)
        self.delete_action.setEnabled(not live)
        if live:
            for a in (self.rename_action, self.delete_action):
                a.setToolTip("Stop the recording first.")
        menu.setToolTipsVisible(True)
        self.sync_continue()
        more.setMenu(menu)
        more.setStyleSheet("QPushButton::menu-indicator { image: none; width: 0; }")
        actions.addWidget(more)
        v.addLayout(actions)

    def sizeHint(self):
        return QSize(300, 300)

    def hasHeightForWidth(self):
        return True

    def heightForWidth(self, w):
        return int((w - 24) * 9 / 16) + 128

    def sync_continue(self):
        """Carrying on needs the camera and no other recording; checked again each time the menu opens."""
        why = self.continue_blocked()
        self.continue_action.setEnabled(why is None)
        self.continue_action.setToolTip(why or "Carry on recording into this session, at its own interval. "
                                               "New frames go on the end, in the same folder.")

    def _rename(self):
        if self.live:
            return
        text, ok = QInputDialog.getText(self, "Rename session", "Name", text=self.title.text())
        if ok and text.strip():
            self.session.meta["title"] = text.strip()
            self.session.save_meta()
            self.title.setText(text.strip())

    def _delete(self):
        if self.live:
            return
        n = len(self.session.frames())
        r = QMessageBox.question(self, "Delete session",
                                 f"Delete this session and its {n} frames and videos? This can't be undone.")
        if r == QMessageBox.Yes:
            self.session.delete()
            self.changed.emit()


class LibraryPage(QWidget):
    export_requested = Signal(object)
    folder_chosen = Signal(str)   # the user picked a different sessions folder
    continue_requested = Signal(object)   # carry on recording into this session
    continue_blocked = staticmethod(lambda: None)   # MainWindow's: why nothing can carry on now, or None

    def __init__(self, cfg):
        super().__init__()
        self.setObjectName("Page")
        self.cfg = cfg
        self.live = None   # path of the session being recorded, if any
        root = QVBoxLayout(self)
        root.setContentsMargins(24, 20, 24, 20)
        root.setSpacing(14)
        head = QHBoxLayout()
        col = QVBoxLayout()
        col.setSpacing(2)
        col.addWidget(label("library", "H1"))
        self.sub = label("", "Muted")
        col.addWidget(self.sub)
        head.addLayout(col, 1)
        open_btn = QPushButton("open folder")
        open_btn.clicked.connect(self.open_root)
        open_btn.setToolTip("Open the folder your sessions are saved in.")
        head.addWidget(open_btn)
        change_btn = QPushButton("change folder…")
        change_btn.clicked.connect(self.choose_root)
        change_btn.setToolTip("Choose where new sessions are saved, and which folder the library shows. "
                              "Sessions you've already recorded stay where they are.")
        head.addWidget(change_btn)
        # "merge…" and its selection mode (rewnd/ui/merge_select.py)
        self.merging = MergeSelection(self, hide_while_selecting=(open_btn, change_btn))
        for w in self.merging.widgets():
            head.addWidget(w)
        refresh = QPushButton("refresh")
        refresh.clicked.connect(self.refresh)
        head.addWidget(refresh)
        root.addLayout(head)

        self.scroll = QScrollArea()
        self.scroll.setWidgetResizable(True)
        self.scroll.setFrameShape(QFrame.NoFrame)
        self.grid_host = QWidget()
        self.grid_host.setObjectName("Panel")
        self.flow = FlowLayout(self.grid_host, spacing=16)
        self.scroll.setWidget(self.grid_host)
        root.addWidget(self.scroll, 1)
        self.empty = label("no sessions yet. hit record and they'll show up here.", "Muted")
        self.empty.setAlignment(Qt.AlignCenter)
        root.addWidget(self.empty)

    def open_root(self):
        """Open the sessions folder. It is only created by the first recording, so make it if needed."""
        root = self.cfg["capture"]["output_root"]
        if not open_folder(root):
            self.sub.setText(f"couldn't open {root}")

    def choose_root(self):
        d = QFileDialog.getExistingDirectory(self, "save sessions to", self.cfg["capture"]["output_root"])
        if d and d != self.cfg["capture"]["output_root"]:
            self.folder_chosen.emit(d)

    def set_live_session(self, path):
        """Mark the session at `path` as recording (None: nothing is). Called by MainWindow on
        start and stop; rebuilds the cards if they're on screen, so the badge and the final frame
        count are right as soon as the recording ends."""
        self.live = Path(path) if path is not None else None
        if self.isVisible():
            self.refresh()

    def _is_live(self, session):
        if self.live is None:
            return False
        try:
            return Path(session.path).resolve() == self.live.resolve()
        except OSError:
            return False

    def refresh(self):
        while self.flow.count():
            item = self.flow.takeAt(0)
            if item and item.widget():
                item.widget().deleteLater()
        sessions = list_sessions(self.cfg["capture"]["output_root"])
        for s in sessions:
            card = SessionCard(s, live=self._is_live(s))
            card.export_clicked.connect(self.export_requested)
            card.continue_blocked = self.continue_blocked
            card.sync_continue()
            card.continue_requested.connect(self.continue_requested)
            card.changed.connect(self.refresh)
            self.flow.addWidget(card)
        n = len(sessions)
        self.sub.setText(f"{n} session{'s' if n != 1 else ''} · {self.cfg['capture']['output_root']}")
        self.empty.setVisible(n == 0)
        self.scroll.setVisible(n > 0)
        self.grid_host.updateGeometry()
        self.merging.attach()
