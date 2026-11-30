"""The faster render paths must produce the same picture as the slow ones they replaced."""
import cv2
import numpy as np

from rewnd import exporter, imaging


def test_blend_matches_a_float_average():
    rng = np.random.default_rng(1)
    imgs = [rng.integers(0, 256, (90, 160, 3), dtype=np.uint8) for _ in range(7)]
    w = rng.random(7)
    w = w / w.sum()
    want = np.clip(sum(i.astype(np.float64) * x for i, x in zip(imgs, w)), 0, 255)
    got = exporter.blend(imgs, w)
    assert got.dtype == np.uint8 and got.shape == imgs[0].shape
    assert np.abs(got.astype(np.float64) - want).max() <= 1.0
    assert exporter.blend(imgs[:1], [1.0]) is imgs[0]


def test_blurred_fill_is_the_same_picture_as_a_full_size_blur():
    """The fill is now blurred at 1/8 size; it has to look like the full-size blur it replaced."""
    rng = np.random.default_rng(2)
    src = cv2.resize(rng.integers(0, 256, (27, 48, 3), dtype=np.uint8), (1920, 1080),
                     interpolation=cv2.INTER_CUBIC)
    W, H = 540, 960
    out = imaging.frame_to(src, W, H, "blur")
    assert out.shape == (H, W, 3)

    fh = round(1080 * W / 1920)
    y0 = (H - fh) // 2
    sharp = cv2.resize(src, (W, fh), interpolation=cv2.INTER_AREA)
    assert np.array_equal(out[y0:y0 + fh], sharp)          # the shot itself is untouched

    small = cv2.resize(src, (240, 135), interpolation=cv2.INTER_AREA)
    cw = round(135 * W / H)
    x0 = (240 - cw) // 2
    old = cv2.resize(small[:, x0:x0 + cw], (W, H), interpolation=cv2.INTER_LINEAR)
    old = (cv2.GaussianBlur(old, (0, 0), sigmaX=H / 40).astype(np.float32) * 0.55).astype(np.uint8)
    for band in (slice(0, y0), slice(y0 + fh, H)):
        diff = np.abs(out[band].astype(int) - old[band].astype(int))
        assert diff.mean() < 2 and diff.max() < 20   # the largest gap is at the frame's very edge


def test_overlay_pills_are_cached_between_frames():
    ov = {"timer": True, "watermark": True, "text": "deep work"}
    img = np.zeros((1920, 1080, 3), np.uint8)
    imaging.draw_overlays(img, ov, elapsed=5)
    before = imaging._pill.cache_info()
    again = np.zeros_like(img)
    imaging.draw_overlays(again, ov, elapsed=5)
    after = imaging._pill.cache_info()
    assert after.misses == before.misses           # nothing was drawn from scratch the second time
    assert np.array_equal(img, again)
