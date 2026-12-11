import assert from "node:assert/strict";
import { createHash, randomBytes } from "node:crypto";
import { mkdtempSync, readFileSync, rmSync } from "node:fs";
import { createServer } from "node:http";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { after, before, describe, it } from "node:test";

import * as nip04 from "nostr-tools/nip04";
import * as nip06 from "nostr-tools/nip06";
import * as nip19 from "nostr-tools/nip19";
import * as nip44 from "nostr-tools/nip44";
import { finalizeEvent, generateSecretKey, getEventHash, getPublicKey, verifyEvent } from "nostr-tools/pure";
import { bytesToHex } from "nostr-tools/utils";

import { mintPersonToken } from "../auth.mjs";
import { encryptMediaAesGcm } from "../media.mjs";
import { chatIdForDm, chatIdForNip29, chatIdForPrivateGroup } from "../normalize.mjs";
import { createNostrRelayServer } from "../relay.mjs";
import { LocalSigner, wrapNip17Rumor } from "../signer.mjs";
import { upgradeToWebSocket } from "../ws.mjs";

/**
 * In-process mock Nostr WebSocket relay implementing NIP-01 (`EVENT`/`OK`,
 * `REQ`/`EVENT`/`EOSE`/`CLOSE`) with filter matching for kinds, authors,
 * `#p`, `#h`, `#d`.
 */
function createMockNostrRelay() {
  const events = [];
  const clients = new Set();

  function matchesFilter(event, filter) {
    if (!filter || typeof filter !== "object") return true;
    if (Array.isArray(filter.kinds) && !filter.kinds.includes(event.kind)) return false;
    if (Array.isArray(filter.authors) && !filter.authors.includes(event.pubkey)) return false;
    for (const [k, vals] of Object.entries(filter)) {
      if (!k.startsWith("#") || !Array.isArray(vals)) continue;
      const tagName = k.slice(1);
      const tagVals = (event.tags ?? []).filter((t) => Array.isArray(t) && t[0] === tagName).map((t) => t[1]);
      if (!vals.some((v) => tagVals.includes(v))) return false;
    }
    return true;
  }

  function injectEvent(event) {
    if (!events.some((e) => e.id === event.id)) {
      events.push(event);
    }
    for (const client of clients) {
      if (client.ws.closed) continue;
      for (const [subId, filters] of client.subs) {
        if (filters.some((f) => matchesFilter(event, f))) {
          client.ws.sendJson(["EVENT", subId, event]);
        }
      }
    }
  }

  const server = createServer((req, res) => {
    res.writeHead(200, { "content-type": "text/plain" });
    res.end("mock-nostr-relay");
  });

  server.on("upgrade", (req, socket, head) => {
    const ws = upgradeToWebSocket(req, socket, head);
    if (!ws) return;
    const client = { ws, subs: new Map() };
    clients.add(client);
    ws.on("close", () => clients.delete(client));
    ws.on("message", (text) => {
      let msg;
      try {
        msg = JSON.parse(text);
      } catch {
        return;
      }
      if (!Array.isArray(msg) || msg.length < 2) return;
      const [type] = msg;
      if (type === "EVENT" && msg[1]) {
        const ev = msg[1];
        injectEvent(ev);
        ws.sendJson(["OK", ev.id, true, ""]);
      } else if (type === "REQ" && typeof msg[1] === "string") {
        const subId = msg[1];
        const filters = msg.slice(2);
        client.subs.set(subId, filters);
        for (const ev of events) {
          if (filters.some((f) => matchesFilter(ev, f))) {
            ws.sendJson(["EVENT", subId, ev]);
          }
        }
        ws.sendJson(["EOSE", subId]);
      } else if (type === "CLOSE" && typeof msg[1] === "string") {
        client.subs.delete(msg[1]);
      }
    });
  });

  return {
    events,
    injectEvent,
    async start() {
      await new Promise((resolve) => server.listen(0, "127.0.0.1", resolve));
      const { port } = server.address();
      return { port, url: `ws://127.0.0.1:${port}`, host: `127.0.0.1:${port}` };
    },
    async stop() {
      for (const c of clients) c.ws.close(1001, "shutdown");
      clients.clear();
      await new Promise((resolve) => server.close(() => resolve()));
    },
  };
}

/**
 * In-process mock Blossom (BUD-01/BUD-02) server storing uploaded ciphertext blobs.
 */
function createMockBlossomServer() {
  const blobs = new Map(); // sha256 -> { bytes, contentType, authHeader }
  let baseUrl = null;

  const server = createServer(async (req, res) => {
    const url = new URL(req.url ?? "/", "http://127.0.0.1");
    if (req.method === "PUT" && url.pathname === "/upload") {
      const auth = req.headers.authorization || "";
      if (!auth.startsWith("Nostr ")) {
        res.writeHead(401, { "content-type": "application/json" });
        res.end(JSON.stringify({ error: "missing nostr auth" }));
        return;
      }
      const chunks = [];
      for await (const c of req) chunks.push(c);
      const bytes = Buffer.concat(chunks);
      const sha256 = createHash("sha256").update(bytes).digest("hex");
      blobs.set(sha256, { bytes, contentType: req.headers["content-type"] || "application/octet-stream", auth });
      res.writeHead(200, { "content-type": "application/json" });
      res.end(JSON.stringify({ url: `${baseUrl}/${sha256}`, sha256, size: bytes.length }));
      return;
    }
    if (req.method === "GET" && url.pathname.length > 1) {
      const sha256 = url.pathname.slice(1);
      const entry = blobs.get(sha256);
      if (!entry) {
        res.writeHead(404);
        res.end();
        return;
      }
      res.writeHead(200, { "content-type": entry.contentType, "content-length": entry.bytes.length });
      res.end(entry.bytes);
      return;
    }
    res.writeHead(404);
    res.end();
  });

  return {
    blobs,
    async start() {
      await new Promise((resolve) => server.listen(0, "127.0.0.1", resolve));
      const { port } = server.address();
      baseUrl = `http://127.0.0.1:${port}`;
      return { port, url: baseUrl };
    },
    async stop() {
      await new Promise((resolve) => server.close(() => resolve()));
    },
  };
}

/**
 * In-process mock NIP-46 remote signer (bunker) over the mock Nostr relay.
 */
function createMockBunkerSigner(relayUrl, secret = "peel-bunker-secret") {
  const userSk = generateSecretKey();
  const userPubkey = getPublicKey(userSk);
  const ws = new WebSocket(relayUrl);
  const ready = new Promise((resolve) => ws.addEventListener("open", resolve));

  ws.addEventListener("open", () => {
    ws.send(JSON.stringify(["REQ", "bunker_sub", { kinds: [24133], "#p": [userPubkey] }]));
  });

  ws.addEventListener("message", async (evt) => {
    const msg = JSON.parse(String(evt.data));
    if (msg[0] !== "EVENT") return;
    const ev = msg[2];
    if (!ev || ev.kind !== 24133) return;
    const convKey = nip44.v2.utils.getConversationKey(userSk, ev.pubkey);
    let req;
    try {
      req = JSON.parse(nip44.v2.decrypt(ev.content, convKey));
    } catch {
      return;
    }
    let result = null;
    let error = null;
    try {
      if (req.method === "connect") {
        result = "ack";
      } else if (req.method === "get_public_key") {
        result = userPubkey;
      } else if (req.method === "sign_event") {
        const template = JSON.parse(req.params[0]);
        result = JSON.stringify(finalizeEvent(template, userSk));
      } else if (req.method === "nip44_encrypt") {
        const k = nip44.v2.utils.getConversationKey(userSk, req.params[0]);
        result = nip44.v2.encrypt(req.params[1], k);
      } else if (req.method === "nip44_decrypt") {
        const k = nip44.v2.utils.getConversationKey(userSk, req.params[0]);
        result = nip44.v2.decrypt(req.params[1], k);
      } else if (req.method === "nip04_encrypt") {
        result = await nip04.encrypt(userSk, req.params[0], req.params[1]);
      } else if (req.method === "nip04_decrypt") {
        result = await nip04.decrypt(userSk, req.params[0], req.params[1]);
      } else {
        error = `unsupported method: ${req.method}`;
      }
    } catch (err) {
      error = err?.message ?? String(err);
    }

    const resp = finalizeEvent(
      {
        kind: 24133,
        created_at: Math.floor(Date.now() / 1000),
        tags: [["p", ev.pubkey]],
        content: nip44.v2.encrypt(JSON.stringify({ id: req.id, ...(error ? { error } : { result }) }), convKey),
      },
      userSk
    );
    ws.send(JSON.stringify(["EVENT", resp]));
  });

  return {
    userSk,
    userPubkey,
    uri: `bunker://${userPubkey}?relay=${encodeURIComponent(relayUrl)}&secret=${encodeURIComponent(secret)}`,
    ready,
    async sendQrConnectAck(nostrConnectUri) {
      await ready;
      const u = new URL(nostrConnectUri);
      const clientPubkey = u.hostname || u.pathname.replace(/^\/+/, "");
      const qrSecret = u.searchParams.get("secret");
      const convKey = nip44.v2.utils.getConversationKey(userSk, clientPubkey);
      const ackEvent = finalizeEvent(
        {
          kind: 24133,
          created_at: Math.floor(Date.now() / 1000),
          tags: [["p", clientPubkey]],
          content: nip44.v2.encrypt(JSON.stringify({ id: randomBytes(8).toString("hex"), result: qrSecret }), convKey),
        },
        userSk
      );
      ws.send(JSON.stringify(["EVENT", ackEvent]));
    },
    close() {
      try {
        ws.close();
      } catch {}
    },
  };
}

function waitFor(predicate, timeoutMs = 4000) {
  return new Promise((resolve, reject) => {
    const start = Date.now();
    const tick = () => {
      const val = predicate();
      if (val) return resolve(val);
      if (Date.now() - start > timeoutMs) return reject(new Error("Timed out waiting for condition"));
      setTimeout(tick, 25);
    };
    tick();
  });
}

describe("nostr-relay integration against mock Nostr relay & Blossom server", () => {
  let tmpDir;
  let mockRelay;
  let mockRelayInfo;
  let mockBlossom;
  let mockBlossomInfo;
  let pushServer;
  let pushUrl;
  const pushWakes = [];

  const strutApiKey = "test-strut-api-key-0123456789abcdef";
  const relayToken = "test-loopback-token-fedcba9876543210";
  const storageKey = randomBytes(32).toString("hex");
  let validPersonToken;
  let relay;
  let baseUrl;
  let wsBaseUrl;

  before(async () => {
    tmpDir = mkdtempSync(join(tmpdir(), "peel-nostr-test-"));
    validPersonToken = mintPersonToken("alice", strutApiKey);

    mockRelay = createMockNostrRelay();
    mockRelayInfo = await mockRelay.start();

    mockBlossom = createMockBlossomServer();
    mockBlossomInfo = await mockBlossom.start();

    pushServer = createServer(async (req, res) => {
      const chunks = [];
      for await (const c of req) chunks.push(c);
      pushWakes.push({
        auth: req.headers.authorization,
        body: JSON.parse(Buffer.concat(chunks).toString("utf8")),
      });
      res.writeHead(200, { "content-type": "application/json" });
      res.end(JSON.stringify({ ok: true }));
    });
    await new Promise((resolve) => pushServer.listen(0, "127.0.0.1", resolve));
    pushUrl = `http://127.0.0.1:${pushServer.address().port}/wake`;

    relay = createNostrRelayServer({
      host: "127.0.0.1",
      port: 0,
      dataDir: join(tmpDir, "store"),
      strutApiKey,
      relayToken,
      storageKey,
      pushUrl,
      pushToken: "push-secret",
      defaultRelays: [mockRelayInfo.url],
      defaultBlossomServers: [mockBlossomInfo.url],
    });
    const addr = await relay.start();
    baseUrl = `http://127.0.0.1:${addr.port}`;
    wsBaseUrl = `ws://127.0.0.1:${addr.port}`;
  });

  after(async () => {
    await relay.stop();
    await mockRelay.stop();
    await mockBlossom.stop();
    await new Promise((resolve) => pushServer.close(() => resolve()));
    rmSync(tmpDir, { recursive: true, force: true });
  });

  async function api(path, { method = "GET", token = validPersonToken, body = null, headers = {} } = {}) {
    const reqHeaders = { ...headers };
    if (token !== null) reqHeaders["authorization"] = `Bearer ${token}`;
    let payload = undefined;
    if (body !== null && !Buffer.isBuffer(body) && typeof body !== "string") {
      reqHeaders["content-type"] = "application/json";
      payload = JSON.stringify(body);
    } else if (body !== null) {
      payload = body;
    }
    const res = await fetch(`${baseUrl}${path}`, { method, headers: reqHeaders, body: payload });
    const ct = res.headers.get("content-type") || "";
    const data = ct.includes("application/json") ? await res.json() : Buffer.from(await res.arrayBuffer());
    return { status: res.status, headers: res.headers, data };
  }

  it("rejects missing, tampered, and expired tokens on HTTP and WebSocket", async () => {
    const expired = mintPersonToken("alice", strutApiKey, -1000);
    const tampered = `${validPersonToken}x`;

    assert.equal((await api("/nostr/auth/status", { token: null })).status, 401);
    assert.equal((await api("/nostr/auth/status", { token: expired })).status, 401);
    assert.equal((await api("/nostr/auth/status", { token: tampered })).status, 401);

    // Valid person token and loopback token both succeed
    const okPerson = await api("/nostr/auth/status", { token: validPersonToken });
    assert.equal(okPerson.status, 200);
    assert.equal(okPerson.data.connected, false);

    const okLoopback = await api("/nostr/auth/status", { token: relayToken });
    assert.equal(okLoopback.status, 200);

    // WebSocket upgrade without Authorization is rejected
    await assert.rejects(
      () =>
        new Promise((resolve, reject) => {
          const ws = new WebSocket(`${wsBaseUrl}/nostr/stream`);
          ws.addEventListener("open", () => {
            ws.close();
            resolve();
          });
          ws.addEventListener("error", () => reject(new Error("rejected")));
        })
    );
  });

  it("supports local nsec, NIP-06 12-word mnemonic, key generation, config, and logout", async () => {
    // 1. Generate new key
    const gen = await api("/nostr/auth/key", { method: "POST", body: { generate: true } });
    assert.equal(gen.status, 200);
    assert.equal(gen.data.connected, true);
    assert.equal(gen.data.mode, "local");
    assert.match(gen.data.pubkey, /^[0-9a-f]{64}$/);
    assert.match(gen.data.npub, /^npub1/);

    // 2. Import NIP-06 12-word mnemonic
    const words = nip06.generateSeedWords();
    const expectedPk = getPublicKey(nip06.privateKeyFromSeedWords(words));
    const mn = await api("/nostr/auth/key", { method: "POST", body: { mnemonic: words } });
    assert.equal(mn.status, 200);
    assert.equal(mn.data.pubkey, expectedPk);

    // 3. Import explicit nsec
    const sk = generateSecretKey();
    const nsec = nip19.nsecEncode(sk);
    const pk = getPublicKey(sk);
    const imp = await api("/nostr/auth/key", { method: "POST", body: { nsec } });
    assert.equal(imp.status, 200);
    assert.equal(imp.data.pubkey, pk);
    assert.equal(imp.data.npub, nip19.npubEncode(pk));

    // 4. Update config
    const cfg = await api("/nostr/config", {
      method: "PUT",
      body: { relays: [mockRelayInfo.url], blossomServers: [mockBlossomInfo.url] },
    });
    assert.equal(cfg.status, 200);
    assert.deepEqual(cfg.data.relays, [mockRelayInfo.url]);
    assert.deepEqual(cfg.data.blossomServers, [mockBlossomInfo.url]);

    // 5. Logout
    const out = await api("/nostr/auth/logout", { method: "POST" });
    assert.equal(out.status, 200);
    assert.equal(out.data.connected, false);
    const st = await api("/nostr/auth/status");
    assert.equal(st.data.connected, false);
  });

  it("supports NIP-46 Nostr Connect bunker:// URI and QR nostrconnect:// handshake", async () => {
    const bunker = createMockBunkerSigner(mockRelayInfo.url);
    await bunker.ready;
    try {
      // 1. Direct bunker:// connect
      const res = await api("/nostr/auth/bunker", { method: "POST", body: { uri: bunker.uri } });
      assert.equal(res.status, 200);
      assert.equal(res.data.connected, true);
      assert.equal(res.data.mode, "nip46");
      assert.equal(res.data.pubkey, bunker.userPubkey);

      // Send a NIP-17 DM signed through NIP-46 remote signer
      const bobSk = generateSecretKey();
      const bobPk = getPublicKey(bobSk);
      const send = await api("/nostr/send", {
        method: "POST",
        body: { chatId: chatIdForDm(bobPk), text: "Hello via NIP-46 bunker!" },
      });
      assert.equal(send.status, 200);
      assert.equal(send.data.protocol, "nip17");

      // Verify Bob can unwrap the NIP-17 gift wrap from the mock relay
      const wrap = mockRelay.events.find(
        (e) => e.kind === 1059 && e.tags.some((t) => t[0] === "p" && t[1] === bobPk)
      );
      assert.ok(wrap, "Expected NIP-17 gift wrap published for Bob");

      await api("/nostr/auth/logout", { method: "POST" });

      // 2. QR nostrconnect:// handshake
      const qr = await api("/nostr/auth/bunker", {
        method: "POST",
        body: { startQr: true, relays: [mockRelayInfo.url] },
      });
      assert.equal(qr.status, 200);
      assert.equal(qr.data.connected, false);
      assert.match(qr.data.nostrConnectUri, /^nostrconnect:\/\//);

      await bunker.sendQrConnectAck(qr.data.nostrConnectUri);
      await waitFor(async () => false, 1).catch(() => {});
      // Poll /nostr/auth/status until QR handshake completes
      let status;
      for (let i = 0; i < 40; i++) {
        status = (await api("/nostr/auth/status")).data;
        if (status.connected) break;
        await new Promise((r) => setTimeout(r, 50));
      }
      assert.equal(status.connected, true);
      assert.equal(status.mode, "nip46");
      assert.equal(status.pubkey, bunker.userPubkey);
    } finally {
      bunker.close();
      await api("/nostr/auth/logout", { method: "POST" });
    }
  });

  it("handles NIP-17 1:1 & private group DMs, reactions, deletes, NIP-04 read/fallback, WS fan-out, and push wake", async () => {
    const aliceSk = generateSecretKey();
    const alicePk = getPublicKey(aliceSk);
    const bobSk = generateSecretKey();
    const bobPk = getPublicKey(bobSk);
    const carolSk = generateSecretKey();
    const carolPk = getPublicKey(carolSk);
    const bobSigner = new LocalSigner(bytesToHex(bobSk));

    await api("/nostr/auth/key", { method: "POST", body: { nsec: nip19.nsecEncode(aliceSk) } });

    // Open authenticated WebSocket stream
    const wsMessages = [];
    const ws = new WebSocket(`${wsBaseUrl}/nostr/stream?after=0`, {
      headers: { authorization: `Bearer ${validPersonToken}` },
    });
    await new Promise((resolve, reject) => {
      ws.addEventListener("open", resolve);
      ws.addEventListener("error", reject);
    });
    ws.addEventListener("message", (evt) => wsMessages.push(JSON.parse(String(evt.data))));

    try {
      // 1. Incoming NIP-17 1:1 DM from Bob with NIP-30 custom emoji
      const { rumor: bobRumor, giftWrap: bobWrap } = await wrapNip17Rumor(bobSigner, alicePk, {
        kind: 14,
        tags: [
          ["p", alicePk],
          ["emoji", "peel", "https://example.com/peel.png"],
        ],
        content: "Hi Alice :peel:",
      });
      mockRelay.injectEvent(bobWrap);

      const dmMsg = await waitFor(() =>
        wsMessages.find((m) => m.type === "event" && m.event.nostrEventId === bobRumor.id)
      );
      assert.equal(dmMsg.event.chatId, chatIdForDm(bobPk));
      assert.equal(dmMsg.event.protocol, "nip17");
      assert.equal(dmMsg.event.text, "Hi Alice :peel:");
      assert.deepEqual(dmMsg.event.customEmojis, [{ shortcode: "peel", url: "https://example.com/peel.png" }]);

      // Push wake fired with NO plaintext
      const wake = await waitFor(() => pushWakes.find((w) => w.body.chatId === chatIdForDm(bobPk)));
      assert.equal(wake.body.type, "nostr_wake");
      assert.equal(wake.body.seq, dmMsg.event.seq);
      assert.equal("text" in wake.body, false);

      // 2. React (NIP-25) and delete (NIP-09) on the DM
      const reactRes = await api("/nostr/react", {
        method: "POST",
        body: { chatId: chatIdForDm(bobPk), targetEventId: bobRumor.id, emoji: "🔥" },
      });
      assert.equal(reactRes.status, 200);
      const delRes = await api("/nostr/delete", {
        method: "POST",
        body: { chatId: chatIdForDm(bobPk), targetEventId: bobRumor.id },
      });
      assert.equal(delRes.status, 200);

      // 3. Incoming NIP-17 private group DM (Alice + Bob + Carol)
      const groupParticipants = [alicePk, bobPk, carolPk].sort();
      const expectedGroupId = chatIdForPrivateGroup(groupParticipants);
      const { rumor: groupRumor, giftWrap: groupWrap } = await wrapNip17Rumor(bobSigner, alicePk, {
        kind: 14,
        tags: [
          ["p", alicePk],
          ["p", carolPk],
          ["subject", "Peel Core Team"],
        ],
        content: "Welcome to the private group!",
      });
      mockRelay.injectEvent(groupWrap);

      const groupEvt = await waitFor(() =>
        wsMessages.find((m) => m.type === "event" && m.event.nostrEventId === groupRumor.id)
      );
      assert.equal(groupEvt.event.chatId, expectedGroupId);
      assert.equal(groupEvt.event.text, "Welcome to the private group!");

      // Reply to private group DM
      const groupReply = await api("/nostr/send", {
        method: "POST",
        body: { chatId: expectedGroupId, text: "Glad to be here!", replyTo: groupRumor.id },
      });
      assert.equal(groupReply.status, 200);
      assert.equal(groupReply.data.protocol, "nip17");

      // 4. Legacy NIP-04 incoming DM from Carol
      const nip04Cipher = await nip04.encrypt(carolSk, alicePk, "Legacy NIP-04 hello");
      const nip04Ev = finalizeEvent(
        {
          kind: 4,
          created_at: Math.floor(Date.now() / 1000),
          tags: [["p", alicePk]],
          content: nip04Cipher,
        },
        carolSk
      );
      mockRelay.injectEvent(nip04Ev);

      const legacyEvt = await waitFor(() =>
        wsMessages.find((m) => m.type === "event" && m.event.nostrEventId === nip04Ev.id)
      );
      assert.equal(legacyEvt.event.protocol, "nip04");
      assert.equal(legacyEvt.event.chatId, chatIdForDm(carolPk));
      assert.equal(legacyEvt.event.text, "Legacy NIP-04 hello");

      // 5. Optional NIP-04 fallback send when recipient has no kind 10050 DM relays
      const fallbackSend = await api("/nostr/send", {
        method: "POST",
        body: {
          chatId: chatIdForDm(carolPk),
          text: "Fallback NIP-04 reply",
          legacyNip04Fallback: true,
        },
      });
      assert.equal(fallbackSend.status, 200);
      assert.equal(fallbackSend.data.protocol, "nip04");

      // Verify cursor catch-up returns ordered events
      const page1 = await api("/nostr/events?after=0&limit=3");
      assert.equal(page1.status, 200);
      assert.equal(page1.data.events.length, 3);
      assert.equal(page1.data.hasMore, true);
      const page2 = await api(`/nostr/events?after=${page1.data.nextSeq}&limit=50`);
      assert.equal(page2.status, 200);
      assert.ok(page2.data.events.length >= 1);
      assert.ok(page2.data.events[0].seq > page1.data.nextSeq);

      // Verify /nostr/chats includes DMs and private group
      const chats = await api("/nostr/chats");
      assert.equal(chats.status, 200);
      assert.ok(chats.data.chats.some((c) => c.chatId === chatIdForDm(bobPk)));
      assert.ok(chats.data.chats.some((c) => c.chatId === expectedGroupId && c.subject === "Peel Core Team"));
    } finally {
      ws.close();
    }
  });

  it("discovers, joins, messages, reacts, deletes, and leaves NIP-29 relay-hosted groups", async () => {
    // Seed a kind 39000 group metadata event on mockRelay
    const relayAdminSk = generateSecretKey();
    const metaEv = finalizeEvent(
      {
        kind: 39000,
        created_at: Math.floor(Date.now() / 1000),
        tags: [
          ["d", "builders"],
          ["name", "Peel Builders"],
          ["about", "Relay-hosted group"],
        ],
        content: "",
      },
      relayAdminSk
    );
    mockRelay.injectEvent(metaEv);

    // 1. Discover NIP-29 groups
    const disc = await api(`/nostr/groups/nip29?relay=${encodeURIComponent(mockRelayInfo.url)}`);
    assert.equal(disc.status, 200);
    assert.equal(disc.data.groups.length, 1);
    assert.equal(disc.data.groups[0].groupId, "builders");
    assert.equal(disc.data.groups[0].name, "Peel Builders");
    const expectedChatId = chatIdForNip29(mockRelayInfo.url, "builders");
    assert.equal(disc.data.groups[0].chatId, expectedChatId);

    // 2. Join group (publishes kind 9021)
    const joinRes = await api("/nostr/groups/nip29/join", {
      method: "POST",
      body: { relay: mockRelayInfo.url, groupId: "builders", inviteCode: "secret-invite" },
    });
    assert.equal(joinRes.status, 200);
    assert.equal(joinRes.data.chatId, expectedChatId);
    assert.ok(mockRelay.events.some((e) => e.kind === 9021 && e.tags.some((t) => t[0] === "h" && t[1] === "builders")));

    // 3. Send kind 9 message
    const sendRes = await api("/nostr/send", {
      method: "POST",
      body: { chatId: expectedChatId, text: "Hello NIP-29!" },
    });
    assert.equal(sendRes.status, 200);
    assert.equal(sendRes.data.protocol, "nip29");
    assert.ok(mockRelay.events.some((e) => e.kind === 9 && e.id === sendRes.data.eventId));

    // 4. Receive kind 9 message from another member
    const memberSk = generateSecretKey();
    const incoming = finalizeEvent(
      {
        kind: 9,
        created_at: Math.floor(Date.now() / 1000),
        tags: [["h", "builders"]],
        content: "Hi from another NIP-29 member",
      },
      memberSk
    );
    mockRelay.injectEvent(incoming);

    await waitFor(() => relay.store.hasNostrEvent(incoming.id));

    // 5. React & delete in NIP-29 group
    const reactRes = await api("/nostr/react", {
      method: "POST",
      body: { chatId: expectedChatId, targetEventId: incoming.id, emoji: "👍" },
    });
    assert.equal(reactRes.status, 200);
    const delRes = await api("/nostr/delete", {
      method: "POST",
      body: { chatId: expectedChatId, targetEventId: sendRes.data.eventId },
    });
    assert.equal(delRes.status, 200);

    // 6. Leave group (publishes kind 9022)
    const leaveRes = await api("/nostr/groups/nip29/leave", {
      method: "POST",
      body: { chatId: expectedChatId },
    });
    assert.equal(leaveRes.status, 200);
    assert.ok(mockRelay.events.some((e) => e.kind === 9022 && e.tags.some((t) => t[0] === "h" && t[1] === "builders")));
  });

  it("uploads, encrypts, sends, and downloads NIP-17 kind 15 media over Blossom", async () => {
    const plaintext = Buffer.from("secret-photo-bytes-1234567890");
    const up = await api("/nostr/attachments", {
      method: "POST",
      headers: { "content-type": "image/png", "x-filename": "photo.png" },
      body: plaintext,
    });
    assert.equal(up.status, 201);
    assert.ok(up.data.id);
    assert.ok(up.data.url.startsWith(mockBlossomInfo.url));
    assert.ok(up.data.encryptionKey);
    assert.ok(up.data.nonce);

    // Verify Blossom holds ONLY ciphertext, never plaintext
    const storedBlob = mockBlossom.blobs.get(up.data.encryptedSha256);
    assert.ok(storedBlob, "Expected encrypted blob on Blossom");
    assert.equal(storedBlob.bytes.includes(plaintext), false);

    // Verify local cached file on disk is also encrypted at rest
    const diskBytes = readFileSync(join(tmpDir, "store", "attachments", `${up.data.id}.bin`));
    assert.equal(diskBytes.includes(plaintext), false);

    // Download decrypted attachment via /nostr/attachments/:id
    const dl = await api(`/nostr/attachments/${up.data.id}`);
    assert.equal(dl.status, 200);
    assert.equal(dl.headers.get("content-type"), "image/png");
    assert.deepEqual(dl.data, plaintext);

    // Receive an incoming kind 15 encrypted media message from a peer and download it
    const peerSk = generateSecretKey();
    const peerSigner = new LocalSigner(bytesToHex(peerSk));
    const alicePk = (await api("/nostr/auth/status")).data.pubkey;
    const remotePlain = Buffer.from("incoming-voice-note-opus-data");
    const enc = encryptMediaAesGcm(remotePlain);
    mockBlossom.blobs.set(enc.encryptedSha256, {
      bytes: enc.ciphertext,
      contentType: "audio/ogg",
      auth: "seed",
    });

    const { rumor: fileRumor, giftWrap: fileWrap } = await wrapNip17Rumor(peerSigner, alicePk, {
      kind: 15,
      tags: [
        ["p", alicePk],
        ["file-type", "audio/ogg"],
        ["encryption-algorithm", "aes-gcm"],
        ["decryption-key", enc.encryptionKey],
        ["decryption-nonce", enc.nonce],
        ["x", enc.encryptedSha256],
        ["ox", enc.sha256],
        ["size", String(remotePlain.length)],
        ["filename", "voice.ogg"],
      ],
      content: `${mockBlossomInfo.url}/${enc.encryptedSha256}`,
    });
    mockRelay.injectEvent(fileWrap);

    await waitFor(() => relay.store.hasNostrEvent(fileRumor.id));
    const evs = (await api("/nostr/events?after=0&limit=100")).data.events;
    const fileEvt = evs.find((e) => e.nostrEventId === fileRumor.id);
    assert.ok(fileEvt);
    assert.equal(fileEvt.attachments.length, 1);

    const dlRemote = await api(`/nostr/attachments/${fileEvt.attachments[0].id}`);
    assert.equal(dlRemote.status, 200);
    assert.equal(dlRemote.headers.get("content-type"), "audio/ogg");
    assert.deepEqual(dlRemote.data, remotePlain);
  });

  it("persists auth state and events durably across relay restarts", async () => {
    const beforeEvents = (await api("/nostr/events?after=0&limit=500")).data;
    const beforeStatus = (await api("/nostr/auth/status")).data;
    assert.equal(beforeStatus.connected, true);
    assert.ok(beforeEvents.events.length > 0);

    // Restart relay against the same dataDir and storageKey
    await relay.stop();
    relay = createNostrRelayServer({
      host: "127.0.0.1",
      port: 0,
      dataDir: join(tmpDir, "store"),
      strutApiKey,
      relayToken,
      storageKey,
      pushUrl,
      pushToken: "push-secret",
      defaultRelays: [mockRelayInfo.url],
      defaultBlossomServers: [mockBlossomInfo.url],
    });
    const addr = await relay.start();
    baseUrl = `http://127.0.0.1:${addr.port}`;
    wsBaseUrl = `ws://127.0.0.1:${addr.port}`;

    const afterStatus = (await api("/nostr/auth/status")).data;
    const afterEvents = (await api("/nostr/events?after=0&limit=500")).data;
    assert.equal(afterStatus.connected, true);
    assert.equal(afterStatus.pubkey, beforeStatus.pubkey);
    assert.equal(afterEvents.events.length, beforeEvents.events.length);
    assert.equal(afterEvents.nextSeq, beforeEvents.nextSeq);
  });
});
