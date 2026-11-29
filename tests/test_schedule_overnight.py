"""Scheduled exposure across midnight, across several days, at the switch itself and on
daylight-saving days; the window checks; and v1.2.0 schedules loading unchanged.

Every test pins its own time zone, so the results don't depend on the computer running them.
"""
import json
from datetime import datetime, timedelta
from zoneinfo import ZoneInfo

import pytest

from rewnd import config, schedule

LONDON = ZoneInfo("Europe/London")
NEW_YORK = ZoneInfo("America/New_York")
UTC = ZoneInfo("UTC")


def sched(**kw):
    cfg = config.defaults()["exposure_schedule"]
    cfg.update(**kw)
    return schedule.clean(cfg)


def day_night(start="08:00", end="16:00", day=-7.0, night=-4.0, **kw):
    return sched(mode="day", profiles=[{"name": "day", "start": start, "end": end, "value": day}],
                 night_value=night, **kw)


def ts(tz, y, mo, d, h=0, mi=0, s=0, fold=0):
    return datetime(y, mo, d, h, mi, s, tzinfo=tz, fold=fold).timestamp()


def name_at(cfg, tz, *when, **kw):
    return schedule.fixed_slot_at(cfg, ts(tz, *when, **kw), tz).name


def switches(cfg, tz, start, hours, step=60, recording=True):
    """Run a Schedule like the capture engine does and list [(local time, profile)] at each change."""
    s = schedule.Schedule(cfg, tz=tz)
    out, prev = [], None
    for k in range(int(hours * 3600 / step) + 1):
        now = start + k * step
        st = s.update(now, recording=recording)
        if st["key"] != prev:
            out.append((datetime.fromtimestamp(now, tz).strftime("%a %H:%M"), st["name"]))
            prev = st["key"]
    return out


# ---------- a window that crosses midnight ----------

def test_window_with_end_before_start_runs_into_the_next_day():
    cfg = sched(mode="fixed", profiles=[{"name": "dark", "start": "17:00", "end": "08:00", "value": -3}],
                night_value=-7)
    assert name_at(cfg, UTC, 2026, 11, 27, 16, 59) == "night"
    assert name_at(cfg, UTC, 2026, 11, 27, 17, 0) == "dark"
    assert name_at(cfg, UTC, 2026, 11, 27, 23, 59, 59) == "dark"
    assert name_at(cfg, UTC, 2026, 11, 28, 0, 0) == "dark"          # midnight changes nothing
    assert name_at(cfg, UTC, 2026, 11, 28, 7, 59, 59) == "dark"
    assert name_at(cfg, UTC, 2026, 11, 28, 8, 0) == "night"         # end is exclusive
    # it is fifteen hours long, not rejected and not empty
    res = schedule.check_windows(cfg)
    assert res["empty"] == [] and res["errors"] == []
    assert res["gaps"] == [(8 * 60, 17 * 60)]
    # the next switch, asked late in the evening, is tomorrow morning
    p = schedule.plan_at(cfg, ts(UTC, 2026, 11, 27, 23, 0), UTC)
    assert p.slot.name == "dark" and p.next_at == ts(UTC, 2026, 11, 28, 8, 0) and p.next_slot.name == "night"
    # and asked just after midnight it is still this morning
    p = schedule.plan_at(cfg, ts(UTC, 2026, 11, 28, 0, 30), UTC)
    assert p.next_at == ts(UTC, 2026, 11, 28, 8, 0)


def test_day_window_itself_may_cross_midnight():
    """Night-shift worker: the "day" profile is 22:00 to 06:00 and night is the rest."""
    cfg = day_night("22:00", "06:00")
    assert name_at(cfg, UTC, 2026, 11, 27, 23, 0) == "day"
    assert name_at(cfg, UTC, 2026, 11, 28, 3, 0) == "day"
    assert name_at(cfg, UTC, 2026, 11, 28, 12, 0) == "night"


def test_day_mode_night_covers_everything_else():
    cfg = day_night("08:00", "16:00")
    for h in range(24):
        assert name_at(cfg, UTC, 2026, 11, 27, h, 30) == ("day" if 8 <= h < 16 else "night")
    res = schedule.check_windows(cfg)
    assert res["errors"] == [] and res["gaps"] == [(16 * 60, 8 * 60)]
    assert res["notes"] == ["Night runs 16:00–08:00, every day."]


def test_day_mode_ignores_other_saved_profiles():
    """Switching from custom to day + night keeps the other profiles saved but doesn't run them."""
    cfg = sched(mode="day", profiles=[{"name": "day", "start": "08:00", "end": "16:00", "value": -7},
                                      {"name": "late", "start": "22:00", "end": "02:00", "value": -3}])
    assert len(cfg["profiles"]) == 2
    assert name_at(cfg, UTC, 2026, 11, 27, 23, 0) == "night"
    cfg["mode"] = "fixed"
    assert name_at(cfg, UTC, 2026, 11, 27, 23, 0) == "late"


# ---------- sessions longer than a day ----------

def test_overnight_session_21_to_09():
    start = ts(LONDON, 2026, 11, 27, 21, 0)
    assert switches(day_night(), LONDON, start, 12) == [("Fri 21:00", "night"), ("Sat 08:00", "day")]


def test_session_longer_than_24_hours_keeps_switching():
    """50 hours from Friday 21:00: every switch lands on the clock time, on every day."""
    start = ts(LONDON, 2026, 11, 27, 21, 0)
    assert switches(day_night(), LONDON, start, 50) == [
        ("Fri 21:00", "night"), ("Sat 08:00", "day"), ("Sat 16:00", "night"),
        ("Sun 08:00", "day"), ("Sun 16:00", "night"),
    ]


def test_profile_comes_from_the_clock_not_from_when_the_session_started():
    """Schedules started at different times (or days apart) agree at any given moment."""
    cfg = day_night()
    probe = ts(LONDON, 2026, 12, 3, 9, 30)
    seen = set()
    for days_before in (0, 1, 2, 6):
        s = schedule.Schedule(cfg, tz=LONDON)
        s.update(probe - days_before * 86400 - 3600, recording=True)   # "session start"
        seen.add(s.update(probe, recording=True)["name"])
    assert seen == {"day"}
    # a Schedule that is only asked once, days into a run, is right straight away
    assert schedule.Schedule(cfg, tz=LONDON).update(probe + 12 * 3600, recording=True)["name"] == "night"


def test_many_midnights_custom_windows():
    cfg = sched(mode="fixed", night_value=-5,
                profiles=[{"name": "day", "start": "08:00", "end": "17:00", "value": -7},
                          {"name": "dark", "start": "17:00", "end": "08:00", "value": -3}])
    start = ts(LONDON, 2026, 11, 27, 12, 0)
    got = switches(cfg, LONDON, start, 72)
    assert got == [("Fri 12:00", "day"), ("Fri 17:00", "dark"), ("Sat 08:00", "day"), ("Sat 17:00", "dark"),
                   ("Sun 08:00", "day"), ("Sun 17:00", "dark"), ("Mon 08:00", "day")]
    assert schedule.check_windows(cfg)["gaps"] == []


# ---------- the moment of switching ----------

def test_the_switch_happens_on_the_second():
    cfg = day_night("08:00", "16:00", day=-7, night=-4, ease_minutes=0)
    s = schedule.Schedule(cfg, tz=LONDON)
    before = s.update(ts(LONDON, 2026, 11, 27, 15, 59, 59), recording=True)
    assert before["name"] == "day" and before["value"] == -7
    assert before["next_at"] == ts(LONDON, 2026, 11, 27, 16, 0) and before["next_name"] == "night"
    at = s.update(ts(LONDON, 2026, 11, 27, 16, 0, 0), recording=True)
    assert at["name"] == "night" and at["value"] == -4 and not at["easing"]     # no ramp: instant
    assert at["next_at"] == ts(LONDON, 2026, 11, 28, 8, 0) and at["next_name"] == "day"


def test_the_switch_ramps_instead_of_jumping():
    """With a 5 minute ramp the value starts moving at the switch and never jumps."""
    cfg = day_night("08:00", "16:00", day=-7, night=-4, ease_minutes=5)
    s = schedule.Schedule(cfg, tz=LONDON)
    t0 = ts(LONDON, 2026, 11, 27, 16, 0)
    assert s.update(t0 - 1, recording=True)["value"] == -7
    values = [s.update(t0 + k, recording=True)["value"] for k in range(0, 301)]
    assert values[0] == -7                                    # the switch second itself: nothing yet
    assert values[150] == pytest.approx(-5.5, abs=0.01)       # halfway through, halfway there
    assert values[-1] == -4
    steps = [b - a for a, b in zip(values, values[1:])]
    assert all(0 <= d < 0.02 for d in steps)                  # monotonic, under 1/50 stop a second
    st = s.update(t0 + 60, recording=True)
    assert st["name"] == "night" and st["target"] == -4       # the profile itself flipped at 16:00
    assert s.update(t0 + 400, recording=True)["easing"] is False


def test_ramp_carries_across_midnight():
    """A switch at 23:58 with a 5 minute ramp finishes at 00:03 the next day."""
    cfg = day_night("09:00", "23:58", day=-7, night=-3, ease_minutes=5)
    s = schedule.Schedule(cfg, tz=LONDON)
    t0 = ts(LONDON, 2026, 11, 27, 23, 58)
    s.update(t0 - 1, recording=True)
    s.update(t0, recording=True)                 # the engine asks every second; the ramp starts here
    assert s.update(t0 + 150, recording=True)["value"] == pytest.approx(-5.0, abs=0.01)   # 00:00:30
    assert s.update(t0 + 300, recording=True)["value"] == -3


# ---------- daylight saving ----------

def test_spring_forward_day_follows_the_wall_clock():
    """Europe/London, 29 March 2026: 01:00 jumps to 02:00, so the night is an hour shorter."""
    cfg = day_night("08:00", "16:00")
    start = ts(LONDON, 2026, 3, 28, 12, 0)
    assert switches(cfg, LONDON, start, 48) == [
        ("Sat 12:00", "day"), ("Sat 16:00", "night"), ("Sun 08:00", "day"), ("Sun 16:00", "night"),
        ("Mon 08:00", "day"),
    ]
    p = schedule.plan_at(cfg, ts(LONDON, 2026, 3, 28, 20, 0), LONDON)
    assert p.next_at == ts(LONDON, 2026, 3, 29, 8, 0)
    assert p.next_at - ts(LONDON, 2026, 3, 28, 16, 0) == 15 * 3600   # 16 clock hours, 15 real ones


def test_fall_back_day_follows_the_wall_clock():
    """Europe/London, 25 October 2026: 02:00 goes back to 01:00, so the night is an hour longer."""
    cfg = day_night("08:00", "16:00")
    start = ts(LONDON, 2026, 10, 24, 12, 0)
    assert switches(cfg, LONDON, start, 48) == [
        ("Sat 12:00", "day"), ("Sat 16:00", "night"), ("Sun 08:00", "day"), ("Sun 16:00", "night"),
        ("Mon 08:00", "day"),
    ]
    p = schedule.plan_at(cfg, ts(LONDON, 2026, 10, 24, 20, 0), LONDON)
    assert p.next_at == ts(LONDON, 2026, 10, 25, 8, 0)
    assert p.next_at - ts(LONDON, 2026, 10, 24, 16, 0) == 17 * 3600


@pytest.mark.parametrize("tz, d_before, d_change", [
    (NEW_YORK, (2026, 3, 7), (2026, 3, 8)),      # US spring forward, 02:00 -> 03:00
    (NEW_YORK, (2026, 10, 31), (2026, 11, 1)),   # US fall back, 02:00 -> 01:00
    (LONDON, (2026, 3, 28), (2026, 3, 29)),
    (LONDON, (2026, 10, 24), (2026, 10, 25)),
])
def test_overnight_window_on_changeover_nights(tz, d_before, d_change):
    """A 17:00 to 08:00 window across the changeover night: on at 17:00, off at 08:00 on the clock,
    and the announced next switch is always the moment the profile really changes."""
    cfg = sched(mode="fixed", night_value=-7,
                profiles=[{"name": "dark", "start": "17:00", "end": "08:00", "value": -3}])
    start = ts(tz, *d_before, 12, 0)
    s = schedule.Schedule(cfg, tz=tz)
    announced, prev, changes = None, None, []
    for k in range(0, 31 * 60):     # 31 hours: the autumn night is an hour longer
        now = start + k * 60
        st = s.update(now, recording=True)
        if prev is not None and st["key"] != prev:
            changes.append(datetime.fromtimestamp(now, tz).strftime("%d %H:%M"))
            assert announced == now               # what the UI promised is what happened
        prev, announced = st["key"], st["next_at"]
    assert changes == [f"{d_before[2]:02d} 17:00", f"{d_change[2]:02d} 08:00", f"{d_change[2]:02d} 17:00"]


def test_window_edge_inside_the_skipped_hour():
    """London, 29 March 2026: 01:30 doesn't exist. A window starting then starts when the clock
    jumps from 01:00 to 02:00, and the announced time says so."""
    cfg = sched(mode="fixed", night_value=-7,
                profiles=[{"name": "late", "start": "01:30", "end": "05:00", "value": -3}])
    jump = ts(UTC, 2026, 3, 29, 1, 0)                      # 01:00 GMT becomes 02:00 BST
    assert schedule.fixed_slot_at(cfg, jump - 1, LONDON).name == "night"      # 00:59:59
    assert schedule.fixed_slot_at(cfg, jump, LONDON).name == "late"           # 02:00:00
    p = schedule.plan_at(cfg, jump - 3600, LONDON)
    assert p.next_at == jump and p.next_slot.name == "late"


def test_window_edge_inside_the_repeated_hour():
    """London, 25 October 2026: 01:30 happens twice. A window ending at 01:30 ends the first time,
    comes back when the clock returns to 01:00, and ends again at the second 01:30. Each of those
    is announced correctly."""
    cfg = sched(mode="fixed", night_value=-7,
                profiles=[{"name": "late", "start": "22:00", "end": "01:30", "value": -3}])
    first = ts(LONDON, 2026, 10, 25, 1, 30, fold=0)
    back = ts(UTC, 2026, 10, 25, 1, 0)                     # 02:00 BST becomes 01:00 GMT
    second = ts(LONDON, 2026, 10, 25, 1, 30, fold=1)
    assert first < back < second
    now, seen = ts(LONDON, 2026, 10, 24, 23, 0), []
    for _ in range(4):
        p = schedule.plan_at(cfg, now, LONDON)
        seen.append((p.next_at, p.next_slot.name))
        now = p.next_at
    assert seen[:3] == [(first, "night"), (back, "late"), (second, "night")]
    assert seen[3] == (ts(LONDON, 2026, 10, 25, 22, 0), "late")


def test_local_clock_default_still_works():
    """Without a pinned zone (how the app runs) the computer's clock is used."""
    cfg = day_night()
    noon = datetime(2026, 11, 27, 12, 0).timestamp()
    p = schedule.plan_at(cfg, noon)
    assert p.slot.name == "day" and p.next_at == datetime(2026, 11, 27, 16, 0).timestamp()


# ---------- checking the windows ----------

def test_overlap_is_reported_with_names_and_times():
    cfg = sched(mode="fixed", profiles=[{"name": "day", "start": "08:00", "end": "16:00", "value": -7},
                                        {"name": "dusk", "start": "15:00", "end": "18:00", "value": -5}])
    res = schedule.check_windows(cfg)
    assert res["overlaps"] == [(0, 1, [(15 * 60, 16 * 60)])]
    assert res["errors"] == ["“day” and “dusk” overlap from 15:00 to 16:00. “day” is used "
                             "then, because it is higher in the list. Change the times so they don't overlap."]
    # and the schedule still does what the message says
    assert name_at(cfg, UTC, 2026, 11, 27, 15, 30) == "day"
    assert name_at(cfg, UTC, 2026, 11, 27, 16, 30) == "dusk"


def test_overlap_across_midnight_is_reported():
    cfg = sched(mode="fixed", profiles=[{"name": "dark", "start": "17:00", "end": "08:00", "value": -3},
                                        {"name": "early", "start": "06:00", "end": "09:00", "value": -5},
                                        {"name": "late", "start": "23:00", "end": "01:00", "value": -2}])
    res = schedule.check_windows(cfg)
    assert (0, 1, [(6 * 60, 8 * 60)]) in res["overlaps"]
    assert (0, 2, [(23 * 60, 1 * 60)]) in res["overlaps"]       # one span, joined across midnight
    assert any("23:00 to 01:00" in e for e in res["errors"])


def test_gaps_are_reported():
    cfg = sched(mode="fixed", profiles=[{"name": "day", "start": "08:00", "end": "16:00", "value": -7},
                                        {"name": "dark", "start": "17:00", "end": "07:30", "value": -3}])
    res = schedule.check_windows(cfg)
    assert res["errors"] == []
    assert res["gaps"] == [(7 * 60 + 30, 8 * 60), (16 * 60, 17 * 60)]
    assert res["notes"] == ["No window covers 07:30–08:00 and 16:00–17:00. The night value is used then."]


def test_touching_windows_have_no_gap_and_no_overlap():
    cfg = sched(mode="fixed", profiles=[{"name": "day", "start": "08:00", "end": "17:00", "value": -7},
                                        {"name": "dark", "start": "17:00", "end": "08:00", "value": -3}])
    res = schedule.check_windows(cfg)
    assert res["overlaps"] == [] and res["gaps"] == [] and res["errors"] == []
    assert res["notes"] == ["The windows cover the whole day, so the night value is never used."]


def test_window_with_no_length_is_reported_not_treated_as_all_day():
    cfg = sched(mode="fixed", profiles=[{"name": "odd", "start": "09:00", "end": "09:00", "value": -7}])
    res = schedule.check_windows(cfg)
    assert res["empty"] == [0]
    assert res["errors"] == ["“odd” starts and ends at 09:00, so it never runs. Set a different end time."]
    assert name_at(cfg, UTC, 2026, 11, 27, 9, 0) == "night"
    assert schedule.check_windows(day_night("09:00", "09:00"))["errors"][0].startswith("The day window")


def test_sun_mode_has_nothing_to_check():
    res = schedule.check_windows(sched(mode="sun"))
    assert res["errors"] == [] and res["notes"] == []


# ---------- saved schedules from v1.2.0 ----------

V1_2_SINGLE = {"mode": "fixed", "profiles": [{"name": "desk", "start": "07:30", "end": "18:15", "value": -6.5}],
               "night_value": -3.5, "sun_profile": 0, "ease_minutes": 12.0,
               "location": {"source": "manual", "query": "Leeds", "lat": 53.8, "lon": -1.55, "label": "Leeds"}}
V1_2_MULTI = {"mode": "fixed", "night_value": -4.0, "sun_profile": 1, "ease_minutes": 25.0,
              "profiles": [{"name": "day", "start": "08:00", "end": "16:00", "value": -7.0},
                           {"name": "late", "start": "22:00", "end": "02:00", "value": -3.0}],
              "location": {"source": "system", "query": "", "lat": None, "lon": None, "label": ""}}


def load_with(tmp_path, sched_cfg, **extra):
    path = tmp_path / "config.json"
    path.write_text(json.dumps({"exposure_schedule": sched_cfg, **extra}), encoding="utf-8")
    return config.load(path), path


def same_behaviour(old, new):
    """Same profile, value and next switch at every quarter hour for three days."""
    old, new = schedule.clean(old), schedule.clean(new)
    t0 = ts(LONDON, 2026, 11, 27, 0, 0)
    for k in range(3 * 96):
        a, b = schedule.plan_at(old, t0 + k * 900, LONDON), schedule.plan_at(new, t0 + k * 900, LONDON)
        assert (a.slot.name, a.slot.value, a.next_at) == (b.slot.name, b.slot.value, b.next_at)


def test_v1_2_single_window_schedule_becomes_day_mode_with_nothing_changed(tmp_path):
    cfg, path = load_with(tmp_path, V1_2_SINGLE)
    got = cfg["exposure_schedule"]
    assert got["mode"] == "day"
    assert {k: v for k, v in got.items() if k != "mode"} == {k: v for k, v in V1_2_SINGLE.items() if k != "mode"}
    same_behaviour(V1_2_SINGLE, got)
    assert json.loads(path.read_text(encoding="utf-8"))["exposure_schedule"] == V1_2_SINGLE   # load never writes


def test_v1_2_multi_window_and_sun_schedules_load_untouched(tmp_path):
    cfg, _ = load_with(tmp_path, V1_2_MULTI)
    assert cfg["exposure_schedule"] == V1_2_MULTI
    same_behaviour(V1_2_MULTI, cfg["exposure_schedule"])
    sun = dict(V1_2_SINGLE, mode="sun")
    cfg, _ = load_with(tmp_path, sun)
    assert cfg["exposure_schedule"] == sun


def test_v1_2_schedule_with_no_profiles_stays_all_night(tmp_path):
    cfg, _ = load_with(tmp_path, dict(V1_2_MULTI, profiles=[]))
    assert cfg["exposure_schedule"]["mode"] == "fixed" and cfg["exposure_schedule"]["profiles"] == []
    assert name_at(schedule.clean(cfg["exposure_schedule"]), UTC, 2026, 11, 27, 12, 0) == "night"


def test_migration_runs_once_so_later_choices_stick(tmp_path):
    """After the first save the file is marked as current: picking "custom" with one window later
    is the user's choice and is not turned back into day mode."""
    cfg, path = load_with(tmp_path, V1_2_SINGLE)
    cfg["exposure_schedule"]["mode"] = "fixed"
    config.save(cfg, path)
    again = config.load(path)
    assert again["config_version"] == config.CONFIG_VERSION
    assert again["exposure_schedule"]["mode"] == "fixed"


def test_session_snapshot_from_v1_2_still_cleans_to_the_same_schedule():
    """session.json files keep the schedule as it was saved; reading one needs no migration."""
    same_behaviour(V1_2_MULTI, json.loads(json.dumps(V1_2_MULTI)))
    assert schedule.clean(V1_2_SINGLE)["mode"] == "fixed"
    assert schedule.clean({"mode": "day", "profiles": V1_2_SINGLE["profiles"]})["mode"] == "day"


def test_fresh_install_defaults_to_day_and_night():
    cfg = config.defaults()["exposure_schedule"]
    assert cfg["mode"] == "day" and len(cfg["profiles"]) == 1
    assert switches(schedule.clean(cfg), LONDON, ts(LONDON, 2026, 11, 27, 21, 0), 12) == [
        ("Fri 21:00", "night"), ("Sat 08:00", "day")]
