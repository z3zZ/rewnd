"""The export dialog's trim and cuts: the strip under the scrubber, the preview tag and the edit section.

These only show and change an edit dict (see rewnd/edit.py); the dialog owns it and saves it.
Nothing is made per frame, so a 10,000-frame session costs the same as a short one.
"""

from PySide6.QtCore import QPointF, QRectF, Qt, Signal
from PySide6.QtGui import QBrush, QFont, QPainter, QPainterPath, QPen
from PySide6.QtWidgets import QHBoxLayout, QLineEdit, QPushButton, QSizePolicy, QVBoxLayout, QWidget

from rewnd import edit as frame_edit
from rewnd.ui import theme
from rewnd.ui.widgets import PreviewView, Section, label

# Half the scrubber handle's width (10px plus a 1px border each side, from the stylesheet). The
# handle's centre travels from this far in at one end to this far in at the other, so the strip is
# inset by the same amount to sit exactly under it.
HANDLE_HALF = 6
MAX_LISTED = 40   # cuts listed one by one; past that a "+N more" line keeps the panel short


class TrimStrip(QWidget):
    """A thin bar under the scrubber: kept frames in the accent, removed ones hatched, the playhead,
    and the pending "cut from here" mark. Click or drag it to scrub."""
    seek = Signal(int)

    def __init__(self, parent=None):
        super().__init__(parent)
        self.setFixedHeight(12)
        self.setSizePolicy(QSizePolicy.Expanding, QSizePolicy.Fixed)
        self.setCursor(Qt.PointingHandCursor)
        self.n, self.removed, self.playhead, self.mark = 0, [], 0, None

    def set_state(self, n, removed_runs, playhead, mark=None):
        """removed_runs: (first, last) frame-list indexes; mark: index of a pending cut start."""
        self.n, self.removed, self.playhead, self.mark = n, removed_runs, playhead, mark
        self.update()

    def _x(self, pos):
        span = max(1.0, self.width() - 2 * HANDLE_HALF)
        return HANDLE_HALF + span * (pos / max(1, self.n - 1))

    def _span(self, a, b):
        """x range a run of frames covers: half a frame either side of the first and last."""
        x0, x1 = max(self._x(a - 0.5), 0.0), min(self._x(b + 0.5), float(self.width()))
        if self.n <= 1:
            x0, x1 = 0.0, float(self.width())
        return x0, max(x1, x0 + 1.5)   # a single removed frame in a long session still shows

    def _index_at(self, x):
        span = max(1.0, self.width() - 2 * HANDLE_HALF)
        return int(round(max(0.0, min(1.0, (x - HANDLE_HALF) / span)) * max(0, self.n - 1)))

    def mousePressEvent(self, e):
        if self.n and e.button() == Qt.LeftButton:
            self.seek.emit(self._index_at(e.position().x()))

    def mouseMoveEvent(self, e):
        if self.n and e.buttons() & Qt.LeftButton:
            self.seek.emit(self._index_at(e.position().x()))

    def paintEvent(self, _):
        p = QPainter(self)
        p.setRenderHint(QPainter.Antialiasing)
        h = self.height()
        bar = QRectF(0.5, 3.5, self.width() - 1, h - 7)
        clip = QPainterPath()
        clip.addRoundedRect(bar, 2.5, 2.5)
        p.setPen(Qt.NoPen)
        p.setBrush(theme.qcolor(theme.FIELD))
        p.drawPath(clip)
        if not self.n:
            return
        p.setClipPath(clip)
        p.fillRect(bar, theme.qcolor(theme.ACCENT, 170))       # kept
        hatch = QBrush(theme.qcolor(theme.TEXT_3), Qt.BDiagPattern)
        for a, b in self.removed:                                # removed: dimmed and hatched
            x0, x1 = self._span(a, b)
            r = QRectF(x0, bar.top(), x1 - x0, bar.height())
            p.fillRect(r, theme.qcolor(theme.FIELD))
            p.fillRect(r, hatch)
        if self.mark is not None:                                # the cut being marked
            a, b = sorted((self.mark, self.playhead))
            x0, x1 = self._span(a, b)
            p.fillRect(QRectF(x0, bar.top(), x1 - x0, bar.height()),
                       QBrush(theme.qcolor(theme.ACCENT_TEXT), Qt.DiagCrossPattern))
        p.setClipping(False)
        p.setPen(QPen(theme.qcolor(theme.BORDER), 1))
        p.setBrush(Qt.NoBrush)
        p.drawPath(clip)
        if self.mark is not None:
            x = self._x(self.mark)
            p.setPen(QPen(theme.qcolor(theme.ACCENT_TEXT), 2))
            p.drawLine(QPointF(x, 0), QPointF(x, h))
        x = self._x(self.playhead)
        p.setPen(QPen(theme.qcolor(theme.TEXT), 2))
        p.drawLine(QPointF(x, 0.5), QPointF(x, h - 0.5))


class TrimPreview(PreviewView):
    """The export preview, which dims a removed frame and tags it, leaving kept frames untouched."""

    def __init__(self, parent=None):
        super().__init__(parent)
        self.removed = False

    def set_removed(self, on):
        if on != self.removed:
            self.removed = on
            self.update()

    def paintEvent(self, e):
        super().paintEvent(e)
        if not self.removed or self.image is None or self.image.isNull():
            return
        p = QPainter(self)
        p.setRenderHint(QPainter.Antialiasing)
        r = self.image_rect()
        path = QPainterPath()
        path.addRoundedRect(r, 10, 10)
        p.setClipPath(path)
        p.fillRect(r, theme.qcolor(theme.BASE if theme.BASE.startswith("#") else "#DDF1FF", 165))
        p.fillRect(r, QBrush(theme.qcolor(theme.TEXT_3, 60), Qt.BDiagPattern))
        p.setClipping(False)
        f = QFont(theme.MONO, 10)
        f.setBold(True)
        p.setFont(f)
        text = "removed"
        tw = p.fontMetrics().horizontalAdvance(text)
        pill = QRectF(r.center().x() - tw / 2 - 12, r.top() + 14, tw + 24, 24)
        p.setPen(QPen(theme.qcolor(theme.ACCENT), 1))
        p.setBrush(theme.qcolor(theme.SURFACE))
        p.drawRoundedRect(pill, 12, 12)
        p.setPen(theme.qcolor(theme.ACCENT_TEXT))
        p.drawText(pill, Qt.AlignCenter, text)


def _button(text, tip, ghost=False):
    b = QPushButton(text)
    b.setToolTip(tip)
    b.setCursor(Qt.PointingHandCursor)
    b.setSizePolicy(QSizePolicy.Expanding, QSizePolicy.Fixed)
    if ghost:
        b.setObjectName("Ghost")
    return b


class EditSection(Section):
    """Collapsible "edit" card: trim the start and end, cut ranges out, and see what's left.

    It emits what the user asked for; the dialog changes the edit and calls refresh() with the result.
    """
    start_here = Signal()
    end_here = Signal()
    cut_from = Signal()
    cut_to = Signal()
    cuts_typed = Signal(list)
    clear_start = Signal()
    clear_end = Signal()
    remove_cut = Signal(int)
    restore = Signal()
    seek_frame = Signal(int)

    def __init__(self, expanded=False, parent=None):
        super().__init__("edit", expanded=expanded, parent=parent)
        self.last = None
        self.readout = label("", "Mono")
        self.readout.setWordWrap(True)
        self.add(self.readout)
        self.warn = label("", "Warn")
        self.warn.setWordWrap(True)
        self.warn.hide()
        self.add(self.warn)

        self.form.addWidget(label("trim", "FieldLabel"))
        row = QHBoxLayout()
        row.setSpacing(8)
        self.start_btn = _button("start here", "Start the video at the frame you're on.  Key: I")
        self.end_btn = _button("end here", "End the video at the frame you're on.  Key: O")
        self.start_btn.clicked.connect(self.start_here)
        self.end_btn.clicked.connect(self.end_here)
        row.addWidget(self.start_btn)
        row.addWidget(self.end_btn)
        self.add(row)

        self.form.addWidget(label("cut out a stretch", "FieldLabel"))
        row = QHBoxLayout()
        row.setSpacing(8)
        self.from_btn = _button("cut from here", "Mark where a cut begins, then scrub to where it ends.  Key: X")
        self.to_btn = _button("cut to here", "Cut out everything from the mark to the frame you're on.  Key: X")
        self.from_btn.clicked.connect(self.cut_from)
        self.to_btn.clicked.connect(self.cut_to)
        row.addWidget(self.from_btn)
        row.addWidget(self.to_btn)
        self.add(row)

        hint = ("Frame numbers to leave out, like 120-180, 400. 950- runs to the end. "
                "The frames stay on disk; they're only left out of the video.")
        self.form.addWidget(label("remove frames", "FieldLabel"))
        self.field = QLineEdit()
        self.field.setObjectName("Num")
        self.field.setPlaceholderText("e.g. 120-180, 400")
        self.field.setToolTip(hint)
        self.field.textEdited.connect(self._typed)
        self.field.editingFinished.connect(self._finished)
        self.add(self.field)
        self.field_err = label("", "Warn")
        self.field_err.setWordWrap(True)
        self.field_err.hide()
        self.add(self.field_err)

        self.items = QWidget()
        self.items_lay = QVBoxLayout(self.items)
        self.items_lay.setContentsMargins(0, 0, 0, 0)
        self.items_lay.setSpacing(0)
        self.add(self.items)

        self.restore_btn = QPushButton("restore all frames")
        self.restore_btn.setObjectName("Ghost")
        self.restore_btn.setCursor(Qt.PointingHandCursor)
        self.restore_btn.clicked.connect(self.restore)
        row = QHBoxLayout()
        row.addStretch(1)
        row.addWidget(self.restore_btn)
        self.add(row)

    # ---------- the text field ----------

    def _typed(self, text):
        try:
            cuts = frame_edit.parse_ranges(text, self.last)
        except ValueError as e:
            self.field_err.setText(str(e))
            self.field_err.show()
            return
        self.field_err.hide()
        self._from_field = True
        self.cuts_typed.emit(cuts)
        self._from_field = False

    def _finished(self):
        if self.field_err.isHidden():
            self.field.setText(frame_edit.format_ranges(self._cuts))

    _from_field = False
    _cuts = ()

    # ---------- showing the edit ----------

    def refresh(self, edit, readout, warn="", mark=None, last=None):
        """Show edit (normalised). readout: what's kept; warn: why export is blocked; mark: the
        frame number a cut is waiting to end at, if any; last: the session's last frame number."""
        self.last = last
        self._cuts = [list(c) for c in edit["cuts"]]
        self.readout.setText(readout)
        self.warn.setText(warn)
        self.warn.setVisible(bool(warn))
        self.from_btn.setText(f"cut from {mark:,} ✓" if mark is not None else "cut from here")
        self.to_btn.setEnabled(mark is not None)
        if not self._from_field:
            self.field.setText(frame_edit.format_ranges(self._cuts))
            self.field_err.hide()
        self.restore_btn.setEnabled(not frame_edit.is_empty(edit))
        self._list(edit)

    def _list(self, edit):
        while self.items_lay.count():
            it = self.items_lay.takeAt(0)
            if it.widget():
                it.widget().deleteLater()
        rows = []
        if edit["start"] is not None:
            rows.append((f"starts at frame {edit['start']:,}", edit["start"], self.clear_start.emit))
        if edit["end"] is not None:
            rows.append((f"ends at frame {edit['end']:,}", edit["end"], self.clear_end.emit))
        for i, (a, b) in enumerate(edit["cuts"][:MAX_LISTED]):
            text = f"cut {a:,}" if a == b else f"cut {a:,}–{b:,} · {b - a + 1:,} frames"
            rows.append((text, a, lambda i=i: self.remove_cut.emit(i)))
        for text, frame, drop in rows:
            w = QWidget()
            r = QHBoxLayout(w)
            r.setContentsMargins(0, 0, 0, 0)
            r.setSpacing(4)
            go = QPushButton(text)
            go.setObjectName("Ghost")
            go.setCursor(Qt.PointingHandCursor)
            go.setToolTip("Show this frame")
            go.setStyleSheet("text-align: left;")
            go.clicked.connect(lambda _=False, f=frame: self.seek_frame.emit(f))
            x = QPushButton("×")
            x.setObjectName("Ghost")
            x.setCursor(Qt.PointingHandCursor)
            x.setToolTip("Put these frames back")
            x.setAccessibleName(f"undo {text}")
            x.clicked.connect(lambda _=False, d=drop: d())
            r.addWidget(go, 1)
            r.addWidget(x)
            self.items_lay.addWidget(w)
        more = len(edit["cuts"]) - MAX_LISTED
        if more > 0:
            self.items_lay.addWidget(label(f"+{more:,} more cuts", "Faint"))
        self.items.setVisible(bool(rows))
