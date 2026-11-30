"""Overlays can be kept inside the part of a 9:16 video that TikTok, Reels and Shorts leave uncovered."""
import numpy as np
import pytest

from rewnd import config, imaging

TALL = (1080, 1920)   # W, H
WIDE = (1920, 1080)

ALL_ON = dict(timer=True, clock=False, watermark=True, text="deep work",
              timer_position="top-left", watermark_position="top-right", text_position="bottom-right")


def drawn_box(ov, size):
    """Bounding box (left, top, right, bottom) of everything the overlays painted on a grey frame."""
    W, H = size
    img = np.full((H, W, 3), 128, np.uint8)
    imaging.draw_overlays(img, ov, elapsed=61)
    ys, xs = np.nonzero((img != 128).any(axis=2))
    return xs.min(), ys.min(), xs.max() + 1, ys.max() + 1


def test_defaults_keep_the_old_edge_margin():
    ov = config.defaults()["overlay"]
    assert ov["safe_area"] == "off" and ov["inset"] == 0.0
    edge = int(1080 * 0.035)
    assert imaging.overlay_margins(*TALL, ov) == dict(top=edge, bottom=edge, left=edge, right=edge)
    # A session saved before these settings existed has neither key.
    assert imaging.overlay_margins(*TALL, {}) == imaging.overlay_margins(*TALL, ov)


def test_safe_area_keeps_overlays_clear_of_app_chrome_on_tall_video():
    W, H = TALL
    ov = dict(config.defaults()["overlay"], **ALL_ON, safe_area="social")
    left, top, right, bottom = drawn_box(ov, TALL)
    safe = imaging.SOCIAL_SAFE
    assert top >= H * safe["top"] - 1
    assert bottom <= H * (1 - safe["bottom"]) + 1
    assert left >= W * safe["left"] - 1
    assert right <= W * (1 - safe["right"]) + 1
    # and it really moved: with it off the same overlays reach out to the edges
    off = drawn_box(dict(ov, safe_area="off"), TALL)
    assert off[1] < top and off[3] > bottom and off[2] > right


@pytest.mark.parametrize("size", [WIDE, (1080, 1080), (1080, 1350)])
def test_safe_area_leaves_wide_square_and_4x5_video_alone(size):
    ov = dict(config.defaults()["overlay"], **ALL_ON)
    assert drawn_box(dict(ov, safe_area="social"), size) == drawn_box(ov, size)


def test_inset_moves_top_and_bottom_overlays_towards_the_middle():
    W, H = TALL
    ov = dict(config.defaults()["overlay"], **ALL_ON)
    base = drawn_box(ov, TALL)
    moved = drawn_box(dict(ov, inset=0.2), TALL)
    assert moved[1] - base[1] == round(H * 0.2)
    assert base[3] - moved[3] == round(H * 0.2)
    assert (moved[0], moved[2]) == (base[0], base[2])   # sideways placement is untouched


@pytest.mark.parametrize("bad", [None, "lots", -1, 9])
def test_inset_survives_a_damaged_value(bad):
    m = imaging.overlay_margins(*TALL, {"inset": bad})
    assert 0 < m["top"] <= int(1080 * 0.035) + round(1920 * imaging.MAX_INSET)


def test_a_long_caption_slides_left_before_it_runs_under_the_buttons():
    W, H = TALL
    ov = dict(config.defaults()["overlay"], timer=False, watermark=False, safe_area="social", scale=0.8,
              text="https://rewnd.dev LIVE ON WINDOWS + LINUX", text_position="bottom-left")
    left, _, right, _ = drawn_box(ov, TALL)
    assert right <= W * (1 - imaging.SOCIAL_SAFE["right"]) + 1     # clear of the button column
    assert int(W * 0.035) <= left < W * imaging.SOCIAL_SAFE["left"]   # it gave up some left inset to fit
    # a caption wider than the whole frame still starts on the frame
    huge = drawn_box(dict(ov, scale=3.0), TALL)
    assert huge[0] == 0
