"""Pair a device: pick one on this network (or type its address), compare the code, wait for it.
Or pair an iPhone: show a QR code for droplet's web app to scan (docs/iphone.md)."""

from __future__ import annotations

from PySide6.QtCore import QSize, Qt, QTimer
from PySide6.QtGui import QColor, QPainter
from PySide6.QtWidgets import QLineEdit, QScrollArea, QSizePolicy, QStackedWidget, QVBoxLayout, QWidget

from . import model
from .perms import RelationChoice
from .widgets import Card, Pebble, button, device_glyph, hbox, heading_font, label, primary, title, vbox

IPHONE_HOW = ("On the iPhone, open droplet.noxeratech.com/app in Safari, add it to the Home Screen, "
              "then scan this code.")


class NearbyRow(Card):
    def __init__(self, page: "PairPage", n: dict):
        super().__init__()
        self.n = n
        name = label(str(n.get("name") or n.get("id")), size=1.5, bold=True)
        bits = [model.os_label(n.get("os")), ", ".join(n.get("addresses") or [])]
        go = primary("Pair")
        go.clicked.connect(lambda: page.start(str(n.get("fp") or n.get("name")), n.get("name")))
        self.setLayout(hbox(Pebble(device_glyph(n.get("os"), model.is_phone(n.get("os"))), 44),
                            vbox(name, label(" · ".join(b for b in bits if b), muted=True), spacing=2),
                            None, go, spacing=14, margins=(16, 12, 16, 12)))


class QrView(QWidget):
    """A QR code, drawn dark on white with a quiet zone, as large as fits: at least 4 pixels a
    module for the agent's codes (version 13, 69 modules and the quiet zone), which a phone
    reads from across a desk."""

    def __init__(self):
        super().__init__()
        self.matrix: list[list[bool]] = []
        self.setMinimumSize(320, 320)
        self.setSizePolicy(QSizePolicy.Policy.Expanding, QSizePolicy.Policy.Expanding)

    def set_matrix(self, matrix):
        self.matrix = matrix or []
        self.update()

    def sizeHint(self):
        return QSize(420, 420)

    def paintEvent(self, _event):
        if not self.matrix:
            return
        n, quiet = len(self.matrix), 4
        side = min(self.width(), self.height())
        cell = max(1, side // (n + 2 * quiet))
        full = cell * (n + 2 * quiet)
        x0, y0 = (self.width() - full) // 2, (self.height() - full) // 2
        p = QPainter(self)
        p.fillRect(x0, y0, full, full, QColor("white"))
        dark = QColor("black")
        for r, row in enumerate(self.matrix):
            for c, on in enumerate(row):
                if on:
                    p.fillRect(x0 + (c + quiet) * cell, y0 + (r + quiet) * cell, cell, cell, dark)
        p.end()


class PairPage(QWidget):
    def __init__(self, win):
        super().__init__()
        self.win = win
        self.flow = model.PairFlow()
        self._shape = None
        self.stack = QStackedWidget()

        # 1. pick a device
        pick = QWidget()
        self.rows = QVBoxLayout()
        self.rows.setSpacing(8)
        self.none_nearby = label("No unpaired droplet devices are announcing themselves on this network. "
                                 "You can type one's address instead.", muted=True, wrap=True)
        self.address = QLineEdit()
        self.address.setPlaceholderText("192.168.1.20, or t15.local:1740")
        self.address.returnPressed.connect(lambda: self.start(self.address.text()))
        by_address = button("Pair", ("link",))
        by_address.clicked.connect(lambda: self.start(self.address.text()))
        body = QWidget()
        body.setObjectName("scrollbody")
        # an iPhone first: it has no droplet app to find this computer with, only the code
        self.iphone = primary("Pair an iPhone", "qr")
        self.iphone.clicked.connect(self.show_qr)
        self.iphone.setSizePolicy(QSizePolicy.Policy.Fixed, QSizePolicy.Policy.Fixed)
        iphone_card = Card()
        iphone_card.setLayout(hbox(
            Pebble("phone", 44),
            vbox(label("Pair an iPhone", size=1.5, bold=True),
                 label("Shows a code to scan with droplet on the iPhone.", muted=True, wrap=True), spacing=2),
            self.iphone, spacing=14, margins=(16, 14, 16, 14)))
        body.setLayout(vbox(
            iphone_card, 14,
            title("Who's nearby?", 22),
            label("Devices with droplet open on this Wi-Fi show up here.", muted=True, wrap=True),
            self.rows, self.none_nearby, 14,
            label("Or by address (an IP or name, with :port if it isn't 1739)", size=1.5, bold=True),
            hbox(self.address, by_address), 14,
            label("Open droplet on the other device, on the same network, and keep it open while you pair. "
                  "A device that doesn't show up (some routers hide devices from each other) pairs by its "
                  "address. Another device can also ask this computer: you'll be asked here to accept.",
                  muted=True, wrap=True),
            None, spacing=8))
        scroll = QScrollArea()
        scroll.setWidgetResizable(True)
        scroll.setWidget(body)
        scroll.setHorizontalScrollBarPolicy(Qt.ScrollBarPolicy.ScrollBarAlwaysOff)
        pick.setLayout(vbox(scroll))

        # 2. the code, and what happens next
        flow = QWidget()
        self.headline = title("", 28)
        self.headline.setAlignment(Qt.AlignmentFlag.AlignCenter)
        self.code = label()
        self.code.setObjectName("code")
        self.code.setFont(heading_font(56))
        self.code.setAlignment(Qt.AlignmentFlag.AlignCenter)
        self.detail = label(wrap=True)
        self.detail.setAlignment(Qt.AlignmentFlag.AlignCenter)
        self.detail.setMinimumWidth(380)
        self.detail.setMaximumWidth(460)
        self.cert = label(muted=True, wrap=True, selectable=True)
        self.cert.setAlignment(Qt.AlignmentFlag.AlignCenter)
        self.cert.setMinimumWidth(380)
        self.cert.setMaximumWidth(460)
        self.yes = primary("They match")
        self.no = button("No, cancel")
        self.again = primary("Try again")
        self.done = primary("Show my devices")
        self.back = button("Back")
        self.yes.clicked.connect(lambda: self.confirm(True))
        self.no.clicked.connect(lambda: self.confirm(False))
        self.again.clicked.connect(lambda: self.start(self.flow.target, self.flow.peer.get("name")))
        self.done.clicked.connect(self._finish)
        self.back.clicked.connect(self.reset)
        # after the codes match: is it yours, or someone else's?
        self.relation = RelationChoice()
        self.relation.chosen.connect(self.choose)
        flow.setLayout(vbox(None, self.headline, 6, self.code, 6, hbox(None, self.detail, None),
                            hbox(None, self.relation, None),
                            hbox(None, self.no, self.back, self.yes, self.again, self.done, None),
                            12, hbox(None, self.cert, None), None, spacing=10))

        # 3. the QR code an iPhone scans
        qr_page = QWidget()
        self.qr = QrView()
        self.qr_how = label(IPHONE_HOW, size=1.5, wrap=True)
        self.qr_text = label(muted=True, wrap=True, selectable=True)
        self.qr_error = label(wrap=True, selectable=True)
        qr_done = button("Done")
        qr_done.clicked.connect(self.reset)
        self.qr_after = label("When the iPhone asks to pair, this computer asks you to accept, with a "
                              "code: accept if the iPhone shows the same one. The code is good for "
                              "10 minutes.", muted=True, wrap=True)
        qr_side = QWidget()
        qr_side.setMinimumWidth(160)
        qr_side.setLayout(vbox(self.qr_error, self.qr_text, self.qr_after, None,
                               hbox(qr_done, None), spacing=12, margins=(0, 0, 0, 0)))
        qr_body = QWidget()
        qr_body.setObjectName("scrollbody")
        qr_body.setLayout(vbox(label("Pair an iPhone", size=1.5, bold=True), self.qr_how,
                               hbox(self.qr, qr_side, spacing=20), spacing=10))
        qr_scroll = QScrollArea()       # a small window scrolls; the code is never squeezed
        qr_scroll.setWidgetResizable(True)
        qr_scroll.setWidget(qr_body)
        qr_scroll.setHorizontalScrollBarPolicy(Qt.ScrollBarPolicy.ScrollBarAlwaysOff)
        qr_page.setLayout(vbox(qr_scroll))

        self.stack.addWidget(pick)
        self.stack.addWidget(flow)
        self.stack.addWidget(qr_page)
        self.setLayout(vbox(title("Pair a device"), self.stack, spacing=14, margins=(36, 26, 36, 16)))

        self.timer = QTimer(self)
        self.timer.setInterval(1500)
        self.timer.timeout.connect(self._poll)
        self.show_flow()

    # --- what's on this network ---
    def set_status(self, status: dict | None):
        nearby = [n for n in (status or {}).get("nearby") or [] if isinstance(n, dict)]
        shape = [(n.get("fp"), n.get("name"), tuple(n.get("addresses") or [])) for n in nearby]
        if shape == self._shape:
            return
        self._shape = shape
        while self.rows.count():
            w = self.rows.takeAt(0).widget()
            if w is not None:
                w.setParent(None)
                w.deleteLater()
        for n in nearby:
            self.rows.addWidget(NearbyRow(self, n))
        self.none_nearby.setVisible(not nearby)

    # --- an iPhone ---
    def show_qr(self):
        self.win.agent.ask({"cmd": "qr"}, self._got_qr)

    def _got_qr(self, r):
        # whatever happens, say it on the iPhone's page (the tray may have opened the window on it)
        self.stack.setCurrentIndex(2)
        if not r.ok:
            self.qr.set_matrix([])
            self.qr.setVisible(False)
            self.qr_how.setVisible(False)
            self.qr_after.setVisible(False)
            self.qr_text.setText("")
            self.qr_error.setText(r.error or "Couldn't make the code.")
            self.qr_error.setVisible(True)
            return
        self.qr.setVisible(True)
        self.qr_how.setVisible(True)
        self.qr_after.setVisible(True)
        self.qr_error.setVisible(False)
        link = r.data.get("link") or ""
        try:
            from ..webrtc.qr import matrix
            self.qr.set_matrix(matrix(link))
            self.qr_text.setText(f"{', '.join(r.data.get('addresses') or [])} · UDP port {r.data.get('port')}")
        except ImportError:
            self.qr.set_matrix([])
            self.qr_text.setText(f"Install segno to draw the code here (pip install segno). The link: {link}")

    # --- the flow ---
    def start(self, target: str, name: str | None = None):
        req = self.flow.start(target, name)
        if req is None:
            if not target.strip():
                self.win.say("Type the other device's address first.")
            return
        self.show_flow()
        self.win.agent.ask(req, self._started, timeout=40)

    def _started(self, r):
        self.flow.on_started(r.data, r.error)
        self.show_flow()

    def confirm(self, yes: bool):
        req = self.flow.confirm(yes)
        self.show_flow()
        if req is not None:
            self.win.agent.ask(req, self._confirmed)

    def choose(self, relation: str):
        req = self.flow.choose(relation)
        if req is None:
            return
        self.show_flow()
        self.win.agent.ask(req, self._confirmed)

    def _confirmed(self, r):
        self.flow.on_confirmed(r.data, r.error)
        self.show_flow()

    def _poll(self):
        req = self.flow.poll()
        if req is None:
            self.timer.stop()
            return
        self.win.agent.ask(req, self._polled)

    def _polled(self, r):
        before = self.flow.state
        self.flow.on_status(r.data, r.error)
        if self.flow.state != before:
            self.show_flow()
            if self.flow.state == "paired":
                self.win.refresh()

    def reset(self):
        if self.flow.state in ("code", "relation", "waiting"):
            self.confirm(False)
        self.flow.reset()
        self.address.clear()
        self.show_flow()

    def _finish(self):
        self.flow.reset()
        self.show_flow()
        self.win.go("devices")

    def show_flow(self):
        f = self.flow
        st = f.state
        if st == "pick":
            self.stack.setCurrentIndex(0)
            self.timer.stop()
            return
        self.stack.setCurrentIndex(1)
        self.headline.setText(f.headline())
        self.detail.setText(f.detail())
        self.detail.setVisible(bool(f.detail()))
        self.code.setText(model.spaced_code(f.code) if st in ("code", "waiting") else "")
        self.code.setVisible(st in ("code", "waiting"))
        fp = f.peer.get("fp")
        showing = bool(fp) and st in ("code", "waiting")
        self.cert.setText(f"Its certificate:\n{model.grouped_fp(fp, per_line=8)}" if showing else "")
        self.cert.setVisible(bool(self.cert.text()))
        self.relation.setVisible(st == "relation")
        self.yes.setVisible(st == "code")
        self.no.setVisible(st in ("code", "relation", "waiting"))
        self.no.setText("No, cancel" if st == "code" else "Cancel")
        self.again.setVisible(st in ("declined", "expired", "error") and bool(f.target))
        self.done.setVisible(st == "paired")
        self.back.setVisible(st in ("declined", "expired", "cancelled", "error"))
        if st == "waiting":
            self.timer.start()
        else:
            self.timer.stop()
