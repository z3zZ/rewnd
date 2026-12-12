"""Trim and cuts at export: the edit in session.json, the frames it keeps, the exporter and the dialog."""
import json
import os

import pytest

from rewnd import edit as frame_edit
from rewnd import exporter
from rewnd.session import Session, frame_number

from test_core import make_session, probe


def nums(frames):
    return [frame_number(p) for p in frames]


def snapshot(s):
    """Name, size and mtime of every file under frames/, to prove an export changed none of them."""
    return sorted((p.name, p.stat().st_size, p.stat().st_mtime_ns) for p in s.frames_dir.iterdir())


# ---------- the edit itself ----------

def test_missing_or_garbled_edit_means_every_frame():
    for junk in (None, "", 7, [], "120-180", {"start": "5"}, {"cuts": "1-4"}, {"cuts": [["a", 3], None, [1]]},
                 {"start": True, "end": False}, {"start": float("nan"), "end": float("inf")}, {"start": 0},
                 {"start": -3, "end": -1}, {"cuts": [[-9, -2]]}):
        assert frame_edit.normalise(junk) == frame_edit.empty(), junk
        assert frame_edit.is_empty(junk)


def test_normalise_swaps_clamps_and_merges():
    e = frame_edit.normalise({"start": 90, "end": 10.0, "cuts": [[20, 15], [14, 14], 40, [41, 45], [-5, 2],
                                                                [30, 33], [31, 32]]})
    assert e == {"start": 10, "end": 90, "cuts": [[1, 2], [14, 20], [30, 33], [40, 45]]}
    assert frame_edit.normalise({"start": 1})["start"] is None     # starting at 1 is no trim
    assert frame_edit.normalise({"end": 5, "extra": 1}) == {"start": None, "end": 5, "cuts": []}


def test_parse_and_format_ranges_round_trip():
    assert frame_edit.parse_ranges("120-180, 400, 950-", last=1000) == [[120, 180], [400, 400], [950, 1000]]
    assert frame_edit.parse_ranges("  ") == []
    assert frame_edit.parse_ranges("-5; 10 – 12  20..22 30 to 31 41-40", last=99) == \
        [[1, 5], [10, 12], [20, 22], [30, 31], [40, 41]]
    assert frame_edit.parse_ranges("3-6, 5-9, 10") == [[3, 10]]
    for bad in ("abc", "1-2-3", "-", "12x", "0", "5-0"):
        with pytest.raises(ValueError):
            frame_edit.parse_ranges(bad, last=50)
    with pytest.raises(ValueError, match="no frame 60"):
        frame_edit.parse_ranges("40-60", last=50)
    with pytest.raises(ValueError):
        frame_edit.parse_ranges("40-")           # an open end needs to know the last frame
    for cuts in ([], [[1, 1]], [[3, 9], [12, 12], [100, 2000]]):
        text = frame_edit.format_ranges(cuts)
        assert frame_edit.parse_ranges(text) == cuts
    assert frame_edit.format_ranges([[400, 400], [120, 180]]) == "120-180, 400"


def test_keeper_trim_and_cuts():
    keep = frame_edit.keeper({"start": 3, "end": 20, "cuts": [[5, 6], [6, 9], [15, 15]]})
    assert [n for n in range(1, 25) if keep(n)] == [3, 4, 10, 11, 12, 13, 14, 16, 17, 18, 19, 20]
    assert keep(None)      # a frame without a number can't be addressed, so it is never cut
    mask = frame_edit.kept_mask([1, 2, 3, 4, 5, 6], {"cuts": [[2, 3], [6, 6]]})
    assert mask == [True, False, False, True, True, False]
    assert frame_edit.runs(mask) == [(1, 2), (5, 5)] and frame_edit.runs(mask, True) == [(0, 0), (3, 4)]
    stamps = {n: n * 10.0 for n in range(1, 7)}
    assert frame_edit.kept_seconds([1, 2, 3, 4, 5, 6], stamps, mask) == 10.0   # only 4 -> 5


def test_trim_helpers_never_leave_a_reversed_trim():
    e = frame_edit.with_end(frame_edit.with_start({}, 50), 80)
    assert (e["start"], e["end"]) == (50, 80)
    assert frame_edit.with_start(e, 90) == {"start": 90, "end": None, "cuts": []}
    assert frame_edit.with_end(e, 10) == {"start": None, "end": 10, "cuts": []}
    e = frame_edit.with_cut(frame_edit.with_cut(e, 60, 65), 64, 70)
    assert e["cuts"] == [[60, 70]]
    assert frame_edit.without_cut(e, 0)["cuts"] == [] and frame_edit.without_cut(e, 5) == e


# ---------- the session ----------

def test_kept_frames(tmp_path):
    s, _ = make_session(tmp_path, n=30, w=64, h=36)
    assert s.kept_frames() == s.frames()          # no edit: exactly as before
    s.meta["edit"] = {"start": 4, "end": 25, "cuts": [[10, 12], [11, 14], [20, 20]]}
    assert nums(s.kept_frames()) == [4, 5, 6, 7, 8, 9, 15, 16, 17, 18, 19, 21, 22, 23, 24, 25]
    assert s.kept_frames(s.frames()[:6]) == s.frames()[3:6]       # filters a list it's given
    s.meta["edit"] = "garbage"
    assert s.kept_frames() == s.frames()
    assert len(s.frames()) == 30


def test_edit_survives_another_session_object_saving(tmp_path):
    """The dialog saves through one Session object while the recorder holds another for the same
    folder. Stopping the recording must neither wipe the edit nor put old keys back over it."""
    s, _ = make_session(tmp_path, n=5, w=64, h=36)
    recorder = Session.open(s.path)
    dialog = Session.open(s.path)
    dialog.update_meta(edit={"start": 2, "end": None, "cuts": []})
    recorder.meta["ended"] = 123.0
    recorder.save_meta()
    on_disk = json.loads((s.path / "session.json").read_text())
    assert on_disk["ended"] == 123.0 and on_disk["edit"]["start"] == 2
    assert recorder.meta["edit"]["start"] == 2          # so its auto-export uses the trim too
    dialog.update_meta(title="renamed")                  # only that key; "ended" stays
    on_disk = json.loads((s.path / "session.json").read_text())
    assert on_disk["ended"] == 123.0 and on_disk["title"] == "renamed"


# ---------- the exporter ----------

def test_plan_and_describe_on_an_edited_session(tmp_path):
    s, _ = make_session(tmp_path, n=40, w=64, h=36)
    s.meta["edit"] = {"start": 6, "cuts": [[20, 29]]}
    kept = s.kept_frames()
    assert len(kept) == 25
    fps = {"length_mode": "fps", "fps": 25, "hold_end": 0}
    assert exporter.plan(len(kept), fps) == list(range(25))
    assert max(i for smp in exporter.plan_samples(len(kept), dict(fps, smooth="strong")) for i, _ in smp) == 24
    assert exporter.describe(len(kept), fps, removed=15) == "1.0s at 25 fps · 25 frames · 15 removed"
    target = {"length_mode": "target", "target_seconds": 10, "fps": 30, "hold_end": 0}
    assert exporter.describe(1080, target, removed=120) == "10.0s at 30 fps · uses 300 of 1,080 frames · 120 removed"
    assert exporter.describe(40, fps) == "1.6s at 25 fps · all 40 frames"    # unchanged without an edit
    assert exporter.describe(0, fps, removed=40) == "every frame is removed"


def test_export_uses_kept_frames_and_never_touches_sources(tmp_path, monkeypatch):
    s, cfg = make_session(tmp_path, n=40, w=320, h=180)
    s.meta["edit"] = {"start": 6, "end": 35, "cuts": [[15, 24]]}      # 20 frames kept
    before = snapshot(s)
    meta_before = (s.path / "session.json").read_text()
    used, stamps = [], []
    real_render = exporter.imaging.render

    def spy_render(raw, *a, **k):
        used.append(int(raw[0, 0, 0]))       # make_session fills frame i with (i * 5) % 255
        return real_render(raw, *a, **k)
    monkeypatch.setattr(exporter.imaging, "render", spy_render)
    monkeypatch.setattr(exporter.imaging, "draw_overlays", lambda img, ov, el, wall: stamps.append(el))
    exp = dict(cfg["export"], length_mode="fps", fps=10, hold_end=0, deflicker=False)
    out = exporter.export(s, cfg["look"], exp, dict(cfg["overlay"], timer=True))
    dur, _ = probe(out)
    assert 1.8 < dur < 2.2                                   # 20 kept frames at 10 fps
    # stopwatch: 0 at the first kept frame, then real time, jumping over the cut (shots are 22s apart;
    # frames render in parallel, so the calls arrive in any order)
    assert sorted(stamps) == pytest.approx([(n - 6) * 22.0 for n in list(range(6, 15)) + list(range(25, 36))])
    # smooth motion blends neighbouring shots, but only kept ones
    out = exporter.export(s, cfg["look"], dict(exp, smooth="strong"), cfg["overlay"])
    kept_values = {(i * 5) % 255 for i in list(range(6, 15)) + list(range(25, 36))}
    assert set(used) <= {v + d for v in kept_values for d in (-2, -1, 0, 1, 2)}   # allowing jpeg wobble
    assert set(used) >= {(i * 5) % 255 for i in (6, 14, 25, 35)}
    assert snapshot(s) == before
    assert (s.path / "session.json").read_text() == meta_before
    assert len(s.frames()) == 40


def test_unedited_session_exports_as_before(tmp_path):
    s, cfg = make_session(tmp_path, n=30, w=320, h=180)
    exp = dict(cfg["export"], length_mode="fps", fps=15, hold_end=0, deflicker=False)
    dur, _ = probe(exporter.export(s, cfg["look"], exp, cfg["overlay"]))
    assert 1.8 < dur < 2.2


def test_export_refuses_when_every_frame_is_removed(tmp_path):
    s, cfg = make_session(tmp_path, n=10, w=64, h=36)
    s.meta["edit"] = {"cuts": [[1, 10]]}
    with pytest.raises(RuntimeError, match="Every frame is removed"):
        exporter.export(s, cfg["look"], cfg["export"], cfg["overlay"])
    assert not list(s.path.glob("*.mp4")) and len(s.frames()) == 10


# ---------- the export dialog ----------

def _app():
    os.environ.setdefault("QT_QPA_PLATFORM", "offscreen")
    from PySide6.QtWidgets import QApplication
    app = QApplication.instance() or QApplication([])
    from rewnd.ui import theme
    theme.load_fonts()
    app.setStyleSheet(theme.stylesheet())
    return app


def _wait(app, cond, secs):
    import time
    end = time.time() + secs
    while time.time() < end and not cond():
        app.processEvents()
        time.sleep(0.02)
    return cond()


def test_dialog_edits_and_saves_per_session(tmp_path):
    from PySide6.QtCore import Qt
    from PySide6.QtTest import QTest
    app = _app()
    from rewnd.ui.export_dialog import ExportDialog
    s, cfg = make_session(tmp_path, n=40, w=320, h=180)
    s.meta["edit"] = {"cuts": [[30, 31]]}
    s.meta["export"].update(length_mode="fps", fps=10, hold_end=0, deflicker=False)
    s.save_meta()
    s = Session.open(s.path)
    d = ExportDialog(s, cfg, cfg["ui"]["accent"])
    d.show()
    app.processEvents()
    es = d.edit_section
    assert not es.body.isVisible()                    # collapsed: quick export is unchanged
    assert d.kept == 38 and "2 removed" in d.summary.text()
    assert es.field.text() == "30-31"

    d.scrub.setValue(4)                               # frame 5
    es.start_btn.click()
    d.scrub.setValue(34)                              # frame 35
    QTest.keyClick(d, Qt.Key_O)
    assert (d.edit["start"], d.edit["end"]) == (5, 35)
    d.scrub.setValue(9)
    QTest.keyClick(d, Qt.Key_X)                       # mark at 10
    assert d.mark == 10 and es.to_btn.isEnabled()
    QTest.keyClick(d, Qt.Key_Right)
    QTest.keyClick(d, Qt.Key_Right)
    QTest.keyClick(d, Qt.Key_Left)
    assert d.scrub.value() == 10
    es.to_btn.click()                                 # cut 10-11
    assert d.edit["cuts"] == [[10, 11], [30, 31]] and d.mark is None
    assert d.preview.removed                          # sitting on frame 11, which is cut
    d.scrub.setValue(12)
    assert not d.preview.removed

    es.field.setFocus()
    QTest.keyClicks(es.field, "x")                    # typed into the field, not taken as "cut"
    assert d.mark is None and not es.field_err.isHidden()
    es.field.setText("")
    QTest.keyClicks(es.field, "10-11, 20-22, 30-31")
    assert d.edit["cuts"] == [[10, 11], [20, 22], [30, 31]] and es.field_err.isHidden()
    d.scrub.setFocus()
    assert d.kept == 31 - 7

    # remove a cut with its ×; the list shows start, end, then the cuts
    rows = [es.items_lay.itemAt(i).widget() for i in range(es.items_lay.count())]
    texts = [r.findChildren(type(es.start_btn))[0].text() for r in rows]
    assert texts[0] == "starts at frame 5" and texts[1] == "ends at frame 35" and texts[3].startswith("cut 20–22")
    rows[3].findChildren(type(es.start_btn))[1].click()
    assert d.edit["cuts"] == [[10, 11], [30, 31]]

    # "use as my defaults" never carries the edit
    seen = []
    d.saved_defaults.connect(lambda *a: seen.append(a))
    d.defaults_btn.click()
    assert seen and all("start" not in x and "cuts" not in x for x in seen[0])

    d.export_btn.click()
    assert _wait(app, lambda: d.job is None and s.videos(), 60)
    on_disk = json.loads((s.path / "session.json").read_text())
    assert on_disk["edit"] == {"start": 5, "end": 35, "cuts": [[10, 11], [30, 31]]}
    dur, _ = probe(s.videos()[0])
    assert 2.5 < dur < 2.9                           # 27 kept frames at 10 fps

    # removing every frame blocks export; closing saves the change without exporting
    es.field.setText("")
    QTest.keyClicks(es.field, "1-40")
    assert d.kept == 0 and not d.export_btn.isEnabled() and not es.warn.isHidden()
    assert d.summary.text() == "every frame is removed"
    es.restore_btn.click()
    assert d.kept == 40 and d.export_btn.isEnabled()
    d.scrub.setValue(0)
    QTest.keyClick(d, Qt.Key_X)
    d.scrub.setValue(2)
    QTest.keyClick(d, Qt.Key_X)
    d.close()
    assert json.loads((s.path / "session.json").read_text())["edit"] == {"start": None, "end": None,
                                                                         "cuts": [[1, 3]]}
    assert len(s.frames()) == 40


def test_dialog_on_a_session_still_recording(tmp_path):
    """The dialog snapshots the frames; a trim made at the last frame still includes later ones."""
    import cv2
    import numpy as np
    app = _app()
    from rewnd.ui.export_dialog import ExportDialog
    s, cfg = make_session(tmp_path, n=10, w=64, h=36)
    s.meta["ended"] = None
    s.save_meta()
    d = ExportDialog(Session.open(s.path), cfg, cfg["ui"]["accent"])
    d.show()
    app.processEvents()
    d.scrub.setValue(2)
    d.start_here()
    d.scrub.setValue(9)
    d.end_here()                      # the last frame so far: "through the end"
    assert d.edit == {"start": 3, "end": None, "cuts": []}
    d.reject()                        # Escape: still saves the edit
    for i in (11, 12):                # the recorder keeps going
        cv2.imwrite(str(s.frames_dir / f"frame_{i:06d}.jpg"), np.zeros((36, 64, 3), np.uint8))
    s.meta["ended"] = 99.0            # and stops, saving its own copy of the meta, which has no edit
    s.save_meta()
    after = Session.open(s.path)
    assert after.meta["ended"] == 99.0 and after.edit() == {"start": 3, "end": None, "cuts": []}
    assert nums(after.kept_frames()) == [3, 4, 5, 6, 7, 8, 9, 10, 11, 12]
    assert s.meta["edit"]["start"] == 3          # the recorder's object picked it up, for auto-export


def test_dialog_without_edit_writes_no_edit(tmp_path):
    app = _app()
    from rewnd.ui.export_dialog import ExportDialog
    s, cfg = make_session(tmp_path, n=6, w=64, h=36)
    d = ExportDialog(s, cfg, cfg["ui"]["accent"])
    d.show()
    app.processEvents()
    assert "removed" not in d.summary.text() and d.edit_section.readout.text() == "keeping all 6 frames"
    d.close()
    assert "edit" not in json.loads((s.path / "session.json").read_text())
