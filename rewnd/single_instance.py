"""Only one rewnd runs per user. A second launch asks the first to come to the front, then exits."""

import getpass
import sys

from PySide6.QtCore import QObject, Qt, Signal
from PySide6.QtNetwork import QLocalServer, QLocalSocket

ACTIVATE = b"activate\n"


def server_name():
    try:
        user = getpass.getuser()
    except Exception:
        user = "user"
    return f"rewnd-single-instance-{user}"


def _allow_foreground():
    """Windows only lets the process the user just launched hand focus to another one."""
    if sys.platform.startswith("win"):
        try:
            import ctypes
            ctypes.windll.user32.AllowSetForegroundWindow(-1)  # ASFW_ANY
        except Exception:
            pass


def notify_running(name=None, timeout_ms=500):
    """Ask an already-running rewnd to show itself. True if one answered."""
    sock = QLocalSocket()
    sock.connectToServer(name or server_name())
    if not sock.waitForConnected(timeout_ms):
        return False
    _allow_foreground()
    sock.write(ACTIVATE)
    sock.waitForBytesWritten(timeout_ms)
    sock.waitForReadyRead(timeout_ms)  # the ack: the window is being raised
    sock.disconnectFromServer()
    return True


class SingleInstance(QObject):
    """Held by the first instance; emits `activated` each time another launch is attempted."""

    activated = Signal()

    def __init__(self, name=None, parent=None):
        super().__init__(parent)
        self.name = name or server_name()
        self.server = QLocalServer(self)
        self.server.setSocketOptions(QLocalServer.SocketOption.UserAccessOption)
        self.server.newConnection.connect(self._on_connection)

    def listen(self):
        if self.server.listen(self.name):
            return True
        # A crashed run can leave a stale socket file behind (Linux/macOS).
        QLocalServer.removeServer(self.name)
        return self.server.listen(self.name)

    def _on_connection(self):
        while self.server.hasPendingConnections():
            sock = self.server.nextPendingConnection()
            sock.disconnected.connect(sock.deleteLater)
            self.activated.emit()
            sock.write(b"ok\n")
            sock.flush()


def bring_to_front(win):
    """Restore `win` if minimised and put it in front of other windows."""
    win.setWindowState((win.windowState() & ~Qt.WindowState.WindowMinimized)
                       | Qt.WindowState.WindowActive)
    win.show()
    win.raise_()
    win.activateWindow()
