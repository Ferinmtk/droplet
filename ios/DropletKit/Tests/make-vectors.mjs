// Writes DropletKitTests/vectors.json from the web app's own code (site/app), so the Swift
// port is checked against exactly what the web app does.
//   node ios/DropletKit/Tests/make-vectors.mjs
// The key is made fresh each run; the rest is fixed.
import { writeFileSync } from "fs";
import * as c from "../../../site/app/crypto.js";
import * as rtc from "../../../site/app/rtc.js";
import { webUrl, checkName, cleanPerm } from "../../../site/app/proto.js";

const out = {};
const pair = await crypto.subtle.generateKey({ name: "ECDSA", namedCurve: "P-256" }, true, ["sign", "verify"]);
const jwk = await crypto.subtle.exportKey("jwk", pair.privateKey);
const spki = new Uint8Array(await crypto.subtle.exportKey("spki", pair.publicKey));
const b64u = (s) => s;
const id = { privateKey: pair.privateKey, spki: c.b64(spki), fp: c.hex(await c.sha256(spki)) };
const fpS = "ab".repeat(32), fpD = "cd".repeat(32), nS = "0f".repeat(16);
const authText = c.authTranscript(id.fp, fpS, fpD, nS);
out.identity = { d: b64u(jwk.d), spki: id.spki, fp: id.fp, authText, authSig: await c.sign(id, authText) };

const fpI = "1f".repeat(32), fpR = "e2".repeat(32);
out.pairing = [];
for (const [nI, nR] of [["00".repeat(32), "ff".repeat(32)], ["0123456789abcdef".repeat(4), "fedcba9876543210".repeat(4)], ["9a".repeat(32), "5c".repeat(32)]]) {
  out.pairing.push({ fpI, fpR, nI, nR, transcript: c.pairTranscript(fpI, fpR, nI, nR), commit: await c.commitment(nI), code: await c.pairCode(fpI, fpR, nI, nR) });
}

const qr = { v: 1, n: "slim", i: "9b16170a2c3d4e5f", f: Buffer.from("ab".repeat(32), "hex").toString("base64url"), a: ["192.168.1.20", "100.101.102.103"], p: 1739, t: Buffer.alloc(16, 7).toString("base64url") };
const enc = Buffer.from(JSON.stringify(qr)).toString("base64url");
out.links = [];
for (const text of [`https://droplet.noxeratech.com/app/#pair=${enc}`, enc, `  ${enc}\n`, "https://example.com/", "#pair=" + Buffer.from('{"v":2}').toString("base64url"), "#pair=" + Buffer.from(JSON.stringify({ ...qr, f: "AAAA" })).toString("base64url")]) {
  try { out.links.push({ text, ok: c.parsePairing(text) }); } catch (e) { out.links.push({ text, error: e.message }); }
}

out.sdp = {
  fpHex: "ab".repeat(16) + "0123456789abcdef".repeat(2),
  sdpFingerprint: rtc.sdpFingerprint("ab".repeat(16) + "0123456789abcdef".repeat(2)),
  answer4: rtc.answerSdp({ address: "192.168.1.20", port: 1739, fp: "ab".repeat(32), mid: "0", ufrag: "droplet+v1/ABCDEFGHIJKLMNOPQRSTUVWX" }),
  answer6: rtc.answerSdp({ address: "fe80::1", port: 1740, fp: "cd".repeat(32), mid: "data", ufrag: "droplet+v1/abcdefghijklmnopqrstuv+/" }),
  offerFp: rtc.fingerprintFromSdp("v=0\r\na=fingerprint:sha-256 " + rtc.sdpFingerprint("12".repeat(32)) + "\r\n"),
};

out.urls = ["https://example.com/a?b=c", "http://x.y", " https://ok.com ", "ftp://x.com", "javascript:alert(1)", "https://exa mple.com", "https://", "https://a.com/\u200b", "HTTPS://CAPS.COM", "https://" + "a".repeat(2050) + ".com", 42].map((v) => ({ v, out: webUrl(v) }));
out.names = [["  my   phone ", false], ["", false], ["", true], ["x".repeat(41), false], ["é".repeat(40), false], ["bad\u0001name", false], ["tab\tok", false], ["\u{1F600}".repeat(40), false]].map(([v, emptyOk]) => {
  try { return { v, emptyOk, out: checkName(v, "The name", emptyOk) }; } catch (e) { return { v, emptyOk, error: e.message }; }
});
out.perms = [null, 5, { paused: true, allow: { clipboard: false, files: true, x: "no" } }, { paused: "yes", allow: [] }, { allow: { chat: false } }].map((v) => ({ v, out: cleanPerm(v) }));

writeFileSync(new URL("./DropletKitTests/vectors.json", import.meta.url), JSON.stringify(out, null, 1) + "\n");
console.log("ok", Object.keys(out));
