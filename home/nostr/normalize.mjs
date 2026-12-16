import { createHash } from "node:crypto";
import * as nip19 from "nostr-tools/nip19";

export const HEX_PUBKEY_RE = /^[0-9a-f]{64}$/;

/**
 * Normalizes a hex pubkey or npub into a 64-char lowercase hex string,
 * or returns null if invalid.
 */
export function normalizePubkey(input) {
  if (typeof input !== "string") return null;
  const trimmed = input.trim();
  if (/^[0-9a-fA-F]{64}$/.test(trimmed)) return trimmed.toLowerCase();
  if (trimmed.startsWith("npub1")) {
    try {
      const decoded = nip19.decode(trimmed);
      if (decoded.type === "npub" && typeof decoded.data === "string") {
        return decoded.data.toLowerCase();
      }
    } catch {
      return null;
    }
  }
  return null;
}

/**
 * Normalizes a relay URL (`wss://relay.example.com` or `ws://127.0.0.1:7777`)
 * into a canonical WebSocket URL without trailing slash.
 */
export function normalizeRelayUrl(raw) {
  if (typeof raw !== "string") return null;
  let trimmed = raw.trim();
  if (!trimmed) return null;
  if (!/^wss?:\/\//i.test(trimmed)) {
    trimmed = `wss://${trimmed}`;
  }
  try {
    const u = new URL(trimmed);
    if (u.protocol !== "wss:" && u.protocol !== "ws:") return null;
    const pathname = u.pathname === "/" ? "" : u.pathname.replace(/\/+$/, "");
    return `${u.protocol}//${u.host.toLowerCase()}${pathname}`;
  } catch {
    return null;
  }
}

/**
 * Extracts canonical lowercase `host[:port]` for NIP-29 chat IDs.
 */
export function normalizeRelayHost(relayUrlOrHost) {
  if (typeof relayUrlOrHost !== "string") return null;
  const trimmed = relayUrlOrHost.trim();
  if (!trimmed) return null;
  if (/^wss?:\/\//i.test(trimmed)) {
    try {
      return new URL(trimmed).host.toLowerCase();
    } catch {
      return null;
    }
  }
  try {
    return new URL(`wss://${trimmed}`).host.toLowerCase();
  } catch {
    return null;
  }
}

/**
 * Contract §1: Nostr 1:1 DM chat ID (`nostr:dm:<64-char-lowercase-hex-pubkey>`).
 */
export function chatIdForDm(pubkey) {
  const hex = normalizePubkey(pubkey);
  if (!hex) throw new Error(`Invalid Nostr pubkey: ${pubkey}`);
  return `nostr:dm:${hex}`;
}

/**
 * Contract §1: NIP-17 private group DM chat ID
 * (`nostr:group:<sha256-of-sorted-participant-pubkeys>`).
 */
export function chatIdForPrivateGroup(participantPubkeys) {
  const unique = [...new Set(
    (participantPubkeys ?? [])
      .map((p) => normalizePubkey(p))
      .filter(Boolean)
  )].sort();
  if (unique.length < 2) {
    throw new Error("Private group requires at least 2 valid participant pubkeys");
  }
  const digest = createHash("sha256").update(unique.join(",")).digest("hex");
  return `nostr:group:${digest}`;
}

/**
 * Contract §1: NIP-29 relay-hosted group chat ID
 * (`nostr:nip29:<relay-host>/<group-id>`).
 */
export function chatIdForNip29(relayUrlOrHost, groupId) {
  const host = normalizeRelayHost(relayUrlOrHost);
  const gid = typeof groupId === "string" ? groupId.trim() : "";
  if (!host || !gid || gid.includes("/")) {
    throw new Error(`Invalid NIP-29 group identifier: ${relayUrlOrHost} / ${groupId}`);
  }
  return `nostr:nip29:${host}/${gid}`;
}

/**
 * Parses a Nostr chat ID into its typed components.
 */
export function parseChatId(chatId) {
  if (typeof chatId !== "string") return null;
  if (chatId.startsWith("nostr:dm:")) {
    const pubkey = chatId.slice("nostr:dm:".length);
    if (!HEX_PUBKEY_RE.test(pubkey)) return null;
    return { kind: "dm", pubkey };
  }
  if (chatId.startsWith("nostr:group:")) {
    const groupHash = chatId.slice("nostr:group:".length);
    if (!/^[0-9a-f]{64}$/.test(groupHash)) return null;
    return { kind: "group", groupHash };
  }
  if (chatId.startsWith("nostr:nip29:")) {
    const rest = chatId.slice("nostr:nip29:".length);
    const slash = rest.indexOf("/");
    if (slash <= 0 || slash === rest.length - 1) return null;
    const relayHost = rest.slice(0, slash).toLowerCase();
    const groupId = rest.slice(slash + 1);
    if (!relayHost || !groupId || groupId.includes("/")) return null;
    return { kind: "nip29", relayHost, groupId };
  }
  return null;
}

/**
 * Extracts NIP-30 custom emoji tags (`["emoji", shortcode, url]`).
 */
export function extractCustomEmojis(tags) {
  if (!Array.isArray(tags)) return [];
  const out = [];
  for (const tag of tags) {
    if (Array.isArray(tag) && tag[0] === "emoji" && typeof tag[1] === "string" && typeof tag[2] === "string") {
      if (tag[1] && /^https?:\/\//i.test(tag[2])) {
        out.push({ shortcode: tag[1], url: tag[2] });
      }
    }
  }
  return out;
}

/**
 * Extracts reply target event ID from `e` tags (preferring `reply` marker,
 * falling back to first `e` tag).
 */
export function extractReplyTo(tags) {
  if (!Array.isArray(tags)) return null;
  let fallback = null;
  for (const tag of tags) {
    if (!Array.isArray(tag) || tag[0] !== "e" || typeof tag[1] !== "string" || !tag[1]) continue;
    if (tag[3] === "reply") return tag[1];
    if (!fallback) fallback = tag[1];
  }
  return fallback;
}

/**
 * Parses NIP-17 kind 15 encrypted file message tags.
 */
export function parseKind15Attachment(rumor) {
  const url = typeof rumor.content === "string" ? rumor.content.trim() : "";
  if (!url) return null;
  const tagMap = new Map();
  for (const tag of rumor.tags ?? []) {
    if (Array.isArray(tag) && typeof tag[0] === "string" && typeof tag[1] === "string") {
      if (!tagMap.has(tag[0])) tagMap.set(tag[0], tag[1]);
    }
  }
  const mimeType = tagMap.get("file-type") || "application/octet-stream";
  const encryptionAlgorithm = tagMap.get("encryption-algorithm") || "aes-gcm";
  const encryptionKey = tagMap.get("decryption-key") || null;
  const nonce = tagMap.get("decryption-nonce") || null;
  const encryptedSha256 = tagMap.get("x") || null;
  const sha256 = tagMap.get("ox") || null;
  const sizeStr = tagMap.get("size");
  const size = sizeStr != null && Number.isFinite(Number(sizeStr)) ? Number(sizeStr) : null;
  const filename = tagMap.get("filename") || tagMap.get("alt") || null;
  return {
    url,
    mimeType,
    encryptionAlgorithm,
    encryptionKey,
    nonce,
    encryptedSha256,
    sha256,
    size,
    ...(filename ? { filename } : {}),
  };
}
