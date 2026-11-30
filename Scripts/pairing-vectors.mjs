#!/usr/bin/env node
// Pairing links as the server mints them, for this client's tests.
//
//   node --experimental-strip-types Scripts/pairing-vectors.mjs <dir with pairing.ts and noise.ts> <server commit>
//
// Writes the vectors to stdout. Each link is minted by the server's own PairingOfferManager.mintOffer
// and parsed by its own parsePairingOfferUri (src/mobile-relay/pairing.ts). sync-pairing-vectors.sh
// exports the two files from a checkout of fakechris/lumenbox and calls this; they use Node's
// built-ins only, and Node 22.18 or later runs their TypeScript as it is, so the server is neither
// built nor installed.
import crypto from "node:crypto";
import path from "node:path";
import { syncBuiltinESMExports } from "node:module";
import { pathToFileURL } from "node:url";

const [exportDir, serverCommit] = process.argv.slice(2);
if (!exportDir || !serverCommit) {
  console.error("usage: pairing-vectors.mjs <dir with pairing.ts and noise.ts> <server commit>");
  process.exit(2);
}

// `mintOffer` draws the offer's id and its secret from `randomBytes`. A fixed stream stands in for
// them, so the same server commit always gives the same file; the stream is not a Mac's randomness.
const { createHash } = crypto;
let blocks = 0;
let pool = Buffer.alloc(0);
const fixedBytes = (size) => {
  while (pool.length < size) {
    blocks += 1;
    pool = Buffer.concat([pool, createHash("sha256").update(`lumenbox pairing vectors, block ${blocks}`).digest()]);
  }
  const bytes = Buffer.from(pool.subarray(0, size));
  pool = pool.subarray(size);
  return bytes;
};
crypto.randomBytes = (size, callback) => {
  const bytes = fixedBytes(size);
  return callback ? callback(null, bytes) : bytes;
};
syncBuiltinESMExports();

const { PairingOfferManager, parsePairingOfferUri } = await import(pathToFileURL(path.join(exportDir, "pairing.ts")).href);
const { x25519KeypairFromPrivate } = await import(pathToFileURL(path.join(exportDir, "noise.ts")).href);

const b64url = (bytes) => Buffer.from(bytes).toString("base64url");
// A host key from a fixed private key: canonical, and the same on every run.
const hostKey = (seed) => x25519KeypairFromPrivate(Uint8Array.from({ length: 32 }, (_, i) => seed + i)).publicKey;

// What the Mac gives `mintOffer` (`src/web/phone-relay.ts`): its key, the relay, and a route id that
// is `host_` and 16 base64url characters. The direct lists are what `docs/109 §3.1` describes; the
// web pairing passes none today.
const cases = [
  {
    name: "no direct address, as the Mac's web pairing mints it",
    hostPublicKey: hostKey(1),
    relayUrl: "wss://relay.example.net/v1",
    routeId: "host_kCam1q7QxAab12Cd",
  },
  {
    name: "one LAN address",
    hostPublicKey: hostKey(0x21),
    relayUrl: "wss://relay.example.net/v1",
    routeId: "host_Lx0Pz9QwErTyUi34",
    directUrls: ["ws://studio-mac.local:8412/direct"],
  },
  {
    name: "a LAN address and a tailnet address",
    hostPublicKey: hostKey(0x41),
    relayUrl: "wss://relay.example.net/v1",
    routeId: "host_MnBvCxZAsdfGh567",
    directUrls: ["ws://studio-mac.local:8412/direct", "wss://mac.example.net/direct"],
  },
  {
    name: "an address the phone is to drop, and an empty one, among the rest",
    hostPublicKey: hostKey(0x61),
    relayUrl: "wss://relay.example.net/v1",
    routeId: "host_QwErTyUiOpAsDf78",
    directUrls: ["ws://studio-mac.local:8412/direct", "https://mac.example.net/", "", "wss://mac.example.net/direct"],
  },
  {
    name: "a relay with a port and a path, and a tailnet address with a port",
    hostPublicKey: hostKey(0x81),
    relayUrl: "wss://relay.example.net:8443/lumenbox-relay/v1",
    routeId: "host_ZxCv-Bn_Mqwertyu",
    directUrls: ["wss://mac.example.net:8443/direct"],
  },
  {
    // `URLSearchParams` writes a space as `+`, and `parsePairingOfferUri` trims each address.
    name: "an address with spaces around it, which the server trims",
    hostPublicKey: hostKey(0xA1),
    relayUrl: "wss://relay.example.net/v1",
    routeId: "host_PlMnKoijBvCxZ987",
    directUrls: ["ws://studio-mac.local:8412/direct", " wss://mac.example.net/direct "],
  },
  {
    // `URLSearchParams` escapes `%`, `&`, `=` and `+` inside a value, so that none of them splits a parameter.
    name: "an address with a query string of its own",
    hostPublicKey: hostKey(0xC1),
    relayUrl: "wss://relay.example.net/v1",
    routeId: "host_QaZxSwCdEfVgBg654",
    directUrls: ["wss://mac.example.net/direct?token=a%2Bb&v=1"],
  },
];

const manager = new PairingOfferManager({ now: () => Date.now() });
const vectors = cases.map((input) => {
  const { name, ...mint } = input;
  const { uri } = manager.mintOffer(mint);
  const parsed = parsePairingOfferUri(uri);
  return {
    name,
    mint: { ...mint, hostPublicKey: b64url(mint.hostPublicKey) },
    uri,
    expected: {
      hostPublicKey: b64url(parsed.hostPublicKey),
      relayUrl: parsed.relayUrl,
      routeId: parsed.routeId,
      pairSecret: b64url(parsed.pairSecret),
      directUrls: [...parsed.directUrls],
    },
  };
});

process.stdout.write(
  JSON.stringify(
    {
      serverCommit,
      source: ["src/mobile-relay/pairing.ts", "src/mobile-relay/noise.ts"],
      regeneratedBy: "sync-pairing-vectors.sh",
      vectors,
    },
    null,
    2,
  ) + "\n",
);
