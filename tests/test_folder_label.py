"""A long sessions folder path must not widen the record page's side panel."""
import os

os.environ.setdefault("QT_QPA_PLATFORM", "offscreen")

from PySide6.QtWidgets import QApplication, QScrollArea

from rewnd import camera, config
from rewnd.ui import theme
from rewnd.ui.main_window import MainWindow
from rewnd.ui.widgets import ElidedLabel


def test_long_folder_path_is_shortened_not_widened(tmp_path, monkeypatch):
    monkeypatch.setattr(config, "CONFIG_PATH", tmp_path / "config.json")
    camera.FAKE = True
    app = QApplication.instance() or QApplication([])
    theme.load_fonts()
    cfg = config.defaults()
    cfg["capture"]["output_root"] = str(tmp_path / "out")
    cfg["ui"]["check_updates"] = False
    theme.apply("black", cfg["ui"]["accent"])
    app.setStyleSheet(theme.stylesheet())
    w = MainWindow(cfg)
    try:
        w.resize(1440, 900)
        w.show()
        app.processEvents()
        lab = w.record.folder_label
        side = lab.parent()
        while side.objectName() != "SidePanel":
            side = side.parent()
        scroll = side.findChild(QScrollArea)
        assert scroll.widget().minimumSizeHint().width() <= scroll.viewport().width()

        long = tmp_path / ("a-very-long-folder-name-" * 6) / "sessions"
        long.mkdir(parents=True)
        w.record.set_output_root(str(long))
        app.processEvents()

        assert isinstance(lab, ElidedLabel)
        assert lab.full_text().endswith("sessions") and "…" in lab.text()
        assert lab.toolTip() == str(long)
        # the panel's contents still fit: a plain label asked for the whole path's width, which pushed
        # the toggles and the "change…" button out of the fixed-width panel
        assert scroll.widget().minimumSizeHint().width() <= scroll.viewport().width()
    finally:
        w.close()
