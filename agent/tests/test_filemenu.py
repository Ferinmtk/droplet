"""Send with Droplet in the file managers' menus (filemenu.py)."""

import os
import sys
import shlex
import stat
import threading
import time
from pathlib import Path

import pytest

from droplet_agent import cli, config, filemenu
from droplet_agent.mesh import control

FP1 = "a" * 64
FP2 = "b" * 64
FP3 = "c" * 64
CMD = ["/home/me/.local/share/droplet-agent/bin/droplet-agent"]


def peer(fp, name, relation="own", **kw):
    allow = {"files": True, "chat": True, "clipboard": relation == "own"}
    allow.update(kw.pop("allow", {}))
    return {"id": fp[:12], "fp": fp, "name": name, "relation": relation, "allow": allow, "paused": False,
            "os": "android", **kw}


@pytest.fixture
def desktops(monkeypatch, isolated_home):
    """KDE and Nautilus "installed"; Nemo's folder there; Caja absent."""
    monkeypatch.setattr(filemenu.shutil, "which",
                        lambda name: f"/usr/bin/{name}" if name in ("dolphin", "nautilus") else None)
    (isolated_home / "data" / "nemo").mkdir(parents=True)
    return isolated_home


def parse_desktop(text):
    groups, cur = {}, None
    for line in text.splitlines():
        if line.startswith("[") and line.endswith("]"):
            cur = groups.setdefault(line[1:-1], {})
        elif "=" in line and cur is not None and not line.startswith("#"):
            k, v = line.split("=", 1)
            cur[k] = v
    return groups


# --- the service menu ----------------------------------------------------------------

def test_service_menu_one_action_per_device_and_all_my_devices():
    peers = [peer(FP1, "Pixel 8"), peer(FP2, "Tab S9"), peer(FP3, "Brian's phone", relation="other")]
    g = parse_desktop(filemenu.service_menu(peers, CMD))
    top = g["Desktop Entry"]
    assert top["Type"] == "Service"
    assert top["MimeType"] == "all/allfiles;"
    assert top["X-KDE-Submenu"] == "Send with Droplet"
    assert top["Icon"] == "io.github.ferinmtk.Droplet"
    assert top["Actions"] == f"dev_{FP1};dev_{FP2};dev_{FP3};all;"
    a = g[f"Desktop Action dev_{FP1}"]
    assert a["Name"] == "Pixel 8"
    assert a["Exec"] == f"{CMD[0]} send-file --notify --to {FP1} -- %F"
    assert g[f"Desktop Action dev_{FP3}"]["Name"] == "Brian's phone"
    assert g["Desktop Action all"]["Name"] == "All my devices"
    assert g["Desktop Action all"]["Exec"] == f"{CMD[0]} send-file --notify --all -- %F"
    assert "Desktop Action pair" not in g


def test_service_menu_leaves_out_who_cant_take_files():
    peers = [peer(FP1, "Pixel"), peer(FP2, "Paused", paused=True), peer(FP3, "No files", allow={"files": False}),
             peer("d" * 16, "Bad fp"), peer(FP1, "Twice")]
    g = parse_desktop(filemenu.service_menu(peers, CMD))
    assert g["Desktop Entry"]["Actions"] == f"dev_{FP1};"   # one own device: no All my devices
    assert g[f"Desktop Action dev_{FP1}"]["Name"] == "Pixel"


def test_service_menu_escapes_names_and_never_puts_them_on_the_command_line():
    evil = 'Bad "name"\n[Desktop Action x]\nExec=rm -rf ~ & $(reboot) \\ `id`; %F'
    text = filemenu.service_menu([peer(FP1, evil)], CMD)
    lines = text.splitlines()
    assert "Exec=rm -rf ~ & $(reboot) \\ `id`; %F" not in lines
    assert "[Desktop Action x]" not in lines
    g = parse_desktop(text)
    a = g[f"Desktop Action dev_{FP1}"]
    assert "\n" not in a["Name"]
    assert a["Name"].startswith('Bad "name" [Desktop Action x] Exec=rm -rf ~ & $(reboot) \\\\ `')
    assert a["Exec"] == f"{CMD[0]} send-file --notify --to {FP1} -- %F"
    for line in lines:
        if line.startswith("Exec="):
            assert "reboot" not in line and "Bad" not in line


def test_service_menu_nickname_wins():
    g = parse_desktop(filemenu.service_menu([peer(FP1, "SM-S918B", nickname="Mum's phone")], CMD))
    assert g[f"Desktop Action dev_{FP1}"]["Name"] == "Mum's phone"


def test_service_menu_with_no_devices_offers_pairing():
    g = parse_desktop(filemenu.service_menu([], CMD))
    assert g["Desktop Entry"]["Actions"] == "pair;"
    assert g["Desktop Action pair"]["Exec"] == f"{CMD[0]} app --page pair"


def test_exec_arg_quotes_a_launcher_path_with_spaces_and_specials():
    assert filemenu.exec_arg("/usr/bin/x") == "/usr/bin/x"
    assert filemenu.exec_arg("/home/a b/x") == '"/home/a b/x"'
    assert filemenu.exec_arg('/a"$`\\%') == '"/a\\\\"\\\\$\\\\`\\\\\\\\%%"'


# --- the scripts -------------------------------------------------------------------------

def test_scripts_one_per_device_safe_names_and_quoted_commands():
    peers = [peer(FP1, "../Pixel/8\nx"), peer(FP2, "Tab"), peer(FP3, "Tab")]
    out = filemenu.scripts(peers, ["/opt/my apps/droplet-agent"])
    assert set(out) == {"-Pixel-8 x", "Tab", "Tab (2)", "All my devices"}
    body = out["Tab"]
    assert body.startswith("#!/bin/sh\n" + filemenu.MARK + "\n")
    last = body.strip().splitlines()[-1]
    assert last == f"exec '/opt/my apps/droplet-agent' send-file --notify --to {FP2} -- \"$@\""
    assert shlex.split(last)[-2:] == ["--", "$@"]
    assert "Pixel" not in out["-Pixel-8 x"]
    assert "--all" in out["All my devices"]


def test_scripts_with_no_devices_offer_pairing():
    out = filemenu.scripts([], CMD)
    assert list(out) == ["Pair a device…"]
    assert out["Pair a device…"].strip().endswith("app --page pair")


def test_selection_prefers_the_file_managers_variable(monkeypatch):
    assert filemenu.selection(["a.txt"]) == ["a.txt"]
    monkeypatch.setenv("NEMO_SCRIPT_SELECTED_FILE_PATHS", "/home/me/a b.txt\n/home/me/c.txt\n")
    assert filemenu.selection(["a b.txt", "c.txt"]) == ["/home/me/a b.txt", "/home/me/c.txt"]


# --- writing and keeping them current ---------------------------------------------------------

def test_sync_writes_executable_files_only_when_they_change(desktops):
    data = desktops / "data"
    assert filemenu.sync([peer(FP1, "Pixel")], cmd=CMD)
    sm = data / "kio/servicemenus/io.github.ferinmtk.DropletAgent.send.desktop"
    assert stat.S_IMODE(sm.stat().st_mode) == 0o755
    script = data / "nautilus/scripts/Send with Droplet/Pixel"
    assert os.access(script, os.X_OK)
    assert (data / "nemo/scripts/Send with Droplet/Pixel").exists()
    assert not (desktops / "config/caja").exists()
    before = sm.stat().st_mtime_ns
    assert not filemenu.sync([peer(FP1, "Pixel")], cmd=CMD)
    assert sm.stat().st_mtime_ns == before
    assert not list(sm.parent.glob(".*droplet-tmp"))


def test_sync_follows_renames_and_unpairing(desktops):
    folder = desktops / "data/nautilus/scripts/Send with Droplet"
    filemenu.sync([peer(FP1, "Pixel"), peer(FP2, "Tab")], cmd=CMD)
    assert sorted(p.name for p in folder.iterdir()) == ["All my devices", "Pixel", "Tab"]
    filemenu.sync([peer(FP1, "Pixel 9")], cmd=CMD)
    assert sorted(p.name for p in folder.iterdir()) == ["Pixel 9"]
    filemenu.sync([], cmd=CMD)
    assert sorted(p.name for p in folder.iterdir()) == ["Pair a device…"]


def test_sync_never_touches_other_files(desktops):
    folder = desktops / "data/nautilus/scripts/Send with Droplet"
    folder.mkdir(parents=True)
    (folder / "Pixel").write_text("#!/bin/sh\necho mine\n")
    (folder / "notes").write_text("keep me")
    filemenu.sync([peer(FP1, "Pixel")], cmd=CMD)
    assert (folder / "Pixel").read_text() == "#!/bin/sh\necho mine\n"
    assert (folder / "notes").read_text() == "keep me"
    filemenu.remove_all()
    assert (folder / "notes").exists() and (folder / "Pixel").exists()


def test_switched_off_removes_them(desktops):
    filemenu.sync([peer(FP1, "Pixel")], cmd=CMD)
    assert filemenu.sync([peer(FP1, "Pixel")], on=False, cmd=CMD)
    assert not filemenu.service_menu_path().exists()
    assert not (desktops / "data/nautilus/scripts/Send with Droplet").exists()
    assert filemenu.enabled({}) and not filemenu.enabled({"file_manager_menus": False})
    assert config.load()["file_manager_menus"] is True


def test_no_kde_no_service_menu(monkeypatch, isolated_home):
    monkeypatch.setattr(filemenu.shutil, "which", lambda name: None)
    filemenu.sync([peer(FP1, "Pixel")], cmd=CMD)
    assert not filemenu.service_menu_path().exists()
    assert not (isolated_home / "data/nautilus").exists()


@pytest.mark.skipif(not sys.platform.startswith("linux"), reason="the file manager menus are Linux only")
def test_trust_list_changes_regenerate_the_menus(desktops, tmp_path, monkeypatch):
    from droplet_agent.mesh.trust import TrustList, make_browser_entry
    import base64
    from cryptography.hazmat.primitives import serialization
    from cryptography.hazmat.primitives.asymmetric import ec

    monkeypatch.setattr(filemenu, "SETTLE", 0.05)
    monkeypatch.setattr(filemenu, "launcher", lambda: CMD)
    trust = TrustList(tmp_path / "trust.json", "f" * 64)

    class Node:
        pass
    node = Node()
    node.trust = trust
    stop = threading.Event()
    keeper = filemenu.start(node, stop)
    sm = filemenu.service_menu_path()

    def wait_for(cond):
        end = time.monotonic() + 5
        while time.monotonic() < end:
            if sm.exists() and cond(sm.read_text()):
                return True
            time.sleep(0.02)
        return False
    try:
        assert wait_for(lambda t: "Actions=pair;" in t)
        key = ec.generate_private_key(ec.SECP256R1()).public_key().public_bytes(
            serialization.Encoding.DER, serialization.PublicFormat.SubjectPublicKeyInfo)
        entry = make_browser_entry(name="iPhone", key=base64.b64encode(key).decode())
        trust.add_browser(entry)
        fp = entry["fp"]
        assert wait_for(lambda t: f"--to {fp}" in t and "Name=iPhone" in t)
        trust.set_nickname(fp, "Ann's iPhone")
        assert wait_for(lambda t: "Name=Ann's iPhone" in t)
        trust.set_perms(fp, allow={"files": False})
        assert wait_for(lambda t: "Actions=pair;" in t)
        trust.set_perms(fp, allow={"files": True})
        assert wait_for(lambda t: f"--to {fp}" in t)
        trust.remove(fp)
        assert wait_for(lambda t: "Actions=pair;" in t)
    finally:
        stop.set()
        keeper.poke()


# --- uninstall ------------------------------------------------------------------------------

def test_uninstall_removes_the_menus(desktops, monkeypatch):
    filemenu.sync([peer(FP1, "Pixel")], cmd=CMD)
    from droplet_agent import tray
    monkeypatch.setattr(cli.env, "which", lambda name: None)
    monkeypatch.setattr(tray, "stop_running", lambda: False)
    monkeypatch.setattr(cli, "MAC", False)
    removed = []
    real_unlink = Path.unlink

    def unlink(self, *a, **k):
        # never the real ~/.local/bin/droplet-agent: only files under the test's home
        if str(self).startswith(str(desktops)):
            return real_unlink(self, *a, **k)
        removed.append(self)
    monkeypatch.setattr(Path, "unlink", unlink)
    monkeypatch.setattr(cli.shutil, "rmtree", lambda p: None)
    assert cli.main(["uninstall", "-y"]) == 0
    assert not filemenu.service_menu_path().exists()
    assert not (desktops / "data/nautilus/scripts/Send with Droplet").exists()
    assert not (desktops / "data/nemo/scripts/Send with Droplet").exists()


# --- sending from the menu ---------------------------------------------------------------------

class FakeAgent:
    def __init__(self, peers, end="done"):
        self.peers, self.end, self.sent = peers, end, []

    def __call__(self, req, timeout=30):
        if req["cmd"] == "status":
            return {"peers": self.peers}
        if req["cmd"] == "send-file":
            self.sent.append((req["peer"], Path(req["path"]).name))
            return {"id": f"j{len(self.sent)}"}
        if req["cmd"] == "job":
            return {"state": self.end, "why": "refused"}
        raise AssertionError(req)


def test_send_from_menu_notifies_start_and_end(tmp_path):
    f = tmp_path / "photo.jpg"
    f.write_bytes(b"x")
    agent, shown = FakeAgent([peer(FP1, "Pixel")]), []
    code = filemenu.send_from_menu([FP1], False, [str(f), str(tmp_path)], call=agent,
                                   notify=lambda t, b, k: shown.append((t, b, k)))
    assert code == 0
    assert agent.sent == [(FP1, "photo.jpg")]
    assert shown[0][0] == "Sending photo.jpg to Pixel"
    assert "not folders" in shown[0][1]
    assert shown[-1][0] == "Sent to Pixel"
    assert shown[0][2] == shown[-1][2]   # the result replaces the "Sending" notification


def test_send_from_menu_all_my_devices_and_failures(tmp_path):
    f = tmp_path / "a.txt"
    f.write_text("x")
    agent = FakeAgent([peer(FP1, "Pixel"), peer(FP2, "Tab"), peer(FP3, "Brian", relation="other")], end="failed")
    shown = []
    code = filemenu.send_from_menu([], True, [str(f)], call=agent, notify=lambda t, b, k: shown.append(t))
    assert code == 1
    assert sorted(p for p, _ in agent.sent) == [FP1, FP2]
    assert "Couldn't send to Pixel" in shown and "Couldn't send to Tab" in shown


def test_send_from_menu_when_the_agent_is_off(tmp_path):
    f = tmp_path / "a.txt"
    f.write_text("x")

    def off(req, timeout=30):
        raise control.NotRunning()
    shown = []
    assert filemenu.send_from_menu([FP1], False, [str(f)], call=off,
                                   notify=lambda t, b, k: shown.append(t)) == 1
    assert shown == ["Droplet isn't running"]


def test_send_from_menu_unknown_device(tmp_path):
    f = tmp_path / "a.txt"
    f.write_text("x")
    shown = []
    assert filemenu.send_from_menu([FP2], False, [str(f)], call=FakeAgent([peer(FP1, "Pixel")]),
                                   notify=lambda t, b, k: shown.append(t)) == 1
    assert shown == ["That device can't take files now"]


def test_cli_send_file_notify_goes_to_the_menu_path(monkeypatch):
    got = {}
    monkeypatch.setattr(filemenu, "send_from_menu",
                        lambda to, everyone, paths: got.update(to=to, all=everyone, paths=paths) or 0)
    assert cli.main(["send-file", "--notify", "--to", FP1, "--", "/x/-a.txt"]) == 0
    assert got == {"to": [FP1], "all": False, "paths": ["/x/-a.txt"]}
