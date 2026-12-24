// The Windows app's iPhone link against real browser engines: the web app's own code
// (site/app: rtc.js, crypto.js, proto.js's Session) in WebKit or Chromium pairs with a .NET
// mesh node (host/, the iPhone link's helper behind it), checks the code is the same on both
// sides, and sends a message, a file and the clipboard each way, then the PC unpairs it.
//
//   (cd ../../iphonelink && ./build.sh) && dotnet build host -c Release
//   PLAYWRIGHT_DIR=<node_modules with playwright-core> HOST=host/bin/Release/net10.0/IphoneHost.dll \
//     node test_browser.mjs webkit|chromium
//
// (HEADLESS or WEBKIT: a browser binary other than the one Playwright expects.) The machine
// needs a LAN address: browsers won't send WebRTC to 127.0.0.1.
import { createRequire } from "node:module";
import { spawn } from "node:child_process";
import { createHash, randomBytes } from "node:crypto";
import { createServer } from "node:http";
import { mkdtempSync, readFileSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import path from "node:path";
import { createInterface } from "node:readline";
import { fileURLToPath } from "node:url";

const require = createRequire(path.join(process.env.PLAYWRIGHT_DIR, "x.js"));
const pw = require("playwright-core");
const engine = process.argv[2] || "chromium";
const here = path.dirname(fileURLToPath(import.meta.url));
const site = path.resolve(here, "../../../site");
const root = mkdtempSync(path.join(tmpdir(), "droplet-iphone-"));
const results = [];
const ok = (name, cond, extra = "") => { results.push(cond); console.log(`  ${cond ? "PASS" : "FAIL"} ${name}${extra ? " " + extra : ""}`); };

// --- the PC: a .NET node, driven a line at a time ---
const host = spawn("dotnet", [process.env.HOST, path.join(root, "pc")], { stdio: ["pipe", "pipe", "inherit"] });
const events = [];
let wake = () => {};
createInterface({ input: host.stdout }).on("line", (l) => { try { events.push(JSON.parse(l)); wake(); } catch (_) { console.log(l); } });
const send = (cmd) => host.stdin.write(JSON.stringify(cmd) + "\n");
async function event(t, test = () => true, ms = 20000) {
  const end = Date.now() + ms;
  for (;;) {
    const i = events.findIndex((e) => e.t === t && test(e));
    if (i >= 0) return events.splice(i, 1)[0];
    const err = events.find((e) => e.t === "error");
    if (err) throw new Error(`the PC: ${err.error}`);
    if (Date.now() > end) throw new Error(`the PC didn't say ${t}`);
    await new Promise((r) => { wake = r; setTimeout(r, 200); });
  }
}

// --- the site, on localhost (a secure context, as the real one is over HTTPS) ---
const web = createServer((req, res) => {
  const p = decodeURIComponent(new URL(req.url, "http://x").pathname);
  if (p === "/blank.html") { res.setHeader("content-type", "text/html"); return res.end("<!doctype html><title>t</title>"); }
  try {
    const f = path.join(site, path.normalize(p));
    if (!f.startsWith(site)) throw new Error("outside");
    res.setHeader("content-type", f.endsWith(".js") ? "text/javascript" : "application/octet-stream");
    res.end(readFileSync(f));
  } catch { res.statusCode = 404; res.end(); }
}).listen(0, "127.0.0.1");
await new Promise((r) => web.once("listening", r));

let browser;
try {
  const ready = await event("ready", () => true, 60000);
  console.log(`${engine} → the PC on UDP ${ready.port}`);
  const exe = engine === "chromium" ? process.env.HEADLESS : process.env.WEBKIT;
  browser = await pw[engine].launch(exe ? { executablePath: exe } : {});
  const page = await browser.newPage();
  page.on("console", (m) => { if (m.type() === "error") console.log("  [page]", m.text()); });
  await page.goto(`http://127.0.0.1:${web.address().port}/blank.html`);

  // pairing: the web app scans the PC's QR code (here: its link), and both show a code
  const code = await page.evaluate(async (link) => {
    const { parsePairing, identity } = await import("/app/crypto.js");
    const { Session } = await import("/app/proto.js");
    const peer = parsePairing(link);
    const id = await identity();
    const s = new Session(peer, id, "Test iPhone");
    await s.open();
    Object.assign(window, { peer, id, Session, first: s });
    return s.pair(peer.token);
  }, ready.link);
  const req = await event("pair");
  ok("the request shows on the PC as an iPhone's", req.browser === true && req.name === "Test iPhone");
  ok("both sides show the same code", req.code === code, code);
  send({ cmd: "accept", request: req.request });
  ok("the PC's yes reaches the iPhone", (await page.evaluate(() => window.first.answer())) === "accepted");

  // a paired iPhone connects again and proves who it is, bound to this DTLS session
  const welcome = await page.evaluate(async () => {
    window.first.close();
    const s = new window.Session(window.peer, window.id, "Test iPhone");
    window.got = { text: [], file: [], clip: [], unpair: 0 };
    s.addEventListener("text", (e) => window.got.text.push(e.detail.body));
    s.addEventListener("clip", (e) => window.got.clip.push(e.detail.text));
    s.addEventListener("unpair", () => window.got.unpair++);
    s.addEventListener("file", async (e) => {
      const buf = await e.detail.blob.arrayBuffer();
      const sum = await crypto.subtle.digest("SHA-256", buf);
      window.got.file.push({ name: e.detail.name, sha256: [...new Uint8Array(sum)].map((b) => b.toString(16).padStart(2, "0")).join("") });
    });
    await s.open();
    window.s = s;
    return s.auth();
  });
  ok("it proves who it is (welcome)", welcome.t === "welcome" && welcome.os === "windows");
  ok("the PC says what it understands", Array.isArray(welcome.features) && welcome.features.includes("link"));

  const waitIn = (what, test) => page.waitForFunction(test, null, { timeout: 20000 }).then(() => true, () => false);

  // a message each way
  await page.evaluate(() => window.s.sendText("hello from the iPhone"));
  ok("a message to the PC", (await event("text")).body === "hello from the iPhone");
  send({ cmd: "text", body: "hello iPhone ✓" });
  ok("a message to the iPhone", await waitIn("text", () => window.got.text.includes("hello iPhone ✓")));

  // a file each way, checked by SHA-256
  const t0 = Date.now();
  const sent = await page.evaluate(async () => {
    const big = new Uint8Array(3 * 1024 * 1024);
    for (let i = 0; i < big.length; i += 65536) crypto.getRandomValues(big.subarray(i, i + 65536));
    const sum = await crypto.subtle.digest("SHA-256", big);
    await window.s.sendFile(new File([big], "photo.jpg", { type: "image/jpeg" }));
    return [...new Uint8Array(sum)].map((b) => b.toString(16).padStart(2, "0")).join("");
  });
  const got = await event("file");
  ok("a 3 MB file to the PC", got.name === "photo.jpg" && got.sha256 === sent, `${Date.now() - t0} ms`);
  const data = randomBytes(2 * 1024 * 1024);
  const src = path.join(root, "Payslip October.pdf");
  writeFileSync(src, data);
  const t1 = Date.now();
  send({ cmd: "file", path: src });
  const sha = createHash("sha256").update(data).digest("hex");
  ok("a 2 MB file to the iPhone", await waitIn("file", () => window.got.file.length > 0) &&
    (await page.evaluate(() => window.got.file[0])).sha256 === sha, `${Date.now() - t1} ms`);
  ok("the PC hears it was kept", (await event("job", (e) => e.kind === "file")).state === "done");

  // the clipboard each way (the iPhone's Send clipboard applies with automatic sync off)
  await page.evaluate(() => window.s.sendClip("M-PESA code QJK7XH2L5P"));
  ok("the clipboard to the PC", (await event("clip")).text === "M-PESA code QJK7XH2L5P");
  const long = "é".repeat(96 * 1024); // 192 KB of UTF-8 in one frame
  send({ cmd: "clip", text: long });
  ok("192 KB of clipboard to the iPhone", (await event("clip-sent")).route === "webrtc" &&
    await waitIn("clip", () => window.got.clip.some((t) => t.length === 96 * 1024)));

  // the PC unpairs it, and tells it
  send({ cmd: "unpair" });
  ok("unpairing tells the iPhone", (await event("unpaired")).told === true && await waitIn("unpair", () => window.got.unpair > 0));
} catch (e) {
  ok(String(e.message || e), false);
} finally {
  await browser?.close();
  web.close();
  send({ cmd: "quit" });
  setTimeout(() => host.kill(), 3000).unref();
}
const passed = results.length > 0 && results.every(Boolean);
console.log(passed ? `${engine}: all ${results.length} passed` : `${engine}: FAILED`);
process.exit(passed ? 0 : 1);
