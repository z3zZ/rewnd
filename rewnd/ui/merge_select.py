"""The library's selection mode for merging sessions: a checkbox over each card and the header buttons.

Kept out of library_page.py: LibraryPage makes one MergeSelection, puts its buttons in the header and
calls attach() after every refresh. The overlay sits on top of a card while selecting, so a click
anywhere on the card toggles it and never reaches the card's own buttons.
"""

from pathlib import Path

from PySide6.QtCore import QEvent, QObject, QPointF, QRectF, Qt, Signal
from PySide6.QtGui import QKeySequence, QPainter, QPainterPath, QPen, QShortcut
from PySide6.QtWidgets import QPushButton, QWidget

from rewnd.ui import theme
from rewnd.ui.widgets import label


class SelectOverlay(QWidget):
    """Covers a card in selection mode: a painted checkbox, an accent edge when picked, and a veil
    with a tooltip when the session can't be picked."""
    toggled = Signal()

    def __init__(self, card):
        super().__init__(card)
        self.selectable = True
        self.selected = False
        self.setFocusPolicy(Qt.StrongFocus)
        self.setGeometry(card.rect())
        card.installEventFilter(self)
        self.hide()

    def eventFilter(self, obj, e):
        if e.type() == QEvent.Resize:
            self.setGeometry(obj.rect())
        return False

    def set_state(self, selectable, selected, why=""):
        self.selectable, self.selected = selectable, selected and selectable
        self.setToolTip("" if selectable else why)
        self.setCursor(Qt.PointingHandCursor if selectable else Qt.ForbiddenCursor)
        self.update()

    def mousePressEvent(self, e):
        if e.button() == Qt.LeftButton and self.selectable:
            self.toggled.emit()
        e.accept()

    def mouseReleaseEvent(self, e):
        e.accept()

    def mouseDoubleClickEvent(self, e):
        e.accept()

    def keyPressEvent(self, e):
        if e.key() == Qt.Key_Space and self.selectable:
            self.toggled.emit()
            e.accept()
            return
        super().keyPressEvent(e)

    def paintEvent(self, _):
        p = QPainter(self)
        p.setRenderHint(QPainter.Antialiasing)
        radius = 12 if theme.NAME == "aero" else 10
        r = QRectF(self.rect()).adjusted(1, 1, -1, -1)
        if not self.selectable:
            p.setPen(Qt.NoPen)
            p.setBrush(theme.qcolor(theme.BASE if theme.BASE.startswith("#") else "#DDF1FF", 150))
            p.drawRoundedRect(r, radius, radius)
        elif self.selected:
            p.setPen(QPen(theme.qcolor(theme.ACCENT), 2))
            p.setBrush(theme.qcolor(theme.ACCENT, 22))
            p.drawRoundedRect(r, radius, radius)
        if self.hasFocus() and self.selectable:
            p.setPen(QPen(theme.qcolor(theme.ACCENT, 140), 1, Qt.DashLine))
            p.setBrush(Qt.NoBrush)
            p.drawRoundedRect(r.adjusted(3, 3, -3, -3), radius - 2, radius - 2)
        # the checkbox, on the thumbnail's top-left corner
        box = QRectF(22, 22, 20, 20)
        p.setPen(Qt.NoPen)
        p.setBrush(theme.qcolor("#000000", 70))
        p.drawRoundedRect(box.adjusted(-3, -3, 3, 3), 8, 8)
        if not self.selectable:
            p.setPen(QPen(theme.qcolor(theme.DISABLED), 1.5))
            p.setBrush(theme.qcolor(theme.FIELD if theme.FIELD.startswith("#") else "#FFFFFF"))
            p.drawRoundedRect(box, 5, 5)
            return
        if self.selected:
            p.setPen(Qt.NoPen)
            p.setBrush(theme.qcolor(theme.PRIMARY))
            p.drawRoundedRect(box, 5, 5)
            pen = QPen(theme.qcolor(theme.ON_ACCENT), 2.2)
            pen.setCapStyle(Qt.RoundCap)
            pen.setJoinStyle(Qt.RoundJoin)
            p.setPen(pen)
            path = QPainterPath(QPointF(box.x() + 5, box.y() + 10.5))
            path.lineTo(box.x() + 8.5, box.y() + 14)
            path.lineTo(box.x() + 15, box.y() + 6.5)
            p.setBrush(Qt.NoBrush)
            p.drawPath(path)
        else:
            p.setPen(QPen(theme.qcolor("#FFFFFF"), 1.5))
            p.setBrush(theme.qcolor("#000000", 60))
            p.drawRoundedRect(box, 5, 5)


class MergeSelection(QObject):
    """Selection mode on the library page, and opening the merge dialog for what's picked."""

    def __init__(self, page, hide_while_selecting=()):
        super().__init__(page)
        self.page = page
        self.active = False
        self.selected = []          # folder paths, in the order they were picked
        self._sub = ""
        self._hide = list(hide_while_selecting)
        self.merge_btn = QPushButton("merge…")
        self.merge_btn.setToolTip("Join sessions that got split in two (stopped by mistake, or restarted after "
                                  "a crash) into one new session. The originals are copied, not changed.")
        self.merge_btn.clicked.connect(self.start)
        self.count = label("0 selected", "Mono")
        self.go_btn = QPushButton("merge selected")
        self.go_btn.setObjectName("Primary")
        self.go_btn.clicked.connect(self.open_dialog)
        self.cancel_btn = QPushButton("cancel")
        self.cancel_btn.clicked.connect(self.cancel)
        for w in (self.count, self.go_btn, self.cancel_btn):
            w.hide()
        self.escape = QShortcut(QKeySequence(Qt.Key_Escape), page, self.cancel)
        self.escape.setContext(Qt.WidgetWithChildrenShortcut)
        self.escape.setEnabled(False)

    def widgets(self):
        return [self.merge_btn, self.count, self.go_btn, self.cancel_btn]

    def cards(self):
        flow = self.page.flow
        out = []
        for i in range(flow.count()):
            w = flow.itemAt(i).widget() if flow.itemAt(i) else None
            if w is not None and hasattr(w, "session"):
                out.append(w)
        return out

    @staticmethod
    def _key(session):
        try:
            return str(Path(session.path).resolve())
        except OSError:
            return str(session.path)

    def _why_not(self, card):
        n = getattr(card, "n_frames", None)
        if n is None:
            n = len(card.session.frames())
        if self.page._is_live(card.session):
            return "This session is recording right now, so it can't be merged. Stop the recording first."
        if not n:
            return "This session has no frames, so there's nothing to merge."
        return ""

    def attach(self):
        """Bring the cards in line with selection mode. LibraryPage calls this after every refresh."""
        present = set()
        for card in self.cards():
            ov = getattr(card, "select_overlay", None)
            if ov is None:
                ov = card.select_overlay = SelectOverlay(card)
                ov.toggled.connect(lambda c=card: self.toggle(c))
            key = self._key(card.session)
            why = self._why_not(card) if self.active else ""
            if not why:
                present.add(key)
            ov.set_state(not why, key in self.selected, why)
            ov.setVisible(self.active)
            if self.active:
                ov.raise_()
        self.selected = [k for k in self.selected if k in present]
        self._sync()

    def toggle(self, card):
        key = self._key(card.session)
        if key in self.selected:
            self.selected.remove(key)
        else:
            self.selected.append(key)
        card.select_overlay.set_state(True, key in self.selected)
        self._sync()

    def _sync(self):
        n = len(self.selected)
        self.count.setText(f"{n} selected")
        self.go_btn.setEnabled(n >= 2)
        self.go_btn.setToolTip("" if n >= 2 else "Pick at least two sessions.")
        for w in (self.count, self.go_btn, self.cancel_btn):
            w.setVisible(self.active)
        self.merge_btn.setVisible(not self.active)
        for w in self._hide:
            w.setVisible(not self.active)
        self.escape.setEnabled(self.active)
        if self.active:
            self.page.sub.setText("pick the sessions to merge. they're copied into one new session; "
                                  "the originals aren't changed.")

    def start(self):
        if self.active:
            return
        self._sub = self.page.sub.text()
        self.active = True
        self.selected = []
        self.attach()

    def cancel(self):
        if not self.active:
            return
        self.active = False
        self.selected = []
        self.attach()
        self.page.sub.setText(self._sub)

    def chosen(self):
        by_key = {self._key(c.session): c.session for c in self.cards()}
        return [by_key[k] for k in self.selected if k in by_key]

    def open_dialog(self):
        from rewnd.ui.merge_dialog import MergeDialog
        sessions = self.chosen()
        if len(sessions) < 2:
            return
        try:
            dlg = MergeDialog(sessions, self.page.cfg["capture"]["output_root"],
                              is_live=self.page._is_live, parent=self.page.window())
        except ValueError as e:
            self.page.sub.setText(str(e))
            return
        self.dialog = dlg
        dlg.finished.connect(self._closed)
        dlg.open()

    def _closed(self, _=None):
        self.dialog = None
        self.cancel()
        self.page.refresh()
