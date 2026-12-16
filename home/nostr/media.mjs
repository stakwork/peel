import { createCipheriv, createDecipheriv, createHash, randomBytes } from "node:crypto";

/**
 * Encrypts plaintext bytes with AES-256-GCM for NIP-17 kind 15 file messages.
 * Returns `{ ciphertext, encryptionKey, nonce, sha256, encryptedSha256 }`
 * where `ciphertext` includes the 16-byte GCM authentication tag appended.
 */
export function encryptMediaAesGcm(plaintext) {
  const key = randomBytes(32);
  const nonce = randomBytes(12);
  const cipher = createCipheriv("aes-256-gcm", key, nonce);
  const enc = Buffer.concat([cipher.update(plaintext), cipher.final(), cipher.getAuthTag()]);
  return {
    ciphertext: enc,
    encryptionKey: key.toString("hex"),
    nonce: nonce.toString("hex"),
    sha256: createHash("sha256").update(plaintext).digest("hex"),
    encryptedSha256: createHash("sha256").update(enc).digest("hex"),
  };
}

/**
 * Decrypts AES-256-GCM encrypted bytes (ciphertext || 16-byte auth tag).
 */
export function decryptMediaAesGcm(ciphertext, encryptionKeyHex, nonceHex) {
  const key = Buffer.from(encryptionKeyHex, "hex");
  const nonce = Buffer.from(nonceHex, "hex");
  if (ciphertext.length < 16) {
    throw new Error("Encrypted media too short for AES-GCM auth tag");
  }
  const body = ciphertext.subarray(0, ciphertext.length - 16);
  const authTag = ciphertext.subarray(ciphertext.length - 16);
  const decipher = createDecipheriv("aes-256-gcm", key, nonce);
  decipher.setAuthTag(authTag);
  return Buffer.concat([decipher.update(body), decipher.final()]);
}

/**
 * Builds a BUD-02 Blossom upload authorization header (`Nostr <base64(kind 24242)>`).
 */
async function buildBlossomAuthHeader(signer, encryptedSha256) {
  const now = Math.floor(Date.now() / 1000);
  const authEvent = await signer.signEvent({
    kind: 24242,
    created_at: now,
    tags: [
      ["t", "upload"],
      ["x", encryptedSha256],
      ["expiration", String(now + 300)],
    ],
    content: "Upload encrypted media",
  });
  return `Nostr ${Buffer.from(JSON.stringify(authEvent), "utf8").toString("base64")}`;
}

/**
 * Uploads encrypted media bytes to the first reachable Blossom (BUD-02) server
 * (or NIP-96 fallback). Returns `{ url, server }`.
 */
export async function uploadEncryptedMedia({
  servers,
  ciphertext,
  encryptedSha256,
  mimeType = "application/octet-stream",
  signer,
  fetchImpl = globalThis.fetch,
}) {
  const list = Array.isArray(servers) ? servers.filter(Boolean) : [];
  if (list.length === 0) {
    throw new Error("No Blossom or NIP-96 media servers configured");
  }

  let lastError = null;
  for (const rawServer of list) {
    const base = String(rawServer).replace(/\/+$/, "");
    try {
      const authHeader = await buildBlossomAuthHeader(signer, encryptedSha256);
      const res = await fetchImpl(`${base}/upload`, {
        method: "PUT",
        headers: {
          authorization: authHeader,
          "content-type": mimeType,
          "x-sha-256": encryptedSha256,
        },
        body: ciphertext,
      });
      if (res.ok) {
        let json = null;
        try {
          json = await res.json();
        } catch {}
        const url = json?.url || `${base}/${encryptedSha256}`;
        return { url, server: base };
      }
      lastError = new Error(`Upload to ${base} failed with HTTP ${res.status}`);
    } catch (err) {
      lastError = err;
    }
  }
  throw lastError ?? new Error("Media upload failed");
}

/**
 * Downloads encrypted media from `url` and decrypts it if `encryptionKey` & `nonce` are set.
 */
export async function downloadAndDecryptMedia({
  url,
  encryptionKey = null,
  nonce = null,
  encryptedSha256 = null,
  fetchImpl = globalThis.fetch,
}) {
  const res = await fetchImpl(url);
  if (!res.ok) {
    throw new Error(`Failed to fetch media from ${url}: HTTP ${res.status}`);
  }
  const raw = Buffer.from(await res.arrayBuffer());
  if (encryptedSha256) {
    const actual = createHash("sha256").update(raw).digest("hex");
    if (actual !== encryptedSha256.toLowerCase()) {
      throw new Error("Encrypted media SHA-256 mismatch");
    }
  }
  if (encryptionKey && nonce) {
    return decryptMediaAesGcm(raw, encryptionKey, nonce);
  }
  return raw;
}
