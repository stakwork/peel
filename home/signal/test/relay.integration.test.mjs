import assert from "node:assert/strict";
import { createHash, randomBytes } from "node:crypto";
import { mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { createServer as createHttpServer } from "node:http";
import { createServer as createNetServer, createConnection } from "node:net";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { describe, it, beforeEach, afterEach } from "node:test";

import { mintPersonToken, verifyAuthorization } from "../auth.mjs";
import { createRelayServer } from "../relay.mjs";

/**
 * Minimal mock `signal-cli daemon --tcp` JSON-RPC 2.0 server for integration tests.
 */
class MockSignalCliDaemon {
  constructor() {
    this.sockets = new Set();
    this.calls = [];
    this.accounts = [];
    this.contacts = [];
    this.groups = [];
    this.finishLinkDelayMs = 20;
    this.finishLinkResult = { number: "+15551234567", uuid: "11111111-2222-3333-4444-555555555555" };
    this.lastSendAttachmentContents = [];

    this.server = createNetServer((socket) => {
      this.sockets.add(socket);
      let buf = "";
      socket.on("data", (chunk) => {
        buf += chunk.toString("utf8");
        let nl;
        while ((nl = buf.indexOf("\n")) !== -1) {
          const line = buf.slice(0, nl).trim();
          buf = buf.slice(nl + 1);
          if (!line) continue;
          this._handleRequest(socket, JSON.parse(line));
        }
      });
      socket.on("close", () => this.sockets.delete(socket));
    });
  }

  async start() {
    await new Promise((resolve) => this.server.listen(0, "127.0.0.1", resolve));
    return this.server.address().port;
  }

  async stop() {
    for (const s of this.sockets) s.destroy();
    this.sockets.clear();
    await new Promise((resolve) => this.server.close(resolve));
  }

  pushReceive(envelope, account = "+15551234567") {
    const msg = JSON.stringify({ jsonrpc: "2.0", method: "receive", params: { account, envelope } }) + "\n";
    for (const s of this.sockets) {
      if (!s.destroyed) s.write(msg);
    }
  }

  _reply(socket, id, result) {
    if (!socket.destroyed) {
      socket.write(JSON.stringify({ jsonrpc: "2.0", id, result }) + "\n");
    }
  }

  _handleRequest(socket, req) {
    this.calls.push({ method: req.method, params: req.params });
    const { id, method, params } = req;

    switch (method) {
      case "listAccounts":
        return this._reply(socket, id, this.accounts);
      case "startLink":
        return this._reply(socket, id, {
          deviceLinkUri: "sgnl://linkdevice?uuid=mock-uuid-123&pub_key=mockPubKeyXYZ",
        });
      case "finishLink":
        setTimeout(() => {
          this.accounts = [this.finishLinkResult];
          this._reply(socket, id, this.finishLinkResult);
        }, this.finishLinkDelayMs);
        return;
      case "deleteLocalAccountData":
        this.accounts = [];
        return this._reply(socket, id, {});
      case "listContacts":
        return this._reply(socket, id, this.contacts);
      case "listGroups":
        return this._reply(socket, id, this.groups);
      case "send":
        if (Array.isArray(params?.attachment)) {
          this.lastSendAttachmentContents = params.attachment.map((p) => readFileSync(p));
        }
        return this._reply(socket, id, { timestamp: 1700000100000 + this.calls.length });
      case "sendReaction":
      case "remoteDelete":
        return this._reply(socket, id, { timestamp: 1700000200000 + this.calls.length });
      case "sendReceipt":
      case "sendTyping":
        return this._reply(socket, id, {});
      default:
        return this._reply(socket, id, {});
    }
  }
}

/**
 * Minimal RFC 6455 WebSocket test client using raw TCP so tests work with zero deps.
 */
function connectWs({ port, path, headers = {} }) {
  return new Promise((resolve, reject) => {
    const key = randomBytes(16).toString("base64");
    const socket = createConnection({ host: "127.0.0.1", port });
    let headerDone = false;
    let buf = Buffer.alloc(0);
    const messages = [];
    const waiters = [];

    function dispatch(text) {
      const parsed = JSON.parse(text);
      if (waiters.length > 0) {
        waiters.shift()(parsed);
      } else {
        messages.push(parsed);
      }
    }

    function parseFrames() {
      while (buf.length >= 2) {
        const opcode = buf[0] & 0x0f;
        let len = buf[1] & 0x7f;
        let off = 2;
        if (len === 126) {
          if (buf.length < 4) return;
          len = buf.readUInt16BE(2);
          off = 4;
        } else if (len === 127) {
          if (buf.length < 10) return;
          len = Number(buf.readBigUInt64BE(2));
          off = 10;
        }
        if (buf.length < off + len) return;
        const payload = buf.subarray(off, off + len);
        buf = buf.subarray(off + len);
        if (opcode === 0x1) dispatch(payload.toString("utf8"));
      }
    }

    socket.on("connect", () => {
      const hdrLines = Object.entries(headers).map(([k, v]) => `${k}: ${v}`);
      socket.write(
        `GET ${path} HTTP/1.1\r\n` +
          `Host: 127.0.0.1:${port}\r\n` +
          `Upgrade: websocket\r\n` +
          `Connection: Upgrade\r\n` +
          `Sec-WebSocket-Key: ${key}\r\n` +
          `Sec-WebSocket-Version: 13\r\n` +
          (hdrLines.length ? hdrLines.join("\r\n") + "\r\n" : "") +
          `\r\n`
      );
    });

    socket.on("data", (chunk) => {
      buf = Buffer.concat([buf, chunk]);
      if (!headerDone) {
        const idx = buf.indexOf("\r\n\r\n");
        if (idx === -1) return;
        const head = buf.subarray(0, idx).toString("utf8");
        buf = buf.subarray(idx + 4);
        headerDone = true;
        const statusLine = head.split("\r\n")[0];
        if (!statusLine.includes("101")) {
          socket.destroy();
          reject(new Error(`WS handshake rejected: ${statusLine}`));
          return;
        }
        resolve({
          nextMessage(timeoutMs = 3000) {
            if (messages.length > 0) return Promise.resolve(messages.shift());
            return new Promise((res, rej) => {
              const t = setTimeout(() => rej(new Error("WS message timeout")), timeoutMs);
              waiters.push((m) => {
                clearTimeout(t);
                res(m);
              });
            });
          },
          close() {
            socket.destroy();
          },
        });
      }
      parseFrames();
    });

    socket.on("error", reject);
  });
}

describe("signal-relay integration against mock signal-cli daemon", () => {
  let tmpDir;
  let cliAttDir;
  let daemon;
  let daemonPort;
  let relay;
  let relayPort;
  let pushServer;
  let pushPayloads;
  let pushPort;

  const STRUT_API_KEY = "test-strut-api-key-0123456789abcdef";
  const RELAY_TOKEN = "test-mac-loopback-token-fedcba987654";
  const STORAGE_KEY = randomBytes(32).toString("hex");
  const PUSH_TOKEN = "test-push-secret";

  beforeEach(async () => {
    tmpDir = mkdtempSync(join(tmpdir(), "peel-signal-test-"));
    cliAttDir = join(tmpDir, "cli-attachments");
    mkdtempSync(join(tmpdir(), "peel-signal-att-"));
    pushPayloads = [];

    pushServer = createHttpServer(async (req, res) => {
      const chunks = [];
      for await (const c of req) chunks.push(c);
      pushPayloads.push({
        auth: req.headers.authorization,
        body: JSON.parse(Buffer.concat(chunks).toString("utf8")),
      });
      res.writeHead(200, { "content-type": "application/json" });
      res.end('{"ok":true}');
    });
    await new Promise((r) => pushServer.listen(0, "127.0.0.1", r));
    pushPort = pushServer.address().port;

    daemon = new MockSignalCliDaemon();
    daemonPort = await daemon.start();

    relay = createRelayServer({
      host: "127.0.0.1",
      port: 0,
      dataDir: join(tmpDir, "store"),
      signalCliHost: "127.0.0.1",
      signalCliPort: daemonPort,
      signalCliAttachmentsDir: cliAttDir,
      strutApiKey: STRUT_API_KEY,
      relayToken: RELAY_TOKEN,
      storageKey: STORAGE_KEY,
      pushUrl: `http://127.0.0.1:${pushPort}/wake`,
      pushToken: PUSH_TOKEN,
    });
    const bound = await relay.start();
    relayPort = bound.port;
    await relay.rpc.waitUntilConnected(3000);
  });

  afterEach(async () => {
    await relay.stop();
    await daemon.stop();
    await new Promise((r) => pushServer.close(r));
    rmSync(tmpDir, { recursive: true, force: true });
  });

  function personAuth(actor = "alice") {
    return { authorization: `Bearer ${mintPersonToken(actor, STRUT_API_KEY)}` };
  }

  it("rejects missing, tampered, and expired tokens on HTTP and WebSocket", async () => {
    const base = `http://127.0.0.1:${relayPort}`;

    // Missing auth
    const r1 = await fetch(`${base}/signal/link/status`);
    assert.equal(r1.status, 401);

    // Wrong secret
    const badToken = mintPersonToken("alice", "wrong-secret");
    const r2 = await fetch(`${base}/signal/link/status`, {
      headers: { authorization: `Bearer ${badToken}` },
    });
    assert.equal(r2.status, 401);

    // Expired person token
    const expired = mintPersonToken("alice", STRUT_API_KEY, -1000);
    const r3 = await fetch(`${base}/signal/link/status`, {
      headers: { authorization: `Bearer ${expired}` },
    });
    assert.equal(r3.status, 401);

    // Unauthenticated WebSocket upgrade rejected
    await assert.rejects(() => connectWs({ port: relayPort, path: "/signal/stream" }), /401/);

    // Valid person token accepted
    const r4 = await fetch(`${base}/signal/link/status`, { headers: personAuth() });
    assert.equal(r4.status, 200);

    // Valid Mac loopback token accepted
    const r5 = await fetch(`${base}/signal/link/status`, {
      headers: { authorization: `Bearer ${RELAY_TOKEN}` },
    });
    assert.equal(r5.status, 200);

    // Direct auth unit check
    assert.equal(verifyAuthorization(`Bearer ${expired}`, { strutApiKey: STRUT_API_KEY }), null);
  });

  it("provisions QR link, transitions to linked, broadcasts WS status, and unlinks", async () => {
    const base = `http://127.0.0.1:${relayPort}`;
    const ws = await connectWs({ port: relayPort, path: "/signal/stream", headers: personAuth() });
    const ready = await ws.nextMessage();
    assert.equal(ready.type, "ready");
    assert.equal(ready.linked, false);

    const startRes = await fetch(`${base}/signal/link/start`, {
      method: "POST",
      headers: { ...personAuth(), "content-type": "application/json" },
      body: JSON.stringify({ deviceName: "Peel Home Test" }),
    });
    assert.equal(startRes.status, 200);
    const { deviceLinkUri } = await startRes.json();
    assert.match(deviceLinkUri, /^sgnl:\/\/linkdevice\?/);

    const statusMsg = await ws.nextMessage();
    assert.equal(statusMsg.type, "link_status");
    assert.equal(statusMsg.status.linked, true);
    assert.equal(statusMsg.status.account, "+15551234567");
    assert.equal(statusMsg.status.aci, "11111111-2222-3333-4444-555555555555");

    const statusRes = await fetch(`${base}/signal/link/status`, { headers: personAuth() });
    const statusJson = await statusRes.json();
    assert.equal(statusJson.linked, true);
    assert.equal(statusJson.account, "+15551234567");

    // Unlink clears linked state
    const unlinkRes = await fetch(`${base}/signal/unlink`, { method: "POST", headers: personAuth() });
    assert.equal(unlinkRes.status, 200);
    const unlinkedMsg = await ws.nextMessage();
    assert.equal(unlinkedMsg.type, "link_status");
    assert.equal(unlinkedMsg.status.linked, false);

    ws.close();
  });

  it("namespaces DM and group chats, catches up by cursor, fans out over WS, and triggers push wake", async () => {
    const base = `http://127.0.0.1:${relayPort}`;
    daemon.accounts = [{ number: "+15551234567", uuid: "self-aci" }];
    daemon.contacts = [
      { uuid: "aaaa-bbbb-cccc", number: "+15559990001", name: "Bob" },
      { number: "+15559990002", name: "Unresolved E164" },
    ];
    daemon.groups = [{ id: "Z3JvdXAxMjM=", name: "Family", members: ["aaaa-bbbb-cccc", "self-aci"] }];

    const chatsRes = await fetch(`${base}/signal/chats`, { headers: personAuth() });
    assert.equal(chatsRes.status, 200);
    const { chats } = await chatsRes.json();
    assert.equal(chats.length, 3);
    assert.equal(chats[0].id, "signal:dm:aaaa-bbbb-cccc");
    assert.equal(chats[1].id, "signal:dm:+15559990002");
    assert.equal(chats[2].id, "signal:group:Z3JvdXAxMjM=");

    // Receive two messages before WS connects
    daemon.pushReceive({
      sourceUuid: "aaaa-bbbb-cccc",
      timestamp: 1700000001000,
      dataMessage: { timestamp: 1700000001000, message: "Hello from Signal!" },
    });
    daemon.pushReceive({
      sourceUuid: "aaaa-bbbb-cccc",
      timestamp: 1700000002000,
      dataMessage: {
        timestamp: 1700000002000,
        message: "Group hello",
        groupInfo: { groupId: "Z3JvdXAxMjM=" },
      },
    });

    // Poll briefly until both incoming events are persisted and push wakes fired
    const deadline = Date.now() + 3000;
    while (Date.now() < deadline) {
      const check = await (await fetch(`${base}/signal/events?after=0&limit=10`, { headers: personAuth() })).json();
      if (check.events.length >= 2 && pushPayloads.length >= 2) break;
      await new Promise((r) => setTimeout(r, 25));
    }

    // Cursor pagination: after=0&limit=1
    const page1 = await (await fetch(`${base}/signal/events?after=0&limit=1`, { headers: personAuth() })).json();
    assert.equal(page1.events.length, 1);
    assert.equal(page1.events[0].seq, 1);
    assert.equal(page1.events[0].chatId, "signal:dm:aaaa-bbbb-cccc");
    assert.equal(page1.events[0].text, "Hello from Signal!");
    assert.equal(page1.hasMore, true);

    const page2 = await (await fetch(`${base}/signal/events?after=1&limit=10`, { headers: personAuth() })).json();
    assert.equal(page2.events.length, 1);
    assert.equal(page2.events[0].seq, 2);
    assert.equal(page2.events[0].chatId, "signal:group:Z3JvdXAxMjM=");
    assert.equal(page2.hasMore, false);

    // Push wake fired for both incoming messages without plaintext body
    assert.equal(pushPayloads.length, 2);
    assert.equal(pushPayloads[0].auth, `Bearer ${PUSH_TOKEN}`);
    assert.equal(pushPayloads[0].body.type, "signal_wake");
    assert.equal(pushPayloads[0].body.chatId, "signal:dm:aaaa-bbbb-cccc");
    assert.equal(pushPayloads[0].body.text, undefined);

    // WS connects with after=1 -> replays seq 2, sends ready, then receives live seq 3
    const ws = await connectWs({ port: relayPort, path: "/signal/stream?after=1", headers: personAuth() });
    const replayMsg = await ws.nextMessage();
    assert.equal(replayMsg.type, "event");
    assert.equal(replayMsg.event.seq, 2);
    const readyMsg = await ws.nextMessage();
    assert.equal(readyMsg.type, "ready");
    assert.equal(readyMsg.lastSeq, 2);

    // Live incoming reaction
    daemon.pushReceive({
      sourceUuid: "aaaa-bbbb-cccc",
      timestamp: 1700000003000,
      dataMessage: {
        reaction: { emoji: "🔥", targetAuthorUuid: "self-aci", targetSentTimestamp: 1700000000000, isRemove: false },
      },
    });
    const liveMsg = await ws.nextMessage();
    assert.equal(liveMsg.type, "event");
    assert.equal(liveMsg.event.seq, 3);
    assert.equal(liveMsg.event.kind, "reaction");
    assert.equal(liveMsg.event.emoji, "🔥");

    ws.close();
  });

  it("uploads and downloads all-format attachments encrypted at rest and sends them via signal-cli", async () => {
    const base = `http://127.0.0.1:${relayPort}`;
    const samples = [
      { mime: "image/jpeg", filename: "photo.jpg", bytes: Buffer.from("FAKE-JPEG-BYTES-1234567890") },
      { mime: "video/mp4", filename: "clip.mp4", bytes: Buffer.from("FAKE-MP4-BYTES-ABCDEFGHIJ") },
      { mime: "audio/ogg", filename: "voice.ogg", bytes: Buffer.from("FAKE-OGG-VOICE-NOTE-BYTES") },
      { mime: "application/pdf", filename: "doc.pdf", bytes: Buffer.from("%PDF-1.7\nSecret Document\n") },
      { mime: "image/webp", filename: "sticker.webp", bytes: Buffer.from("RIFF....WEBPVP8X") },
    ];

    const uploadedIds = [];
    for (const sample of samples) {
      const up = await fetch(`${base}/signal/attachments`, {
        method: "POST",
        headers: {
          ...personAuth(),
          "content-type": sample.mime,
          "x-filename": sample.filename,
        },
        body: sample.bytes,
      });
      assert.equal(up.status, 201);
      const meta = await up.json();
      assert.equal(meta.mimeType, sample.mime);
      assert.equal(meta.size, sample.bytes.length);
      assert.equal(meta.sha256, createHash("sha256").update(sample.bytes).digest("hex"));
      uploadedIds.push(meta.id);

      // Verify encryption at rest on disk: raw file must not contain plaintext
      const onDisk = readFileSync(join(tmpDir, "store", "attachments", `${meta.id}.bin`));
      assert.equal(onDisk.includes(sample.bytes), false, "Attachment on disk must be encrypted");

      // Stream download decrypts and matches byte-for-byte
      const dl = await fetch(`${base}/signal/attachments/${meta.id}`, { headers: personAuth() });
      assert.equal(dl.status, 200);
      assert.equal(dl.headers.get("content-type"), sample.mime);
      assert.equal(dl.headers.get("x-content-type-options"), "nosniff");
      const got = Buffer.from(await dl.arrayBuffer());
      assert.deepEqual(got, sample.bytes);
    }

    // Send message with attachment + quote + sticker
    const sendRes = await fetch(`${base}/signal/send`, {
      method: "POST",
      headers: { ...personAuth(), "content-type": "application/json" },
      body: JSON.stringify({
        chatId: "signal:dm:aaaa-bbbb-cccc",
        text: "Check out this PDF",
        quote: { id: 1700000001000, author: "aaaa-bbbb-cccc", text: "Hello from Signal!" },
        attachments: [uploadedIds[3]],
      }),
    });
    assert.equal(sendRes.status, 200);
    const sent = await sendRes.json();
    assert.equal(sent.event.fromMe, true);
    assert.equal(sent.event.attachments.length, 1);
    // Mock daemon received the decrypted PDF bytes
    assert.equal(daemon.lastSendAttachmentContents.length, 1);
    assert.deepEqual(daemon.lastSendAttachmentContents[0], samples[3].bytes);

    // React, edit, delete, receipt
    const reactRes = await fetch(`${base}/signal/react`, {
      method: "POST",
      headers: { ...personAuth(), "content-type": "application/json" },
      body: JSON.stringify({
        chatId: "signal:dm:aaaa-bbbb-cccc",
        emoji: "👍",
        targetAuthor: "aaaa-bbbb-cccc",
        targetTimestamp: 1700000001000,
      }),
    });
    assert.equal(reactRes.status, 200);

    const editRes = await fetch(`${base}/signal/edit`, {
      method: "POST",
      headers: { ...personAuth(), "content-type": "application/json" },
      body: JSON.stringify({
        chatId: "signal:dm:aaaa-bbbb-cccc",
        targetTimestamp: sent.timestamp,
        text: "Edited PDF caption",
      }),
    });
    assert.equal(editRes.status, 200);

    const delRes = await fetch(`${base}/signal/delete`, {
      method: "POST",
      headers: { ...personAuth(), "content-type": "application/json" },
      body: JSON.stringify({
        chatId: "signal:dm:aaaa-bbbb-cccc",
        targetTimestamp: sent.timestamp,
      }),
    });
    assert.equal(delRes.status, 200);

    const recRes = await fetch(`${base}/signal/receipt`, {
      method: "POST",
      headers: { ...personAuth(), "content-type": "application/json" },
      body: JSON.stringify({
        chatId: "signal:dm:aaaa-bbbb-cccc",
        targetTimestamps: [1700000001000],
        type: "read",
      }),
    });
    assert.equal(recRes.status, 200);
  });

  it("persists events durably across relay restarts", async () => {
    const base = `http://127.0.0.1:${relayPort}`;
    await fetch(`${base}/signal/send`, {
      method: "POST",
      headers: { ...personAuth(), "content-type": "application/json" },
      body: JSON.stringify({ chatId: "signal:dm:aaaa-bbbb-cccc", text: "Before restart" }),
    });

    await relay.stop();
    relay = createRelayServer({
      host: "127.0.0.1",
      port: 0,
      dataDir: join(tmpDir, "store"),
      signalCliHost: "127.0.0.1",
      signalCliPort: daemonPort,
      strutApiKey: STRUT_API_KEY,
      relayToken: RELAY_TOKEN,
      storageKey: STORAGE_KEY,
    });
    const bound = await relay.start();
    relayPort = bound.port;
    await relay.rpc.waitUntilConnected(3000);

    const evs = await (await fetch(`http://127.0.0.1:${relayPort}/signal/events?after=0`, { headers: personAuth() })).json();
    assert.equal(evs.events.length, 1);
    assert.equal(evs.events[0].seq, 1);
    assert.equal(evs.events[0].text, "Before restart");
  });
});
