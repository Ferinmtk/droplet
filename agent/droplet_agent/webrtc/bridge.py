"""A connected browser as a mesh peer.

Once a browser has proved who it is, it's a link like any other in the mesh
node (`BrowserLink`): chat to it and from it goes through the node's chat
and outbox, files it sends land in the downloads folder, `droplet-agent
text`/`send-file` reach it, and it shows in `droplet-agent peers`. A
browser is never dialled: things for it wait in the outbox until it
connects (when the web app is open), and go then.
"""

from __future__ import annotations

import asyncio
import concurrent.futures
import logging
import secrets
import sys
import threading
import time
from pathlib import Path

from . import DEFAULT_PORT
from .protocol import Conn, Host, fits
from . import qr

log = logging.getLogger("droplet_agent.webrtc")

APP_URL = "https://droplet.noxeratech.com/app/"
TOKEN_TTL = 600     # a QR code lets a browser ask to pair for this long


class BrowserLink:
    """What the mesh node sees of a browser's connection: the interface of mesh.wslink.Link it uses."""

    kind = "webrtc"
    outbound = False
    port = None
    keep = True

    def __init__(self, bridge: "Bridge", conn: Conn):
        self.bridge, self.conn = bridge, conn
        self.fp, self.address = conn.fp, conn.address
        self.ready = threading.Event()
        self.ready.set()
        self.closed = False
        self.opened = self.last_used = time.monotonic()
        self.hello = {"name": conn.name, "os": "ios", "features": list(conn.features)}

    def send(self, msg: dict) -> bool:
        if self.closed or not fits(msg):
            return False
        self.last_used = time.monotonic()
        self.bridge.listener.call(self.conn.send, msg)
        return True

    @staticmethod
    def fits(msg: dict) -> bool:
        """Whether msg fits in one frame of the channel (a large clipboard may not)."""
        return fits(msg)

    def close(self, code: int = 1000, reason: str = ""):
        if not self.closed:
            self.bridge.listener.call(self.conn.close)

    def send_file(self, job: dict) -> str:
        """Called by the node's delivery thread. "ok", "refused: …", or why it stopped."""
        if self.closed:
            return "the link dropped"
        self.last_used = time.monotonic()
        node = self.bridge.node
        self.conn.on_progress = lambda fid, n: node.transfers.progress(fid, n)
        fut = asyncio.run_coroutine_threadsafe(
            self.conn.send_file(job["id"], job["name"], job["size"], job["mime"], Path(job["path"])),
            self.bridge.listener.loop)
        try:
            ok, why = fut.result()
        except Exception as e:
            return f"stopped: {e}"
        return "ok" if ok else why

    def _on_loop(self, fn, *args):
        """Run fn(*args) on the channel's loop and wait for its answer."""
        done = concurrent.futures.Future()

        def run():
            try:
                done.set_result(fn(*args))
            except Exception as e:
                done.set_exception(e)
        self.bridge.listener.call(run)
        try:
            return done.result(5)
        except Exception:
            return False

    def cancel_send(self, fid: str, why: str = "cancelled here") -> bool:
        return bool(self._on_loop(self.conn.cancel_send, fid, why))

    def cancel_receive(self, fid: str) -> bool:
        return bool(self._on_loop(self.conn.cancel_receive, fid))


class Bridge(Host):
    def __init__(self, node, *, port: int | None = None, app_url: str = APP_URL, listener_factory=None):
        from .transport import Listener
        self.node = node
        self.app_url = app_url or APP_URL
        self._tokens: dict[str, float] = {}
        self._lock = threading.Lock()
        self._worker = concurrent.futures.ThreadPoolExecutor(max_workers=1, thread_name_prefix="webrtc-deliver")
        self.conns: set[Conn] = set()
        factory = listener_factory or Listener
        self.listener = factory(node.identity.cert_path, node.identity.key_path, self._on_channel,
                                port=port or node.port or DEFAULT_PORT)

    # --- life ---------------------------------------------------------------------
    def start(self):
        self.listener.start()
        self.node.webrtc = self
        self.node.control_ext["qr"] = self.control_qr

    def close(self):
        self.listener.close()
        self._worker.shutdown(wait=False)

    def status(self) -> dict:
        with self._lock:
            now = time.monotonic()
            showing = any(t > now for t in self._tokens.values())
        return {"port": self.listener.port, "fp": self.node.identity.fp,
                "connected": sorted(c.name for c in list(self.conns) if c.fp), "qr_showing": showing}

    # --- the QR code ---------------------------------------------------------------------
    def addresses(self) -> list[str]:
        from ..mesh.node import is_tailnet
        found = list(self.node.local_addresses() or [])
        # LAN first; a tailnet address last, for an iPhone on Tailscale away from home
        return [a for a in found if not is_tailnet(a)][:3] + [a for a in found if is_tailnet(a)][:1]

    def new_token(self) -> str:
        token = qr.b64url(secrets.token_bytes(16))
        now = time.monotonic()
        with self._lock:
            self._tokens = {t: exp for t, exp in self._tokens.items() if exp > now}
            self._tokens[token] = now + TOKEN_TTL
        return token

    def control_qr(self, req: dict) -> dict:
        addresses = self.addresses()
        if not addresses:
            raise ValueError("this computer has no network address an iPhone could reach")
        data = qr.payload(name=self.node.name, peer_id=self.node.peer_id, fp=self.node.identity.fp,
                          addresses=addresses, port=self.listener.port, token=self.new_token())
        return {"link": qr.link(self.app_url, data), "payload": data, "expires_in": TOKEN_TTL,
                "port": self.listener.port, "fp": self.node.identity.fp, "addresses": addresses}

    # --- Host: what a connection asks --------------------------------------------------------
    def server_info(self) -> dict:
        return {"id": self.node.peer_id, "name": self.node.name, "fp": self.node.identity.fp}

    def browser(self, fp: str) -> dict | None:
        e = self.node.trust.get(fp)
        return e if e and e["source"] == "browser" else None

    def token_ok(self, token) -> bool:
        if not isinstance(token, str):
            return False
        with self._lock:
            exp = self._tokens.get(token)
            return exp is not None and exp > time.monotonic()

    def pair_open(self, body: dict):
        body = {k: body.get(k) for k in ("key", "name", "os", "commit")}
        body["os"] = body.get("os") or "ios"
        return self.node.incoming.open(body, self.node.peer_id, self.node.name, browser=True)

    def pair_confirm(self, rid: str, body: dict):
        return self.node.incoming.confirm(rid, {k: body.get(k) for k in ("nonce", "sig")})

    def pair_status(self, rid: str) -> str:
        return self.node.incoming.status(rid)[1].get("state", "expired")

    def pair_cancel(self, rid: str):
        self.node.incoming.cancel(rid)

    def authenticated(self, conn: Conn):
        conn.link = BrowserLink(self, conn)
        self.node._add_link(conn.link)
        self.node._kick.set()      # anything waiting in the outbox for it goes now

    def deliver(self, conn: Conn, msg: dict):
        link = getattr(conn, "link", None)
        if link is not None:
            # in order, and off the loop: the node may write to disk or show a notification
            self._worker.submit(self._dispatch, link, msg)

    def _dispatch(self, link: BrowserLink, msg: dict):
        try:
            self.node._on_message(link, msg)
        except Exception:
            log.exception("webrtc: handling %s", msg.get("t"))

    def received(self, conn: Conn, fid: str, path: Path):
        self.node.completed.add(conn.fp, fid, str(path))
        log.info("webrtc: saved %s from %s", path, conn.name)
        self._worker.submit(self.node.desktop.notify, f"{conn.name} sent a file", path.name, key=f"file-{fid}")

    def already_received(self, conn: Conn, fid: str) -> bool:
        return self.node.completed.has(conn.fp, fid) is not None

    def downloads(self, fp: str | None = None) -> Path:
        return self.node.downloads_for(fp)

    def perm(self, fp: str) -> dict | None:
        return self.node.perm_for(fp)

    def transfer(self, conn: Conn, fid: str, **info):
        t = self.node.transfers
        state = info.get("state")
        if info.get("dir") == "in" and state == "active":
            t.start(fid, direction="in", fp=conn.fp, peer=conn.name, name=info.get("name") or "",
                    size=info.get("size") or 0, route="webrtc")
            return
        if "done" in info and state in (None, "active"):
            t.progress(fid, info["done"])
        if state in ("done", "failed", "cancelled"):
            t.finish(fid, state, info.get("error"))

    def renamed(self, conn: Conn, fp: str, name) -> str | None:
        e = self.node.trust.rename(fp, name)
        if e is not None:
            log.info("webrtc: the iPhone is called %s now", e["name"])
        return e["name"] if e else None

    def addresses_for(self, conn: Conn, ask: list) -> list:
        """This computer's addresses, then the asked devices' it knows (docs/iphone.md §3.6).

        Nothing while the iPhone or everything is paused. Other devices only to an iPhone
        that's your own, and only ones this computer trusts too (never a browser): a
        fingerprint is no secret (mDNS announces it), so asking proves nothing by itself.
        """
        node = self.node
        me = node.trust.get(conn.fp)
        if me is None or me.get("paused") or node.paused_all:
            return []
        out = [{"fp": node.identity.fp, "a": self.addresses(), "p": self.listener.port}]
        if me.get("relation", "own") != "own":
            return out
        for fp in ask:
            if fp in (node.identity.fp, conn.fp):
                continue
            e = node.trust.get(fp)
            if e is None or e.get("source") == "browser":
                continue
            found, port = [], None
            link = node.open_link(fp)
            if link is not None and link.kind != "webrtc" and getattr(link, "address", None):
                found.append(link.address)
                if getattr(link, "outbound", False) and getattr(link, "port", None):
                    port = link.port
            directory = getattr(node, "directory", None)
            for seen in directory.by_fp(fp) if directory is not None else []:
                found += list(seen.addresses)
                port = port or seen.port
            found += list(e.get("lan") or [])
            if e.get("tailnet_ip"):
                found.append(e["tailnet_ip"])
            out.append({"fp": fp, "a": found, "p": port or e.get("port") or DEFAULT_PORT})
        return out

    def refuse_file(self, conn: Conn, msg: dict) -> dict | None:
        from ..mesh import perms
        entry = self.node.trust.get(conn.fp)
        no = perms.check(entry, {"t": "file"}, self.node.paused_all, "in")
        if no is None:
            return None
        why, cap = no
        text = perms.refusal_text(self.node.name, why, cap)
        log.info("webrtc: refused a file from %s: %s", conn.name, "paused" if why == "paused" else "files are off")
        if why == "paused":
            return {"t": "refused", "re": "file", "id": msg["id"], "cap": cap, "why": why, "error": text}
        return {"t": "nack", "id": msg["id"], "error": text, "cap": cap, "why": why}

    def closed(self, conn: Conn):
        self.conns.discard(conn)
        link = getattr(conn, "link", None)
        if link is not None and not link.closed:
            link.closed = True
            self.node._on_close(link)
            log.info("webrtc: %s disconnected", conn.name)

    # --- the transport -------------------------------------------------------------------------
    def _on_channel(self, session):
        conn = Conn(self, session.channel, dtls_fp=session.remote_fp, address=session.peer_address)
        self.conns.add(conn)
        session.channel.on("message", conn.message)
        session.on_close.append(lambda _s: conn.close())
        conn.opened()


def start_bridge(node, cfg: dict) -> Bridge | None:
    """Start the iPhone link, unless the config turns it off (`iphone.enabled`: false).

    Never raises. When it doesn't start, one line in the log says why, and so does
    `node.webrtc_off` ({"why": "off" | "missing" | "broken" | "failed", "text": ...}), which the
    agent's status carries for `droplet-agent status`, doctor, the tray and the window.
    """
    m = cfg.get("iphone") or {}
    if m.get("enabled") is False:
        node.webrtc_off = {"why": "off", "text": "the iPhone link is switched off in the config "
                                                 "(\"iphone\": {\"enabled\": false})"}
        log.info("iphone: switched off in the config")
        return None
    from .deps import available
    ok, why = available()
    if not ok:
        node.webrtc_off = {"why": "missing", "text": why}
        log.warning("iphone: %s; the agent runs without it (droplet-agent doctor)", why)
        return None
    try:
        b = Bridge(node, port=m.get("port") if isinstance(m.get("port"), int) else None,
                   app_url=m.get("app_url") if isinstance(m.get("app_url"), str) else APP_URL)
        b.start()
    except ImportError as e:
        # installed, but it won't load (a broken or too old aiortc, say)
        from .deps import AIORTC
        node.webrtc_off = {"why": "broken", "text": f"the iPhone link can't load ({e}). Reinstall it with: "
                                                     f"{sys.executable} -m pip install --no-deps --force-reinstall "
                                                     f"'{AIORTC}'"}
        log.warning("iphone: %s", node.webrtc_off["text"])
        return None
    except Exception as e:
        node.webrtc_off = {"why": "failed", "text": f"the iPhone link couldn't start: {e}"}
        log.error("iphone: the iPhone link couldn't start: %s", e)
        return None
    node.webrtc_off = None
    return b
