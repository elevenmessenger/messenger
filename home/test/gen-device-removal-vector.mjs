// 🤖 Regenerates home/test/device-removal.vectors.json — the cross-
// implementation pin for removing a device so it STICKS
// (docs/accounts-and-recovery.md § Removing a device): the device-session
// derivation home/devicesessions.go hashes (revokeKey → tag), when a vault
// tombstone is in force, and the removal / explicit re-add edits. Read by:
//   web:    home/test/deviceremoval.test.mjs
//   server: home/devicesessions_test.go (the derivation)
//   native: ios/LChatCore/Tests/LChatCoreTests/DeviceRemovalVectorTests.swift
//
//   node home/test/gen-device-removal-vector.mjs > home/test/device-removal.vectors.json
//
// Deterministic: no randomness, so regenerating yields the same file.
import { importDEK } from "../web/static/crypto.js";
import {
  deviceRevokeKey, deviceSessionTag, isTombstoned, withRemovedDevice, withoutTombstone,
  withDeviceWrap, MAX_TOMBSTONES,
} from "../web/static/devicekey.js";

// The vault-keys vector's fixture DEK and device, so the files compose.
const dekRaw = "AAcOFRwjKjE4P0ZNVFtiaXB3foWMk5qhqK-2vcTL0tk";
const deviceId = "AAECAwQFBgcICQoLDA0ODw";
const otherId = "EBESExQVFhcYGRobHB0eHw"; // bytes 16..31
const revokeKey = await deviceRevokeKey(await importDEK(dekRaw), deviceId);
const tag = await deviceSessionTag(revokeKey);

const label = { label: "Safari on Mac", pub: "BPUB", added: 1790000000000 };
const tombstoneCases = [
  { note: "no tombstone", obj: { devices: { [deviceId]: label } }, id: deviceId, tombstoned: false },
  { note: "removed: tombstone, no label", obj: { removedDevices: { [deviceId]: 1790000100000 } }, id: deviceId, tombstoned: true },
  { note: "tombstone newer than the label", obj: { devices: { [deviceId]: label }, removedDevices: { [deviceId]: 1790000100000 } }, id: deviceId, tombstoned: true },
  { note: "a tie goes to the tombstone", obj: { devices: { [deviceId]: label }, removedDevices: { [deviceId]: 1790000000000 } }, id: deviceId, tombstoned: true },
  { note: "re-added after the removal: spent", obj: { devices: { [deviceId]: { ...label, added: 1790000200000 } }, removedDevices: { [deviceId]: 1790000100000 } }, id: deviceId, tombstoned: false },
  { note: "another device's tombstone", obj: { removedDevices: { [otherId]: 1790000100000 } }, id: deviceId, tombstoned: false },
  { note: "junk value is ignored", obj: { removedDevices: { [deviceId]: "yes" } }, id: deviceId, tombstoned: false },
];
for (const c of tombstoneCases) {
  if (isTombstoned(c.obj, c.id) !== c.tombstoned) throw new Error("generator disagrees: " + c.note);
}

// The removal edit: the other device's wrap and label go, a tombstone stays,
// and everything else (a passkey, a future entry, unknown fields) rides on.
const before = {
  obj: {
    v: 1, servers: [{ url: "https://test.example.com" }],
    devices: { [deviceId]: label, [otherId]: { label: "Chrome on Windows", pub: "BPUB2", added: 1790000050000 } },
    futureField: { kept: true },
  },
  keys: { "cred-abc": "W1", ["device/" + deviceId]: "W2", ["device/" + otherId]: "W3", "future/kind": "W4" },
};
const now = 1790000300000;
const removed = withRemovedDevice(before, otherId, now);

// The explicit re-add after a fresh approval: the tombstone is cleared and
// the wrap comes back with a newer `added`.
const readded = withDeviceWrap({ obj: withoutTombstone(removed.obj, otherId), keys: removed.keys },
  { id: otherId, label: "Chrome on Windows", pub: "BPUB2", added: 1790000400000 }, "W5");

process.stdout.write(JSON.stringify({
  _about: "🤖 Removing a device so it sticks (devicekey.js § removal; home/devicesessions.go). Regenerate: node home/test/gen-device-removal-vector.mjs. session: revokeKey = SHA-256('eleven-home-device-revoke-v1' || rawDEK || utf8(deviceId)), tag = SHA-256('eleven-home-device-tag-v1' || revokeKey), base64url. A tombstone obj.removedDevices[id] = epoch ms is in force while it is >= obj.devices[id].added (0 when absent). Tombstones are capped at maxTombstones, newest kept.",
  maxTombstones: MAX_TOMBSTONES,
  session: { dekRaw, deviceId, revokeKey, tag },
  tombstoned: tombstoneCases,
  remove: { before, id: otherId, now, after: removed },
  readd: { id: otherId, added: 1790000400000, wrap: "W5", after: readded },
}, null, 2) + "\n");
