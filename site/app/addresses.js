// Where a paired device is now (docs/iphone.md §3.6). Safari can't look devices up on the
// LAN, so a device this iPhone is connected to tells it the current addresses of its other
// paired devices. This checks what it says and folds it into the stored peer records.
// No DOM and no storage here, so it runs in Node too (agent/tests/webapp_addresses.mjs).

export const MAX_ADDRESSES = 8;   // addresses kept for one device
export const ASK_MAX = 32;        // fingerprints asked about at once
const EACH = 4;                   // addresses taken from one entry
const PEERS = 16;                 // entries taken from one message

// a private (LAN) or tailnet IPv4 address: 10/8, 172.16/12, 192.168/16, 100.64/10
export function shareable(a) {
  if (typeof a !== "string") return false;
  const m = /^(\d{1,3})\.(\d{1,3})\.(\d{1,3})\.(\d{1,3})$/.exec(a);
  if (!m) return false;
  const parts = m.slice(1);
  if (parts.some((p) => p.length > 1 && p[0] === "0")) return false;
  const o = parts.map(Number);
  if (o.some((n) => n > 255)) return false;
  return o[0] === 10 || (o[0] === 172 && o[1] >= 16 && o[1] <= 31) || (o[0] === 192 && o[1] === 168)
    || (o[0] === 100 && o[1] >= 64 && o[1] <= 127);
}

const goodPort = (p) => Number.isInteger(p) && p > 0 && p < 65536;

// an "addresses" message from a device → [{fp, a: [...], p?}], every part checked
export function cleanUpdate(m) {
  const out = [];
  if (!m || !Array.isArray(m.peers)) return out;
  for (const e of m.peers.slice(0, PEERS)) {
    if (!e || typeof e.fp !== "string" || !/^[0-9a-f]{64}$/.test(e.fp) || !Array.isArray(e.a)) continue;
    if (out.some((x) => x.fp === e.fp)) continue;
    const a = [...new Set(e.a.filter(shareable))].slice(0, EACH);
    if (!a.length) continue;
    out.push(goodPort(e.p) ? { fp: e.fp, a, p: e.p } : { fp: e.fp, a });
  }
  return out;
}

// Fold one entry into a stored peer record { addresses, port, ports? }. The address that last
// worked stays first; the new ones come next, then the older ones. `self` is an entry the device
// sent about itself: its port is then the one to use. For another device the port is a hint,
// kept per address (`ports`) when it differs. Returns whether anything changed.
export function merge(peer, entry, self = false) {
  const before = JSON.stringify([peer.addresses, peer.port, peer.ports || {}]);
  const old = Array.isArray(peer.addresses) ? peer.addresses : [];
  const first = old.slice(0, 1);
  const fresh = entry.a.filter((a) => !first.includes(a));
  peer.addresses = [...first, ...fresh, ...old.slice(1).filter((a) => !fresh.includes(a))].slice(0, MAX_ADDRESSES);
  const ports = { ...(peer.ports || {}) };
  if (self) {
    if (goodPort(entry.p)) peer.port = entry.p;
    for (const a of entry.a) delete ports[a];
  } else {
    for (const a of entry.a) {
      if (goodPort(entry.p) && entry.p !== peer.port) ports[a] = entry.p;
      else delete ports[a];
    }
  }
  for (const a of Object.keys(ports)) if (!peer.addresses.includes(a)) delete ports[a];
  if (Object.keys(ports).length) peer.ports = ports;
  else delete peer.ports;
  return JSON.stringify([peer.addresses, peer.port, peer.ports || {}]) !== before;
}

// what to try, in order: [{address, port}]
export function targets(peer) {
  const ports = peer.ports || {};
  return (peer.addresses || []).map((address) => ({ address, port: ports[address] || peer.port }));
}
