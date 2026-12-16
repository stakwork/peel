import { randomBytes } from "node:crypto";
import { createServer } from "node:http";
import { fileURLToPath } from "node:url";
import * as nip19 from "nostr-tools/nip19";
import { generateSecretKey, getPublicKey, verifyEvent } from "nostr-tools/pure";
import { bytesToHex } from "nostr-tools/utils";

import { verifyAuthorization } from "./auth.mjs";
import { downloadAndDecryptMedia, encryptMediaAesGcm, uploadEncryptedMedia } from "./media.mjs";
import {
  chatIdForDm,
  chatIdForNip29,
  chatIdForPrivateGroup,
  extractCustomEmojis,
  extractReplyTo,
  normalizePubkey,
  normalizeRelayHost,
  normalizeRelayUrl,
  parseChatId,
  parseKind15Attachment,
} from "./normalize.mjs";
import { PushWakeClient } from "./push.mjs";
import { NostrRelayPool } from "./relay-pool.mjs";
import {
  buildNostrConnectUri,
  LocalSigner,
  Nip46Signer,
  parseBunkerUri,
  resolveLocalKey,
  unwrapNip17GiftWrap,
  wrapNip17Rumor,
} from "./signer.mjs";
import { NostrStore, sanitizeFilename } from "./store.mjs";
import { upgradeToWebSocket } from "./ws.mjs";

const MAX_JSON_BYTES = 2 * 1024 * 1024; // 2 MB

function sendJson(res, status, body) {
  const payload = JSON.stringify(body);
  res.writeHead(status, {
    "content-type": "application/json; charset=utf-8",
    "content-length": Buffer.byteLength(payload),
    "cache-control": "no-store",
  });
  res.end(payload);
}

async function readJsonBody(req) {
  const chunks = [];
  let total = 0;
  for await (const chunk of req) {
    total += chunk.length;
    if (total > MAX_JSON_BYTES) {
      const err = new Error("Request body too large");
      err.statusCode = 413;
      throw err;
    }
    chunks.push(chunk);
  }
  if (total === 0) return {};
  try {
    return JSON.parse(Buffer.concat(chunks).toString("utf8"));
  } catch {
    const err = new Error("Invalid JSON body");
    err.statusCode = 400;
    throw err;
  }
}

async function readRawBody(req, maxBytes) {
  const chunks = [];
  let total = 0;
  for await (const chunk of req) {
    total += chunk.length;
    if (total > maxBytes) {
      const err = new Error(`Attachment exceeds maximum size of ${maxBytes} bytes`);
      err.statusCode = 413;
      throw err;
    }
    chunks.push(chunk);
  }
  return Buffer.concat(chunks);
}

/**
 * Creates the Peel Nostr Relay HTTP + WebSocket server.
 * Exported for both production use (`node relay.mjs`) and automated tests.
 */
export function createNostrRelayServer({
  host = "127.0.0.1",
  port = 8096,
  dataDir,
  strutApiKey = null,
  relayToken = null,
  storageKey = null,
  pushWake = null,
  pushUrl = null,
  pushToken = null,
  defaultRelays = null,
  defaultBlossomServers = null,
  fetchImpl = globalThis.fetch,
  WebSocketImpl = globalThis.WebSocket,
} = {}) {
  if (!dataDir) throw new Error("dataDir is required");

  const store = new NostrStore(dataDir, { storageKey, defaultRelays, defaultBlossomServers });
  const pool = new NostrRelayPool({ WebSocketImpl });
  const push = pushWake ?? new PushWakeClient({ url: pushUrl, token: pushToken, fetchImpl });
  const clients = new Set();

  let signer = null;
  let pendingQrSigner = null;
  let lastError = null;
  let accountSub = null;
  const nip29Subs = new Map(); // chatId -> sub handle

  function broadcast(payload) {
    const text = JSON.stringify(payload);
    for (const ws of clients) {
      if (!ws.closed) ws.sendText(text);
    }
  }

  function authStatus() {
    const auth = store.state.auth;
    return {
      connected: Boolean(signer && auth?.pubkey),
      pubkey: auth?.pubkey ?? null,
      npub: auth?.npub ?? null,
      mode: auth?.mode ?? (pendingQrSigner ? "nip46" : null),
      relays: [...(store.state.relays ?? [])],
      blossomServers: [...(store.state.blossomServers ?? [])],
      error: lastError,
    };
  }

  function stopSubscriptions() {
    if (accountSub) {
      accountSub.close();
      accountSub = null;
    }
    for (const sub of nip29Subs.values()) {
      sub.close();
    }
    nip29Subs.clear();
  }

  function ensureContact(pubkey, extra = {}) {
    const hex = normalizePubkey(pubkey);
    if (!hex || hex === store.state.auth?.pubkey) return;
    const prev = store.state.contacts[hex] ?? { pubkey: hex, npub: nip19.npubEncode(hex) };
    store.state.contacts[hex] = { ...prev, ...extra, pubkey: hex, npub: nip19.npubEncode(hex) };
  }

  async function emitAndWake(event, { wake = false } = {}) {
    const record = await store.append(event);
    if (!record) return null;
    broadcast({ type: "event", event: record });
    if (wake && !record.fromMe) {
      push
        .wake({
          account: store.state.auth?.pubkey ?? null,
          chatId: record.chatId,
          seq: record.seq,
          timestamp: record.timestamp ?? record.receivedAt,
        })
        .catch(() => {});
    }
    return record;
  }

  async function handleIncomingMetadataEvent(event) {
    if (!event || !verifyEvent(event)) return;
    if (event.kind === 0) {
      try {
        const meta = JSON.parse(event.content || "{}");
        const prev = store.state.profiles[event.pubkey];
        if (!prev || (event.created_at ?? 0) >= (prev.updatedAt ?? 0)) {
          store.state.profiles[event.pubkey] = {
            name: typeof meta.name === "string" ? meta.name : null,
            displayName: typeof meta.display_name === "string" ? meta.display_name : (typeof meta.displayName === "string" ? meta.displayName : null),
            picture: typeof meta.picture === "string" ? meta.picture : null,
            nip05: typeof meta.nip05 === "string" ? meta.nip05 : null,
            about: typeof meta.about === "string" ? meta.about : null,
            updatedAt: event.created_at ?? Math.floor(Date.now() / 1000),
          };
          await store.saveState();
        }
      } catch {}
      return;
    }

    if (event.kind === 3 && event.pubkey === store.state.auth?.pubkey) {
      let changed = false;
      for (const tag of event.tags ?? []) {
        if (Array.isArray(tag) && tag[0] === "p" && tag[1]) {
          const hex = normalizePubkey(tag[1]);
          if (hex && hex !== store.state.auth.pubkey) {
            ensureContact(hex, {
              ...(tag[2] ? { relay: normalizeRelayUrl(tag[2]) } : {}),
              ...(tag[3] ? { petname: tag[3] } : {}),
            });
            changed = true;
          }
        }
      }
      if (changed) await store.saveState();
      return;
    }

    if (event.kind === 10050) {
      const relays = (event.tags ?? [])
        .filter((t) => Array.isArray(t) && t[0] === "relay" && t[1])
        .map((t) => normalizeRelayUrl(t[1]))
        .filter(Boolean);
      if (relays.length > 0) {
        store.state.dmRelays[event.pubkey] = [...new Set(relays)];
        if (event.pubkey === store.state.auth?.pubkey) {
          store.state.relays = [...new Set([...store.state.relays, ...relays])];
        }
        await store.saveState();
      }
      return;
    }

    if (event.kind === 10002 && event.pubkey === store.state.auth?.pubkey) {
      const relays = (event.tags ?? [])
        .filter((t) => Array.isArray(t) && t[0] === "r" && t[1])
        .map((t) => normalizeRelayUrl(t[1]))
        .filter(Boolean);
      if (relays.length > 0) {
        store.state.relays = [...new Set([...store.state.relays, ...relays])];
        await store.saveState();
      }
      return;
    }

    if (event.kind === 10063 && event.pubkey === store.state.auth?.pubkey) {
      const servers = (event.tags ?? [])
        .filter((t) => Array.isArray(t) && t[0] === "server" && t[1])
        .map((t) => String(t[1]).trim().replace(/\/+$/, ""))
        .filter((s) => /^https?:\/\//i.test(s));
      if (servers.length > 0) {
        store.state.blossomServers = [...new Set(servers)];
        await store.saveState();
      }
    }
  }

  async function handleIncomingGiftWrap(giftWrap) {
    if (!signer || !store.state.auth?.pubkey) return;
    let unwrapped;
    try {
      unwrapped = await unwrapNip17GiftWrap(signer, giftWrap);
    } catch {
      return;
    }
    const { rumor } = unwrapped;
    if (store.hasNostrEvent(rumor.id)) return;

    const myPubkey = store.state.auth.pubkey;
    const pTags = (rumor.tags ?? [])
      .filter((t) => Array.isArray(t) && t[0] === "p" && t[1])
      .map((t) => normalizePubkey(t[1]))
      .filter(Boolean);
    const participants = [...new Set([rumor.pubkey, ...pTags])].sort();

    let chatId;
    if (participants.length > 2) {
      chatId = chatIdForPrivateGroup(participants);
      const subjectTag = (rumor.tags ?? []).find((t) => Array.isArray(t) && t[0] === "subject" && t[1]);
      const prev = store.state.privateGroups[chatId];
      store.state.privateGroups[chatId] = {
        chatId,
        participants,
        subject: subjectTag?.[1] ?? prev?.subject ?? null,
        updatedAt: (rumor.created_at ?? Math.floor(Date.now() / 1000)) * 1000,
      };
      for (const p of participants) ensureContact(p);
      await store.saveState();
    } else {
      const peer = rumor.pubkey === myPubkey ? (pTags.find((p) => p !== myPubkey) ?? myPubkey) : rumor.pubkey;
      chatId = chatIdForDm(peer);
      ensureContact(peer);
      await store.saveState();
    }

    const fromMe = rumor.pubkey === myPubkey;
    const timestamp = (rumor.created_at ?? Math.floor(Date.now() / 1000)) * 1000;

    if (rumor.kind === 14) {
      const replyTo = extractReplyTo(rumor.tags);
      const customEmojis = extractCustomEmojis(rumor.tags);
      await emitAndWake(
        {
          type: "message",
          protocol: "nip17",
          chatId,
          nostrEventId: rumor.id,
          senderPubkey: rumor.pubkey,
          fromMe,
          timestamp,
          text: rumor.content ?? "",
          ...(replyTo ? { replyTo } : {}),
          ...(customEmojis.length > 0 ? { customEmojis } : {}),
        },
        { wake: !fromMe }
      );
      return;
    }

    if (rumor.kind === 15) {
      const att = parseKind15Attachment(rumor);
      if (!att) return;
      const meta = await store.registerRemoteAttachment(att);
      const replyTo = extractReplyTo(rumor.tags);
      await emitAndWake(
        {
          type: "message",
          protocol: "nip17",
          chatId,
          nostrEventId: rumor.id,
          senderPubkey: rumor.pubkey,
          fromMe,
          timestamp,
          text: "",
          ...(replyTo ? { replyTo } : {}),
          attachments: [
            {
              id: meta.id,
              url: meta.url,
              mimeType: meta.mimeType,
              ...(meta.size != null ? { size: meta.size } : {}),
              ...(meta.sha256 ? { sha256: meta.sha256 } : {}),
              ...(meta.filename ? { filename: meta.filename } : {}),
            },
          ],
        },
        { wake: !fromMe }
      );
      return;
    }

    if (rumor.kind === 7) {
      const targetEventId = extractReplyTo(rumor.tags);
      if (!targetEventId) return;
      await emitAndWake(
        {
          type: "reaction",
          protocol: "nip17",
          chatId,
          nostrEventId: rumor.id,
          senderPubkey: rumor.pubkey,
          fromMe,
          timestamp,
          targetEventId,
          emoji: rumor.content || "+",
        },
        { wake: false }
      );
      return;
    }

    if (rumor.kind === 5) {
      const targetEventId = extractReplyTo(rumor.tags);
      if (!targetEventId) return;
      await emitAndWake(
        {
          type: "delete",
          protocol: "nip17",
          chatId,
          nostrEventId: rumor.id,
          senderPubkey: rumor.pubkey,
          fromMe,
          timestamp,
          targetEventId,
        },
        { wake: false }
      );
    }
  }

  async function handleIncomingNip04(event) {
    if (!signer || !store.state.auth?.pubkey) return;
    if (!event || event.kind !== 4 || !verifyEvent(event)) return;
    if (store.hasNostrEvent(event.id)) return;

    const myPubkey = store.state.auth.pubkey;
    const recipientTag = (event.tags ?? []).find((t) => Array.isArray(t) && t[0] === "p" && t[1]);
    const recipient = recipientTag ? normalizePubkey(recipientTag[1]) : null;
    const fromMe = event.pubkey === myPubkey;
    const peer = fromMe ? recipient : event.pubkey;
    if (!peer) return;

    let plaintext;
    try {
      plaintext = await signer.nip04Decrypt(peer, event.content);
    } catch {
      return;
    }

    const chatId = chatIdForDm(peer);
    ensureContact(peer);
    await store.saveState();

    const replyTo = extractReplyTo(event.tags);
    const customEmojis = extractCustomEmojis(event.tags);
    await emitAndWake(
      {
        type: "message",
        protocol: "nip04",
        chatId,
        nostrEventId: event.id,
        senderPubkey: event.pubkey,
        fromMe,
        timestamp: (event.created_at ?? Math.floor(Date.now() / 1000)) * 1000,
        text: plaintext,
        ...(replyTo ? { replyTo } : {}),
        ...(customEmojis.length > 0 ? { customEmojis } : {}),
      },
      { wake: !fromMe }
    );
  }

  async function handleIncomingNip29(event, relayUrl, groupId) {
    if (!event || !verifyEvent(event)) return;
    if (store.hasNostrEvent(event.id)) return;

    const myPubkey = store.state.auth?.pubkey ?? null;
    const chatId = chatIdForNip29(relayUrl, groupId);
    const fromMe = Boolean(myPubkey && event.pubkey === myPubkey);
    const timestamp = (event.created_at ?? Math.floor(Date.now() / 1000)) * 1000;

    if (event.kind === 9) {
      const replyTo = extractReplyTo(event.tags);
      const customEmojis = extractCustomEmojis(event.tags);
      await emitAndWake(
        {
          type: "message",
          protocol: "nip29",
          chatId,
          nostrEventId: event.id,
          senderPubkey: event.pubkey,
          fromMe,
          timestamp,
          text: event.content ?? "",
          ...(replyTo ? { replyTo } : {}),
          ...(customEmojis.length > 0 ? { customEmojis } : {}),
        },
        { wake: !fromMe }
      );
    } else if (event.kind === 7) {
      const targetEventId = extractReplyTo(event.tags);
      if (!targetEventId) return;
      await emitAndWake({
        type: "reaction",
        protocol: "nip29",
        chatId,
        nostrEventId: event.id,
        senderPubkey: event.pubkey,
        fromMe,
        timestamp,
        targetEventId,
        emoji: event.content || "+",
      });
    } else if (event.kind === 5) {
      const targetEventId = extractReplyTo(event.tags);
      if (!targetEventId) return;
      await emitAndWake({
        type: "delete",
        protocol: "nip29",
        chatId,
        nostrEventId: event.id,
        senderPubkey: event.pubkey,
        fromMe,
        timestamp,
        targetEventId,
      });
    }
  }

  function subscribeNip29Group(group) {
    if (!group?.chatId || !group?.relay || !group?.groupId) return;
    const existing = nip29Subs.get(group.chatId);
    if (existing) existing.close();
    const sub = pool.subscribe(
      [group.relay],
      [{ kinds: [9, 7, 5], "#h": [group.groupId] }],
      {
        onEvent: (event, relayUrl) => {
          handleIncomingNip29(event, relayUrl || group.relay, group.groupId).catch(() => {});
        },
      }
    );
    nip29Subs.set(group.chatId, sub);
  }

  function startAccountSubscriptions() {
    stopSubscriptions();
    const pubkey = store.state.auth?.pubkey;
    if (!pubkey || !signer) return;
    const relays = store.state.relays ?? [];
    if (relays.length > 0) {
      accountSub = pool.subscribe(
        relays,
        [
          { kinds: [1059], "#p": [pubkey] },
          { kinds: [4], "#p": [pubkey] },
          { kinds: [4], authors: [pubkey] },
          { kinds: [0, 3, 10050, 10002, 10063], authors: [pubkey] },
        ],
        {
          onEvent: (event) => {
            if (event.kind === 1059) {
              handleIncomingGiftWrap(event).catch(() => {});
            } else if (event.kind === 4) {
              handleIncomingNip04(event).catch(() => {});
            } else {
              handleIncomingMetadataEvent(event).catch(() => {});
            }
          },
        }
      );
    }
    for (const group of Object.values(store.state.nip29Groups ?? {})) {
      subscribeNip29Group(group);
    }
  }

  async function hydrateFromStoredAuth() {
    const auth = store.state.auth;
    if (!auth) return;
    try {
      if (auth.mode === "local" && auth.secretKeyHex) {
        signer = new LocalSigner(auth.secretKeyHex);
        startAccountSubscriptions();
      } else if (auth.mode === "nip46" && auth.clientSecretKeyHex && auth.remoteSignerPubkey) {
        signer = new Nip46Signer({
          pool,
          clientSecretKeyHex: auth.clientSecretKeyHex,
          remoteSignerPubkey: auth.remoteSignerPubkey,
          relays: auth.bunkerRelays ?? store.state.relays,
          secret: auth.bunkerSecret ?? null,
          userPubkey: auth.pubkey ?? null,
        });
        signer.startListening();
        startAccountSubscriptions();
      }
    } catch (err) {
      lastError = err?.message ?? String(err);
    }
  }

  async function lookupDmRelays(pubkey) {
    if (store.state.dmRelays[pubkey]?.length > 0) {
      return store.state.dmRelays[pubkey];
    }
    const events = await pool.queryOnce(store.state.relays, [{ kinds: [10050], authors: [pubkey], limit: 1 }], {
      timeoutMs: 1200,
    });
    for (const ev of events) {
      await handleIncomingMetadataEvent(ev);
    }
    return store.state.dmRelays[pubkey] ?? [];
  }

  function relaysForRecipient(pubkey) {
    const dm = store.state.dmRelays[pubkey];
    if (dm && dm.length > 0) return dm;
    return store.state.relays;
  }

  function buildChatsList() {
    const chats = [];
    const seen = new Set();

    // 1. 1:1 DM contacts (from kind 3 + DM peers)
    for (const contact of Object.values(store.state.contacts ?? {})) {
      const chatId = chatIdForDm(contact.pubkey);
      if (seen.has(chatId)) continue;
      seen.add(chatId);
      const profile = store.state.profiles[contact.pubkey] ?? {};
      chats.push({
        chatId,
        kind: "dm",
        pubkey: contact.pubkey,
        npub: contact.npub ?? nip19.npubEncode(contact.pubkey),
        name: contact.petname || profile.displayName || profile.name || null,
        displayName: profile.displayName ?? null,
        picture: profile.picture ?? null,
        nip05: profile.nip05 ?? null,
        dmRelays: store.state.dmRelays[contact.pubkey] ?? [],
      });
    }

    // 2. NIP-17 private group DMs
    for (const group of Object.values(store.state.privateGroups ?? {})) {
      if (seen.has(group.chatId)) continue;
      seen.add(group.chatId);
      chats.push({
        chatId: group.chatId,
        kind: "group",
        participants: group.participants ?? [],
        subject: group.subject ?? null,
        updatedAt: group.updatedAt ?? null,
      });
    }

    // 3. Joined NIP-29 relay-hosted groups
    for (const group of Object.values(store.state.nip29Groups ?? {})) {
      if (seen.has(group.chatId)) continue;
      seen.add(group.chatId);
      chats.push({
        chatId: group.chatId,
        kind: "nip29",
        relay: group.relay,
        relayHost: group.relayHost,
        groupId: group.groupId,
        name: group.name ?? group.groupId,
        about: group.about ?? null,
        picture: group.picture ?? null,
        joinedAt: group.joinedAt ?? null,
      });
    }

    return chats;
  }

  function requireConnectedSigner(res) {
    if (!signer || !store.state.auth?.pubkey) {
      sendJson(res, 409, { error: "Nostr account is not connected" });
      return false;
    }
    return true;
  }

  async function handleRequest(req, res) {
    const url = new URL(req.url ?? "/", `http://${req.headers.host ?? "127.0.0.1"}`);
    const pathname = url.pathname;
    const method = req.method ?? "GET";

    if (method === "GET" && pathname === "/health") {
      return sendJson(res, 200, { ok: true, ...authStatus() });
    }

    if (!pathname.startsWith("/nostr/")) {
      return sendJson(res, 404, { error: "not_found" });
    }

    const auth = verifyAuthorization(req.headers.authorization, { strutApiKey, relayToken });
    if (!auth) {
      return sendJson(res, 401, { error: "unauthorized" });
    }

    try {
      // --- Auth & config ---
      if (method === "POST" && pathname === "/nostr/auth/key") {
        const body = await readJsonBody(req);
        const resolved = resolveLocalKey({
          nsec: body.nsec ?? null,
          hex: body.hex ?? null,
          mnemonic: body.mnemonic ?? null,
          generate: Boolean(body.generate),
        });
        signer?.close();
        pendingQrSigner?.close();
        pendingQrSigner = null;
        lastError = null;

        signer = new LocalSigner(resolved.secretKeyHex);
        store.state.auth = signer.serialize();
        await store.saveState();
        startAccountSubscriptions();
        const status = authStatus();
        broadcast({ type: "status", ...status });
        return sendJson(res, 200, {
          connected: true,
          pubkey: resolved.pubkey,
          npub: resolved.npub,
          mode: "local",
        });
      }

      if (method === "POST" && pathname === "/nostr/auth/bunker") {
        const body = await readJsonBody(req);
        if (body.uri) {
          const parsed = parseBunkerUri(body.uri);
          signer?.close();
          pendingQrSigner?.close();
          pendingQrSigner = null;
          lastError = null;

          const clientSkHex = bytesToHex(generateSecretKey());
          const nip46 = new Nip46Signer({
            pool,
            clientSecretKeyHex: clientSkHex,
            remoteSignerPubkey: parsed.remoteSignerPubkey,
            relays: parsed.relays,
            secret: parsed.secret,
          });
          const { pubkey, npub } = await nip46.connect();
          signer = nip46;
          store.state.auth = signer.serialize();
          store.state.relays = [...new Set([...store.state.relays, ...parsed.relays])];
          await store.saveState();
          startAccountSubscriptions();
          const status = authStatus();
          broadcast({ type: "status", ...status });
          return sendJson(res, 200, {
            connected: true,
            pubkey,
            npub,
            mode: "nip46",
          });
        }

        if (body.startQr) {
          pendingQrSigner?.close();
          lastError = null;
          const clientSk = generateSecretKey();
          const clientSkHex = bytesToHex(clientSk);
          const clientPubkey = getPublicKey(clientSk);
          const secret = randomBytes(16).toString("hex");
          const relays = (Array.isArray(body.relays) && body.relays.length > 0 ? body.relays : store.state.relays)
            .map(normalizeRelayUrl)
            .filter(Boolean);
          if (relays.length === 0) {
            return sendJson(res, 400, { error: "At least one relay is required for NIP-46 QR sign-in" });
          }

          const qrSigner = new Nip46Signer({
            pool,
            clientSecretKeyHex: clientSkHex,
            relays,
            secret,
          });
          pendingQrSigner = qrSigner;
          qrSigner.startListening({
            onQrConnect: async () => {
              if (pendingQrSigner !== qrSigner) return;
              signer?.close();
              signer = qrSigner;
              pendingQrSigner = null;
              store.state.auth = signer.serialize();
              store.state.relays = [...new Set([...store.state.relays, ...relays])];
              await store.saveState();
              startAccountSubscriptions();
              broadcast({ type: "status", ...authStatus() });
            },
          });

          const nostrConnectUri = buildNostrConnectUri({
            clientPubkey,
            relays,
            secret,
            name: typeof body.name === "string" && body.name.trim() ? body.name.trim() : "Peel",
          });
          return sendJson(res, 200, {
            connected: false,
            nostrConnectUri,
            mode: "nip46",
          });
        }

        return sendJson(res, 400, { error: "Provide uri or startQr: true" });
      }

      if (method === "GET" && pathname === "/nostr/auth/status") {
        return sendJson(res, 200, authStatus());
      }

      if (method === "POST" && pathname === "/nostr/auth/logout") {
        stopSubscriptions();
        signer?.close();
        signer = null;
        pendingQrSigner?.close();
        pendingQrSigner = null;
        lastError = null;
        await store.clearAccountState();
        const status = authStatus();
        broadcast({ type: "status", ...status });
        return sendJson(res, 200, { ok: true, connected: false });
      }

      if (method === "PUT" && pathname === "/nostr/config") {
        const body = await readJsonBody(req);
        if (Array.isArray(body.relays)) {
          const normalized = [...new Set(body.relays.map(normalizeRelayUrl).filter(Boolean))];
          store.state.relays = normalized;
        }
        if (Array.isArray(body.blossomServers)) {
          const normalized = [
            ...new Set(
              body.blossomServers
                .map((s) => (typeof s === "string" ? s.trim().replace(/\/+$/, "") : ""))
                .filter((s) => /^https?:\/\//i.test(s))
            ),
          ];
          store.state.blossomServers = normalized;
        }
        await store.saveState();
        if (signer && store.state.auth?.pubkey) {
          startAccountSubscriptions();
        }
        return sendJson(res, 200, {
          relays: [...store.state.relays],
          blossomServers: [...store.state.blossomServers],
        });
      }

      // --- Chats & events ---
      if (method === "GET" && pathname === "/nostr/chats") {
        return sendJson(res, 200, { chats: buildChatsList() });
      }

      if (method === "GET" && pathname === "/nostr/events") {
        const after = url.searchParams.get("after") ?? "0";
        const limit = url.searchParams.get("limit") ?? "200";
        return sendJson(res, 200, store.listAfter(after, limit));
      }

      // --- NIP-29 relay groups ---
      if (method === "GET" && pathname === "/nostr/groups/nip29") {
        const relayParam = url.searchParams.get("relay");
        const relayUrl = normalizeRelayUrl(relayParam);
        if (!relayUrl) {
          return sendJson(res, 400, { error: "Missing or invalid relay query parameter" });
        }
        const relayHost = normalizeRelayHost(relayUrl);
        const events = await pool.queryOnce([relayUrl], [{ kinds: [39000], limit: 100 }], { timeoutMs: 4000 });
        const byId = new Map();
        for (const ev of events) {
          const dTag = (ev.tags ?? []).find((t) => Array.isArray(t) && t[0] === "d" && t[1]);
          const groupId = dTag?.[1]?.trim();
          if (!groupId || groupId.includes("/")) continue;
          const prev = byId.get(groupId);
          if (prev && (prev._createdAt ?? 0) > (ev.created_at ?? 0)) continue;
          const getTag = (k) => (ev.tags ?? []).find((t) => Array.isArray(t) && t[0] === k)?.[1] ?? null;
          const hasFlag = (k) => (ev.tags ?? []).some((t) => Array.isArray(t) && t[0] === k);
          byId.set(groupId, {
            chatId: chatIdForNip29(relayUrl, groupId),
            groupId,
            relay: relayUrl,
            relayHost,
            name: getTag("name") ?? groupId,
            about: getTag("about"),
            picture: getTag("picture"),
            private: hasFlag("private"),
            closed: hasFlag("closed"),
            _createdAt: ev.created_at ?? 0,
          });
        }
        const groups = [...byId.values()].map(({ _createdAt, ...g }) => g);
        return sendJson(res, 200, { relay: relayUrl, relayHost, groups });
      }

      if (method === "POST" && pathname === "/nostr/groups/nip29/join") {
        if (!requireConnectedSigner(res)) return;
        const body = await readJsonBody(req);
        const relayUrl = normalizeRelayUrl(body.relay);
        const groupId = typeof body.groupId === "string" ? body.groupId.trim() : "";
        if (!relayUrl || !groupId || groupId.includes("/")) {
          return sendJson(res, 400, { error: "Invalid relay or groupId" });
        }
        const relayHost = normalizeRelayHost(relayUrl);
        const chatId = chatIdForNip29(relayUrl, groupId);
        const tags = [["h", groupId]];
        if (typeof body.inviteCode === "string" && body.inviteCode.trim()) {
          tags.push(["code", body.inviteCode.trim()]);
        }
        const joinEvent = await signer.signEvent({
          kind: 9021,
          created_at: Math.floor(Date.now() / 1000),
          tags,
          content: "",
        });
        await pool.publish([relayUrl], joinEvent);

        // Fetch metadata for display name if available.
        let name = typeof body.name === "string" && body.name.trim() ? body.name.trim() : groupId;
        let about = null;
        let picture = null;
        const metaEvents = await pool.queryOnce([relayUrl], [{ kinds: [39000], "#d": [groupId], limit: 1 }], {
          timeoutMs: 1500,
        });
        if (metaEvents.length > 0) {
          const ev = metaEvents[0];
          const getTag = (k) => (ev.tags ?? []).find((t) => Array.isArray(t) && t[0] === k)?.[1] ?? null;
          name = getTag("name") ?? name;
          about = getTag("about");
          picture = getTag("picture");
        }

        const group = {
          chatId,
          relay: relayUrl,
          relayHost,
          groupId,
          name,
          about,
          picture,
          joinedAt: Date.now(),
        };
        store.state.nip29Groups[chatId] = group;
        await store.saveState();
        subscribeNip29Group(group);

        return sendJson(res, 200, { ok: true, chatId, group, eventId: joinEvent.id });
      }

      if (method === "POST" && pathname === "/nostr/groups/nip29/leave") {
        if (!requireConnectedSigner(res)) return;
        const body = await readJsonBody(req);
        let chatId = typeof body.chatId === "string" ? body.chatId.trim() : null;
        let group = chatId ? store.state.nip29Groups[chatId] : null;
        if (!group && body.relay && body.groupId) {
          chatId = chatIdForNip29(body.relay, body.groupId);
          group = store.state.nip29Groups[chatId] ?? {
            chatId,
            relay: normalizeRelayUrl(body.relay),
            relayHost: normalizeRelayHost(body.relay),
            groupId: String(body.groupId).trim(),
          };
        }
        if (!group || !group.relay || !group.groupId) {
          return sendJson(res, 404, { error: "NIP-29 group not found" });
        }

        const leaveEvent = await signer.signEvent({
          kind: 9022,
          created_at: Math.floor(Date.now() / 1000),
          tags: [["h", group.groupId]],
          content: "",
        });
        await pool.publish([group.relay], leaveEvent);

        const sub = nip29Subs.get(chatId);
        if (sub) {
          sub.close();
          nip29Subs.delete(chatId);
        }
        delete store.state.nip29Groups[chatId];
        await store.saveState();
        return sendJson(res, 200, { ok: true, chatId, eventId: leaveEvent.id });
      }

      // --- Send message (NIP-17, optional NIP-04 fallback, NIP-29) ---
      if (method === "POST" && pathname === "/nostr/send") {
        if (!requireConnectedSigner(res)) return;
        const body = await readJsonBody(req);
        const myPubkey = store.state.auth.pubkey;
        const text = typeof body.text === "string" ? body.text : "";
        const replyTo = typeof body.replyTo === "string" && body.replyTo.trim() ? body.replyTo.trim() : null;
        const attachments = Array.isArray(body.attachments) ? body.attachments : [];
        const customEmojis = Array.isArray(body.customEmojis) ? body.customEmojis : [];

        if (!text && attachments.length === 0) {
          return sendJson(res, 400, { error: "Message must include text or attachments" });
        }

        let chatId = typeof body.chatId === "string" ? body.chatId.trim() : null;
        let parsed = chatId ? parseChatId(chatId) : null;

        // Allow starting a NIP-17 private group DM by passing `participants` without a precomputed chatId.
        if (!parsed && Array.isArray(body.participants) && body.participants.length >= 2) {
          const allParticipants = [...new Set([myPubkey, ...body.participants.map(normalizePubkey).filter(Boolean)])].sort();
          if (allParticipants.length >= 3) {
            chatId = chatIdForPrivateGroup(allParticipants);
            parsed = parseChatId(chatId);
            store.state.privateGroups[chatId] = {
              chatId,
              participants: allParticipants,
              subject: typeof body.subject === "string" ? body.subject : (store.state.privateGroups[chatId]?.subject ?? null),
              updatedAt: Date.now(),
            };
            await store.saveState();
          } else if (allParticipants.length === 2) {
            const peer = allParticipants.find((p) => p !== myPubkey);
            chatId = chatIdForDm(peer);
            parsed = parseChatId(chatId);
          }
        }

        if (!parsed) {
          return sendJson(res, 400, { error: "Invalid or missing chatId" });
        }

        // Branch A: NIP-29 relay-hosted group (kind 9)
        if (parsed.kind === "nip29") {
          const group = store.state.nip29Groups[chatId];
          if (!group) {
            return sendJson(res, 404, { error: "Not joined to NIP-29 group" });
          }
          const tags = [["h", group.groupId]];
          if (replyTo) tags.push(["e", replyTo, "", "reply"]);
          for (const em of customEmojis) {
            if (em?.shortcode && em?.url) tags.push(["emoji", String(em.shortcode), String(em.url)]);
          }
          let content = text;
          const resolvedAtts = [];
          for (const attRef of attachments) {
            const attId = typeof attRef === "string" ? attRef : attRef?.id;
            const meta = attId ? await store.getAttachmentMeta(attId) : null;
            if (meta?.url) {
              resolvedAtts.push({
                id: meta.id,
                url: meta.url,
                mimeType: meta.mimeType,
                size: meta.size,
                sha256: meta.sha256,
                ...(meta.filename ? { filename: meta.filename } : {}),
              });
              content = content ? `${content}\n${meta.url}` : meta.url;
            }
          }
          const event = await signer.signEvent({
            kind: 9,
            created_at: Math.floor(Date.now() / 1000),
            tags,
            content,
          });
          await pool.publish([group.relay], event);
          const record = await emitAndWake({
            type: "message",
            protocol: "nip29",
            chatId,
            nostrEventId: event.id,
            senderPubkey: myPubkey,
            fromMe: true,
            timestamp: event.created_at * 1000,
            text: content,
            ...(replyTo ? { replyTo } : {}),
            ...(customEmojis.length > 0 ? { customEmojis } : {}),
            ...(resolvedAtts.length > 0 ? { attachments: resolvedAtts } : {}),
          });
          return sendJson(res, 200, {
            ok: true,
            eventId: event.id,
            chatId,
            protocol: "nip29",
            seq: record?.seq ?? store.lastSeq(),
          });
        }

        // Branch B: 1:1 DM or NIP-17 private group DM
        let recipients = [];
        let subject = typeof body.subject === "string" ? body.subject : null;
        if (parsed.kind === "dm") {
          recipients = [parsed.pubkey];
          ensureContact(parsed.pubkey);
          await store.saveState();
        } else if (parsed.kind === "group") {
          let group = store.state.privateGroups[chatId];
          if (!group && Array.isArray(body.participants)) {
            const all = [...new Set([myPubkey, ...body.participants.map(normalizePubkey).filter(Boolean)])].sort();
            if (chatIdForPrivateGroup(all) === chatId) {
              group = { chatId, participants: all, subject, updatedAt: Date.now() };
              store.state.privateGroups[chatId] = group;
              await store.saveState();
            }
          }
          if (!group) {
            return sendJson(res, 404, { error: "Unknown private group; provide participants" });
          }
          if (subject && subject !== group.subject) {
            group.subject = subject;
            await store.saveState();
          } else {
            subject = group.subject ?? null;
          }
          recipients = group.participants.filter((p) => p !== myPubkey);
        }

        // Optional legacy NIP-04 fallback for 1:1 DM when contact has no NIP-17 DM relays
        if (parsed.kind === "dm" && body.legacyNip04Fallback === true && attachments.length === 0) {
          const peerDmRelays = await lookupDmRelays(parsed.pubkey);
          if (peerDmRelays.length === 0) {
            const ciphertext = await signer.nip04Encrypt(parsed.pubkey, text);
            const tags = [["p", parsed.pubkey]];
            if (replyTo) tags.push(["e", replyTo, "", "reply"]);
            for (const em of customEmojis) {
              if (em?.shortcode && em?.url) tags.push(["emoji", String(em.shortcode), String(em.url)]);
            }
            const nip04Event = await signer.signEvent({
              kind: 4,
              created_at: Math.floor(Date.now() / 1000),
              tags,
              content: ciphertext,
            });
            await pool.publish(store.state.relays, nip04Event);
            const record = await emitAndWake({
              type: "message",
              protocol: "nip04",
              chatId,
              nostrEventId: nip04Event.id,
              senderPubkey: myPubkey,
              fromMe: true,
              timestamp: nip04Event.created_at * 1000,
              text,
              ...(replyTo ? { replyTo } : {}),
              ...(customEmojis.length > 0 ? { customEmojis } : {}),
            });
            return sendJson(res, 200, {
              ok: true,
              eventId: nip04Event.id,
              chatId,
              protocol: "nip04",
              seq: record?.seq ?? store.lastSeq(),
            });
          }
        }

        // Default: NIP-17 (kind 14 text and/or kind 15 encrypted media)
        const baseTags = recipients.map((p) => ["p", p]);
        if (replyTo) baseTags.push(["e", replyTo, "", "reply"]);
        if (subject) baseTags.push(["subject", subject]);
        for (const em of customEmojis) {
          if (em?.shortcode && em?.url) baseTags.push(["emoji", String(em.shortcode), String(em.url)]);
        }

        const nowSec = Math.floor(Date.now() / 1000);
        const rumorsToSend = [];

        if (text) {
          rumorsToSend.push({
            kind: 14,
            created_at: nowSec,
            tags: baseTags,
            content: text,
            _recordExtras: {
              text,
              ...(replyTo ? { replyTo } : {}),
              ...(customEmojis.length > 0 ? { customEmojis } : {}),
            },
          });
        }

        for (const attRef of attachments) {
          const attId = typeof attRef === "string" ? attRef : attRef?.id;
          const meta = attId ? await store.getAttachmentMeta(attId) : null;
          const urlVal = meta?.url ?? attRef?.url;
          if (!urlVal) {
            return sendJson(res, 400, { error: `Unknown attachment: ${attId}` });
          }
          const tags = [...recipients.map((p) => ["p", p])];
          if (replyTo) tags.push(["e", replyTo, "", "reply"]);
          if (subject) tags.push(["subject", subject]);
          tags.push(["file-type", meta?.mimeType ?? attRef?.mimeType ?? "application/octet-stream"]);
          tags.push(["encryption-algorithm", "aes-gcm"]);
          if (meta?.encryptionKey ?? attRef?.encryptionKey) {
            tags.push(["decryption-key", meta?.encryptionKey ?? attRef.encryptionKey]);
          }
          if (meta?.nonce ?? attRef?.nonce) {
            tags.push(["decryption-nonce", meta?.nonce ?? attRef.nonce]);
          }
          if (meta?.encryptedSha256 ?? attRef?.encryptedSha256) {
            tags.push(["x", meta?.encryptedSha256 ?? attRef.encryptedSha256]);
          }
          if (meta?.sha256 ?? attRef?.sha256) {
            tags.push(["ox", meta?.sha256 ?? attRef.sha256]);
          }
          if ((meta?.size ?? attRef?.size) != null) {
            tags.push(["size", String(meta?.size ?? attRef.size)]);
          }
          if (meta?.filename ?? attRef?.filename) {
            tags.push(["filename", meta?.filename ?? attRef.filename]);
          }
          rumorsToSend.push({
            kind: 15,
            created_at: nowSec,
            tags,
            content: urlVal,
            _recordExtras: {
              text: "",
              ...(replyTo ? { replyTo } : {}),
              attachments: [
                {
                  id: meta?.id ?? attId,
                  url: urlVal,
                  mimeType: meta?.mimeType ?? attRef?.mimeType ?? "application/octet-stream",
                  ...(meta?.size != null ? { size: meta.size } : {}),
                  ...(meta?.sha256 ? { sha256: meta.sha256 } : {}),
                  ...(meta?.filename ? { filename: meta.filename } : {}),
                },
              ],
            },
          });
        }

        let lastEventId = null;
        let lastSeq = store.lastSeq();
        const wrapTargets = [...new Set([...recipients, myPubkey])];

        for (const item of rumorsToSend) {
          let rumorId = null;
          for (const targetPubkey of wrapTargets) {
            const { rumor, giftWrap } = await wrapNip17Rumor(signer, targetPubkey, item);
            rumorId = rumor.id;
            const targetRelays = targetPubkey === myPubkey ? store.state.relays : relaysForRecipient(targetPubkey);
            await pool.publish(targetRelays, giftWrap);
          }
          lastEventId = rumorId;
          const record = await emitAndWake({
            type: "message",
            protocol: "nip17",
            chatId,
            nostrEventId: rumorId,
            senderPubkey: myPubkey,
            fromMe: true,
            timestamp: item.created_at * 1000,
            ...item._recordExtras,
          });
          if (record) lastSeq = record.seq;
        }

        return sendJson(res, 200, {
          ok: true,
          eventId: lastEventId,
          chatId,
          protocol: "nip17",
          seq: lastSeq,
        });
      }

      // --- NIP-25 Reaction ---
      if (method === "POST" && pathname === "/nostr/react") {
        if (!requireConnectedSigner(res)) return;
        const body = await readJsonBody(req);
        const myPubkey = store.state.auth.pubkey;
        const parsed = parseChatId(body.chatId);
        const targetEventId = typeof body.targetEventId === "string" ? body.targetEventId.trim() : "";
        const emoji = typeof body.emoji === "string" && body.emoji ? body.emoji : "+";
        if (!parsed || !targetEventId) {
          return sendJson(res, 400, { error: "Invalid chatId or targetEventId" });
        }

        if (parsed.kind === "nip29") {
          const group = store.state.nip29Groups[body.chatId];
          if (!group) return sendJson(res, 404, { error: "Not joined to NIP-29 group" });
          const tags = [
            ["h", group.groupId],
            ["e", targetEventId],
          ];
          if (body.targetPubkey) {
            const pk = normalizePubkey(body.targetPubkey);
            if (pk) tags.push(["p", pk]);
          }
          const event = await signer.signEvent({
            kind: 7,
            created_at: Math.floor(Date.now() / 1000),
            tags,
            content: emoji,
          });
          await pool.publish([group.relay], event);
          const record = await emitAndWake({
            type: "reaction",
            protocol: "nip29",
            chatId: body.chatId,
            nostrEventId: event.id,
            senderPubkey: myPubkey,
            fromMe: true,
            timestamp: event.created_at * 1000,
            targetEventId,
            emoji,
          });
          return sendJson(res, 200, { ok: true, eventId: event.id, seq: record?.seq ?? store.lastSeq() });
        }

        const recipients =
          parsed.kind === "dm"
            ? [parsed.pubkey]
            : (store.state.privateGroups[body.chatId]?.participants ?? []).filter((p) => p !== myPubkey);
        if (recipients.length === 0) {
          return sendJson(res, 404, { error: "Unknown chat recipients" });
        }
        const tags = [...recipients.map((p) => ["p", p]), ["e", targetEventId]];
        const rumorTemplate = {
          kind: 7,
          created_at: Math.floor(Date.now() / 1000),
          tags,
          content: emoji,
        };
        let rumorId = null;
        for (const targetPubkey of [...new Set([...recipients, myPubkey])]) {
          const { rumor, giftWrap } = await wrapNip17Rumor(signer, targetPubkey, rumorTemplate);
          rumorId = rumor.id;
          const targetRelays = targetPubkey === myPubkey ? store.state.relays : relaysForRecipient(targetPubkey);
          await pool.publish(targetRelays, giftWrap);
        }
        const record = await emitAndWake({
          type: "reaction",
          protocol: "nip17",
          chatId: body.chatId,
          nostrEventId: rumorId,
          senderPubkey: myPubkey,
          fromMe: true,
          timestamp: rumorTemplate.created_at * 1000,
          targetEventId,
          emoji,
        });
        return sendJson(res, 200, { ok: true, eventId: rumorId, seq: record?.seq ?? store.lastSeq() });
      }

      // --- NIP-09 Delete ---
      if (method === "POST" && pathname === "/nostr/delete") {
        if (!requireConnectedSigner(res)) return;
        const body = await readJsonBody(req);
        const myPubkey = store.state.auth.pubkey;
        const parsed = parseChatId(body.chatId);
        const targetEventId = typeof body.targetEventId === "string" ? body.targetEventId.trim() : "";
        if (!parsed || !targetEventId) {
          return sendJson(res, 400, { error: "Invalid chatId or targetEventId" });
        }

        if (parsed.kind === "nip29") {
          const group = store.state.nip29Groups[body.chatId];
          if (!group) return sendJson(res, 404, { error: "Not joined to NIP-29 group" });
          const event = await signer.signEvent({
            kind: 5,
            created_at: Math.floor(Date.now() / 1000),
            tags: [
              ["h", group.groupId],
              ["e", targetEventId],
            ],
            content: "",
          });
          await pool.publish([group.relay], event);
          const record = await emitAndWake({
            type: "delete",
            protocol: "nip29",
            chatId: body.chatId,
            nostrEventId: event.id,
            senderPubkey: myPubkey,
            fromMe: true,
            timestamp: event.created_at * 1000,
            targetEventId,
          });
          return sendJson(res, 200, { ok: true, eventId: event.id, seq: record?.seq ?? store.lastSeq() });
        }

        const recipients =
          parsed.kind === "dm"
            ? [parsed.pubkey]
            : (store.state.privateGroups[body.chatId]?.participants ?? []).filter((p) => p !== myPubkey);
        if (recipients.length === 0) {
          return sendJson(res, 404, { error: "Unknown chat recipients" });
        }
        const tags = [...recipients.map((p) => ["p", p]), ["e", targetEventId]];
        const rumorTemplate = {
          kind: 5,
          created_at: Math.floor(Date.now() / 1000),
          tags,
          content: "",
        };
        let rumorId = null;
        for (const targetPubkey of [...new Set([...recipients, myPubkey])]) {
          const { rumor, giftWrap } = await wrapNip17Rumor(signer, targetPubkey, rumorTemplate);
          rumorId = rumor.id;
          const targetRelays = targetPubkey === myPubkey ? store.state.relays : relaysForRecipient(targetPubkey);
          await pool.publish(targetRelays, giftWrap);
        }
        const record = await emitAndWake({
          type: "delete",
          protocol: "nip17",
          chatId: body.chatId,
          nostrEventId: rumorId,
          senderPubkey: myPubkey,
          fromMe: true,
          timestamp: rumorTemplate.created_at * 1000,
          targetEventId,
        });
        return sendJson(res, 200, { ok: true, eventId: rumorId, seq: record?.seq ?? store.lastSeq() });
      }

      // --- Media upload (Blossom / NIP-96 + local encrypted cache) ---
      if (method === "POST" && pathname === "/nostr/attachments") {
        if (!requireConnectedSigner(res)) return;
        const mimeType = req.headers["content-type"] || "application/octet-stream";
        const filename = req.headers["x-filename"] ? sanitizeFilename(req.headers["x-filename"]) : null;
        const plaintext = await readRawBody(req, store.maxAttachmentBytes);
        const encrypted = encryptMediaAesGcm(plaintext);

        const uploaded = await uploadEncryptedMedia({
          servers: store.state.blossomServers,
          ciphertext: encrypted.ciphertext,
          encryptedSha256: encrypted.encryptedSha256,
          mimeType,
          signer,
          fetchImpl,
        });

        const meta = await store.putAttachmentBuffer(plaintext, {
          mimeType,
          filename,
          url: uploaded.url,
          encryptionKey: encrypted.encryptionKey,
          nonce: encrypted.nonce,
          encryptedSha256: encrypted.encryptedSha256,
        });

        return sendJson(res, 201, {
          id: meta.id,
          url: meta.url,
          mimeType: meta.mimeType,
          size: meta.size,
          sha256: meta.sha256,
          encryptedSha256: meta.encryptedSha256,
          encryptionKey: meta.encryptionKey,
          nonce: meta.nonce,
          ...(meta.filename ? { filename: meta.filename } : {}),
        });
      }

      // --- Media download (decrypted from local cache or Blossom) ---
      if ((method === "GET" || method === "HEAD") && pathname.startsWith("/nostr/attachments/")) {
        const id = pathname.slice("/nostr/attachments/".length);
        if (!store.validateAttachmentId(id)) {
          return sendJson(res, 400, { error: "Invalid attachment id" });
        }
        const meta = await store.getAttachmentMeta(id);
        if (!meta) {
          return sendJson(res, 404, { error: "Attachment not found" });
        }

        let found = await store.getAttachmentStream(id);
        if (!found && meta.url) {
          const plaintext = await downloadAndDecryptMedia({
            url: meta.url,
            encryptionKey: meta.encryptionKey,
            nonce: meta.nonce,
            encryptedSha256: meta.encryptedSha256,
            fetchImpl,
          });
          await store.putAttachmentBuffer(plaintext, {
            id: meta.id,
            mimeType: meta.mimeType,
            filename: meta.filename,
            url: meta.url,
            encryptionKey: meta.encryptionKey,
            nonce: meta.nonce,
            encryptedSha256: meta.encryptedSha256,
          });
          found = await store.getAttachmentStream(id);
        }
        if (!found) {
          return sendJson(res, 404, { error: "Attachment bytes unavailable" });
        }

        const headers = {
          "content-type": found.meta.mimeType || "application/octet-stream",
          "cache-control": "private, max-age=3600",
        };
        if (typeof found.meta.size === "number") {
          headers["content-length"] = found.meta.size;
        }
        if (found.meta.filename) {
          headers["content-disposition"] = `inline; filename="${sanitizeFilename(found.meta.filename)}"`;
        }
        res.writeHead(200, headers);
        if (method === "HEAD") {
          found.stream.destroy();
          return res.end();
        }
        found.stream.on("error", () => {
          if (!res.headersSent) res.writeHead(500);
          res.end();
        });
        found.stream.pipe(res);
        return;
      }

      return sendJson(res, 404, { error: "not_found" });
    } catch (err) {
      const status = err?.statusCode && Number.isInteger(err.statusCode) ? err.statusCode : 500;
      return sendJson(res, status, { error: err?.message ?? String(err) });
    }
  }

  const server = createServer((req, res) => {
    handleRequest(req, res).catch((err) => {
      if (!res.headersSent) sendJson(res, 500, { error: err?.message ?? "internal_error" });
    });
  });

  server.on("upgrade", (req, socket, head) => {
    const url = new URL(req.url ?? "/", `http://${req.headers.host ?? "127.0.0.1"}`);
    if (url.pathname !== "/nostr/stream") {
      socket.write("HTTP/1.1 404 Not Found\r\nConnection: close\r\n\r\n");
      socket.destroy();
      return;
    }
    const auth = verifyAuthorization(req.headers.authorization, { strutApiKey, relayToken });
    if (!auth) {
      socket.write("HTTP/1.1 401 Unauthorized\r\nConnection: close\r\n\r\n");
      socket.destroy();
      return;
    }

    const ws = upgradeToWebSocket(req, socket, head);
    if (!ws) return;
    clients.add(ws);
    ws.on("close", () => clients.delete(ws));

    ws.sendJson({ type: "status", ...authStatus() });

    const afterParam = url.searchParams.get("after");
    if (afterParam !== null) {
      let cursor = Number(afterParam) || 0;
      while (true) {
        const page = store.listAfter(cursor, 500);
        for (const ev of page.events) {
          ws.sendJson({ type: "event", event: ev });
        }
        cursor = page.nextSeq;
        if (!page.hasMore) break;
      }
    }
  });

  return {
    server,
    store,
    pool,
    async start() {
      await hydrateFromStoredAuth();
      await new Promise((resolve, reject) => {
        server.once("error", reject);
        server.listen(port, host, () => {
          server.off("error", reject);
          resolve();
        });
      });
      const addr = server.address();
      return { host: addr.address, port: addr.port };
    },
    async stop() {
      stopSubscriptions();
      signer?.close();
      signer = null;
      pendingQrSigner?.close();
      pendingQrSigner = null;
      pool.close();
      for (const ws of clients) ws.close(1001, "shutdown");
      clients.clear();
      await new Promise((resolve) => server.close(() => resolve()));
    },
  };
}

// Standalone entrypoint (`node relay.mjs`)
const isMain = process.argv[1] && fileURLToPath(import.meta.url) === process.argv[1];
if (isMain) {
  const host = process.env.NOSTR_RELAY_HOST || "127.0.0.1";
  const port = Number(process.env.NOSTR_RELAY_PORT || 8096);
  const dataDir = process.env.NOSTR_DATA_DIR || "/data/nostr/store";
  const strutApiKey = process.env.STRUT_API_KEY || null;
  const relayToken = process.env.NOSTR_RELAY_TOKEN || null;
  const storageKey = process.env.NOSTR_STORAGE_KEY || null;
  const pushUrl = process.env.NOSTR_PUSH_URL || null;
  const pushToken = process.env.NOSTR_PUSH_TOKEN || null;

  const relay = createNostrRelayServer({
    host,
    port,
    dataDir,
    strutApiKey,
    relayToken,
    storageKey,
    pushUrl,
    pushToken,
  });

  relay
    .start()
    .then((addr) => {
      process.stdout.write(JSON.stringify({ event: "listening", host: addr.host, port: addr.port }) + "\n");
    })
    .catch((err) => {
      process.stderr.write(`nostr-relay failed to start: ${err?.message ?? err}\n`);
      process.exit(1);
    });

  const shutdown = () => {
    relay.stop().finally(() => process.exit(0));
  };
  process.on("SIGTERM", shutdown);
  process.on("SIGINT", shutdown);

  // Mac local NostrSidecar closes stdin when Peel quits so no orphan survives.
  if (process.env.NOSTR_EXIT_ON_STDIN_EOF === "1") {
    process.stdin.resume();
    process.stdin.on("end", shutdown);
    process.stdin.on("close", shutdown);
  }
}
