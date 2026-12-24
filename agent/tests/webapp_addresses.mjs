// The web app's handling of "addresses" (docs/iphone.md §3.6), in Node:
//   node --test agent/tests/webapp_addresses.mjs
import assert from "node:assert/strict";
import test from "node:test";
import { cleanUpdate, merge, shareable, targets, MAX_ADDRESSES } from "../../site/app/addresses.js";

const A = "a".repeat(64), B = "b".repeat(64);

test("only private and tailnet IPv4 addresses are taken", () => {
  for (const a of ["192.168.8.11", "10.0.0.1", "172.16.0.1", "172.31.255.255", "100.64.0.1", "100.127.1.1"]) assert.ok(shareable(a), a);
  for (const a of ["8.8.8.8", "127.0.0.1", "169.254.1.1", "172.32.0.1", "100.128.0.1", "fd00::1", "192.168.001.1", "300.1.1.1", "", null, 7])
    assert.ok(!shareable(a), String(a));
});

test("an update is checked and capped", () => {
  const got = cleanUpdate({
    t: "addresses",
    peers: [
      { fp: A, a: ["192.168.8.11", "8.8.8.8", "192.168.8.11", "10.0.0.2", "10.0.0.3", "10.0.0.4", "10.0.0.5"], p: 1739 },
      { fp: A, a: ["10.9.9.9"] },
      { fp: "B".repeat(64), a: ["10.0.0.1"] },
      { fp: B, a: ["8.8.8.8"] },
      { fp: B, a: ["10.0.0.9"], p: 70000 },
      "junk",
      ...Array.from({ length: 30 }, (_, i) => ({ fp: i.toString(16).padStart(64, "0"), a: ["10.1.1.1"] })),
    ],
  });
  assert.deepEqual(got[0], { fp: A, a: ["192.168.8.11", "10.0.0.2", "10.0.0.3", "10.0.0.4"], p: 1739 });
  assert.deepEqual(got[1], { fp: B, a: ["10.0.0.9"] });
  assert.ok(got.length <= 16);
  assert.deepEqual(cleanUpdate({ t: "addresses" }), []);
  assert.deepEqual(cleanUpdate(null), []);
});

test("a new address is tried right after the one that last worked", () => {
  // the phone was at .9 (it worked last), its router gave it .11
  const peer = { fp: B, addresses: ["192.168.8.9", "100.70.1.2"], port: 1739 };
  assert.ok(merge(peer, { fp: B, a: ["192.168.8.11"], p: 1739 }));
  assert.deepEqual(peer.addresses, ["192.168.8.9", "192.168.8.11", "100.70.1.2"]);
  assert.equal(peer.ports, undefined);
  assert.ok(!merge(peer, { fp: B, a: ["192.168.8.11"], p: 1739 }), "nothing new: no change");
  assert.deepEqual(targets(peer).map((t) => `${t.address}:${t.port}`), ["192.168.8.9:1739", "192.168.8.11:1739", "100.70.1.2:1739"]);
});

test("another device's port is a hint for its new addresses only", () => {
  const peer = { fp: B, addresses: ["192.168.8.9"], port: 1739 };
  merge(peer, { fp: B, a: ["192.168.8.11"], p: 1741 });
  assert.deepEqual(targets(peer), [{ address: "192.168.8.9", port: 1739 }, { address: "192.168.8.11", port: 1741 }]);
  merge(peer, { fp: B, a: ["192.168.8.11"], p: 1739 });
  assert.equal(peer.ports, undefined);
});

test("a device's own entry sets its port", () => {
  const peer = { fp: A, addresses: ["192.168.1.20"], port: 1739, ports: { "192.168.1.30": 1741 } };
  peer.addresses.push("192.168.1.30");
  merge(peer, { fp: A, a: ["192.168.1.20", "192.168.1.30", "100.64.1.2"], p: 1740 }, true);
  assert.equal(peer.port, 1740);
  assert.equal(peer.ports, undefined);
  assert.deepEqual(peer.addresses, ["192.168.1.20", "192.168.1.30", "100.64.1.2"]);
});

test("the list stays short", () => {
  const peer = { fp: B, addresses: ["10.0.0.1"], port: 1739 };
  for (let i = 2; i < 20; i++) merge(peer, { fp: B, a: [`10.0.0.${i}`], p: 1739 });
  assert.equal(peer.addresses.length, MAX_ADDRESSES);
  assert.equal(peer.addresses[0], "10.0.0.1");
  assert.equal(peer.addresses[1], "10.0.0.19", "the newest next");
});
