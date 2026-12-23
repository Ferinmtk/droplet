"""Send with Droplet in the file manager's right-click menu (Linux).

- Dolphin (KDE): a service menu, kio/servicemenus/io.github.ferinmtk.DropletAgent.send.desktop,
  with a "Send with Droplet" submenu: one entry per paired device that takes files plus
  "All my devices" when you have more than one of your own.
- Files (GNOME), Nemo (Cinnamon) and Caja (MATE): a "Send with Droplet" folder in their
  Scripts menu, with one small script per device.

The agent writes these at start and again whenever the trust list changes (pairing,
unpairing, a rename, a nickname, a permission). It also checks once a minute, so a
hand edit of config.json is picked up too. A file is written only when its content
changes and atomically. Only files this module made are ever replaced or removed:
each carries MARK.

What goes on a command line is the launcher's path and a device's fingerprint (64
hex, checked), never a name, so no device name can reach a shell. Names only appear
as menu labels and script file names, cleaned first.

The menus run `droplet-agent send-file --notify --to <fingerprint> <files>`: with no
terminal to print to, it says how it went in desktop notifications (send_from_menu).

Off with "file_manager_menus": false in config.json.
"""

from __future__ import annotations

import logging
import os
import re
import shlex
import shutil
import sys
import threading
import unicodedata
from pathlib import Path

from . import APP_ID

log = logging.getLogger("droplet_agent.filemenu")

SUBMENU = "Send with Droplet"
SERVICE_MENU = f"{APP_ID}.send.desktop"
ICON = "io.github.ferinmtk.Droplet"   # the launcher's icon (tray.LAUNCHER_ID)
MARK = "# Made by droplet-agent, which rewrites it when your devices change. Turn it off with "\
       '"file_manager_menus": false in its config.json.'
FP = re.compile(r"^[0-9a-f]{64}$")
OS_ICONS = {"android": "smartphone", "ios": "smartphone", "windows": "computer", "linux": "computer",
            "macos": "computer"}
CHECK_EVERY = 60.0   # seconds between checks when nothing pokes it
SETTLE = 1.0         # wait this long after a change, so a burst of them writes once
MAX_LABEL = 60
SELECTION_VARS = ("NAUTILUS_SCRIPT_SELECTED_FILE_PATHS", "NEMO_SCRIPT_SELECTED_FILE_PATHS",
                  "CAJA_SCRIPT_SELECTED_FILE_PATHS")


# --- where they go ----------------------------------------------------------------

def _data_home() -> Path:
    return Path(os.environ.get("XDG_DATA_HOME") or Path.home() / ".local/share")


def _config_home() -> Path:
    return Path(os.environ.get("XDG_CONFIG_HOME") or Path.home() / ".config")


def service_menu_path() -> Path:
    return _data_home() / "kio" / "servicemenus" / SERVICE_MENU


def _kde_present() -> bool:
    return bool(shutil.which("dolphin") or shutil.which("konqueror") or (_data_home() / "kio").is_dir())


def script_roots() -> list[Path]:
    """The Scripts folders of the file managers this computer has. Nautilus's when it's installed
    (or has its folder); Nemo's and Caja's only when their folders exist."""
    roots = []
    if shutil.which("nautilus") or (_data_home() / "nautilus").is_dir():
        roots.append(_data_home() / "nautilus" / "scripts")
    if (_data_home() / "nemo").is_dir():
        roots.append(_data_home() / "nemo" / "scripts")
    if (_config_home() / "caja").is_dir():
        roots.append(_config_home() / "caja" / "scripts")
    return roots


def all_script_roots() -> list[Path]:
    """Every place a script folder may have been written, present or not: for removing them."""
    return [_data_home() / "nautilus" / "scripts", _data_home() / "nemo" / "scripts",
            _config_home() / "caja" / "scripts"]


def launcher() -> list[str]:
    """How to run droplet-agent from a menu: the installed launcher (as tray.agent_command finds it)."""
    from . import config
    installed = config.data_dir() / "bin" / "droplet-agent"
    found = str(installed) if installed.exists() else shutil.which("droplet-agent")
    return [found] if found else [sys.executable, "-m", "droplet_agent"]


def enabled(cfg: dict | None) -> bool:
    return (cfg or {}).get("file_manager_menus", True) is not False


# --- who to offer -------------------------------------------------------------------

def _label(p: dict) -> str:
    """What the menu calls a device: its nickname here, else its name; one clean line."""
    raw = str(p.get("nickname") or p.get("name") or p.get("id") or "a device")
    out = "".join(" " if unicodedata.category(c)[0] in ("C", "Z") else c for c in raw)
    out = " ".join(out.split())[:MAX_LABEL].strip()
    return out or "a device"


def targets(peers: list | None) -> list[dict]:
    """The devices files can be sent to: trusted, files allowed here, not paused, with a valid
    fingerprint. [{"fp", "label", "icon"}], in the trust list's order, each once."""
    from .mesh.perms import allowed
    out, seen = [], set()
    for p in peers or []:
        if not isinstance(p, dict) or p.get("paused") or not allowed(p, "files"):
            continue
        fp = p.get("fp")
        if not isinstance(fp, str) or not FP.match(fp) or fp in seen:
            continue
        seen.add(fp)
        out.append({"fp": fp, "label": _label(p), "icon": OS_ICONS.get(str(p.get("os") or ""), "computer")})
    return out


def mine_count(peers: list | None) -> int:
    """How many of your own devices take files: "All my devices" shows from two."""
    from .mesh.perms import own_targets
    return len({p["fp"] for p in own_targets(peers, "files")
                if not p.get("paused") and isinstance(p.get("fp"), str) and FP.match(p["fp"])})


# --- the KDE service menu ---------------------------------------------------------------

def desktop_value(text: str) -> str:
    """A label as a .desktop string value: one line (control characters and line breaks become
    spaces), backslashes escaped."""
    one_line = "".join(" " if unicodedata.category(c)[0] in ("C", "Z") else c for c in str(text))
    return " ".join(one_line.split()).replace("\\", "\\\\")


def exec_arg(arg: str) -> str:
    """One argument for an Exec= line: quoted by the Desktop Entry spec's rules, % doubled, then
    escaped as a string value (so a backslash ends up written four times)."""
    if not arg or re.search(r"[^A-Za-z0-9_./=:+,@-]", arg):
        for c in ("\\", '"', "`", "$"):
            arg = arg.replace(c, "\\" + c)
        arg = f'"{arg}"'
    return arg.replace("%", "%%").replace("\\", "\\\\")


def _exec(cmd: list[str]) -> str:
    return " ".join(exec_arg(a) for a in cmd)


def service_menu(peers: list | None, cmd: list[str] | None = None) -> str:
    """The service menu's text for these peers (as the trust list or `status` gives them)."""
    cmd = cmd or launcher()
    devices = targets(peers)
    actions = []   # (id, name, icon, Exec)
    for d in devices:
        actions.append((f"dev_{d['fp']}", d["label"], d["icon"],
                        _exec([*cmd, "send-file", "--notify", "--to", d["fp"], "--"]) + " %F"))
    if mine_count(peers) > 1:
        actions.append(("all", "All my devices", "document-send",
                        _exec([*cmd, "send-file", "--notify", "--all", "--"]) + " %F"))
    if not devices:
        actions.append(("pair", "Pair a device…", ICON, _exec([*cmd, "app", "--page", "pair"])))
    lines = [
        "[Desktop Entry]",
        MARK,
        "Type=Service",
        "X-KDE-ServiceTypes=KonqPopupMenu/Plugin",
        "MimeType=all/allfiles;",
        "Actions=" + "".join(f"{a[0]};" for a in actions),
        f"X-KDE-Submenu={desktop_value(SUBMENU)}",
        "X-KDE-Priority=TopLevel",
        f"Icon={ICON}",
    ]
    for aid, name, icon, line in actions:
        lines += ["", f"[Desktop Action {aid}]", f"Name={desktop_value(name)}", f"Icon={icon}", f"Exec={line}"]
    return "\n".join(lines) + "\n"


# --- the Nautilus, Nemo and Caja scripts -----------------------------------------------------

def file_name(label: str) -> str:
    """A label as a file name: no slashes, no control characters, no leading dot."""
    out = "".join("-" if c in "/\\" else (" " if unicodedata.category(c)[0] in ("C", "Z") else c)
                  for c in str(label))
    out = " ".join(out.split()).lstrip(".").strip()[:MAX_LABEL].strip()
    return out or "a device"


def _script(cmd: list[str]) -> str:
    return "#!/bin/sh\n" + MARK + "\n" + "exec " + " ".join(shlex.quote(a) for a in cmd) + "\n"


def scripts(peers: list | None, cmd: list[str] | None = None) -> dict[str, str]:
    """{file name: script} for the "Send with Droplet" folder. The selection comes as arguments
    (and in NAUTILUS_SCRIPT_SELECTED_FILE_PATHS, which send-file --notify reads)."""
    cmd = cmd or launcher()
    out: dict[str, str] = {}

    def put(label: str, body: str):
        name, n = file_name(label), 2
        base = name
        while name in out:
            name, n = f"{base} ({n})", n + 1
        out[name] = body

    devices = targets(peers)
    for d in devices:
        put(d["label"], _script([*cmd, "send-file", "--notify", "--to", d["fp"], "--"])[:-1] + ' "$@"\n')
    if mine_count(peers) > 1:
        put("All my devices", _script([*cmd, "send-file", "--notify", "--all", "--"])[:-1] + ' "$@"\n')
    if not devices:
        put("Pair a device…", _script([*cmd, "app", "--page", "pair"]))
    return out


# --- writing -------------------------------------------------------------------------------

def ours(path: Path) -> bool:
    """Whether this module wrote the file (it carries MARK near the top)."""
    try:
        with open(path, "r", encoding="utf-8", errors="replace") as f:
            head = f.read(512)
    except OSError:
        return False
    return MARK in head


def _write(path: Path, text: str, mode: int = 0o755) -> bool:
    """Write it atomically, only if it changed and isn't someone else's. True if written."""
    try:
        if path.read_text(encoding="utf-8") == text and (path.stat().st_mode & 0o777) == mode:
            return False
    except (OSError, UnicodeDecodeError):
        pass
    if (path.exists() or path.is_symlink()) and not ours(path):
        log.info("file menu: %s isn't droplet-agent's, so it's left alone", path)
        return False
    path.parent.mkdir(parents=True, exist_ok=True)
    tmp = path.with_name(f".{path.name}.droplet-tmp")
    fd = os.open(tmp, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, mode)
    with os.fdopen(fd, "w", encoding="utf-8") as f:
        f.write(text)
    os.chmod(tmp, mode)
    tmp.replace(path)
    return True


def _remove(path: Path) -> bool:
    if not ours(path):
        return False
    try:
        path.unlink()
        return True
    except OSError:
        return False


def _sync_folder(folder: Path, wanted: dict[str, str]) -> bool:
    changed = False
    if folder.is_dir():
        for f in folder.iterdir():
            if f.name not in wanted and f.is_file() and not f.is_symlink():
                changed |= _remove(f)
    for name, text in wanted.items():
        changed |= _write(folder / name, text)
    if not wanted:
        try:
            folder.rmdir()   # only when empty: anything else in it stays
        except OSError:
            pass
    return changed


def sync(peers: list | None, on: bool = True, cmd: list[str] | None = None) -> bool:
    """Make the menus match these peers (or remove them, when off). True if anything changed."""
    if not on:
        return remove_all()
    cmd = cmd or launcher()
    changed = False
    if _kde_present():
        changed |= _write(service_menu_path(), service_menu(peers, cmd))
    else:
        changed |= _remove(service_menu_path())
    wanted = scripts(peers, cmd)
    present = script_roots()
    for root in all_script_roots():
        changed |= _sync_folder(root / SUBMENU, wanted if root in present else {})
    return changed


def remove_all() -> bool:
    """Remove every menu file this module wrote (uninstall or the switch turned off)."""
    changed = _remove(service_menu_path())
    for root in all_script_roots():
        changed |= _sync_folder(root / SUBMENU, {})
    return changed


class Keeper:
    """Keeps the menus current while the agent runs: on a poke (the trust list was saved) and
    once a minute. `peers()` gives the trust list's entries."""

    def __init__(self, peers, stop: threading.Event, load_config=None):
        self.peers = peers
        self.stop = stop
        self.load_config = load_config
        self._poke = threading.Event()

    def poke(self):
        self._poke.set()

    def start(self) -> threading.Thread:
        t = threading.Thread(target=self._loop, name="file-menu", daemon=True)
        t.start()
        return t

    def check(self) -> bool:
        try:
            on = enabled(self.load_config()) if self.load_config else True
        except (OSError, ValueError):
            on = True
        try:
            changed = sync(self.peers(), on)
        except Exception as e:
            log.warning("file menu: couldn't update Send with Droplet: %s", e)
            return False
        if changed:
            log.info("file menu: Send with Droplet updated" if on else "file menu: Send with Droplet removed")
        return changed

    def _loop(self):
        while not self.stop.is_set():
            self.check()
            self._poke.wait(CHECK_EVERY)
            if self._poke.is_set() and not self.stop.wait(SETTLE):
                self._poke.clear()


def start(node, stop: threading.Event) -> Keeper | None:
    """Start keeping the menus for this mesh node (Linux only)."""
    if not sys.platform.startswith("linux"):
        return None
    from . import config
    keeper = Keeper(node.trust.all, stop, config.load)
    node.trust.on_saved = keeper.poke
    keeper.start()
    return keeper


# --- sending from the menu ----------------------------------------------------------------

def selection(argv_paths: list[str]) -> list[str]:
    """The files the file manager chose: its NAUTILUS/NEMO/CAJA variable (full paths, one a
    line) when set, else the arguments."""
    for var in SELECTION_VARS:
        got = [line for line in (os.environ.get(var) or "").split("\n") if line.startswith("/")]
        if got:
            return got
    return list(argv_paths)


def send_from_menu(to: list[str], everyone: bool, paths: list[str], call=None, notify=None) -> int:
    """send-file from a menu, with no terminal: a notification when it starts and one per device
    when it ends (sent, waiting or failed). `notify(title, body, key)`."""
    from .mesh import control
    from .tray import Actions, start_hint
    call = call or control.call
    if notify is None:
        from .mesh.desktop import Desktop
        notify = Desktop(dry_run=False).notify

    files, skipped = [], []
    for raw in selection(paths):
        p = Path(raw).expanduser()
        (files if p.is_file() else skipped).append(p)
    skip_note = ""
    if skipped:
        names = ", ".join(p.name or str(p) for p in skipped[:3]) + (" and more" if len(skipped) > 3 else "")
        skip_note = f"Skipped {names}: Droplet sends files, not folders."
    if not files:
        notify("Nothing to send", skip_note or "Pick one or more files.", None)
        return 1

    try:
        status = call({"cmd": "status"}, timeout=10)
    except control.NotRunning:
        notify("Droplet isn't running", f"Start it with: {start_hint()}", None)
        return 1
    except (OSError, ValueError) as e:
        notify("Couldn't reach Droplet", str(e), None)
        return 1
    if status.get("error"):
        notify("Couldn't send", status["error"], None)
        return 1
    peers = status.get("peers") or []
    by_fp = {p["fp"]: p for p in targets(peers)}
    if everyone:
        from .mesh.perms import own_targets
        chosen = [by_fp[p["fp"]] for p in own_targets(peers, "files") if p.get("fp") in by_fp]
        if not chosen:
            notify("No devices to send to", "None of your own devices takes files right now.", None)
            return 1
    else:
        chosen = []
        for fp in to:
            if fp in by_fp:
                chosen.append(by_fp[fp])
            else:
                notify("That device can't take files now",
                       "It was unpaired, paused or isn't allowed files. Open Droplet to check.", None)
        if not chosen:
            return 1

    what = files[0].name if len(files) == 1 else f"{len(files)} files"
    status_code = [0]

    def one(d: dict):
        key = f"droplet-menu-{d['fp'][:16]}-{os.getpid()}"
        notify(f"Sending {what} to {d['label']}", skip_note or "You'll see here when it's done.", key)

        def told(title: str, body: str):
            notify(title, body, key)
            if title.startswith(("Couldn't", "Some files")):
                status_code[0] = 1
        try:
            Actions(call, told).send_files(d["fp"], d["label"], files)
        except control.NotRunning:
            told("Droplet isn't running", f"Start it with: {start_hint()}")
        except Exception as e:
            told(f"Couldn't send to {d['label']}", str(e))

    threads = [threading.Thread(target=one, args=(d,), daemon=True) for d in chosen]
    for t in threads:
        t.start()
    for t in threads:
        t.join()
    return status_code[0]
