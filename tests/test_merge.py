"""Merge sessions: plan, copy, carry edits over, never touch the sources, and the dialog around it."""
import filecmp
import json
import os
import shutil
import threading
import time
from collections import namedtuple

import cv2
import numpy as np
import pytest

from rewnd import config, exporter, merge
from rewnd import edit as frame_edit
from rewnd.session import Session, list_sessions

from test_core import probe

T0 = 1_700_000_000.0


def make(root, n, t0, interval=10.0, size=(320, 180), title="", ev=None, edit=None, video=False, name=None):
    cfg = config.defaults()
    cfg["capture"]["interval"] = interval
    s = Session.create(root, cfg)
    if name:
        s.path = s.path.rename(s.path.parent / name)
    w, h = size
    for i in range(1, n + 1):
        img = np.full((h, w, 3), (i * 7) % 255, np.uint8)
        cv2.putText(img, str(i), (10, h // 2), cv2.FONT_HERSHEY_SIMPLEX, 1, (255, 255, 255), 2)
        cv2.imwrite(str(s.frames_dir / f"frame_{i:06d}.jpg"), img)
        s.log_frame(i, t0 + (i - 1) * interval, ev=(ev or {}).get(i, 0.0))
    s.meta.update(started=t0, ended=t0 + (n - 1) * interval, title=title)
    if edit is not None:
        s.meta["edit"] = edit
    s.save_meta()
    if video:
        (s.path / "rewnd_9x16_30s.mp4").write_bytes(b"\0" * 1000)
    return Session.open(s.path)


def snapshot(root):
    """Every file under root with its size, mtime and bytes of session.json: proof nothing changed."""
    out = []
    for p in sorted(root.rglob("*")):
        st = p.stat()
        out.append((str(p.relative_to(root)), p.is_dir(), st.st_size if p.is_file() else 0, st.st_mtime_ns,
                    p.read_bytes() if p.name in ("session.json", "frames.jsonl") else None))
    return out


def log(s):
    return [json.loads(line) for line in (s.path / "frames.jsonl").read_text().splitlines()]


def two(tmp_path, **kw):
    src = tmp_path / "src"
    a = make(src, 5, T0, name="a")
    b = make(src, 4, T0 + 3600, name="b", **kw)
    return src, a, b


# ---------- plan ----------

def test_plan_orders_totals_and_warns(tmp_path):
    src = tmp_path / "src"
    late = make(src, 3, T0 + 2 * 3600 + 630, interval=30.0, size=(640, 360), name="late")
    early = make(src, 4, T0, name="early")
    empty = make(src, 0, T0 + 99, name="empty")
    p = merge.plan_merge([late, empty, early], root=src)
    assert [r["name"] for r in p["sessions"]] == ["early", "late"]
    assert p["frames"] == 7 and [r["frames"] for r in p["sessions"]] == [4, 3]
    assert p["sessions"][0]["first"] == T0 and p["sessions"][0]["last"] == T0 + 30
    assert p["sessions"][0]["frame_size"] == (320, 180) and p["sessions"][1]["frame_size"] == (640, 360)
    assert p["frame_bytes"] == sum(f.stat().st_size for s in (early, late) for f in s.frames())
    assert p["bytes_needed"] > p["frame_bytes"] and p["enough_space"] and p["free"] > 0
    assert [s.path.name for s in p["skipped"]] == ["empty"]
    text = " ".join(p["warnings"])
    assert "different frame sizes (320×180, 640×360). the video will scale them to match." in text
    assert "every 10s, every 30s" in text and "play at different speeds" in text
    assert "the stopwatch will jump forward by 2h 10m" in text   # T0+30 -> T0+2h10m30s
    assert "has no frames, so it's skipped" in text
    assert not p["interleaved"] and "overlap" not in text


def test_plan_no_gap_warning_under_a_minute_and_overlap_warning(tmp_path):
    src = tmp_path / "src"
    a = make(src, 3, T0, name="a")
    b = make(src, 3, T0 + 20 + 50, name="b")    # 50 s after a's last frame
    p = merge.plan_merge([a, b])
    assert p["warnings"] == []
    c = make(src, 3, T0 + 5, name="c", edit={"cuts": [[2, 2]]})   # inside a's time range
    p = merge.plan_merge([a, c])
    assert p["interleaved"] and any("interleaved by capture time" in w and "can't be carried over" in w
                                    for w in p["warnings"])


def test_plan_refuses_fewer_than_two_with_frames(tmp_path):
    src = tmp_path / "src"
    a = make(src, 3, T0, name="a")
    e = make(src, 0, T0, name="e")
    for bad in ([], [a], [a, e], [a, a]):
        with pytest.raises(ValueError):
            merge.plan_merge(bad)
        with pytest.raises(ValueError):
            merge.merge_sessions(bad, src)


def test_jpeg_size_reads_header(tmp_path):
    p = tmp_path / "x.jpg"
    cv2.imwrite(str(p), np.zeros((123, 456, 3), np.uint8))
    assert merge.jpeg_size(p) == (456, 123)
    (tmp_path / "bad.jpg").write_bytes(b"nope")
    assert merge.jpeg_size(tmp_path / "bad.jpg") is None


# ---------- the merge ----------

def test_merge_two_copies_renumbers_and_keeps_sources(tmp_path):
    src = tmp_path / "src"
    b = make(src, 4, T0 + 3600, name="b", ev={2: 0.25}, interval=20.0, video=True)
    a = make(src, 5, T0, name="a", title="desk build", ev={5: -0.5})
    b.meta["ended"] = T0 + 9999
    b.save_meta()
    before = snapshot(src)
    calls = []
    m = merge.merge_sessions([b, a], src, progress=lambda d, t: calls.append((d, t)))
    assert [x for x in snapshot(src) if not x[0].startswith(m.path.name)] == before
    assert calls[-1] == (9, 9)
    frames = m.frames()
    assert [f.name for f in frames] == [f"frame_{i:06d}.jpg" for i in range(1, 10)]
    for new, old in zip(frames, a.frames() + b.frames()):
        assert filecmp.cmp(new, old, shallow=False)
    recs = log(m)
    assert [r["i"] for r in recs] == list(range(1, 10))
    assert [r["t"] for r in recs] == [x["t"] for x in log(a) + log(b)]
    assert recs[4]["ev"] == -0.5 and recs[6]["ev"] == 0.25 and sum("ev" in r for r in recs) == 2
    meta = m.meta
    assert meta["title"] == "desk build" and meta["started"] == T0 and meta["ended"] == T0 + 9999
    assert meta["interval"] == 10.0 and meta["look"] == a.meta["look"]
    assert meta["merged_from"] == [{"name": "a", "frames": 5, "started": T0},
                                   {"name": "b", "frames": 4, "started": T0 + 3600}]
    assert meta["parts"] == [{"resumed": T0 + 3600, "from_frame": 6}]
    assert "edit" not in meta and m.videos() == []
    assert m.path.name.endswith("_merged") and m.path.parent == src
    assert m.notes == []
    assert {s.path.name for s in list_sessions(src)} == {"a", "b", m.path.name}


def test_merge_three_and_custom_title(tmp_path):
    src = tmp_path / "src"
    c = make(src, 2, T0 + 7200, name="c")
    a = make(src, 3, T0, name="a")
    b = make(src, 4, T0 + 3600, name="b", title="not first")
    m = merge.merge_sessions([c, b, a], src, title="  whole day  ")
    assert m.meta["title"] == "whole day" and len(m.frames()) == 9
    assert [r["t"] for r in log(m)] == sorted(r["t"] for r in log(a) + log(b) + log(c))
    assert m.meta["parts"] == [{"resumed": T0 + 3600, "from_frame": 4}, {"resumed": T0 + 7200, "from_frame": 8}]
    m2 = merge.merge_sessions([b, c], src)
    assert m2.meta["title"] == "not first" and m2.path != m.path
    m3 = merge.merge_sessions([a, c], src)
    assert m3.meta["title"] == ""   # the first session has no name: the date title shows


def test_merge_interleaved_orders_by_time_and_drops_edits(tmp_path):
    src = tmp_path / "src"
    a = make(src, 4, T0, interval=10.0, name="a", edit={"start": 2})
    b = make(src, 4, T0 + 5, interval=10.0, name="b")
    m = merge.merge_sessions([a, b], src)
    assert [r["t"] for r in log(m)] == [T0, T0 + 5, T0 + 10, T0 + 15, T0 + 20, T0 + 25, T0 + 30, T0 + 35]
    names = [f.name for f in a.frames()]
    for k, f in enumerate(m.frames()):   # a, b, a, b ...
        other = (a if k % 2 == 0 else b).frames()[k // 2]
        assert filecmp.cmp(f, other, shallow=False)
    assert "parts" not in m.meta and "edit" not in m.meta
    assert m.notes and "weren't carried over" in m.notes[0]
    assert m.meta["merged_from"][0]["edit"]["start"] == 2   # recorded, not lost
    assert names == [f.name for f in a.frames()]


def test_ties_and_missing_timestamps_keep_session_order(tmp_path):
    src = tmp_path / "src"
    a = make(src, 3, T0, name="a")
    b = make(src, 3, T0 + 20, name="b")         # b's first frame at a's last frame's time
    lines = (a.path / "frames.jsonl").read_text().splitlines()
    (a.path / "frames.jsonl").write_text("\n".join([lines[0], lines[2]]) + "\n")   # frame 2 lost its line
    m = merge.merge_sessions([b, a], src)
    olds = a.frames() + b.frames()
    for new, old in zip(m.frames(), olds):
        assert filecmp.cmp(new, old, shallow=False)
    recs = log(m)
    assert "t" not in recs[1] and recs[1]["i"] == 2 and m.meta["parts"] == [{"resumed": T0 + 20, "from_frame": 4}]


def test_edits_translate_into_the_new_numbering(tmp_path):
    src = tmp_path / "src"
    a = make(src, 10, T0, name="a", edit={"start": 3, "end": 8, "cuts": [[5, 5]]})
    b = make(src, 6, T0 + 1000, name="b", edit={"start": 2, "end": 5, "cuts": [[3, 3]]})
    c = make(src, 8, T0 + 2000, name="c", edit={"start": 2, "end": 6, "cuts": [[4, 4]]})
    m = merge.merge_sessions([a, b, c], src)
    # a: 1-10, b: 11-16, c: 17-24
    assert m.meta["edit"] == {"start": 3, "end": 22,
                              "cuts": [[5, 5], [9, 11], [13, 13], [16, 17], [20, 20]]}
    kept = [p for s in (a, b, c) for p in s.kept_frames()]
    got = m.kept_frames()
    assert len(got) == len(kept)
    for new, old in zip(got, kept):
        assert filecmp.cmp(new, old, shallow=False)


def test_edits_with_gaps_in_numbering_and_whole_parts_removed(tmp_path):
    src = tmp_path / "src"
    a = make(src, 6, T0, name="a", edit={"start": 99})          # trims every frame away
    (a.frames()[2]).unlink()                                      # a's numbers: 1 2 4 5 6
    a = Session.open(a.path)
    b = make(src, 4, T0 + 1000, name="b", edit={"cuts": [[2, 3]]})
    c = make(src, 3, T0 + 2000, name="c", edit={"end": 0})        # junk end: normalised away
    m = merge.merge_sessions([a, b, c], src)
    kept = [p for s in (a, b, c) for p in s.kept_frames()]
    assert [p.name for p in kept] == ["frame_000001.jpg", "frame_000004.jpg",
                                      "frame_000001.jpg", "frame_000002.jpg", "frame_000003.jpg"]
    got = m.kept_frames()
    assert len(got) == len(kept) and all(filecmp.cmp(n, o, shallow=False) for n, o in zip(got, kept))
    assert frame_edit.normalise(m.meta["edit"]) == m.meta["edit"]


def test_cancel_and_copy_failure_leave_nothing(tmp_path, monkeypatch):
    src, a, b = two(tmp_path)
    before = snapshot(src)
    cancel = threading.Event()

    def prog(d, t):
        if d >= 3:
            cancel.set()
    monkeypatch.setattr(merge, "needed_bytes", lambda b, n: (b, b))
    with pytest.raises(merge.MergeCancelled):
        merge.merge_sessions([a, b], src, progress=prog, cancel=cancel)
    assert snapshot(src) == before

    real = shutil.copy2
    count = {"n": 0}

    def flaky(s, d, **kw):
        count["n"] += 1
        if count["n"] == 6:
            raise OSError("disk went away")
        return real(s, d, **kw)
    monkeypatch.setattr(merge.shutil, "copy2", flaky)
    with pytest.raises(OSError, match="disk went away"):
        merge.merge_sessions([a, b], src)
    assert snapshot(src) == before

    def short(s, d, **kw):   # a copy that comes out a byte short is caught before it becomes a session
        real(s, d, **kw)
        if str(d).endswith("frame_000007.jpg"):
            with open(d, "r+b") as f:
                f.truncate(os.path.getsize(d) - 1)
    monkeypatch.setattr(merge.shutil, "copy2", short)
    with pytest.raises(merge.MergeError, match="frame_000007"):
        merge.merge_sessions([a, b], src)
    assert snapshot(src) == before
    assert not [d for d in src.iterdir() if d.name.startswith(".")]


def test_not_enough_space(tmp_path, monkeypatch):
    src, a, b = two(tmp_path)
    before = snapshot(src)
    Usage = namedtuple("Usage", "total used free")
    monkeypatch.setattr(merge.shutil, "disk_usage", lambda p: Usage(10 ** 9, 10 ** 9 - 1000, 1000))
    with pytest.raises(merge.NotEnoughSpace, match="not enough free space"):
        merge.merge_sessions([a, b], src)
    assert snapshot(src) == before
    p = merge.plan_merge([a, b], root=src)
    assert not p["enough_space"] and any("not enough free space" in w for w in p["warnings"])


def test_list_sessions_skips_dot_folders_and_cleanup_stale(tmp_path):
    src, a, b = two(tmp_path)
    half = src / ".merging-abc"
    (half / "frames").mkdir(parents=True)
    (half / "session.json").write_text("{}")
    (half / "frames" / "frame_000001.jpg").write_bytes(b"x")
    assert {s.path.name for s in list_sessions(src)} == {"a", "b"}
    assert merge.cleanup_stale(src) == 0          # fresh: could be a merge in progress
    old = 1_000_000_000
    for p in (half, half / "frames", half / "session.json"):
        os.utime(p, (old, old))
    keep = src / ".other"
    keep.mkdir()
    os.utime(keep, (old, old))
    assert merge.cleanup_stale(src) == 1
    assert not half.exists() and keep.exists() and a.path.exists() and b.path.exists()


def test_merged_session_exports(tmp_path):
    src = tmp_path / "src"
    a = make(src, 6, T0, name="a")
    b = make(src, 6, T0 + 600, name="b", size=(480, 270))
    m = merge.merge_sessions([a, b], src)
    exp = dict(config.DEFAULTS["export"], target_seconds=1, aspect="original", size=360, hold_end=0)
    out = exporter.export(m, m.meta["look"], exp, m.meta["overlay"])
    dur, (w, h) = probe(out)
    assert out.exists() and dur > 0.5 and (w, h) == (320, 180)


def test_still_safe_to_remove(tmp_path):
    src, a, b = two(tmp_path)
    m = merge.merge_sessions([a, b], src)
    ok, keep = merge.still_safe_to_remove(m, [a, b])
    assert ok == [a, b] and keep == []
    ok, keep = merge.still_safe_to_remove(m, [a, b], is_live=lambda s: s.path.name == "a")
    assert ok == [b] and keep[0][1] == "it's recording right now"
    shutil.copy(b.frames()[0], b.frames_dir / "frame_000099.jpg")
    ok, keep = merge.still_safe_to_remove(m, [a, b])
    assert ok == [a] and "new frames" in keep[0][1]


def test_remove_originals_uses_a_private_trash_and_never_deletes(tmp_path, monkeypatch):
    """Points the trash at a folder in tmp_path (XDG_DATA_HOME), never the real one."""
    import sys
    if not sys.platform.startswith("linux"):
        pytest.skip("redirecting the trash is only reliable on Linux")
    src, a, b = two(tmp_path)
    home = tmp_path / "home"
    (home / "Trash" / "files").mkdir(parents=True)
    (home / "Trash" / "info").mkdir(parents=True)
    monkeypatch.setenv("XDG_DATA_HOME", str(home))
    monkeypatch.setenv("HOME", str(tmp_path))
    from PySide6.QtCore import QStandardPaths
    assert QStandardPaths.writableLocation(QStandardPaths.GenericDataLocation) == str(home)
    moved, not_moved = merge.remove_originals([a])
    assert moved == [a] and not_moved == [] and not a.path.exists()
    assert (home / "Trash" / "files" / "a" / "frames").is_dir()
    # no trash: the folder stays where it is
    shutil.rmtree(home / "Trash")
    (home / "Trash").write_text("not a folder")
    moved, not_moved = merge.remove_originals([b])
    assert moved == [] and not_moved[0][0] is b and b.path.is_dir() and len(b.frames()) == 4


# ---------- UI ----------

@pytest.fixture
def app():
    os.environ.setdefault("QT_QPA_PLATFORM", "offscreen")
    from PySide6.QtWidgets import QApplication
    from rewnd.ui import theme
    a = QApplication.instance() or QApplication([])
    theme.load_fonts()
    theme.apply("black")
    a.setStyleSheet(theme.stylesheet())
    return a


def library(tmp_path, root):
    from rewnd.ui.library_page import LibraryPage
    cfg = config.defaults()
    cfg["capture"]["output_root"] = str(root)
    page = LibraryPage(cfg)
    page.resize(1100, 800)
    page.show()
    page.refresh()
    return page


def cards(page):
    return {page.flow.itemAt(i).widget().session.path.name: page.flow.itemAt(i).widget()
            for i in range(page.flow.count())}


def test_selection_mode(tmp_path, app):
    from PySide6.QtCore import Qt
    from PySide6.QtTest import QTest
    src = tmp_path / "src"
    make(src, 3, T0, name="a")
    make(src, 3, T0 + 900, name="b")
    make(src, 0, T0 + 1800, name="empty")
    live = make(src, 2, T0 + 2700, name="live")
    page = library(tmp_path, src)
    page.set_live_session(live.path)
    sel = page.merging
    assert not sel.active and sel.merge_btn.isVisible()
    sel.merge_btn.click()
    assert sel.active and sel.go_btn.isVisible() and not sel.go_btn.isEnabled()
    c = cards(page)
    assert not c["empty"].select_overlay.selectable and "no frames" in c["empty"].select_overlay.toolTip()
    assert not c["live"].select_overlay.selectable and "recording" in c["live"].select_overlay.toolTip()
    QTest.mouseClick(c["empty"].select_overlay, Qt.LeftButton)
    QTest.mouseClick(c["live"].select_overlay, Qt.LeftButton)
    assert sel.count.text() == "0 selected"
    QTest.mouseClick(c["a"].select_overlay, Qt.LeftButton)
    assert sel.count.text() == "1 selected" and not sel.go_btn.isEnabled()
    QTest.mouseClick(c["b"].select_overlay, Qt.LeftButton)
    assert sel.count.text() == "2 selected" and sel.go_btn.isEnabled()
    page.refresh()                                  # selection survives a rebuild of the cards
    assert sel.count.text() == "2 selected" and cards(page)["a"].select_overlay.selected
    QTest.mouseClick(cards(page)["b"].select_overlay, Qt.LeftButton)
    assert sel.count.text() == "1 selected"
    QTest.mouseClick(cards(page)["b"].select_overlay, Qt.LeftButton)
    sel.go_btn.click()                              # opens the dialog with the picked sessions
    d = sel.dialog
    assert [s.path.name for s in d.sources] == ["a", "b"] and d.isVisible()
    d.reject()
    assert sel.dialog is None and not sel.active    # closing it leaves selection mode
    sel.merge_btn.click()
    sel.cancel_btn.click()
    assert not sel.active and not cards(page)["a"].select_overlay.isVisible()
    page.close()


def make_dialog(tmp_path, app, n=2, **kw):
    from rewnd.ui.merge_dialog import MergeDialog
    src = tmp_path / "src"
    ss = [make(src, 4, T0 + k * 3600, name=f"s{k}", video=(k == 0)) for k in range(n)]
    d = MergeDialog(ss, src, **kw)
    d.show()
    app.processEvents()
    return d, ss, src


def wait(app, cond, secs=20):
    import time
    end = time.time() + secs
    while time.time() < end and not cond():
        app.processEvents()
        time.sleep(0.01)
    return cond()


def test_dialog_review_working_done_keep(tmp_path, app):
    d, ss, src = make_dialog(tmp_path, app)
    assert d.state == "review"
    assert "copied, not changed" in d.copy_note.text()
    d.name_edit.setText("one long day")
    d.merge_btn.click()
    assert d.state in ("working", "done")
    assert wait(app, lambda: d.state == "done")
    assert "merged 8 frames into one long day" in d.done_title.text()
    assert "2 sessions" in d.question.text() and "1 exported video" in d.question.text()
    assert not d.trash_btn.isEnabled() and d.trash_btn.text().endswith("(3)")
    assert d.keep_btn.isDefault() and not d.trash_btn.autoDefault()
    d.close()
    assert all(s.path.is_dir() for s in ss)
    names = {s.path.name for s in list_sessions(src)}
    assert len(names) == 3


def test_countdown_enter_and_escape(tmp_path, app, monkeypatch):
    from PySide6.QtCore import Qt
    from PySide6.QtTest import QTest
    from rewnd.ui import merge_dialog
    calls = []
    monkeypatch.setattr(merge_dialog.merge, "remove_originals", lambda ss: calls.append(ss) or (list(ss), []))
    d, ss, src = make_dialog(tmp_path, app)
    d.merge_btn.click()
    assert wait(app, lambda: d.state == "done")
    b = d.trash_btn
    assert not b.isEnabled()
    for key in (Qt.Key_Return, Qt.Key_Enter, Qt.Key_Space):
        QTest.keyClick(b, key)
    b.click()
    assert calls == []
    d._tick()
    assert b.text().endswith("(2)") and not b.isEnabled()
    d._tick()
    d._tick()
    assert b.isEnabled() and "(" not in b.text()
    # hidden and shown again: the wait starts over
    d.hide()
    d.show()
    app.processEvents()
    assert not b.isEnabled() and b.text().endswith("(3)")
    for _ in range(3):
        d._tick()
    assert b.isEnabled()
    # Enter, even with the destructive button focused, never presses it
    b.setFocus()
    QTest.keyClick(b, Qt.Key_Return)
    QTest.keyClick(d, Qt.Key_Return)
    assert calls == []
    assert not d.isVisible()     # Enter pressed "keep the originals"
    assert all(s.path.is_dir() for s in ss)

    d2, ss2, _ = make_dialog(tmp_path / "two", app)
    d2.merge_btn.click()
    assert wait(app, lambda: d2.state == "done")
    QTest.keyClick(d2, Qt.Key_Escape)
    assert not d2.isVisible() and calls == [] and all(s.path.is_dir() for s in ss2)


def test_trash_path_reports_what_moved(tmp_path, app, monkeypatch):
    from rewnd.ui import merge_dialog
    calls = []

    def fake(sessions):
        calls.append([s.path.name for s in sessions])
        return [sessions[0]], [(sessions[1], "the trash wouldn't take it")]
    monkeypatch.setattr(merge_dialog.merge, "remove_originals", fake)
    d, ss, src = make_dialog(tmp_path, app)
    d.merge_btn.click()
    assert wait(app, lambda: d.state == "done")
    for _ in range(3):
        d._tick()
    d.trash_btn.click()
    assert calls == [["s0", "s1"]]
    text = d.result_label.text()
    assert text.startswith("moved 1 session to the ")
    assert "couldn't move “" in text and "wouldn't take it. it's left in place." in text
    assert d.state == "removed" and d.close_btn.isVisible()


def test_trash_skips_sources_that_changed(tmp_path, app, monkeypatch):
    from rewnd.ui import merge_dialog
    calls = []
    monkeypatch.setattr(merge_dialog.merge, "remove_originals", lambda ss: calls.append(list(ss)) or (list(ss), []))
    live = {"name": None}
    d, ss, src = make_dialog(tmp_path, app, is_live=lambda s: s.path.name == live["name"])
    d.merge_btn.click()
    assert wait(app, lambda: d.state == "done")
    for _ in range(3):
        d._tick()
    live["name"] = "s0"    # started recording into it meanwhile
    d.trash_btn.click()
    assert [s.path.name for s in calls[0]] == ["s1"]
    assert "recording" in d.result_label.text()


def test_dialog_cancel_while_working(tmp_path, app, monkeypatch):
    from rewnd.ui import merge_dialog
    started = threading.Event()
    real = merge.merge_sessions

    def slow(*a, cancel=None, **kw):
        started.set()
        while not cancel.is_set():
            time.sleep(0.005)
        return real(*a, cancel=cancel, **kw)
    monkeypatch.setattr(merge_dialog.merge, "merge_sessions", slow)
    d, ss, src = make_dialog(tmp_path, app)
    before = snapshot(src)
    d.merge_btn.click()
    assert d.state == "working" and started.wait(5)
    d.close()
    assert d.job is None or not d.job.thread.isRunning()
    assert snapshot(src) == before
