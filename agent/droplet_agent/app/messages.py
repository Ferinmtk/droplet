"""Messages: a chat with each paired device, newest at the bottom."""

from __future__ import annotations

from PySide6.QtCore import QRect, QRectF, QSize, Qt, QTimer, QUrl
from PySide6.QtGui import QColor, QDesktopServices, QFont, QKeyEvent, QPainter
from PySide6.QtWidgets import (QFrame, QListWidget, QListWidgetItem, QPlainTextEdit, QScrollArea, QSizePolicy,
                               QSplitter, QStyle, QStyledItemDelegate, QVBoxLayout, QWidget)

from . import model
from .widgets import (Pebble, button, device_glyph, device_icon, hbox, label, primary, text_color, theme, title,
                      vbox)

NAME, PREVIEW, WHEN = (Qt.ItemDataRole.UserRole + i for i in range(1, 4))


class PersonDelegate(QStyledItemDelegate):
    """A conversation in the list: the device on a pebble, its name, when and the last message."""

    def sizeHint(self, option, index):
        return QSize(220, 66)

    def paint(self, p: QPainter, option, index):
        t = theme(option.widget)
        r = QRectF(option.rect).adjusted(2, 2, -2, -2)
        p.save()
        p.setRenderHint(QPainter.RenderHint.Antialiasing)
        if option.state & QStyle.StateFlag.State_Selected:
            p.setPen(QColor(t["edge"]))
            p.setBrush(QColor(t["card"]))
            p.drawRoundedRect(r, 20, 20)
        elif option.state & QStyle.StateFlag.State_MouseOver:
            p.setPen(Qt.PenStyle.NoPen)
            p.setBrush(QColor(t["hover"]))
            p.drawRoundedRect(r, 20, 20)
        ic = index.data(Qt.ItemDataRole.DecorationRole)
        side = 40
        icon_rect = QRect(int(r.left()) + 12, int(r.center().y() - side / 2), side, side)
        if ic is not None:
            ic.paint(p, icon_rect)
        x = icon_rect.right() + 13
        right = int(r.right()) - 12
        base = QFont(option.font)
        when = str(index.data(WHEN) or "")
        small = QFont(base)
        small.setPixelSize(12)
        p.setFont(small)
        when_w = p.fontMetrics().horizontalAdvance(when) if when else 0
        top = int(r.center().y()) - 19
        if when:
            p.setPen(QColor(t["text2"]))
            p.drawText(QRect(right - when_w, top, when_w, 20), int(Qt.AlignmentFlag.AlignVCenter), when)
        name = QFont(base)
        name.setPixelSize(14)
        name.setWeight(QFont.Weight.Bold)
        p.setFont(name)
        p.setPen(QColor(t["text"]))
        w = right - x - (when_w + 8 if when else 0)
        p.drawText(QRect(x, top, w, 20), int(Qt.AlignmentFlag.AlignVCenter),
                   p.fontMetrics().elidedText(str(index.data(NAME) or ""), Qt.TextElideMode.ElideRight, w))
        prev = QFont(base)
        prev.setPixelSize(13)
        p.setFont(prev)
        p.setPen(QColor(t["text2"]))
        p.drawText(QRect(x, top + 20, right - x, 20), int(Qt.AlignmentFlag.AlignVCenter),
                   p.fontMetrics().elidedText(str(index.data(PREVIEW) or ""), Qt.TextElideMode.ElideRight,
                                              right - x))
        p.restore()


def open_link(url: str) -> bool:
    """Open a web link from a message in the browser: checked again, http and https only."""
    from ..mesh.links import check_url
    try:
        return QDesktopServices.openUrl(QUrl(check_url(url)))
    except ValueError:
        return False

POLL_MS = 2500


class Composer(QPlainTextEdit):
    """Enter sends; Shift+Enter starts a new line."""

    def __init__(self, send):
        super().__init__()
        self.send = send
        self.setPlaceholderText("Write a message")
        self.setTabChangesFocus(True)
        self.setFixedHeight(48)

    def keyPressEvent(self, e: QKeyEvent):
        if e.key() in (Qt.Key.Key_Return, Qt.Key.Key_Enter) and not e.modifiers() & Qt.KeyboardModifier.ShiftModifier:
            self.send()
            return
        super().keyPressEvent(e)


class Bubble(QWidget):
    def __init__(self, m: dict):
        super().__init__()
        out = m.get("dir") == "out"
        box = QFrame()
        box.setObjectName("bubble_out" if out else "bubble_in")
        body = label(str(m.get("body") or ""), wrap=True, selectable=True)
        body.setTextFormat(Qt.TextFormat.PlainText)
        # a wrapping label is as narrow as Qt can make it: let short messages stay on one line
        longest = max((body.fontMetrics().horizontalAdvance(line) for line in body.text().splitlines()), default=0)
        body.setMinimumWidth(min(longest + 4, 380))
        text = model.message_note(m)
        if out and m.get("state") in (None, "done", "delivered", "sent"):
            text = f"{text} · Dropped in ✓" if text else "Dropped in ✓"
        note = label(text, size=-1.5, muted=True)
        if m.get("state") == "failed":
            note.setStyleSheet(f"color: {text_color('bad', self)};")
        note.setAlignment(Qt.AlignmentFlag.AlignRight if out else Qt.AlignmentFlag.AlignLeft)
        parts = [body]
        self.url = model.message_url(m)
        self.open = None
        if self.url:
            # a link: an Open button (a link from your own device has opened already; it's here again)
            self.open = button("Open", ("internet-web-browser", "applications-internet"))
            self.open.setToolTip(f"Open {self.url} in your browser")
            self.open.clicked.connect(lambda: open_link(self.url))
            parts.append(hbox(*((None, self.open) if out else (self.open, None)), spacing=0))
        box.setLayout(vbox(*parts, note, spacing=3, margins=(16, 10, 16, 8)))
        box.setMaximumWidth(520)
        box.setSizePolicy(QSizePolicy.Policy.Maximum, QSizePolicy.Policy.Preferred)
        self.setLayout(hbox(*((None, box) if out else (box, None)), spacing=0))


class MessagesPage(QWidget):
    def __init__(self, win):
        super().__init__()
        self.win = win
        self.status = None
        self.messages: list[dict] = []
        self.current: str | None = None      # the fingerprint of the device shown
        self._shown = None
        self._rows = None

        self.people = QListWidget()
        self.people.setObjectName("people")
        self.people.setIconSize(QSize(40, 40))
        self.people.setSpacing(2)
        self.people.setMinimumWidth(220)
        self.people.setItemDelegate(PersonDelegate(self.people))
        self.people.setMouseTracking(True)
        self.people.currentItemChanged.connect(self._picked)

        self.who = label(size=2.5, bold=True)
        self.who_state = label(muted=True)
        self.who_state.setObjectName("state")
        self.who_icon = Pebble("phone", 40)
        self.thread = QVBoxLayout()
        self.thread.setSpacing(8)
        self.thread.setContentsMargins(4, 4, 8, 4)
        body = QWidget()
        body.setObjectName("scrollbody")
        body.setLayout(vbox(None, self.thread, spacing=0))
        self.scroll = QScrollArea()
        self.scroll.setWidgetResizable(True)
        self.scroll.setWidget(body)
        self.scroll.setHorizontalScrollBarPolicy(Qt.ScrollBarPolicy.ScrollBarAlwaysOff)
        self.scroll.verticalScrollBar().rangeChanged.connect(self._stick)
        self._at_bottom = True
        self.empty_thread = label("No messages yet. Say hello.", muted=True)
        self.empty_thread.setAlignment(Qt.AlignmentFlag.AlignCenter)
        self.composer = Composer(self.send)
        self.send_button = primary("Drop")
        self.send_button.setToolTip("Send the message (Enter)")
        self.send_button.clicked.connect(self.send)
        right = QWidget()
        right.setLayout(vbox(hbox(self.who_icon, vbox(self.who, self.who_state, spacing=0), None, spacing=12),
                             self.scroll, self.empty_thread,
                             hbox(self.composer, self.send_button, spacing=10), spacing=12, margins=(20, 0, 0, 0)))
        right.layout().setStretchFactor(self.scroll, 1)
        right.layout().setStretchFactor(self.empty_thread, 1)
        self.right = right
        self.nobody = label("Pair a device to send it messages.", muted=True)
        self.nobody.setAlignment(Qt.AlignmentFlag.AlignCenter)

        split = QSplitter()
        split.addWidget(self.people)
        split.addWidget(right)
        split.setStretchFactor(1, 1)
        split.setSizes([270, 600])
        split.setHandleWidth(1)
        split.setChildrenCollapsible(False)
        self.split = split
        self.setLayout(vbox(title("Messages"), split, self.nobody, spacing=14, margins=(36, 26, 36, 16)))
        self.layout().setStretchFactor(split, 1)
        self.layout().setStretchFactor(self.nobody, 1)

        self.timer = QTimer(self)
        self.timer.setInterval(POLL_MS)
        self.timer.timeout.connect(self.load)

    # --- page life ---
    def showEvent(self, e):
        super().showEvent(e)
        self.timer.start()

    def hideEvent(self, e):
        super().hideEvent(e)
        self.timer.stop()

    def open(self, fp: str | None):
        if fp:
            self.current = fp
            self._fill_people()
        self.load()

    def set_status(self, status: dict | None):
        self.status = status
        self._fill_people()

    # --- data ---
    def load(self):
        def got(r):
            if r.ok:
                self.messages = r.data.get("messages") or []
                self._fill_people()
                self._fill_thread()
            elif r.not_running:
                self.win.agent_gone()
        self.win.agent.ask({"cmd": "chat", "n": 300}, got)

    def _fill_people(self):
        rows = model.conversations(self.messages, self.status)
        shape = [(r["peer"]["fp"], model.display_name(r["peer"]), model.device_state(r["peer"]),
                  (r["last"] or {}).get("id"), (r["last"] or {}).get("state")) for r in rows]
        has = bool(rows)
        self.split.setVisible(has)
        self.nobody.setVisible(not has)
        if self.current is None and rows:
            self.current = rows[0]["peer"]["fp"]
        self.people.blockSignals(True)
        if shape != self._rows:
            self._rows = shape
            self.people.clear()
            for r in rows:
                p = r["peer"]
                when = model.when_text((r["last"] or {}).get("ts"))
                text = f"{model.display_name(p)}\n{model.preview(r['last'], 34)}"
                it = QListWidgetItem(device_icon(p.get("os"), model.is_phone(p.get("os")),
                                                 off=model.device_state(p) == model.AWAY), text)
                it.setData(Qt.ItemDataRole.UserRole, p["fp"])
                it.setData(NAME, model.display_name(p))
                it.setData(PREVIEW, model.preview(r["last"], 80))
                it.setData(WHEN, when)
                it.setToolTip(f"{model.display_name(p)}: {model.state_text(p)}" + (f" · last message {when}" if when else ""))
                it.setSizeHint(QSize(0, 66))
                self.people.addItem(it)
        for i in range(self.people.count()):
            it = self.people.item(i)
            if it.data(Qt.ItemDataRole.UserRole) == self.current and self.people.currentItem() is not it:
                self.people.setCurrentItem(it)
        self.people.blockSignals(False)
        self._fill_head()
        self._fill_thread()

    def _fill_head(self):
        p = next((p for p in model.peers(self.status) if p["fp"] == self.current), None)
        self.who_icon.setVisible(p is not None)
        if p is None:
            self.who.setText("")
            self.who_state.setText("")
            return
        self.who.setText(model.display_name(p))
        st = model.device_state(p)
        self.who_icon.set_glyph(device_glyph(p.get("os"), model.is_phone(p.get("os"))),
                                "off" if st == model.AWAY else "")
        self.who_state.setProperty("tone", "on" if st == model.CONNECTED else "")
        self.who_state.style().unpolish(self.who_state)
        self.who_state.style().polish(self.who_state)
        note = model.own_name_note(p)
        self.who_state.setText(model.state_text(p) + (f" · {note}" if note else ""))

    def _picked(self, item, _old=None):
        if item is None:
            return
        self.current = item.data(Qt.ItemDataRole.UserRole)
        self._shown = None
        self._at_bottom = True
        self._fill_head()
        self._fill_thread()
        self.composer.setFocus()

    def _fill_thread(self):
        msgs = model.for_peer(self.messages, self.current or "")
        shape = (self.current, [(m.get("id"), m.get("state")) for m in msgs])
        if shape == self._shown:
            return
        bar = self.scroll.verticalScrollBar()
        self._at_bottom = self._shown is None or shape[0] != (self._shown or (None,))[0] \
            or bar.value() >= bar.maximum() - 24
        self._shown = shape
        while self.thread.count():
            w = self.thread.takeAt(0).widget()
            if w is not None:
                w.setParent(None)
                w.deleteLater()
        for m in msgs:
            self.thread.addWidget(Bubble(m))
        self.scroll.setVisible(bool(msgs))
        self.empty_thread.setVisible(not msgs)

    def _stick(self, _lo, hi):
        if self._at_bottom:
            self.scroll.verticalScrollBar().setValue(hi)

    def send(self):
        text = self.composer.toPlainText().strip()
        if not text or not self.current:
            return
        fp = self.current
        self.composer.clear()

        def done(r):
            if r.ok:
                if r.data.get("state") not in ("done", None):
                    self.win.say("It can't be reached right now. The message waits and goes as soon as it can.")
            else:
                self.composer.setPlainText(text)
                self.win.say(f"Couldn't send it: {r.error}")
            self._at_bottom = True
            self.load()
        self.win.agent.ask({"cmd": "text", "peer": fp, "body": text, "wait": 5}, done, timeout=15)
