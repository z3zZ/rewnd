"""Carrying on into an earlier session: the metadata, the window with the demo camera, the library
action and the after-a-crash prompt."""
import hashlib
import json
import os
import time

import cv2
import numpy as np
import pytest

os.environ.setdefault("QT_QPA_PLATFORM", "offscreen")
pytest.importorskip("PySide6")

from rewnd import config, exporter  # noqa: E402
from rewnd.session import Session, frame_number, list_sessions  # noqa: E402

from test_core import make_session, probe  # noqa: E402


# ---------- the session on its own ----------

def add_frames(s, first, n, t0, interval, w=320, h=180):
    for i in range(first, first + n):
        img = np.full((h, w, 3), (i * 5) % 255, np.uint8)
        cv2.imwrite(str(s.frames_dir / f"frame_{i:06d}.jpg"), img)
        s.log_frame(i, t0 + (i - first) * interval)


def test_recorded_seconds_leaves_out_the_gap(tmp_path):
    s, cfg = make_session(tmp_path, n=10, w=320, h=180, interval=10.0)   # 90s of shots
    assert s.recorded_seconds() == pytest.approx(s.duration()) == pytest.approx(90.0)
    first, cleared = s.begin_part(now=1_700_100_000.0)
    assert (first, cleared) == (11, False)
    add_frames(s, 11, 4, 1_700_100_000.0, 10.0)                          # 30s more, a day later
    s = Session.open(s.path)
    assert s.duration() > 80_000
    assert s.recorded_seconds() == pytest.approx(120.0)
    # damaged parts never break it: bad entries are skipped
    s.meta["parts"] = [{"from_frame": "x"}, None, {"from_frame": True}, {"from_frame": 11}]
    assert s.part_starts() == [11]
    assert s.recorded_seconds() == pytest.approx(120.0)


def test_begin_part_keeps_everything_but_a_trim_end(tmp_path):
    s, cfg = make_session(tmp_path, n=6, w=320, h=180)
    s.meta["ended"] = 123.0
    s.save_meta()
    # another Session object (the export dialog's) wrote an edit and a title meanwhile
    other = Session.open(s.path)
    other.update_meta(edit={"start": 2, "end": 5, "cuts": [[3, 3]]}, title="desk")
    started = s.meta["started"]
    first, cleared = s.begin_part(now=500.0)
    assert (first, cleared) == (7, True)
    disk = json.loads((s.path / "session.json").read_text())
    assert disk["ended"] is None and disk["started"] == started and disk["title"] == "desk"
    assert disk["edit"] == {"start": 2, "end": None, "cuts": [[3, 3]]}
    assert disk["parts"] == [{"resumed": 500.0, "from_frame": 7}]
    assert s.begin_part(now=600.0) == (7, False)        # a second carry-on appends, nothing to clear
    assert [p["resumed"] for p in Session.open(s.path).meta["parts"]] == [500.0, 600.0]


def test_two_part_session_exports_in_order(tmp_path, monkeypatch):
    s, cfg = make_session(tmp_path, n=10, w=320, h=180, interval=10.0)
    t1 = 1_700_000_000.0 + 3600                                          # an hour after part one began
    s.begin_part(now=t1)
    add_frames(s, 11, 10, t1, 10.0)
    s = Session.open(s.path)
    kept = s.kept_frames()
    assert [frame_number(p) for p in kept] == list(range(1, 21))
    stamps = s.timestamps()
    assert [stamps[frame_number(p)] for p in kept] == sorted(stamps.values())
    seen = []
    monkeypatch.setattr(exporter.imaging, "draw_overlays", lambda img, ov, el, wall: seen.append(el))
    exp = dict(cfg["export"], length_mode="fps", fps=10, hold_end=0, deflicker=False)
    dur, _ = probe(exporter.export(s, cfg["look"], exp, dict(cfg["overlay"], timer=True)))
    assert 1.8 < dur < 2.2                                               # all 20 frames, both parts
    # the stopwatch is real time, so it jumps across the gap, like it does over a cut
    want = [i * 10.0 for i in range(10)] + [3600 + i * 10.0 for i in range(10)]
    assert sorted(seen) == pytest.approx(want)


# ---------- the window ----------

@pytest.fixture
def app():
    from PySide6.QtWidgets import QApplication
    a = QApplication.instance() or QApplication([])
    from rewnd.ui import theme
    theme.apply("black", theme.DEFAULT_ACCENT)
    theme.load_fonts()
    a.setStyleSheet(theme.stylesheet())
    return a


def wait(app, cond, secs):
    end = time.time() + secs
    while time.time() < end and not cond():
        app.processEvents()
        time.sleep(0.02)
    return cond()


@pytest.fixture
def make_window(tmp_path, monkeypatch, app):
    monkeypatch.setenv("XDG_CONFIG_HOME", str(tmp_path / "cfg"))
    from rewnd import camera
    monkeypatch.setattr(camera, "FAKE", True)
    monkeypatch.setattr(config, "CONFIG_PATH", tmp_path / "cfg" / "config.json")
    from rewnd.ui.main_window import MainWindow
    made = []

    def make(**capture):
        cfg = config.defaults()
        cfg["capture"].update(output_root=str(tmp_path / "out"), interval=0.5, auto_export=False)
        cfg["capture"].update(capture)
        cfg["ui"]["check_updates"] = False
        w = MainWindow(cfg)
        w.show()
        made.append(w)
        assert wait(app, lambda: w.engine.status == "live", 10)
        app.processEvents()
        return w
    yield make
    for w in made:
        if w.session is not None:
            w.stop_recording()
        w.jobs and wait(app, lambda: not w.jobs, 30)
        w.close()


def frame_hashes(s):
    return {p.name: hashlib.sha1(p.read_bytes()).hexdigest() for p in s.frames()}


def record(app, w, more):
    """Wait until `more` new frames have landed."""
    target = w.engine.shot_count + more
    assert wait(app, lambda: w.engine.shot_count >= target, 15)


def test_stop_then_carry_on_into_the_same_session(app, make_window):
    w = make_window()
    cfg = w.cfg
    w.start_recording()
    record(app, w, 3)
    w.stop_recording()
    (s,) = list_sessions(cfg["capture"]["output_root"])
    meta1 = dict(s.meta)
    n1 = len(s.frames())
    before = frame_hashes(s)
    # trimmed and cut in the export dialog, then the settings moved on
    Session.open(s.path).update_meta(edit={"start": 2, "end": n1, "cuts": [[2, 2]]})
    cfg["capture"]["interval"] = 1.0
    cfg["export"]["aspect"] = "1:1" if meta1["export"]["aspect"] != "1:1" else "16:9"
    cfg["look"]["rotate"] = 90 if meta1["look"].get("rotate") != 90 else 0
    w.record.set_recording(None)   # what the UI shows when idle: the setting
    assert w.record.int_spin.value() == pytest.approx(1.0)

    assert w.continue_recording(s.path)
    assert w.session is not None and w.resumed and w.engine.interval == pytest.approx(0.5)
    assert w.record.int_spin.value() == pytest.approx(0.5), "shows what it's recording at"
    assert not w.record.int_spin.isEnabled()
    assert cfg["capture"]["interval"] == 1.0, "continuing never changes the setting"
    assert w.toast.isVisible() and w.toast.title.text() == "carrying on"
    assert "trim end is cleared" in w.toast.body.text() and "scale" not in w.toast.body.text()
    disk = json.loads((s.path / "session.json").read_text())
    assert disk["ended"] is None and disk["parts"][0]["from_frame"] == n1 + 1
    record(app, w, 3)
    w.stop_recording()
    assert w.record.int_spin.value() == pytest.approx(1.0) and w.record.int_spin.isEnabled()
    assert cfg["capture"]["interval"] == 1.0

    (s2,) = list_sessions(cfg["capture"]["output_root"])
    assert s2.path == s.path
    nums = [frame_number(p) for p in s2.frames()]
    assert nums == list(range(1, len(nums) + 1)) and len(nums) >= n1 + 3
    after = frame_hashes(s2)
    assert {k: after[k] for k in before} == before, "the first part's frames are untouched"
    log = [json.loads(line) for line in (s2.path / "frames.jsonl").read_text().splitlines()]
    assert [r["i"] for r in log] == nums
    m = s2.meta
    assert m["started"] == meta1["started"]
    assert m["ended"] and m["ended"] > meta1["ended"]
    assert len(m["parts"]) == 1 and m["parts"][0]["from_frame"] == n1 + 1
    assert m["parts"][0]["resumed"] > meta1["ended"]
    assert m["edit"] == {"start": 2, "end": None, "cuts": [[2, 2]]}
    assert (m["look"], m["overlay"], m["export"]) == (meta1["look"], meta1["overlay"], meta1["export"])
    assert m["interval"] == meta1["interval"] == 0.5
    w.close()
    assert config.load()["capture"]["interval"] == 1.0


def test_carry_on_auto_exports_the_whole_session(app, make_window):
    w = make_window()
    w.start_recording()
    record(app, w, 3)
    w.stop_recording()
    (s,) = list_sessions(w.cfg["capture"]["output_root"])
    Session.open(s.path).update_meta(resolution="640x480")   # shot at another size back then
    w.cfg["capture"]["auto_export"] = True
    w.cfg["export"].update(target_seconds=2, aspect="9:16", size=480)
    assert w.continue_recording(s)
    assert "scale the two parts" in w.toast.body.text()
    record(app, w, 3)
    w.stop_recording()
    assert wait(app, lambda: not w.jobs, 60)
    s = Session.open(s.path)
    assert len(s.videos()) == 1
    assert w.toast.title.text() == "video ready"
    assert s.meta["resolution"] == "640x480"


def test_auto_stop_and_elapsed_count_from_carrying_on(app, make_window):
    w = make_window(auto_stop_minutes=60)
    w.start_recording()
    record(app, w, 2)
    w.stop_recording()
    (s,) = list_sessions(w.cfg["capture"]["output_root"])
    Session.open(s.path).update_meta(started=time.time() - 5 * 3600)   # began hours ago
    assert w.continue_recording(s.path)
    w._tick()
    assert w.session is not None, "auto-stop must not fire straight away"
    w.record._tick()
    assert w.record.stat_elapsed.value.text().startswith("00:00:0")
    w.go(1)
    app.processEvents()
    w.rec_bar.refresh()
    assert w.rec_bar.elapsed.text().startswith("0:0")
    w.engine.run_started = time.time() - 3601
    w._tick()
    assert w.session is None
    assert Session.open(s.path).meta["started"] < time.time() - 4 * 3600


def test_refusals(app, make_window, tmp_path):
    w = make_window()
    w.start_recording()
    record(app, w, 2)
    w.stop_recording()
    (s,) = list_sessions(w.cfg["capture"]["output_root"])
    w.start_recording()
    other = w.session
    assert not w.continue_recording(s.path)
    assert w.toast.title.text() == "already recording" and w.session is other
    w.stop_recording()
    assert not w.continue_recording(tmp_path / "out" / "not-there")
    assert w.toast.title.text() == "session's gone" and w.session is None
    w.engine.status = "connecting"   # the thread only writes status on a change, so this holds
    try:
        assert not w.continue_recording(s.path)
        assert w.toast.title.text() == "no camera yet"
        assert w._continue_blocked() == "Wait for the camera to come up first."
    finally:
        w.engine.status = "live"
    assert Session.open(s.path).meta["ended"], "a refusal writes nothing"


def test_library_action(app, make_window):
    w = make_window()
    for _ in range(2):
        w.start_recording()
        record(app, w, 2)
        w.stop_recording()
        time.sleep(1.1)   # session folders are named to the second
    w.start_recording()
    w.go(1)
    app.processEvents()
    cards = [w.library.flow.itemAt(i).widget() for i in range(w.library.flow.count())]
    assert len(cards) == 3
    for c in cards:
        assert not c.continue_action.isEnabled()
        assert c.continue_action.toolTip() == "Stop the recording first."
    actions = [a.text() for a in cards[0].continue_action.parent().actions() if a.text()]
    assert actions.index("continue recording") == actions.index("rename…") - 1
    w.stop_recording()
    app.processEvents()
    cards = [w.library.flow.itemAt(i).widget() for i in range(w.library.flow.count())]
    assert all(c.continue_action.isEnabled() for c in cards)
    target = cards[-1].session.path   # the oldest
    cards[-1].continue_action.trigger()
    app.processEvents()
    assert w.session is not None and w.session.path == target and w.resumed
    assert w.stack.currentIndex() == 0
    w.stop_recording()


def unfinished(root, frames_ago, n=3):
    """A session that never got its "ended", as a crash leaves it, last shot `frames_ago` seconds ago."""
    cfg = config.defaults()
    cfg["capture"]["interval"] = 0.4
    s = Session.create(root, cfg)
    now = time.time()
    add_frames(s, 1, n, now - frames_ago - (n - 1) * 5, 5.0)
    return s, now - frames_ago


def test_crash_prompt_leave_it(app, make_window, tmp_path):
    s, last = unfinished(tmp_path / "out", 600)
    w = make_window()
    assert wait(app, lambda: w.toast.isVisible(), 3)
    assert w.toast.title.text() == "last session didn't finish"
    assert w.toast.body.text() == f"3 frames from {s.title.lower()}. Carry on into it?"
    assert w.session is None, "never carries on without the click"
    buttons = {b.text(): b for b in w.toast.findChildren(type(w.update_btn)) if b.isVisible()}
    assert {"continue it", "leave it", "dismiss"} <= set(buttons)
    buttons["leave it"].click()
    app.processEvents()
    assert not w.toast.isVisible() and w.session is None
    assert Session.open(s.path).meta["ended"] == pytest.approx(last, abs=0.01)
    w.check_unfinished()
    assert not w.toast.isVisible(), "asks once"


def test_crash_prompt_continue_it(app, make_window, tmp_path):
    s, _ = unfinished(tmp_path / "out", 60)
    w = make_window()
    assert wait(app, lambda: w.toast.isVisible(), 3)
    buttons = {b.text(): b for b in w.toast.findChildren(type(w.update_btn)) if b.isVisible()}
    buttons["continue it"].click()
    app.processEvents()
    assert w.session is not None and w.session.path == s.path and w.resumed
    record(app, w, 2)
    w.stop_recording()
    m = Session.open(s.path).meta
    assert m["ended"] and m["parts"][0]["from_frame"] == 4


def test_no_crash_prompt_for_finished_or_old_sessions(app, make_window, tmp_path):
    root = tmp_path / "out"
    old, _ = unfinished(root, 13 * 3600)
    os.utime(old.path / "frames.jsonl", (time.time() - 13 * 3600,) * 2)
    time.sleep(1.1)
    done, _ = unfinished(root, 60)
    done.update_meta(ended=time.time())
    time.sleep(1.1)
    empty = Session.create(root, config.defaults())   # crashed before its first shot
    assert empty.meta["ended"] is None
    w = make_window()
    for _ in range(20):
        app.processEvents()
        time.sleep(0.02)
    assert not w.toast.isVisible()
    # and never for the session that is recording now
    w.start_recording()
    w.check_unfinished()
    assert not w.toast.isVisible()
    w.stop_recording()
