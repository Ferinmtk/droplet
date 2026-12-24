"""Drives the real Linux agent for DropletMesh's interop tests (InteropTests.swift).

Run with the Python of a venv that has ./agent installed. Each instance is a throwaway
HOME/XDG tree under <root>; the agent runs with --dry-run, so nothing on this computer is
typed, played or copied.

    mesh_agent.py init <root> <name> <runtime dir> [max rate]   write a config (no mDNS)
    mesh_agent.py run <root>                                     exec `droplet-agent run --dry-run -v`
    mesh_agent.py ctl <root> <json>                              one control request; prints the answer
    mesh_agent.py fp <root>                                      the agent's fingerprint
    mesh_agent.py request <root|-> <host> <port> <method> <path> [json]
        one HTTPS request as that identity (- for no certificate); prints the status
        or "refused: <why>" if TLS refused it
    mesh_agent.py handshake <host> <port>                        TLS only; prints the server's fingerprint
"""

import json
import os
import socket
import sys
from pathlib import Path

from droplet_agent.mesh import identity, tlsctx


def env_for(root: Path) -> dict:
    cfg = json.loads((root / "instance.json").read_text())
    env = dict(os.environ, HOME=str(root / "h"), XDG_CONFIG_HOME=str(root / "h/.config"),
               XDG_DATA_HOME=str(root / "h/.local/share"), XDG_RUNTIME_DIR=cfg["runtime"])
    for k in ("DBUS_SESSION_BUS_ADDRESS", "WAYLAND_DISPLAY", "DISPLAY"):
        env.pop(k, None)
    return env


def main():
    cmd, args = sys.argv[1], sys.argv[2:]
    if cmd == "handshake":
        host, port = args[0], int(args[1])
        with tlsctx.client_context(None, None).wrap_socket(socket.create_connection((host, port), timeout=5)) as s:
            print(tlsctx.peer_fingerprint(s))
        return
    root = Path(args[0]) if args[0] != "-" else None
    if cmd == "init":
        name, runtime = args[1], args[2]
        Path(runtime).mkdir(parents=True, exist_ok=True)
        os.chmod(runtime, 0o700)
        (root / "h/.config/droplet-agent").mkdir(parents=True, exist_ok=True)
        (root / "instance.json").write_text(json.dumps({"runtime": runtime}))
        mesh = {"announce": False}
        if len(args) > 3:
            mesh["max_rate"] = int(args[3])
        cfg = {"device": {"id": "", "name": name}, "mesh": mesh, "iphone": {"enabled": False}}
        (root / "h/.config/droplet-agent/config.json").write_text(json.dumps(cfg))
        return
    if cmd == "run":
        os.execvpe(sys.executable, [sys.executable, "-m", "droplet_agent", "run", "--dry-run", "-v"], env_for(root))
    if cmd == "ctl":
        from droplet_agent.mesh import control
        os.environ["XDG_RUNTIME_DIR"] = env_for(root)["XDG_RUNTIME_DIR"]
        try:
            print(json.dumps(control.call(json.loads(args[1]), timeout=60)))
        except Exception as e:
            print(json.dumps({"error": f"{type(e).__name__}: {e}"}))
        return
    if cmd == "fp":
        print(identity.load_or_create(root / "h/.config/droplet-agent/mesh").fp)
        return
    if cmd == "request":
        host, port, method, path = args[1], int(args[2]), args[3], args[4]
        body = args[5].encode() if len(args) > 5 else b""
        me = identity.load_or_create(root / "h/.config/droplet-agent/mesh") if root else None
        try:
            s = tlsctx.client_context(me, None).wrap_socket(socket.create_connection((host, port), timeout=5))
            s.sendall(f"{method} {path} HTTP/1.1\r\nHost: x\r\nContent-Length: {len(body)}\r\n"
                      f"Connection: close\r\n\r\n".encode() + body)
            out = b""
            while True:
                chunk = s.recv(65536)
                if not chunk:
                    break
                out += chunk
            print(int(out.split(b" ", 2)[1]) if out else "refused: closed with no answer")
        except (OSError, ValueError, IndexError) as e:
            print(f"refused: {e}")
        return
    raise SystemExit(f"unknown command {cmd}")


if __name__ == "__main__":
    main()
