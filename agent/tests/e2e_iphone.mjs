// End to end: the iPhone web app (site/app) in a real browser engine, against a real agent.
// Not collected by pytest.
//
//   npm install playwright@1.64 && npx playwright install webkit chromium-headless-shell
//   PLAYWRIGHT_DIR=<where it's installed> PYTHON=<a python with aiortc> node agent/tests/e2e_iphone.mjs webkit
//
// The agent is `droplet-agent run --dry-run` with its own HOME and XDG directories under
// $E2E_TMP (default /tmp; Unix socket paths are short), the iPhone link on. The page is
// served from site/ on localhost (a secure context, as the real site is over HTTPS). The
// camera isn't used: the pairing link from the agent's QR code is pasted instead.
//
// It pairs (the code on both sides must match), sends a message each way, a file each way
// (checked by SHA-256), the clipboard each way with the computer's automatic sync off (the
// context is granted clipboard-read, and clipboard-write where the engine knows it), reconnects after a reload (the key survives in IndexedDB), and
// unpairs from the computer. Screenshots go to $SHOTS if it's set.

import { createRequire } from "node:module";
import { spawn } from "node:child_process";
import crypto from "node:crypto";
import fs from "node:fs";
import http from "node:http";
import net from "node:net";
import os from "node:os";
import path from "node:path";
import { fileURLToPath } from "node:url";

const require = createRequire(process.env.PLAYWRIGHT_DIR ? path.join(process.env.PLAYWRIGHT_DIR, "x.js") : import.meta.url);
const playwright = require("playwright");

const browserName = process.argv[2] || "webkit";
const AGENT_DIR = path.resolve(path.dirname(fileURLToPath(import.meta.url)), "..");
const SITE = path.resolve(AGENT_DIR, "..", "site");
const PYTHON = process.env.PYTHON || "python3";
const SHOTS = process.env.SHOTS || "";
const ROOT = fs.mkdtempSync(path.join(process.env.E2E_TMP || "/tmp", "di-"));
const checks = [];

function check(name, ok, detail = "") {
  checks.push([name, !!ok]);
  console.log(`  ${ok ? "PASS" : "FAIL"}  ${name}${!ok && detail ? "  " + String(detail).slice(0, 400) : ""}`);
  return ok;
}

const sleep = (ms) => new Promise((r) => setTimeout(r, ms));
async function waitUntil(fn, timeout = 20000, every = 200) {
  const end = Date.now() + timeout;
  while (Date.now() < end) {
    try { const v = await fn(); if (v) return v; } catch (_) {}
    await sleep(every);
  }
  return null;
}

// --- the agent ---
const home = path.join(ROOT, "h");
const runtime = path.join(ROOT, "r");
const downloads = path.join(ROOT, "Downloads");
fs.mkdirSync(path.join(home, ".config/droplet-agent"), { recursive: true });
fs.mkdirSync(runtime, { mode: 0o700 });
const env = { ...process.env, HOME: home, XDG_CONFIG_HOME: path.join(home, ".config"), XDG_DATA_HOME: path.join(home, ".local/share"),
  XDG_RUNTIME_DIR: runtime, PYTHONPATH: AGENT_DIR };
for (const k of ["DBUS_SESSION_BUS_ADDRESS", "WAYLAND_DISPLAY", "DISPLAY"]) delete env[k];

function control(req, timeout = 30000) {
  return new Promise((resolve, reject) => {
    const s = net.createConnection(path.join(runtime, "droplet-agent/control.sock"));
    let buf = "";
    const t = setTimeout(() => { s.destroy(); reject(new Error("control timeout")); }, timeout);
    s.on("connect", () => s.write(JSON.stringify(req) + "\n"));
    s.on("data", (d) => { buf += d; if (buf.includes("\n")) { clearTimeout(t); s.end(); resolve(JSON.parse(buf.slice(0, buf.indexOf("\n")))); } });
    s.on("error", (e) => { clearTimeout(t); reject(e); });
  });
}

// --- the site, as the real one would serve it ---
const TYPES = { ".html": "text/html", ".js": "text/javascript", ".css": "text/css", ".png": "image/png", ".svg": "image/svg+xml", ".webmanifest": "application/manifest+json" };
const server = http.createServer((req, res) => {
  const p = path.normalize(decodeURIComponent(new URL(req.url, "http://x").pathname));
  let f = path.join(SITE, p);
  if (!f.startsWith(SITE)) { res.writeHead(403).end(); return; }
  if (fs.existsSync(f) && fs.statSync(f).isDirectory()) f = path.join(f, "index.html");
  if (!fs.existsSync(f)) { res.writeHead(404).end(); return; }
  res.writeHead(200, { "Content-Type": TYPES[path.extname(f)] || "application/octet-stream" });
  fs.createReadStream(f).pipe(res);
});
await new Promise((r) => server.listen(0, "127.0.0.1", r));
const siteUrl = `http://localhost:${server.address().port}/app/`;

fs.writeFileSync(path.join(home, ".config/droplet-agent/config.json"), JSON.stringify({
  device: { id: "", name: "t15-e2e" },
  // automatic clipboard sync off: the iPhone's "Send clipboard" must still work
  caps: { input: true, media: true, lock: true, screenshot: true, clipboard: false },
  mesh: { announce: false, port: 1771, downloads },
  iphone: { enabled: true, app_url: siteUrl },
}));
const logFile = fs.openSync(path.join(ROOT, "agent.log"), "a");
const agent = spawn(PYTHON, ["-m", "droplet_agent", "run", "--dry-run", "-v"], { env, cwd: AGENT_DIR, stdio: ["ignore", logFile, logFile] });
const agentLog = () => fs.readFileSync(path.join(ROOT, "agent.log"), "utf8");

let browser;
const consoleErrors = [];
const shot = async (page, name) => {
  if (!SHOTS) return;
  fs.mkdirSync(SHOTS, { recursive: true });
  const file = name.startsWith("clipboard-") ? name.replace("clipboard-", `clipboard-${browserName}-`) : `${browserName}-${name}`;
  await page.screenshot({ path: path.join(SHOTS, `${file}.png`) });
};
// the dry-run agent logs what it would put on the clipboard: `would set N characters: 'text…'`
const appliedClip = (n, start) => agentLog().includes(`would set ${n} characters: ${JSON.stringify(start).replace(/^"|"$/g, "'")}`);

try {
  const st = await waitUntil(async () => { const s = await control({ cmd: "status" }); return s.webrtc ? s : null; }, 30000);
  check("the agent runs with the iPhone link on", st && st.webrtc && st.webrtc.port, st && JSON.stringify(st.webrtc));
  console.log(`  agent: mesh port ${st.port}, UDP port ${st.webrtc.port}, fingerprint ${st.fp.slice(0, 16)}…`);

  browser = await playwright[browserName].launch({ headless: true });
  const context = await browser.newContext({ viewport: { width: 390, height: 844 }, deviceScaleFactor: 2, isMobile: browserName === "chromium" });
  // the clipboard without a person to tap iOS's Paste button: Chromium needs both permissions;
  // WebKit takes clipboard-read (and allows writes from a click anyway)
  // (WebKit only fails on an unknown permission later, at newPage: so it's asked for just the one)
  const granted = browserName === "webkit" ? ["clipboard-read"] : ["clipboard-read", "clipboard-write"];
  await context.grantPermissions(granted, { origin: new URL(siteUrl).origin });
  console.log(`  clipboard permissions granted: ${granted.join(", ")}`);
  const page = await context.newPage();
  page.on("console", (m) => { if (m.type() === "error") consoleErrors.push(m.text()); });
  page.on("pageerror", (e) => consoleErrors.push(String(e)));
  await page.goto(siteUrl);
  await page.waitForSelector("#home:not([hidden])");
  check("the app starts with no computers", await page.isVisible("#empty"));
  await shot(page, "1-home-empty");
  const sw = await page.evaluate(async () => { const r = await navigator.serviceWorker.ready; return !!r.active; });
  check("the service worker is installed (offline after the first visit)", sw);

  // --- pair ---
  const qr = await control({ cmd: "qr" });
  check("the agent makes a QR link", qr.link && qr.link.startsWith(siteUrl + "#pair="), JSON.stringify(qr));
  await page.click("#pair-start");
  await page.waitForSelector("#pair:not([hidden])");
  // the paste field was once folded away under a <summary>; now it's always shown
  if (await page.$("#pair summary")) await page.click("#pair summary");
  await sleep(300);
  await shot(page, "2-pair-scan");
  await page.fill("#pair-link", qr.link);
  await page.click("#pair-go");
  const code = await waitUntil(async () => { const t = await page.textContent("#pair-code"); return /^\d{4}$/.test(t) ? t : null; }, 20000);
  const waiting = await waitUntil(async () => (await control({ cmd: "status" })).incoming.find((r) => r.kind === "browser"), 10000);
  check("both sides show the same 4-digit code", code && waiting && waiting.code === code, `${code} vs ${waiting && waiting.code} ${await page.textContent("#pair-error")}`);
  await shot(page, "3-pair-code");
  await page.click("#pair-match");
  const ans = await control({ cmd: "pair-answer", request: waiting.request, accept: true });
  check("the computer accepts", ans.state === "accepted", JSON.stringify(ans));
  await page.waitForSelector("#peer:not([hidden])", { timeout: 15000 });
  const connected = await waitUntil(async () => (await page.textContent("#peer-state")) === "Connected", 15000);
  check("the app is paired and connected", connected, await page.textContent("#peer-state"));
  const st2 = await control({ cmd: "status" });
  const me = st2.peers.find((p) => p.source === "browser");
  check("the computer lists it as a peer, linked over WebRTC", me && me.link && me.link.startsWith("webrtc"), JSON.stringify(st2.peers));

  // --- messages ---
  await page.fill("#composer", "hello from the iPhone");
  await page.press("#composer", "Enter");
  const got = await waitUntil(async () => (await control({ cmd: "chat" })).messages.find((m) => m.dir === "in" && m.body === "hello from the iPhone"), 10000);
  check("a message from the app reaches the computer's chat", got);
  const sent = await control({ cmd: "text", peer: me.name, body: "hello from linux ✓", wait: 15 });
  check("a message from the computer is delivered directly", sent.state === "done" && sent.route === "webrtc", JSON.stringify(sent));
  const shown = await waitUntil(async () => (await page.textContent("#messages")).includes("hello from linux ✓"), 10000);
  check("…and shows in the app", shown);

  // --- files ---
  const up = crypto.randomBytes(3 * 1024 * 1024 + 123);
  const t0 = Date.now();
  await page.setInputFiles("#file-input", { name: "photo from iphone.jpg", mimeType: "image/jpeg", buffer: up });
  const upDone = await waitUntil(async () => (await page.textContent("#transfers")).includes("Sent"), 60000);
  const upMs = Date.now() - t0;
  const saved = path.join(downloads, "photo from iphone.jpg");
  const upOk = upDone && fs.existsSync(saved) && crypto.createHash("sha256").update(fs.readFileSync(saved)).digest("hex") === crypto.createHash("sha256").update(up).digest("hex");
  check(`a 3 MB file from the app lands in the computer's downloads, intact (${upMs} ms)`, upOk, await page.textContent("#transfers"));
  const rec = await control({ cmd: "received" });
  check("…and in its list of received files", rec.files.some((f) => f.name === "photo from iphone.jpg" && f.from === me.name), JSON.stringify(rec.files));

  const down = crypto.randomBytes(2 * 1024 * 1024 + 77);
  const src = path.join(ROOT, "report from linux.pdf");
  fs.writeFileSync(src, down);
  const t1 = Date.now();
  const job = await control({ cmd: "send-file", peer: me.name, path: src, wait: 60 }, 70000);
  const downMs = Date.now() - t1;
  check(`a 2 MB file from the computer is delivered directly (${downMs} ms)`, job.state === "done" && job.route === "webrtc", JSON.stringify(job));
  await page.waitForSelector("#received li", { timeout: 10000 });
  const hash = await page.evaluate(async () => {
    const list = await window.droplet.db.files.forPeer([...window.droplet.sessions.keys()][0]);
    const f = list.find((x) => x.name === "report from linux.pdf");
    if (!f) return null;
    const buf = f.data;
    return [...new Uint8Array(await crypto.subtle.digest("SHA-256", buf))].map((b) => b.toString(16).padStart(2, "0")).join("");
  });
  check("…and the app has it, intact", hash === crypto.createHash("sha256").update(down).digest("hex"), hash);
  await shot(page, "4-peer");

  // --- the clipboard (automatic sync is off on the computer) ---
  const toastHas = (t) => waitUntil(async () => (await page.textContent("#toast")).includes(t), 10000);
  const readClipboard = () => page.evaluate(() => navigator.clipboard.readText());
  // computer → iPhone: droplet-agent clip <iphone> (the tray's and window's Send clipboard)
  const down1 = "from linux: ssh t15.local 📋";
  const cl = await control({ cmd: "clip", peer: me.name, text: down1 });
  check("the computer sends its clipboard to the app directly, with sync off", cl.route === "webrtc", JSON.stringify(cl));
  const card = await waitUntil(async () => (await page.textContent("#peer-clip")).includes(down1), 10000);
  check("…and the app shows it on a card above the message box", card, await page.textContent("#peer-clip"));
  check("…from the computer, by name", (await page.textContent("#peer-clip .clip-head b")) === "From t15-e2e");
  check("…kept in memory, not in IndexedDB", await page.evaluate(async (t) => {
    const msgs = await window.droplet.db.messages.forPeer([...window.droplet.sessions.keys()][0]);
    return window.droplet.clips.length === 1 && !msgs.some((m) => m.body === t);
  }, down1));
  await sleep(400);
  await shot(page, "clipboard-1-card");
  await page.click("#peer-clip .copy");
  await toastHas("Copied");
  const copied = await readClipboard().catch((e) => `error: ${e.message}`);
  check("tapping Copy puts it on the iPhone's clipboard", copied === down1, copied);
  await shot(page, "clipboard-2-copied");

  // iPhone → computer: Send clipboard
  const up1 = "from the iPhone: wifi password is on the fridge";
  const wrote = await page.evaluate((t) => navigator.clipboard.writeText(t).then(() => "ok", (e) => e.message), up1);
  check("(the test puts text on the browser's clipboard)", wrote === "ok", wrote);
  await page.click("#send-clip");
  const sentClip = await toastHas("Sent to t15-e2e");
  check("Send clipboard in the app says it's on the computer", sentClip, await page.textContent("#toast"));
  check("…and the computer put it on its clipboard (sync off: an explicit send still works)",
    await waitUntil(() => appliedClip(up1.length, up1.slice(0, 60)), 5000), agentLog().split("\n").filter((l) => l.includes("clipboard")).join(" | "));
  await sleep(500);
  check("…and nothing came back to the app (no echo)", await page.evaluate(() => window.droplet.clips.length) === 1);

  // large texts both ways, as one frame each
  const big = "0123456789abcdef".repeat(12 * 1024);   // 192 KB
  await page.evaluate((t) => navigator.clipboard.writeText(t), big);
  await page.click("#send-clip");
  check("192 KB of clipboard text from the app reaches the computer",
    await waitUntil(() => appliedClip(big.length, big.slice(0, 60)), 10000), await page.textContent("#toast"));
  const bigDown = await control({ cmd: "clip", peer: me.name, text: big.toUpperCase() });
  const gotBig = await waitUntil(() => page.evaluate((n) => window.droplet.clips[0] && window.droplet.clips[0].text.length === n, big.length), 10000);
  check("…and 192 KB from the computer reaches the app", bigDown.route === "webrtc" && gotBig, JSON.stringify(bigDown));
  const tooBig = await control({ cmd: "clip", peer: me.name, text: "\n".repeat(200 * 1024) });
  check("text too large for one frame is refused with a reason, not lost", tooBig.error && tooBig.error.includes("too much text"), JSON.stringify(tooBig));

  // the home screen: every card, and Send clipboard on the computer's row
  await page.click("#peer .back");
  await page.waitForSelector("#home:not([hidden])");
  check("the home screen lists the clipboard cards, newest first",
    (await page.$$eval("#home-clips .clip", (cs) => cs.length)) === 2 && (await page.textContent("#home-clips .clip")).includes("0123456789ABCDEF"));
  check("…and the computer's row has Send clipboard", await page.isVisible(".device-card .chip"));
  await page.evaluate((t) => navigator.clipboard.writeText(t), "sent from home");
  await page.click(".device-card .chip");
  check("Send clipboard from the home screen works too", await toastHas("Sent to t15-e2e") && await waitUntil(() => appliedClip(14, "sent from home"), 5000));
  await control({ cmd: "clip", peer: me.name, text: "a new one while on home" });
  await waitUntil(async () => (await page.textContent("#devices")).includes("New clipboard"), 5000);
  check("a new clipboard shows a badge on the computer's row", (await page.textContent("#devices")).includes("New clipboard"));
  await sleep(400);
  await page.evaluate(() => { document.getElementById("toast").hidden = true; });
  await shot(page, "clipboard-3-home");
  await page.click("#home-clips .clip .x");
  check("a card can be dismissed", (await page.$$eval("#home-clips .clip", (cs) => cs.length)) === 2);
  await page.click(".device-card .device");
  await page.waitForSelector("#peer:not([hidden])");
  await sleep(300);
  await page.evaluate(() => { document.getElementById("toast").hidden = true; });
  await shot(page, "clipboard-4-peer");

  // --- permissions and Pause (docs/mesh.md §9.9) ---
  // the computer says the iPhone is someone else's: files and messages yes, clipboard no
  const asOther = await control({ cmd: "perm-set", peer: me.name, relation: "other" });
  check("the computer marks the iPhone as someone else's", asOther.relation === "other" && asOther.allow.clipboard === false && asOther.allow.files === true, JSON.stringify(asOther));
  check("…the app is told, and greys out Send clipboard",
    await waitUntil(() => page.evaluate(() => document.getElementById("send-clip").disabled), 10000));
  // the computer enforces it whatever the app does: a clip sent past the app's own check
  const forced = await page.evaluate(async () => {
    const s = [...window.droplet.sessions.values()][0];
    const id = "forcedclip01";
    const done = s._ack(id, 8000);
    s.dc.send(JSON.stringify({ t: "clip", id, text: "past the hint" }));
    return done;
  });
  check("…and refuses a clipboard from it anyway, with the reason", !forced.ok && /doesn't allow the clipboard from you/.test(forced.error || ""), JSON.stringify(forced));
  check("…without touching its clipboard", !agentLog().includes("'past the hint'"));
  const noClipOut = await control({ cmd: "clip", peer: me.name, text: "not for a guest" });
  check("…and won't send its own clipboard to it", noClipOut.error && noClipOut.error.includes("switched off here"), JSON.stringify(noClipOut));
  const small = crypto.randomBytes(40 * 1024);
  await page.evaluate(() => { document.getElementById("transfers").replaceChildren(); });
  await page.setInputFiles("#file-input", { name: "guest file.bin", mimeType: "application/octet-stream", buffer: small });
  const guestFile = await waitUntil(async () => (await page.textContent("#transfers")).includes("Sent"), 20000);
  check("files from someone else's iPhone still arrive", guestFile && fs.existsSync(path.join(downloads, "guest file.bin")), await page.textContent("#transfers"));
  await page.fill("#composer", "a guest can still message");
  await page.press("#composer", "Enter");
  check("…and messages", await waitUntil(async () => (await control({ cmd: "chat" })).messages.find((m) => m.body === "a guest can still message"), 10000));
  await shot(page, "6-someone-elses");

  // the computer pauses the iPhone: shown in the app; what the computer sends waits, then goes
  await control({ cmd: "perm-set", peer: me.name, relation: "own" });
  await control({ cmd: "pause", peer: me.name });
  const pausedBy = await waitUntil(async () => (await page.textContent("#peer-state")) === "Paused by t15-e2e", 10000);
  check("the computer pauses it: the app says \"Paused by t15-e2e\"", pausedBy, await page.textContent("#peer-state"));
  check("…and its message box and Send clipboard are off", await page.evaluate(() => document.getElementById("composer").disabled && document.getElementById("send-clip").disabled));
  await sleep(300);
  await shot(page, "7-paused-by-computer");
  const held = await control({ cmd: "text", peer: me.name, body: "after the pause", wait: 5 });
  check("…a message from the computer waits, it doesn't fail", held.state === "queued" && /^waiting: /.test(held.why || ""), JSON.stringify(held));
  await control({ cmd: "resume", peer: me.name });
  check("…and arrives on resume", await waitUntil(async () => (await page.textContent("#messages")).includes("after the pause"), 15000));
  check("…and the app is back to Connected", await waitUntil(async () => (await page.textContent("#peer-state")) === "Connected", 5000));

  // the iPhone pauses the computer: enforced in the app, and the computer is told
  await page.click("#peer-menu");
  await page.click("#pause-toggle");
  const told = await waitUntil(async () => {
    const p = (await control({ cmd: "status" })).peers.find((x) => x.fp === me.fp);
    return p && p.remote && p.remote.paused;
  }, 10000);
  check("Pause in the app tells the computer", told);
  check("…the app shows Resume, and that it's paused", await page.isVisible("#peer-resume") && (await page.textContent("#peer-paused")).includes("You paused"));
  const toPaused = await control({ cmd: "clip", peer: me.name, text: "should not go" });
  check("…the computer doesn't send to it, and says why", toPaused.error && toPaused.error.includes("paused sharing with you"), JSON.stringify(toPaused));
  const heldByApp = await control({ cmd: "text", peer: me.name, body: "while you paused me", wait: 5 });
  check("…its messages wait", heldByApp.state === "queued" && (heldByApp.why || "").includes("paused sharing with you"), JSON.stringify(heldByApp));
  const pausedRefusal = await page.evaluate(async () => {
    // the app refuses what reaches it anyway (a computer that ignored the hint)
    const s = [...window.droplet.sessions.values()][0];
    const sent = [];
    const orig = s._send.bind(s);
    s._send = (m) => { sent.push(m); orig(m); };
    s._message(JSON.stringify({ t: "text", id: "sneaky000001", body: "ignored the hint" }));
    s._send = orig;
    return sent;
  });
  check("…and the app refuses what arrives anyway, saying it's paused",
    pausedRefusal.length === 1 && pausedRefusal[0].t === "refused" && pausedRefusal[0].why === "paused" && pausedRefusal[0].id === "sneaky000001", JSON.stringify(pausedRefusal));
  await sleep(300);
  await page.evaluate(() => { document.getElementById("toast").hidden = true; });
  await shot(page, "8-paused-in-app");
  await page.click("#peer .back");
  await page.waitForSelector("#home:not([hidden])");
  check("the home screen shows it paused, with Resume", (await page.textContent("#devices")).includes("Paused") && (await page.textContent(".device-card .pause-chip")) === "Resume");
  await page.evaluate(() => { document.getElementById("toast").hidden = true; });
  await shot(page, "9-home-paused");
  check("the app keeps its Pause (it holds after a restart)", await page.evaluate(async () => {
    const p = (await window.droplet.db.peers.all())[0];
    return p.paused === true;
  }));
  await page.click(".device-card .pause-chip");
  check("resuming in the app delivers what waited", await waitUntil(async () => {
    const m = (await control({ cmd: "chat" })).messages.find((x) => x.body === "while you paused me");
    return m && m.state === "sent";
  }, 15000));
  await page.click(".device-card .device");
  await page.waitForSelector("#peer:not([hidden])");

  // --- the key survives, and it reconnects ---
  await page.reload();
  await page.waitForSelector("#home:not([hidden])");
  const again = await waitUntil(async () => (await page.textContent("#devices")).includes("Connected"), 20000);
  check("after a reload it reconnects and proves itself with the stored key", again, await page.textContent("#devices"));
  await shot(page, "5-home-connected");

  // a browser with another key can't get in
  const other = await browser.newContext();
  const op = await other.newPage();
  await op.goto(siteUrl);
  const refused = await op.evaluate(async ({ fp, addresses, port }) => {
    const { Session } = await import("./proto.js");
    const { identity } = await import("./crypto.js");
    const s = new Session({ fp, addresses, port }, await identity(), "intruder");
    await s.open();
    try { await s.auth(); return "accepted"; } catch (e) { return e.unpaired ? "refused, unpaired" : "refused: " + e.message; }
  }, { fp: qr.fp, addresses: qr.addresses, port: qr.port });
  check("a browser that isn't paired is refused", refused === "refused, unpaired", refused);
  await other.close();

  // --- progress and Cancel, both ways (docs/mesh.md §9.11) ---
  await page.click(".device-card .device");
  await page.waitForSelector("#peer:not([hidden])");
  await waitUntil(async () => (await page.textContent("#peer-state")) === "Connected", 15000);
  const partials = () => fs.readdirSync(downloads).filter((f) => f.startsWith(".droplet-"));
  const transfersOf = async (dir) => ((await control({ cmd: "transfers" })).transfers || []).filter((t) => t.dir === dir);
  // the computer sends a big file; the app shows how far it has got, and cancels it
  const huge = path.join(ROOT, "huge from linux.bin");
  fs.writeFileSync(huge, crypto.randomBytes(48 * 1024 * 1024));
  const hj = await control({ cmd: "send-file", peer: me.fp, path: huge, wait: 0 });
  const inRow = `#t-in-${hj.id}`;
  const showing = await waitUntil(async () => {
    const t = await page.textContent(inRow).catch(() => "");
    return /\d+%\s+of\s+[\d.]+\s+MB/.test(t) ? t : null;
  }, 20000, 100);
  check("a file from the computer shows its progress in the app", showing, showing);
  const speed = await waitUntil(async () => { const t = await page.textContent(inRow).catch(() => ""); return /MB\/s · \d+\s+(s|min)\s+left/.test(t) ? t : null; }, 10000, 100);
  check("…with its speed and time left", speed, speed);
  await shot(page, "10-progress");
  await page.click(`${inRow} .cancel`);
  const hjEnd = await waitUntil(async () => { const j = await control({ cmd: "job", id: hj.id, wait: 0 }); return j.state === "cancelled" ? j : null; }, 10000);
  check("Cancel in the app stops the computer's send, and says who", hjEnd && /cancelled it$/.test(hjEnd.why || ""), JSON.stringify(hjEnd));
  check("…the app says it's cancelled, and keeps nothing of it", (await page.textContent(inRow)).includes("Cancelled")
    && await page.evaluate(() => [...window.droplet.sessions.values()][0]._in.size === 0));
  // the computer cancels a file it's sending the app
  const hj2 = await control({ cmd: "send-file", peer: me.fp, path: huge, wait: 0 });
  await waitUntil(async () => (await page.textContent(`#t-in-${hj2.id}`).catch(() => "")).includes("%"), 20000, 100);
  const c2 = await control({ cmd: "cancel", id: hj2.id });
  check("the computer cancels a send to the app", c2.dir === "out", JSON.stringify(c2));
  check("…and the app shows it was cancelled there", await waitUntil(async () => (await page.textContent(`#t-in-${hj2.id}`)).includes("Cancelled by t15-e2e"), 10000), await page.textContent("#transfers"));
  // the app sends a big file; the computer cancels it: the partial file goes, the app is told
  await page.evaluate(() => { document.getElementById("transfers").replaceChildren(); });
  const upBig = crypto.randomBytes(40 * 1024 * 1024);
  await page.setInputFiles("#file-input", { name: "big from iphone.mov", mimeType: "video/quicktime", buffer: upBig });
  const goingIn = await waitUntil(async () => (await transfersOf("in")).find((t) => t.state === "active" && t.done > 0), 20000, 100);
  check("the computer lists a file arriving from the app, with real byte counts", goingIn && goingIn.name === "big from iphone.mov", JSON.stringify(goingIn));
  await control({ cmd: "cancel", id: goingIn.id });
  check("the computer cancels it: the app says so", await waitUntil(async () => (await page.textContent("#transfers")).includes("t15-e2e cancelled it"), 10000), await page.textContent("#transfers"));
  check("…and nothing of it is left on the computer", await waitUntil(() => !partials().length && !fs.existsSync(path.join(downloads, "big from iphone.mov")), 5000), partials());
  // the app cancels its own send
  await page.evaluate(() => { document.getElementById("transfers").replaceChildren(); });
  await page.setInputFiles("#file-input", { name: "another.mov", mimeType: "video/quicktime", buffer: upBig });
  await waitUntil(async () => (await page.textContent("#transfers")).includes("%"), 20000, 100);
  await page.click("#transfers .transfer .cancel");
  const cancelledIn = await waitUntil(async () => (await transfersOf("in")).find((t) => t.name === "another.mov" && t.state === "cancelled"), 10000);
  check("Cancel on a send in the app: the computer drops it", cancelledIn && await waitUntil(() => !partials().length, 5000), JSON.stringify(cancelledIn));
  check("…and the app says Cancelled", (await page.textContent("#transfers")).includes("Cancelled"));
  await shot(page, "11-cancelled");

  // --- links ---
  await page.evaluate(() => { document.getElementById("transfers").replaceChildren(); });
  await page.click("#send-link");
  await page.fill("#link-url", "javascript:alert(1)");
  await page.click("#link-go");
  check("Send a link refuses anything but a web link", (await page.textContent("#link-why")).includes("Only web links"));
  await page.fill("#link-url", "https://example.com/from-the-iphone");
  await shot(page, "12-send-link");
  await page.click("#link-go");
  check("a link from the app (your own device) opens on the computer",
    await waitUntil(() => agentLog().includes("would open (dry run): https://example.com/from-the-iphone"), 10000));
  const linkMsg = (await control({ cmd: "chat" })).messages.find((m) => m.body === "https://example.com/from-the-iphone");
  check("…and is in its Messages as a link", linkMsg && linkMsg.kind === "link" && linkMsg.dir === "in", JSON.stringify(linkMsg));
  const sentLink = await control({ cmd: "link", peer: me.fp, url: "https://example.com/from-linux" });
  check("a link from the computer reaches the app as a link", sentLink.how === "link" && sentLink.route === "webrtc", JSON.stringify(sentLink));
  const openA = await waitUntil(async () => page.$eval("#messages li.link:last-child a.open-link", (a) => [a.href, a.target, a.rel]).catch(() => null), 10000);
  check("…with an Open button (a web app can't open it by itself)", openA && openA[0] === "https://example.com/from-linux" && openA[1] === "_blank" && /noopener/.test(openA[2]), JSON.stringify(openA));
  const bad = await control({ cmd: "link", peer: me.fp, url: "file:///etc/passwd" });
  check("the computer won't send a file: link", bad.error && bad.error.includes("only web links"), JSON.stringify(bad));
  await sleep(300);
  await shot(page, "13-link-open-button");

  // --- names ---
  const rn = await control({ cmd: "rename", name: "t15 renamed" });
  check("renaming the computer tells the app at once", rn.told >= 1 && await waitUntil(async () => (await page.textContent("#peer-name")) === "t15 renamed", 10000), JSON.stringify(rn));
  await control({ cmd: "rename", name: "t15-e2e" });
  await waitUntil(async () => (await page.textContent("#peer-name")) === "t15-e2e", 10000);
  await page.click("#peer-menu");
  await page.click("#nickname");
  await page.fill("#name-input", "Office PC");
  await page.click("#name-save");
  check("a nickname for the computer shows here, with its own name small",
    await waitUntil(async () => (await page.textContent("#peer-name")) === "Office PC", 5000)
      && (await page.textContent("#peer-own-name")) === "its own name: t15-e2e",
    (await page.textContent("#peer-name")) + " / " + (await page.textContent("#peer-own-name")));
  check("…and is never sent (the computer still calls itself t15-e2e)", (await control({ cmd: "status" })).name === "t15-e2e");
  await shot(page, "14-nickname");
  await page.click("#peer .back");
  await page.waitForSelector("#home:not([hidden])");
  await page.click("#rename-me");
  await page.fill("#name-input", "bad\u0007name");
  await page.click("#name-save");
  check("renaming the iPhone checks the name", (await page.textContent("#name-why")).includes("control characters"));
  await page.fill("#name-input", "Ann's  iPhone");
  await shot(page, "15-rename-iphone");
  await page.click("#name-save");
  const renamed = await waitUntil(async () => (await control({ cmd: "status" })).peers.find((p) => p.fp === me.fp && p.name === "Ann's iPhone"), 10000);
  check("renaming the iPhone tells the computer at once", renamed, JSON.stringify((await control({ cmd: "status" })).peers));
  check("…and the home screen shows it", (await page.textContent("#me-name")) === "Ann's iPhone");

  // --- unpair from the computer ---
  const un = await control({ cmd: "unpair", peer: me.fp });
  check("unpairing on the computer tells the app", un.told, JSON.stringify(un));
  const gone = await waitUntil(async () => page.isVisible("#empty"), 10000);
  check("…which forgets the computer", gone);
  check("no errors in the page", consoleErrors.length === 0, consoleErrors.join(" | "));
} catch (e) {
  check("the run finished", false, e.stack || e);
} finally {
  if (browser) await browser.close();
  agent.kill("SIGTERM");
  await new Promise((r) => { agent.on("exit", r); setTimeout(r, 8000); });
  server.close();
  const failed = checks.filter(([, ok]) => !ok);
  if (failed.length && consoleErrors.length) console.log("\n--- page errors ---\n" + consoleErrors.join("\n"));
  if (failed.length) console.log("\n--- agent log (tail) ---\n" + agentLog().split("\n").slice(-40).join("\n"));
  if (!process.env.KEEP) fs.rmSync(ROOT, { recursive: true, force: true });
  console.log(`\n${browserName}: ${checks.length - failed.length}/${checks.length} passed`);
  process.exit(failed.length ? 1 : 0);
}
