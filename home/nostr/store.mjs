import { createCipheriv, createDecipheriv, createHash, randomBytes } from "node:crypto";
import { createReadStream, createWriteStream, existsSync, mkdirSync, readFileSync, unlinkSync } from "node:fs";
import { open, readFile, rename, unlink, writeFile } from "node:fs/promises";
import { join } from "node:path";

const ATTACHMENT_ID_RE = /^[A-Za-z0-9_-]{8,128}$/;
const DEFAULT_MAX_ATTACHMENT_BYTES = 100 * 1024 * 1024; // 100 MB

export const DEFAULT_RELAYS = [
  "wss://relay.damus.io",
  "wss://nos.lol",
  "wss://relay.primal.net",
];

export const DEFAULT_BLOSSOM_SERVERS = [
  "https://blossom.primal.net",
];

function parseStorageKey(raw) {
  if (!raw) return null;
  const trimmed = String(raw).trim();
  if (/^[0-9a-fA-F]{64}$/.test(trimmed)) return Buffer.from(trimmed, "hex");
  const b64 = Buffer.from(trimmed, "base64");
  if (b64.length === 32) return b64;
  return createHash("sha256").update(trimmed).digest();
}

function defaultState() {
  return {
    auth: null,
    relays: [...DEFAULT_RELAYS],
    blossomServers: [...DEFAULT_BLOSSOM_SERVERS],
    profiles: {},
    dmRelays: {},
    contacts: {},
    privateGroups: {},
    nip29Groups: {},
  };
}

/**
 * Durable per-account Nostr store under `dataDir` (mode 0700):
 * - `events.ndjson`: ordered, append-only event log with monotonic `seq`
 *   and `nostrEventId` deduplication.
 * - `state.json`: auth credentials (local secret key or NIP-46 bunker client
 *   key), relay/Blossom config, profiles, contacts, private groups, and joined
 *   NIP-29 groups (encrypted with AES-256-GCM at rest when `storageKey` is set).
 * - `attachments/`: encrypted-at-rest local media cache.
 */
export class NostrStore {
  constructor(dataDir, { storageKey = null, maxAttachmentBytes = DEFAULT_MAX_ATTACHMENT_BYTES, defaultRelays = null, defaultBlossomServers = null } = {}) {
    this.dataDir = dataDir;
    this.eventsPath = join(dataDir, "events.ndjson");
    this.statePath = join(dataDir, "state.json");
    this.attachmentsDir = join(dataDir, "attachments");
    this.storageKey = parseStorageKey(storageKey);
    this.maxAttachmentBytes = maxAttachmentBytes;
    this._defaultRelays = Array.isArray(defaultRelays) ? [...defaultRelays] : [...DEFAULT_RELAYS];
    this._defaultBlossomServers = Array.isArray(defaultBlossomServers) ? [...defaultBlossomServers] : [...DEFAULT_BLOSSOM_SERVERS];

    mkdirSync(this.dataDir, { recursive: true, mode: 0o700 });
    mkdirSync(this.attachmentsDir, { recursive: true, mode: 0o700 });

    this._events = [];
    this._seenEventIds = new Set();
    this._lastSeq = 0;
    this._state = {
      ...defaultState(),
      relays: [...this._defaultRelays],
      blossomServers: [...this._defaultBlossomServers],
    };

    this._loadState();
    this._loadEvents();
  }

  _loadState() {
    if (!existsSync(this.statePath)) return;
    try {
      const raw = readFileSync(this.statePath, "utf8");
      const parsed = JSON.parse(raw);
      let data = parsed;
      if (parsed && parsed.encrypted === true && typeof parsed.ciphertext === "string") {
        if (!this.storageKey) return;
        const decipher = createDecipheriv("aes-256-gcm", this.storageKey, Buffer.from(parsed.iv, "base64"));
        decipher.setAuthTag(Buffer.from(parsed.authTag, "base64"));
        const plain = Buffer.concat([
          decipher.update(Buffer.from(parsed.ciphertext, "base64")),
          decipher.final(),
        ]);
        data = JSON.parse(plain.toString("utf8"));
      }
      if (data && typeof data === "object") {
        this._state = {
          ...defaultState(),
          relays: [...this._defaultRelays],
          blossomServers: [...this._defaultBlossomServers],
          ...data,
        };
      }
    } catch {
      // Ignore corrupt state file; caller will see disconnected state.
    }
  }

  async saveState() {
    const tmpPath = `${this.statePath}.tmp-${randomBytes(4).toString("hex")}`;
    let payload;
    if (this.storageKey) {
      const iv = randomBytes(12);
      const cipher = createCipheriv("aes-256-gcm", this.storageKey, iv);
      const plain = Buffer.from(JSON.stringify(this._state), "utf8");
      const enc = Buffer.concat([cipher.update(plain), cipher.final()]);
      payload = JSON.stringify({
        encrypted: true,
        iv: iv.toString("base64"),
        authTag: cipher.getAuthTag().toString("base64"),
        ciphertext: enc.toString("base64"),
      });
    } else {
      payload = JSON.stringify(this._state, null, 2);
    }
    await writeFile(tmpPath, payload, { mode: 0o600 });
    await rename(tmpPath, this.statePath);
  }

  get state() {
    return this._state;
  }

  _loadEvents() {
    if (!existsSync(this.eventsPath)) return;
    const raw = readFileSync(this.eventsPath, "utf8");
    for (const line of raw.split("\n")) {
      if (!line.trim()) continue;
      try {
        const parsed = JSON.parse(line);
        if (typeof parsed.seq === "number" && parsed.seq > 0) {
          this._events.push(parsed);
          if (parsed.seq > this._lastSeq) this._lastSeq = parsed.seq;
          if (typeof parsed.nostrEventId === "string" && parsed.nostrEventId) {
            this._seenEventIds.add(parsed.nostrEventId);
          }
        }
      } catch {
        // Ignore truncated trailing line after an unclean shutdown.
      }
    }
  }

  lastSeq() {
    return this._lastSeq;
  }

  hasNostrEvent(nostrEventId) {
    return Boolean(nostrEventId && this._seenEventIds.has(nostrEventId));
  }

  async append(event) {
    if (event.nostrEventId && this._seenEventIds.has(event.nostrEventId)) {
      return null;
    }
    const seq = ++this._lastSeq;
    const record = {
      seq,
      receivedAt: Date.now(),
      ...event,
    };
    const line = JSON.stringify(record) + "\n";
    const fh = await open(this.eventsPath, "a", 0o600);
    try {
      await fh.writeFile(line, "utf8");
      await fh.sync();
    } finally {
      await fh.close();
    }
    this._events.push(record);
    if (record.nostrEventId) {
      this._seenEventIds.add(record.nostrEventId);
    }
    return record;
  }

  listAfter(afterSeq = 0, limit = 200) {
    const after = Math.max(0, Number.isFinite(Number(afterSeq)) ? Math.floor(Number(afterSeq)) : 0);
    const cap = Math.min(1000, Math.max(1, Number.isFinite(Number(limit)) ? Math.floor(Number(limit)) : 200));
    const filtered = this._events.filter((e) => e.seq > after);
    const slice = filtered.slice(0, cap);
    const hasMore = filtered.length > slice.length;
    const nextSeq = slice.length > 0 ? slice[slice.length - 1].seq : after;
    return { events: slice, nextSeq, hasMore };
  }

  validateAttachmentId(id) {
    return typeof id === "string" && ATTACHMENT_ID_RE.test(id);
  }

  async putAttachmentBuffer(buf, {
    mimeType = "application/octet-stream",
    filename = null,
    id = null,
    url = null,
    encryptionKey = null,
    nonce = null,
    encryptedSha256 = null,
  } = {}) {
    if (buf.length > this.maxAttachmentBytes) {
      const err = new Error(`Attachment exceeds maximum size of ${this.maxAttachmentBytes} bytes`);
      err.statusCode = 413;
      throw err;
    }
    const attId = id && this.validateAttachmentId(id) ? id : randomBytes(18).toString("base64url");
    const tmpPath = join(this.attachmentsDir, `.${attId}.tmp-${randomBytes(4).toString("hex")}`);
    const dataPath = join(this.attachmentsDir, `${attId}.bin`);
    const metaPath = join(this.attachmentsDir, `${attId}.json`);

    const sha256 = createHash("sha256").update(buf).digest("hex");
    let iv = null;
    let authTag = null;
    let toWrite = buf;
    if (this.storageKey) {
      iv = randomBytes(12);
      const cipher = createCipheriv("aes-256-gcm", this.storageKey, iv);
      toWrite = Buffer.concat([cipher.update(buf), cipher.final()]);
      authTag = cipher.getAuthTag().toString("base64");
    }

    await writeFile(tmpPath, toWrite, { mode: 0o600 });
    await rename(tmpPath, dataPath);

    const meta = {
      id: attId,
      mimeType: String(mimeType || "application/octet-stream"),
      size: buf.length,
      sha256,
      ...(filename ? { filename: sanitizeFilename(filename) } : {}),
      ...(url ? { url } : {}),
      ...(encryptionKey ? { encryptionKey } : {}),
      ...(nonce ? { nonce } : {}),
      ...(encryptedSha256 ? { encryptedSha256 } : {}),
      encrypted: Boolean(this.storageKey),
      ...(iv ? { iv: iv.toString("base64"), authTag } : {}),
      cached: true,
      createdAt: Date.now(),
    };
    await writeFile(metaPath, JSON.stringify(meta, null, 2), { mode: 0o600 });

    return meta;
  }

  async registerRemoteAttachment({
    id = null,
    url,
    mimeType = "application/octet-stream",
    filename = null,
    size = null,
    sha256 = null,
    encryptedSha256 = null,
    encryptionKey = null,
    nonce = null,
    encryptionAlgorithm = "aes-gcm",
  }) {
    const attId = id && this.validateAttachmentId(id)
      ? id
      : createHash("sha256").update(`${url}|${encryptedSha256 ?? ""}|${nonce ?? ""}`).digest("base64url").slice(0, 24);
    const metaPath = join(this.attachmentsDir, `${attId}.json`);
    const existing = await this.getAttachmentMeta(attId);
    if (existing) return existing;

    const meta = {
      id: attId,
      url,
      mimeType: String(mimeType || "application/octet-stream"),
      ...(size != null ? { size } : {}),
      ...(sha256 ? { sha256 } : {}),
      ...(encryptedSha256 ? { encryptedSha256 } : {}),
      ...(encryptionKey ? { encryptionKey } : {}),
      ...(nonce ? { nonce } : {}),
      encryptionAlgorithm,
      ...(filename ? { filename: sanitizeFilename(filename) } : {}),
      cached: false,
      createdAt: Date.now(),
    };
    await writeFile(metaPath, JSON.stringify(meta, null, 2), { mode: 0o600 });
    return meta;
  }

  async getAttachmentMeta(id) {
    if (!this.validateAttachmentId(id)) return null;
    const metaPath = join(this.attachmentsDir, `${id}.json`);
    if (!existsSync(metaPath)) return null;
    try {
      return JSON.parse(await readFile(metaPath, "utf8"));
    } catch {
      return null;
    }
  }

  async getAttachmentStream(id) {
    const meta = await this.getAttachmentMeta(id);
    if (!meta) return null;
    const dataPath = join(this.attachmentsDir, `${id}.bin`);
    if (!existsSync(dataPath)) return null;

    const rawStream = createReadStream(dataPath);
    if (meta.encrypted) {
      if (!this.storageKey) {
        throw new Error("Attachment is encrypted but no storageKey is configured");
      }
      const decipher = createDecipheriv("aes-256-gcm", this.storageKey, Buffer.from(meta.iv, "base64"));
      decipher.setAuthTag(Buffer.from(meta.authTag, "base64"));
      const plain = rawStream.pipe(decipher);
      return { meta, stream: plain };
    }
    return { meta, stream: rawStream };
  }

  async clearAccountState() {
    this._events = [];
    this._seenEventIds.clear();
    this._lastSeq = 0;
    this._state = {
      ...defaultState(),
      relays: [...this._defaultRelays],
      blossomServers: [...this._defaultBlossomServers],
    };
    if (existsSync(this.eventsPath)) {
      try {
        unlinkSync(this.eventsPath);
      } catch {}
    }
    await this.saveState();
  }
}

export function sanitizeFilename(name) {
  return String(name)
    .replace(/[\r\n"\\/]/g, "_")
    .slice(0, 200);
}
