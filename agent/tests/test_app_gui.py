"""Droplet's window, offscreen, against the demo agent. Skipped without PySide6."""

import os
import time
from pathlib import Path

import pytest

os.environ.setdefault("QT_QPA_PLATFORM", "offscreen")
pytest.importorskip("PySide6.QtWidgets")

from PySide6.QtWidgets import QApplication, QLabel  # noqa: E402

from droplet_agent import config  # noqa: E402
from droplet_agent.app import main as appmain  # noqa: E402
from droplet_agent.app.agent import Agent  # noqa: E402
from droplet_agent.app.demo import ASKING_FP, LINUX_FP, PHONE_FP, WIN_FP, DemoAgent  # noqa: E402
from droplet_agent.app.window import Window  # noqa: E402


@pytest.fixture(scope="module")
def qapp():
    return QApplication.instance() or appmain.make_app(["droplet-test"])


@pytest.fixture
def demo():
    return DemoAgent(folder="/tmp/droplet-test-received")


@pytest.fixture
def win(qapp, demo):
    restarts = []
    w = Window(demo.call, sync=True, restart=lambda: restarts.append(1) or (True, "Saved. Restarted."))
    w.restarts = restarts
    w.resize(900, 600)
    yield w
    w.close()
    w.deleteLater()


def texts(widget) -> list[str]:
    return [lb.text() for lb in widget.findChildren(QLabel) if not lb.isHidden()]


def pump(qapp, until, timeout=5):
    end = time.time() + timeout
    while time.time() < end:
        qapp.processEvents()
        if until():
            return True
        time.sleep(0.01)
    return False


def test_the_window_shows_the_devices_and_who_asks_to_pair(win):
    assert win.windowTitle() == "Droplet"
    assert win.outer.currentIndex() == 0 and win.current_page() == "devices"
    cards = win.pages["devices"].cards
    assert [c.name.text() for c in cards.values()] == ["redmi-note-11e-pro", "maryanne", "sheffield"]
    assert cards[PHONE_FP].state.text() == "Connected on this network · Android"
    assert cards[LINUX_FP].state.text().startswith("Not reachable")
    assert win.summary.text() == "3 devices · 1 connected"
    assert win.me.text() == "on slim"
    # the pairing request, with its code, above every page
    assert win.banners.count() == 1
    banner = win.banners.itemAt(0).widget()
    assert "anna-phone wants to pair (Android)" in texts(banner) and "4 8 1 7" in texts(banner)


def test_accepting_a_pairing_request(win, demo):
    banner = win.banners.itemAt(0).widget()
    asked = []
    win.ask_relation = lambda r: asked.append(r["name"]) or "other"
    win.answer(banner.r, True)
    assert asked == ["anna-phone"]
    assert not demo.incoming and any(p["fp"] == ASKING_FP for p in demo.peers)
    assert demo.calls[-2]["relation"] == "other"
    assert win.banners.count() == 0
    card = win.pages["devices"].cards[ASKING_FP]
    assert not card.other_badge.isHidden() and not card.b_clip.isEnabled() and card.b_files.isEnabled()
    assert win.statusBar().currentMessage() == "Paired with anna-phone, as someone else's device."


def test_closing_the_relation_question_leaves_the_request_waiting(win, demo):
    banner = win.banners.itemAt(0).widget()
    win.ask_relation = lambda r: None
    win.answer(banner.r, True)
    assert demo.incoming and not any(c.get("cmd") == "pair-answer" for c in demo.calls)


def test_the_relation_dialog_has_two_big_choices(win):
    from droplet_agent.app.perms import RelationDialog
    dlg = RelationDialog(win, "anna-phone", "4817")
    assert "Is anna-phone your device, or someone else's?" in texts(dlg)
    dlg.choice.buttons["other"].click()
    assert dlg.result() == dlg.DialogCode.Accepted and dlg.relation == "other"


def test_the_relation_choices_stay_tall_under_the_style_sheet(qapp, win):
    # the general button rule (min-height: 20px) once squashed both choices into a thin strip
    from droplet_agent.app.main import follow_scheme
    from droplet_agent.app.perms import RelationDialog
    follow_scheme(qapp)
    dlg = RelationDialog(win, "anna-phone", "4817")
    dlg.show()
    qapp.processEvents()
    dlg.adjustSize()
    qapp.processEvents()
    for b in dlg.choice.buttons.values():
        assert b.minimumHeight() >= 76 and b.isVisible()
    dlg.reject()


def test_pause_and_resume_a_device(win, demo):
    page = win.pages["devices"]
    phone = next(p for p in demo.peers if p["fp"] == PHONE_FP)
    card = page.cards[PHONE_FP]
    assert card.b_pause.text() == "Pause" and card.paused_badge.isHidden()
    card.b_pause.click()
    assert demo.calls[-2] == {"cmd": "pause", "peer": PHONE_FP} and phone["paused"]
    card = page.cards[PHONE_FP]
    assert card.b_pause.text() == "Resume" and not card.paused_badge.isHidden()
    assert card.state.text().startswith("Paused") and not card.b_clip.isEnabled() and not card.b_ring.isEnabled()
    assert card.b_files.isEnabled()       # what you send waits for the resume
    assert "until you resume" in card.perms_line.text()
    card.b_pause.click()
    assert not phone["paused"] and page.cards[PHONE_FP].b_pause.text() == "Pause"


def test_someone_elses_device_has_a_badge(win):
    card = win.pages["devices"].cards[WIN_FP]
    assert not card.other_badge.isHidden() and card.other_badge.text() == "Someone else's"
    assert not card.b_clip.isEnabled()
    assert card.perms_line.text().startswith("The clipboard, notifications, remote control")
    assert win.pages["devices"].cards[PHONE_FP].other_badge.isHidden()
    assert win.pages["devices"].cards[PHONE_FP].perms_line.isHidden()


def test_the_permissions_dialog_saves_the_switches(win, demo):
    from droplet_agent.app.perms import PermissionsDialog
    page = win.pages["devices"]
    phone = next(p for p in demo.peers if p["fp"] == PHONE_FP)
    dlg = PermissionsDialog(page, phone, list(page.capabilities))
    assert list(dlg.boxes) == ["files", "chat", "clipboard", "notify", "control", "ring", "access"]
    assert all(cb.isChecked() for cb in dlg.boxes.values()) and dlg.own.isChecked()
    assert any("both ways" in t for t in texts(dlg))
    dlg._relation("other")       # the defaults of someone else's device
    assert not dlg.boxes["clipboard"].isChecked() and dlg.boxes["files"].isChecked()
    dlg.boxes["ring"].setChecked(False)
    dlg.exec = lambda: True
    page.permissions(phone, dialog=dlg)
    req = next(c for c in reversed(demo.calls) if c["cmd"] == "perm-set")
    assert req["relation"] == "other" and req["allow"]["ring"] is False and req["allow"]["files"] is True
    assert phone["relation"] == "other" and phone["allow"]["ring"] is False
    assert "Saved redmi-note-11e-pro's permissions." == win.statusBar().currentMessage()


def test_pause_everything_from_settings(win, demo):
    win.go("settings")
    page = win.pages["settings"]
    assert not page.pause_all.isChecked() and win.paused_banner.isHidden()
    page.pause_all.setChecked(True)
    assert demo.paused_all and not win.paused_banner.isHidden()
    assert win.summary.text().startswith("Everything paused")
    card = win.pages["devices"].cards[PHONE_FP]
    assert not card.b_clip.isEnabled() and "Everything is paused" in card.perms_line.text()
    win.pause_everything(False)
    assert not demo.paused_all and win.paused_banner.isHidden() and not page.pause_all.isChecked()


def test_the_agent_not_running_and_coming_back(win, demo):
    demo.running = False
    win.refresh()
    assert win.outer.currentIndex() == 1
    assert "The droplet agent isn't running" in texts(win.not_running)
    demo.running = True
    win.refresh()
    assert win.outer.currentIndex() == 0


def test_sending_files_shows_how_it_went(win, demo, tmp_path):
    f = tmp_path / "photo.jpg"
    f.write_bytes(b"x")
    page = win.pages["devices"]
    phone = next(p for p in demo.peers if p["fp"] == PHONE_FP)
    page.send_files(phone, [f, tmp_path])        # a folder is left out
    card = page.cards[PHONE_FP]
    assert card.transfer.text() == "Sending photo.jpg…"
    page._poll_jobs()
    page._poll_jobs()
    assert card.transfer.text() == "Sent photo.jpg directly, over the network."
    assert demo.calls[-1]["cmd"] == "job"
    sent = [c for c in demo.calls if c["cmd"] == "send-file"]
    assert sent == [{"cmd": "send-file", "peer": PHONE_FP, "path": str(f.resolve()), "wait": 0}]
    # a device that can't be reached: it waits
    away = next(p for p in demo.peers if p["fp"] == LINUX_FP)
    page.send_files(away, [f])
    page._poll_jobs()
    page._poll_jobs()
    assert page.cards[LINUX_FP].transfer.text() == "photo.jpg waits until sheffield can be reached."


def test_ring_and_clipboard_report_back(win, demo, qapp):
    page = win.pages["devices"]
    phone = next(p for p in demo.peers if p["fp"] == PHONE_FP)
    page.ring(phone)
    assert win.statusBar().currentMessage() == "Ringing redmi-note-11e-pro, directly, over the network."
    away = next(p for p in demo.peers if p["fp"] == LINUX_FP)
    page.ring(away)
    assert win.statusBar().currentMessage().startswith("Couldn't ring sheffield")
    qapp.clipboard().setText("hello from the test")
    page.send_clipboard(phone)
    assert demo.calls[-1] == {"cmd": "clip", "peer": PHONE_FP, "text": "hello from the test"}
    assert win.statusBar().currentMessage() == ("Sent the clipboard to redmi-note-11e-pro, "
                                                "directly, over the network.")


def test_a_clipboard_a_password_manager_marked_secret_isnt_sent(win, demo, qapp):
    from PySide6.QtCore import QMimeData
    from droplet_agent.clip import PASSWORD_HINT
    page = win.pages["devices"]
    phone = next(p for p in demo.peers if p["fp"] == PHONE_FP)
    md = QMimeData()
    md.setText("hunter2")
    md.setData(PASSWORD_HINT, b"secret")
    qapp.clipboard().setMimeData(md)
    n = len(demo.calls)
    page.send_clipboard(phone)
    assert len(demo.calls) == n
    assert "secret" in win.statusBar().currentMessage()
    qapp.clipboard().clear()   # the clipboard owns md; let it go before the app does


def test_pairing_from_the_pair_page(win, demo):
    win.go("pair")
    page = win.pages["pair"]
    assert page.rows.count() == 2 and page.none_nearby.isHidden()
    page.start(demo.nearby[0]["fp"], "pixel-tablet")
    assert page.stack.currentIndex() == 1
    assert page.code.text() == "2 6 0 4" and page.headline.text() == "Pairing with pixel-tablet"
    assert not page.yes.isHidden() and page.done.isHidden()
    page.confirm(True)
    # is it yours, or someone else's: two big choices, each with its defaults in a line
    assert page.headline.text() == "Is pixel-tablet your device, or someone else's?"
    assert not page.relation.isHidden() and page.yes.isHidden() and not page.timer.isActive()
    assert "files, messages and ring only" in page.relation.buttons["other"].text.text()
    assert "Everything on" in page.relation.buttons["own"].text.text()
    page.relation.buttons["own"].click()
    assert demo.calls[-1]["relation"] == "own"
    assert page.headline.text() == "Waiting for pixel-tablet to accept" and page.timer.isActive()
    assert page.relation.isHidden()
    page._poll()
    page._poll()
    assert page.headline.text() == "Paired with pixel-tablet" and not page.done.isHidden()
    assert not page.timer.isActive()
    page._finish()
    assert win.current_page() == "devices" and page.flow.state == "pick"
    assert any(c.name.text() == "pixel-tablet" for c in win.pages["devices"].cards.values())


def test_pairing_an_iphone_shows_a_qr_code(win, demo):
    win.go("pair")
    page = win.pages["pair"]
    page.iphone.click()
    assert page.stack.currentIndex() == 2
    try:
        import segno  # noqa: F401
    except ImportError:
        assert "pip install segno" in page.qr_text.text()
    else:
        assert len(page.qr.matrix) >= 21 and "192.168.1.20" in page.qr_text.text()
    assert "droplet.noxeratech.com/app in Safari, add it to the Home Screen" in page.qr_how.text()
    assert page.qr.minimumWidth() >= 320 and not page.qr_error.isVisibleTo(page)
    page.reset()
    assert page.stack.currentIndex() == 0


def test_the_trays_pair_an_iphone_opens_on_the_code(win, demo):
    # what `droplet-agent app --page iphone` (the tray's "Pair an iPhone…") asks the window
    win.go("devices")
    win.bring_up("iphone")
    page = win.pages["pair"]
    assert win.current_page() == "pair" and page.stack.currentIndex() == 2
    page.reset()


def test_pair_an_iphone_says_plainly_when_it_cant(win, demo, monkeypatch):
    real = demo.call

    def call(req, timeout=30):
        if req.get("cmd") == "qr":
            return {"error": "This computer can't pair an iPhone yet: the iPhone link isn't installed."}
        return real(req, timeout=timeout)
    monkeypatch.setattr(win.agent, "call", call, raising=False)
    win.go("iphone")
    page = win.pages["pair"]
    assert page.stack.currentIndex() == 2
    assert page.qr_error.isVisibleTo(page) and "isn't installed" in page.qr_error.text()
    assert not page.qr.isVisibleTo(page)
    page.reset()


def test_pairing_by_address_that_fails(win, demo):
    page = win.pages["pair"]
    page.address.setText("nowhere")
    page.start(page.address.text())
    assert page.flow.state == "error" and "isn't announcing" not in page.headline.text()
    assert "announcing itself" in page.detail.text()
    page.reset()
    assert page.stack.currentIndex() == 0 and page.address.text() == ""


def test_messages(win, demo):
    win.go("messages", fp=PHONE_FP)
    page = win.pages["messages"]
    assert page.who.text() == "redmi-note-11e-pro"
    assert page.thread.count() == 5
    assert page.people.currentItem().data(0x0100) == PHONE_FP
    page.composer.setPlainText("On my way")
    page.send()
    assert demo.chat[-1]["body"] == "On my way" and demo.chat[-1]["fp"] == PHONE_FP
    assert page.composer.toPlainText() == "" and page.thread.count() == 6
    # to a device that can't be reached: sent later
    win.go("messages", fp=LINUX_FP)
    page.composer.setPlainText("hello?")
    page.send()
    assert "waits" in win.statusBar().currentMessage()


def test_received(win, demo):
    win.go("received")
    page = win.pages["received"]
    assert page.rows.count() == 4
    assert page.where.text() == "Saved in /tmp/droplet-test-received"
    gone = page.rows.itemAt(3).widget()
    assert "moved or deleted" in " ".join(texts(gone))


def test_settings_save_to_config_and_restart_the_agent(win):
    win.go("settings")
    page = win.pages["settings"]
    assert page.name.text() == "slim" and "9be1 9be1" in page.fp.text()
    assert not page.apply.isEnabled()
    page.boxes[("caps", "clipboard")].setChecked(False)
    page.boxes[("mesh", "phone_notifications")].setChecked(False)
    assert page.apply.isEnabled()
    page.save()
    cfg = config.load()
    assert cfg["caps"]["clipboard"] is False and cfg["mesh"]["phone_notifications"] is False
    assert cfg["caps"]["input"] is True
    assert win.restarts == [1] and not page.apply.isEnabled()
    assert win.statusBar().currentMessage() == "Saved. Restarted."


def visible_text(widget) -> str:
    """Every word a person can see on a page: labels, group titles, buttons, check boxes."""
    from PySide6.QtWidgets import QAbstractButton, QGroupBox
    out = [lb.text() for lb in widget.findChildren(QLabel) if lb.isVisibleTo(widget)]
    out += [g.title() for g in widget.findChildren(QGroupBox) if g.isVisibleTo(widget)]
    out += [b.text() for b in widget.findChildren(QAbstractButton) if b.isVisibleTo(widget)]
    return " ".join(out)


def no_hub(text: str) -> bool:
    return "hub" not in text.lower().replace("github", "")


def test_a_fresh_install_never_mentions_the_hub(win, qapp):
    """The hub is optional and hidden: a computer that isn't linked to one doesn't see it anywhere."""
    win.show()
    for name, page in win.pages.items():
        win.go(name)
        qapp.processEvents()
        assert no_hub(visible_text(page)), (name, visible_text(page))
    page = win.pages["settings"]
    assert not page.hub.isVisibleTo(page) and not page.form.isRowVisible(page.hub)
    shot(win, "settings-fresh")


def test_a_computer_linked_to_a_hub_still_shows_it(win, qapp):
    cfg = config.load()
    cfg.update(hub="http://t15.local:8000", token="t0ken")
    config.save(cfg)
    win.show()
    win.go("settings")
    page = win.pages["settings"]
    page.load()
    qapp.processEvents()
    assert page.form.isRowVisible(page.hub) and page.hub.isVisibleTo(page)
    assert page.hub.text() == "Linked to http://t15.local:8000"
    shot(win, "settings-hub")


def shot(win, name):
    shots = os.environ.get("SHOTS")
    if shots:
        Path(shots).mkdir(parents=True, exist_ok=True)
        win.grab().save(str(Path(shots) / f"{name}.png"))


def test_the_worker_answers_on_the_gui_thread(qapp):
    import threading
    seen = []
    agent = Agent(lambda req, timeout: {"echo": req["cmd"], "thread": threading.current_thread().name})
    agent.ask({"cmd": "status"}, lambda r: seen.append((r, threading.current_thread() is threading.main_thread())))
    assert pump(qapp, lambda: seen)
    reply, on_gui = seen[0]
    assert reply.ok and reply.data["echo"] == "status" and on_gui
    assert reply.data["thread"] != threading.main_thread().name

    from droplet_agent.mesh import control

    def down(req, timeout):
        raise control.NotRunning("no")
    agent = Agent(down)
    agent.ask({"cmd": "status"}, seen.append)
    assert pump(qapp, lambda: len(seen) == 2)
    assert seen[1].not_running and not seen[1].ok


def test_a_second_launch_brings_up_the_first(qapp, tmp_path):
    import tempfile
    # a Mac's temp dir is too deep for a Unix socket's 104 bytes (the real one is in ~/.config)
    short = Path(tempfile.mkdtemp(dir="/tmp")) if len(str(tmp_path)) > 70 else tmp_path
    name = str(short / "app.sock")
    got = []
    server = appmain.listen(name, got.append)
    try:
        assert appmain.hand_over(name, {"cmd": "raise", "page": "messages", "token": "t"})
        assert pump(qapp, lambda: got)
        assert got[0] == {"cmd": "raise", "page": "messages", "token": "t"}
    finally:
        server.close()
    assert not appmain.hand_over(str(short / "nobody.sock"), {"cmd": "raise"})


def test_the_window_has_the_drop_icon(qapp):
    from droplet_agent.app.widgets import app_icon
    assert not app_icon().isNull()
    assert QApplication.desktopFileName() == "io.github.ferinmtk.Droplet"
    assert Path(appmain.server_name()).name in ("app.sock",) or appmain.server_name().startswith("droplet-app-")


def test_the_pair_page_has_the_agent_ask_the_gateway(win, demo):
    """On a phone's hotspot nothing announces itself: while the Pair page is open, the agent
    also asks the gateway who it is (docs/mesh.md §9.10), and only then."""
    win.refresh()
    assert [c for c in demo.calls if c.get("cmd") == "status"][-1].get("scan") is False
    win.go("pair")
    win.refresh()
    assert [c for c in demo.calls if c.get("cmd") == "status"][-1].get("scan") is True


def test_the_look_has_its_fonts_and_follows_dark(qapp, monkeypatch):
    from PySide6.QtGui import QFontDatabase
    from droplet_agent.app import widgets
    assert widgets.load_fonts()
    assert {"Bricolage Grotesque", "Plus Jakarta Sans"} <= set(QFontDatabase.families())
    assert qapp.font().family() == "Plus Jakarta Sans"
    monkeypatch.setenv("DROPLET_THEME", "dark")
    appmain.follow_scheme(qapp)
    assert widgets.is_dark() and widgets.theme()["bg"] == "#000000"
    monkeypatch.setenv("DROPLET_THEME", "light")
    appmain.follow_scheme(qapp)
    assert not widgets.is_dark() and widgets.theme()["primary"] == "#7C3AED"


def test_a_pebble_fills_with_a_file_on_its_way(win, demo, qapp):
    demo.transfers = DemoAgent(transfers=True).transfers
    win.show()
    win.refresh()
    qapp.processEvents()
    card = win.pages["devices"].cards[PHONE_FP]
    assert card.icon.level is not None and 0 < card.icon.level < 1
    demo.transfers = []
    win.pages["devices"].set_transfers([])
    assert card.icon.level is None and not card.icon.wave.isActive()
