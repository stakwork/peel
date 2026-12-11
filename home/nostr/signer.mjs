import { randomBytes } from "node:crypto";
import * as nip04 from "nostr-tools/nip04";
import * as nip06 from "nostr-tools/nip06";
import * as nip19 from "nostr-tools/nip19";
import * as nip44 from "nostr-tools/nip44";
import { finalizeEvent, generateSecretKey, getEventHash, getPublicKey, verifyEvent } from "nostr-tools/pure";
import { bytesToHex, hexToBytes } from "nostr-tools/utils";

import { normalizePubkey, normalizeRelayUrl } from "./normalize.mjs";

const TWO_DAYS_SEC = 2 * 24 * 60 * 60;

function randomPastTimestamp(nowSec = Math.floor(Date.now() / 1000)) {
  const offset = randomBytes(4).readUInt32BE(0) % TWO_DAYS_SEC;
  return nowSec - offset;
}

/**
 * Resolves a local secret key from `nsec`, 64-char hex, 12-word NIP-06 seed
 * phrase, or generates a fresh key. Returns `{ secretKey, secretKeyHex, pubkey, npub }`.
 */
export function resolveLocalKey({ nsec = null, hex = null, mnemonic = null, generate = false } = {}) {
  let secretKey;
  if (generate) {
    secretKey = generateSecretKey();
  } else if (typeof nsec === "string" && nsec.trim()) {
    const decoded = nip19.decode(nsec.trim());
    if (decoded.type !== "nsec" || !(decoded.data instanceof Uint8Array)) {
      throw new Error("Invalid nsec key");
    }
    secretKey = decoded.data;
  } else if (typeof hex === "string" && hex.trim()) {
    const trimmed = hex.trim().toLowerCase();
    if (!/^[0-9a-f]{64}$/.test(trimmed)) {
      throw new Error("Invalid 64-char hex private key");
    }
    secretKey = hexToBytes(trimmed);
  } else if (typeof mnemonic === "string" && mnemonic.trim()) {
    const words = mnemonic.trim().replace(/\s+/g, " ");
    if (!nip06.validateWords(words)) {
      throw new Error("Invalid BIP-39 mnemonic seed phrase");
    }
    secretKey = nip06.privateKeyFromSeedWords(words);
  } else {
    throw new Error("Provide nsec, hex, mnemonic, or generate: true");
  }

  const secretKeyHex = bytesToHex(secretKey);
  const pubkey = getPublicKey(secretKey);
  const npub = nip19.npubEncode(pubkey);
  return { secretKey, secretKeyHex, pubkey, npub };
}

/**
 * Local in-process Nostr signer backed by a secret key in `./data/nostr/`.
 */
export class LocalSigner {
  constructor(secretKeyHex) {
    this.mode = "local";
    this.secretKeyHex = secretKeyHex.toLowerCase();
    this.secretKey = hexToBytes(this.secretKeyHex);
    this.pubkey = getPublicKey(this.secretKey);
    this.npub = nip19.npubEncode(this.pubkey);
  }

  async getPublicKey() {
    return this.pubkey;
  }

  async signEvent(template) {
    return finalizeEvent(template, this.secretKey);
  }

  async nip44Encrypt(peerPubkey, plaintext) {
    const key = nip44.v2.utils.getConversationKey(this.secretKey, peerPubkey);
    return nip44.v2.encrypt(plaintext, key);
  }

  async nip44Decrypt(peerPubkey, ciphertext) {
    const key = nip44.v2.utils.getConversationKey(this.secretKey, peerPubkey);
    return nip44.v2.decrypt(ciphertext, key);
  }

  async nip04Encrypt(peerPubkey, plaintext) {
    return nip04.encrypt(this.secretKey, peerPubkey, plaintext);
  }

  async nip04Decrypt(peerPubkey, ciphertext) {
    return nip04.decrypt(this.secretKey, peerPubkey, ciphertext);
  }

  serialize() {
    return {
      mode: "local",
      pubkey: this.pubkey,
      npub: this.npub,
      secretKeyHex: this.secretKeyHex,
    };
  }

  close() {}
}

/**
 * Parses a NIP-46 `bunker://<remote-signer-pubkey>?relay=...&secret=...` URI.
 */
export function parseBunkerUri(uri) {
  if (typeof uri !== "string" || !uri.trim().startsWith("bunker://")) {
    throw new Error("Invalid bunker:// URI");
  }
  const u = new URL(uri.trim());
  const remoteSignerPubkey = normalizePubkey(u.hostname || u.pathname.replace(/^\/+/, ""));
  if (!remoteSignerPubkey) {
    throw new Error("bunker:// URI missing valid remote signer pubkey");
  }
  const relays = u.searchParams.getAll("relay").map(normalizeRelayUrl).filter(Boolean);
  if (relays.length === 0) {
    throw new Error("bunker:// URI must include at least one relay parameter");
  }
  const secret = u.searchParams.get("secret") || null;
  return { remoteSignerPubkey, relays, secret };
}

/**
 * Builds a NIP-46 `nostrconnect://` URI for QR code sign-in.
 */
export function buildNostrConnectUri({ clientPubkey, relays, secret, name = "Peel" }) {
  const params = new URLSearchParams();
  for (const r of relays) params.append("relay", r);
  params.set("secret", secret);
  params.set("name", name);
  return `nostrconnect://${clientPubkey}?${params.toString()}`;
}

/**
 * NIP-46 Nostr Connect remote signer over kind 24133 NIP-44 JSON-RPC.
 * Supports both `bunker://` URI connection and `nostrconnect://` QR handshake.
 */
export class Nip46Signer {
  constructor({
    pool,
    clientSecretKeyHex,
    remoteSignerPubkey = null,
    relays = [],
    secret = null,
    userPubkey = null,
    rpcTimeoutMs = 15000,
  }) {
    this.mode = "nip46";
    this.pool = pool;
    this.clientSecretKeyHex = clientSecretKeyHex.toLowerCase();
    this.clientSecretKey = hexToBytes(this.clientSecretKeyHex);
    this.clientPubkey = getPublicKey(this.clientSecretKey);
    this.remoteSignerPubkey = remoteSignerPubkey;
    this.relays = [...relays];
    this.secret = secret;
    this.pubkey = userPubkey;
    this.npub = userPubkey ? nip19.npubEncode(userPubkey) : null;
    this.rpcTimeoutMs = rpcTimeoutMs;
    this._pending = new Map(); // id -> { resolve, reject, timer }
    this._sub = null;
    this._onConnected = null;
  }

  startListening({ onQrConnect = null } = {}) {
    if (this._sub) return;
    this._onConnected = onQrConnect;
    const filter = { kinds: [24133], "#p": [this.clientPubkey] };
    this._sub = this.pool.subscribe(this.relays, [filter], {
      onEvent: (event) => {
        this._handleRpcEvent(event).catch(() => {});
      },
    });
  }

  async _handleRpcEvent(event) {
    if (!event || event.kind !== 24133 || !verifyEvent(event)) return;
    const convKey = nip44.v2.utils.getConversationKey(this.clientSecretKey, event.pubkey);
    let msg;
    try {
      const plain = nip44.v2.decrypt(event.content, convKey);
      msg = JSON.parse(plain);
    } catch {
      return;
    }
    if (!msg || typeof msg !== "object") return;

    // QR handshake: remote signer sends an unsolicited response whose result
    // matches our `secret` (or "ack"), or a `connect` result from its pubkey.
    if (!this.remoteSignerPubkey && (msg.result === this.secret || msg.result === "ack")) {
      this.remoteSignerPubkey = event.pubkey;
      try {
        const userPubkey = await this.getPublicKey();
        this.pubkey = userPubkey;
        this.npub = nip19.npubEncode(userPubkey);
        this._onConnected?.({ pubkey: this.pubkey, npub: this.npub, remoteSignerPubkey: this.remoteSignerPubkey });
      } catch {}
      return;
    }

    if (msg.id && this._pending.has(msg.id)) {
      const waiter = this._pending.get(msg.id);
      this._pending.delete(msg.id);
      clearTimeout(waiter.timer);
      if (msg.error) {
        waiter.reject(new Error(`NIP-46 error: ${msg.error}`));
      } else {
        waiter.resolve(msg.result);
      }
    }
  }

  async _rpc(method, params = []) {
    if (!this.remoteSignerPubkey) {
      throw new Error("NIP-46 remote signer not connected");
    }
    this.startListening();
    const id = randomBytes(12).toString("hex");
    const convKey = nip44.v2.utils.getConversationKey(this.clientSecretKey, this.remoteSignerPubkey);
    const content = nip44.v2.encrypt(JSON.stringify({ id, method, params }), convKey);
    const reqEvent = finalizeEvent(
      {
        kind: 24133,
        created_at: Math.floor(Date.now() / 1000),
        tags: [["p", this.remoteSignerPubkey]],
        content,
      },
      this.clientSecretKey
    );

    const responsePromise = new Promise((resolve, reject) => {
      const timer = setTimeout(() => {
        this._pending.delete(id);
        reject(new Error(`NIP-46 ${method} timed out`));
      }, this.rpcTimeoutMs);
      this._pending.set(id, { resolve, reject, timer });
    });

    await this.pool.publish(this.relays, reqEvent);
    return await responsePromise;
  }

  async connect() {
    this.startListening();
    const params = this.secret ? [this.remoteSignerPubkey, this.secret] : [this.remoteSignerPubkey];
    await this._rpc("connect", params);
    const pk = await this.getPublicKey();
    this.pubkey = normalizePubkey(pk);
    if (!this.pubkey) throw new Error("NIP-46 get_public_key returned invalid pubkey");
    this.npub = nip19.npubEncode(this.pubkey);
    return { pubkey: this.pubkey, npub: this.npub };
  }

  async getPublicKey() {
    if (this.pubkey) return this.pubkey;
    const pk = await this._rpc("get_public_key", []);
    const normalized = normalizePubkey(pk);
    if (!normalized) throw new Error("Invalid pubkey from NIP-46 signer");
    this.pubkey = normalized;
    this.npub = nip19.npubEncode(normalized);
    return normalized;
  }

  async signEvent(template) {
    const res = await this._rpc("sign_event", [JSON.stringify(template)]);
    const signed = typeof res === "string" ? JSON.parse(res) : res;
    if (!signed || !verifyEvent(signed)) {
      throw new Error("NIP-46 signer returned invalid signed event");
    }
    return signed;
  }

  async nip44Encrypt(peerPubkey, plaintext) {
    return await this._rpc("nip44_encrypt", [peerPubkey, plaintext]);
  }

  async nip44Decrypt(peerPubkey, ciphertext) {
    return await this._rpc("nip44_decrypt", [peerPubkey, ciphertext]);
  }

  async nip04Encrypt(peerPubkey, plaintext) {
    return await this._rpc("nip04_encrypt", [peerPubkey, plaintext]);
  }

  async nip04Decrypt(peerPubkey, ciphertext) {
    return await this._rpc("nip04_decrypt", [peerPubkey, ciphertext]);
  }

  serialize() {
    return {
      mode: "nip46",
      pubkey: this.pubkey,
      npub: this.npub,
      clientSecretKeyHex: this.clientSecretKeyHex,
      remoteSignerPubkey: this.remoteSignerPubkey,
      bunkerRelays: this.relays,
      bunkerSecret: this.secret,
    };
  }

  close() {
    if (this._sub) {
      this._sub.close();
      this._sub = null;
    }
    for (const waiter of this._pending.values()) {
      clearTimeout(waiter.timer);
      waiter.reject(new Error("NIP-46 signer closed"));
    }
    this._pending.clear();
  }
}

/**
 * Wraps an unsigned rumor event (kind 14 / 15 / 7 / 5) into a NIP-59 / NIP-17
 * gift-wrap (kind 1059) for `recipientPubkey`, using `signer` (works for both
 * LocalSigner and Nip46Signer).
 */
export async function wrapNip17Rumor(signer, recipientPubkey, rumorTemplate) {
  const senderPubkey = await signer.getPublicKey();
  const rumor = {
    kind: rumorTemplate.kind,
    pubkey: senderPubkey,
    created_at: rumorTemplate.created_at ?? Math.floor(Date.now() / 1000),
    tags: rumorTemplate.tags ?? [],
    content: rumorTemplate.content ?? "",
  };
  rumor.id = getEventHash(rumor);

  const sealContent = await signer.nip44Encrypt(recipientPubkey, JSON.stringify(rumor));
  const seal = await signer.signEvent({
    kind: 13,
    created_at: randomPastTimestamp(),
    tags: [],
    content: sealContent,
  });

  const ephemeralSk = generateSecretKey();
  const wrapConvKey = nip44.v2.utils.getConversationKey(ephemeralSk, recipientPubkey);
  const wrapContent = nip44.v2.encrypt(JSON.stringify(seal), wrapConvKey);
  const giftWrap = finalizeEvent(
    {
      kind: 1059,
      created_at: randomPastTimestamp(),
      tags: [["p", recipientPubkey]],
      content: wrapContent,
    },
    ephemeralSk
  );

  return { rumor, seal, giftWrap };
}

/**
 * Unwraps a NIP-59 / NIP-17 gift wrap (kind 1059) into its verified inner
 * rumor event. Verifies the gift wrap signature, seal signature, and that
 * `seal.pubkey === rumor.pubkey` to prevent impersonation.
 */
export async function unwrapNip17GiftWrap(signer, giftWrap) {
  if (!giftWrap || giftWrap.kind !== 1059 || !verifyEvent(giftWrap)) {
    throw new Error("Invalid gift wrap event");
  }
  const sealJson = await signer.nip44Decrypt(giftWrap.pubkey, giftWrap.content);
  const seal = JSON.parse(sealJson);
  if (!seal || seal.kind !== 13 || !verifyEvent(seal)) {
    throw new Error("Invalid NIP-59 seal event");
  }
  const rumorJson = await signer.nip44Decrypt(seal.pubkey, seal.content);
  const rumor = JSON.parse(rumorJson);
  if (!rumor || typeof rumor !== "object" || rumor.pubkey !== seal.pubkey) {
    throw new Error("Rumor pubkey does not match seal signer");
  }
  if (!rumor.id) {
    rumor.id = getEventHash(rumor);
  }
  return { rumor, seal, giftWrap };
}
