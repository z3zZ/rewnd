"""Entry point."""

import sys

from PySide6.QtWidgets import QApplication

from rewnd import APP_NAME, config
from rewnd.ui import theme


def install_crash_handler():
    """pythonw has no console, so uncaught errors are written to a log and shown in a dialog."""
    import traceback
    log = config.config_dir() / "crash.log"

    def hook(etype, value, tb):
        text = "".join(traceback.format_exception(etype, value, tb))
        try:
            log.parent.mkdir(parents=True, exist_ok=True)
            with open(log, "a", encoding="utf-8") as f:
                f.write(text + "\n")
        except Exception:
            pass
        sys.__stderr__ and sys.__stderr__.write(text)
        try:
            from PySide6.QtWidgets import QMessageBox
            if QApplication.instance():
                QMessageBox.critical(None, "rewnd hit a problem",
                                     f"{value}\n\nDetails were saved to:\n{log}")
        except Exception:
            pass
    sys.excepthook = hook


def main():
    install_crash_handler()
    if sys.platform.startswith("win"):
        try:  # own taskbar icon instead of Python's
            import ctypes
            ctypes.windll.shell32.SetCurrentProcessExplicitAppUserModelID("z3zZ.rewnd")
        except Exception:
            pass
    app = QApplication(sys.argv)
    app.setApplicationName(APP_NAME)
    app.setOrganizationName("rewnd")
    theme.load_fonts()
    app.setFont(theme.ui_font(10))
    cfg = config.load()
    theme.apply(cfg["ui"].get("theme", "black"), cfg["ui"].get("accent", theme.DEFAULT_ACCENT))
    app.setStyleSheet(theme.stylesheet())
    app.setWindowIcon(theme.app_icon())

    from rewnd.ui.main_window import MainWindow
    win = MainWindow(cfg)
    win.show()
    sys.exit(app.exec())


if __name__ == "__main__":
    main()
