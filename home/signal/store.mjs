import { createCipheriv, createDecipheriv, createHash, randomBytes } from "node:crypto";
import { createReadStream, createWriteStream, existsSync, mkdirSync, readFileSync, unlinkSync } from "node:fs";
import { open, readFile, rename, unlink, writeFile } from "node:fs/promises";
import { join } from "node:path";
import { Readable } from "node:stream";
import { pipeline } from "node:stream/promises";

const ATTACHMENT_ID_RE = /^[A-Za-z0-9_-]{8,128}$/;
const DEFAULT_MAX_ATTACHMENT_BYTES = 100 * 1024 * 1024; // 100 MB

function parseStorageKey(raw) {
  if (!raw) return null;
  const trimmed = String(raw).trim();
  if (/^[0-9a-fA-F]{64}$/.test(trimmed)) return Buffer.from(trimmed, "hex");
  const b64 = Buffer.from(trimmed, "base64");
  if (b64.length === 32) return b64;
  return createHash("sha256").update(trimmed).digest();
}

/**
 * Durable per-account event log and local attachment cache under `dataDir`
 * (mode 0700). Optionally encrypts cached attachments at rest with AES-256-GCM
 * when `storageKey` is provided.
 */
export class SignalStore {
  constructor(dataDir, { storageKey = null, maxAttachmentBytes = DEFAULT_MAX_ATTACHMENT_BYTES } = {}) {
    this.dataDir = dataDir;
    this.eventsPath = join(dataDir, "events.ndjson");
    this.attachmentsDir = join(dataDir, "attachments");
    this.storageKey = parseStorageKey(storageKey);
    this.maxAttachmentBytes = maxAttachmentBytes;

    mkdirSync(this.dataDir, { recursive: true, mode: 0o700 });
    mkdirSync(this.attachmentsDir, { recursive: true, mode: 0o700 });

    this._events = [];
    this._lastSeq = 0;
    this._writeQueue = Promise.resolve();
    this._loadEvents();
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
        }
      } catch {
        // Ignore truncated trailing line after an unclean shutdown.
      }
    }
  }

  lastSeq() {
    return this._lastSeq;
  }

  async append(event) {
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

  async putAttachmentStream(readable, { mimeType = "application/octet-stream", filename = null, id = null } = {}) {
    const attId = id && this.validateAttachmentId(id) ? id : randomBytes(18).toString("base64url");
    const tmpPath = join(this.attachmentsDir, `.${attId}.tmp-${randomBytes(4).toString("hex")}`);
    const dataPath = join(this.attachmentsDir, `${attId}.bin`);
    const metaPath = join(this.attachmentsDir, `${attId}.json`);

    const hash = createHash("sha256");
    let size = 0;
    const maxBytes = this.maxAttachmentBytes;

    let iv = null;
    let cipher = null;
    if (this.storageKey) {
      iv = randomBytes(12);
      cipher = createCipheriv("aes-256-gcm", this.storageKey, iv);
    }

    const out = createWriteStream(tmpPath, { mode: 0o600 });
    try {
      for await (const chunk of readable) {
        const buf = Buffer.isBuffer(chunk) ? chunk : Buffer.from(chunk);
        size += buf.length;
        if (size > maxBytes) {
          const err = new Error(`Attachment exceeds maximum size of ${maxBytes} bytes`);
          err.statusCode = 413;
          throw err;
        }
        hash.update(buf);
        const toWrite = cipher ? cipher.update(buf) : buf;
        if (toWrite.length > 0 && !out.write(toWrite)) {
          await new Promise((resolve, reject) => {
            out.once("drain", resolve);
            out.once("error", reject);
          });
        }
      }
      if (cipher) {
        const finalBuf = cipher.final();
        if (finalBuf.length > 0) out.write(finalBuf);
      }
      await new Promise((resolve, reject) => {
        out.end((err) => (err ? reject(err) : resolve()));
      });
    } catch (err) {
      out.destroy();
      await unlink(tmpPath).catch(() => {});
      throw err;
    }

    const sha256 = hash.digest("hex");
    await rename(tmpPath, dataPath);

    const meta = {
      id: attId,
      mimeType: String(mimeType || "application/octet-stream"),
      size,
      sha256,
      ...(filename ? { filename: sanitizeFilename(filename) } : {}),
      encrypted: Boolean(this.storageKey),
      ...(iv ? { iv: iv.toString("base64"), authTag: cipher.getAuthTag().toString("base64") } : {}),
      createdAt: Date.now(),
    };
    await writeFile(metaPath, JSON.stringify(meta, null, 2), { mode: 0o600 });

    return {
      id: meta.id,
      mimeType: meta.mimeType,
      size: meta.size,
      sha256: meta.sha256,
      ...(meta.filename ? { filename: meta.filename } : {}),
    };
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

  /**
   * Returns a local filesystem path for an attachment (for signal-cli `send`).
   * If encrypted at rest, materializes a temporary 0600 file and returns a
   * `cleanup()` callback to remove it once signal-cli has sent it.
   */
  async materializeAttachmentPath(id) {
    const meta = await this.getAttachmentMeta(id);
    if (!meta) return null;
    const dataPath = join(this.attachmentsDir, `${id}.bin`);
    if (!existsSync(dataPath)) return null;
    if (!meta.encrypted) {
      return { path: dataPath, meta, cleanup: async () => {} };
    }
    const { stream } = await this.getAttachmentStream(id);
    const tmp = join(this.attachmentsDir, `.send-${id}-${randomBytes(4).toString("hex")}`);
    await pipeline(stream, createWriteStream(tmp, { mode: 0o600 }));
    return {
      path: tmp,
      meta,
      cleanup: async () => {
        await unlink(tmp).catch(() => {});
      },
    };
  }

  /**
   * Clears events and attachments on unlink if requested.
   */
  async clearAccountState() {
    this._events = [];
    this._lastSeq = 0;
    if (existsSync(this.eventsPath)) {
      try {
        unlinkSync(this.eventsPath);
      } catch {}
    }
  }
}

export function sanitizeFilename(name) {
  return String(name)
    .replace(/[\r\n"\\/]/g, "_")
    .slice(0, 200);
}
