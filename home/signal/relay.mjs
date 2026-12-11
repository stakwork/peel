import { createReadStream, existsSync } from "node:fs";
import { createServer } from "node:http";
import { join } from "node:path";
import { fileURLToPath } from "node:url";

import { verifyAuthorization } from "./auth.mjs";
import { chatIdForDm, chatIdForGroup, normalizeReceiveParams, parseChatId } from "./normalize.mjs";
import { PushWakeClient } from "./push.mjs";
import { SignalCliClient } from "./signal-cli-client.mjs";
import { SignalStore, sanitizeFilename } from "./store.mjs";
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

/**
 * Creates the Peel Signal Relay HTTP + WebSocket server.
 * Exported for both production use (`node relay.mjs`) and automated tests.
 */
export function createRelayServer({
  host = "127.0.0.1",
  port = 8095,
  dataDir,
  signalCliHost = "127.0.0.1",
  signalCliPort = 7583,
  signalCliAttachmentsDir = null,
  strutApiKey = null,
  relayToken = null,
  storageKey = null,
  pushWake = null,
  pushUrl = null,
  pushToken = null,
  deviceName = "Peel",
} = {}) {
  if (!dataDir) throw new Error("dataDir is required");

  const store = new SignalStore(dataDir, { storageKey });
  const rpc = new SignalCliClient({ host: signalCliHost, port: signalCliPort });
  const push = pushWake ?? new PushWakeClient({ url: pushUrl, token: pushToken });
  const clients = new Set();

  let linkState = {
    linked: false,
    account: null,
    aci: null,
    error: null,
    linking: false,
  };

  function broadcast(payload) {
    const text = JSON.stringify(payload);
    for (const ws of clients) {
      if (!ws.closed) ws.sendText(text);
    }
  }

  async function refreshAccountStatus() {
    if (!rpc.connected) return linkState;
    try {
      const accounts = await rpc.call("listAccounts", {}, 10000);
      if (Array.isArray(accounts) && accounts.length > 0) {
        const first = accounts[0];
        const number = typeof first === "string" ? first : (first.number ?? first.username ?? null);
        const aci = typeof first === "object" ? (first.uuid ?? first.aci ?? null) : null;
        linkState = {
          linked: Boolean(number || aci),
          account: number,
          aci,
          error: null,
          linking: false,
        };
      } else if (!linkState.linking) {
        linkState = { linked: false, account: null, aci: null, error: linkState.error, linking: false };
      }
    } catch {
      // Keep last known state if listAccounts isn't ready yet.
    }
    return linkState;
  }

  async function ingestIncomingAttachments(event) {
    if (!signalCliAttachmentsDir || !Array.isArray(event.attachments)) return;
    for (const att of event.attachments) {
      if (!att.id) continue;
      const existing = await store.getAttachmentMeta(att.id);
      if (existing) continue;
      const candidate = join(signalCliAttachmentsDir, att.id);
      if (!existsSync(candidate)) continue;
      try {
        const stored = await store.putAttachmentStream(createReadStream(candidate), {
          id: att.id,
          mimeType: att.mimeType,
          filename: att.filename,
        });
        att.id = stored.id;
        att.size = stored.size;
        att.sha256 = stored.sha256;
      } catch {
        // Leave original attachment metadata if local copy fails.
      }
    }
  }

  rpc.on("connected", () => {
    refreshAccountStatus().catch(() => {});
  });

  rpc.on("notification", async (msg) => {
    if (msg.method !== "receive") return;
    const events = normalizeReceiveParams(msg.params, linkState.account);
    for (const ev of events) {
      await ingestIncomingAttachments(ev);
      const saved = await store.append(ev);
      broadcast({ type: "event", event: saved });
      if (!saved.fromMe && (saved.kind === "message" || saved.kind === "reaction" || saved.kind === "edit")) {
        // Fire-and-forget wake notification; never blocks live delivery.
        push
          .wake({
            account: saved.account ?? linkState.account,
            chatId: saved.chatId,
            seq: saved.seq,
            timestamp: saved.timestamp,
          })
          .catch(() => {});
      }
    }
  });

  function requireAuth(req, res) {
    const auth = verifyAuthorization(req.headers.authorization, { strutApiKey, relayToken });
    if (!auth) {
      sendJson(res, 401, { error: "unauthorized" });
      return null;
    }
    return auth;
  }

  function targetParams(parsed) {
    const base = linkState.account ? { account: linkState.account } : {};
    if (parsed.kind === "group") {
      return { ...base, groupId: parsed.groupId };
    }
    return { ...base, recipient: [parsed.recipient] };
  }

  const server = createServer(async (req, res) => {
    try {
      const url = new URL(req.url || "/", `http://${req.headers.host || "localhost"}`);
      const pathname = url.pathname;
      const method = (req.method || "GET").toUpperCase();

      // Internal unauthenticated health check (not exposed through Caddyfile).
      if (method === "GET" && pathname === "/health") {
        sendJson(res, 200, { ok: true, daemonConnected: rpc.connected, linked: linkState.linked });
        return;
      }

      if (!pathname.startsWith("/signal/")) {
        sendJson(res, 404, { error: "not_found" });
        return;
      }

      if (!requireAuth(req, res)) return;

      // ── Provisioning ────────────────────────────────────────────────────
      if (method === "POST" && pathname === "/signal/link/start") {
        const body = await readJsonBody(req);
        const name = typeof body.deviceName === "string" && body.deviceName.trim() ? body.deviceName.trim() : deviceName;
        const started = await rpc.call("startLink", {});
        const deviceLinkUri = started?.deviceLinkUri ?? started?.uri ?? (typeof started === "string" ? started : null);
        if (!deviceLinkUri) {
          sendJson(res, 502, { error: "signal-cli did not return a deviceLinkUri" });
          return;
        }
        linkState = { ...linkState, linking: true, error: null };
        // Complete linking in the background as soon as the user scans the QR code.
        rpc
          .call("finishLink", { deviceLinkUri, deviceName: name }, 180000)
          .then(async (finished) => {
            const number = finished?.number ?? finished?.username ?? null;
            const aci = finished?.uuid ?? finished?.aci ?? null;
            if (number || aci) {
              linkState = { linked: true, account: number, aci, error: null, linking: false };
            } else {
              await refreshAccountStatus();
            }
            broadcast({
              type: "link_status",
              status: { linked: linkState.linked, account: linkState.account, aci: linkState.aci },
            });
          })
          .catch((err) => {
            linkState = { ...linkState, linking: false, error: err?.message ?? String(err) };
            broadcast({
              type: "link_status",
              status: { linked: linkState.linked, account: linkState.account, aci: linkState.aci, error: linkState.error },
            });
          });
        sendJson(res, 200, { deviceLinkUri });
        return;
      }

      if (method === "GET" && pathname === "/signal/link/status") {
        if (!linkState.linking) await refreshAccountStatus();
        sendJson(res, 200, {
          linked: linkState.linked,
          ...(linkState.account ? { account: linkState.account } : {}),
          ...(linkState.aci ? { aci: linkState.aci } : {}),
          ...(linkState.error ? { error: linkState.error } : {}),
        });
        return;
      }

      if (method === "POST" && pathname === "/signal/unlink") {
        const account = linkState.account;
        if (account && rpc.connected) {
          try {
            await rpc.call("deleteLocalAccountData", { account });
          } catch {
            // Fall back if signal-cli version doesn't support deleteLocalAccountData over RPC.
          }
        }
        linkState = { linked: false, account: null, aci: null, error: null, linking: false };
        await store.clearAccountState();
        broadcast({ type: "link_status", status: { linked: false } });
        sendJson(res, 200, { ok: true });
        return;
      }

      // ── Chats & Event Catch-up ──────────────────────────────────────────
      if (method === "GET" && pathname === "/signal/chats") {
        const base = linkState.account ? { account: linkState.account } : {};
        const [contactsRaw, groupsRaw] = await Promise.all([
          rpc.call("listContacts", base).catch(() => []),
          rpc.call("listGroups", base).catch(() => []),
        ]);
        const chats = [];
        if (Array.isArray(contactsRaw)) {
          for (const c of contactsRaw) {
            const id = chatIdForDm({ aci: c.aci, uuid: c.uuid, number: c.number });
            if (!id) continue;
            chats.push({
              id,
              kind: "dm",
              name: c.name || c.profileName || c.givenName || c.number || id,
              number: c.number ?? null,
              aci: c.aci ?? c.uuid ?? null,
              blocked: Boolean(c.blocked),
            });
          }
        }
        if (Array.isArray(groupsRaw)) {
          for (const g of groupsRaw) {
            const id = chatIdForGroup(g.id ?? g.groupId);
            if (!id) continue;
            chats.push({
              id,
              kind: "group",
              groupId: g.id ?? g.groupId,
              name: g.name || "Signal Group",
              description: g.description ?? null,
              isMember: g.isMember !== false,
              members: Array.isArray(g.members)
                ? g.members.map((m) => (typeof m === "string" ? m : (m.uuid ?? m.aci ?? m.number))).filter(Boolean)
                : [],
            });
          }
        }
        sendJson(res, 200, { chats });
        return;
      }

      if (method === "GET" && pathname === "/signal/events") {
        const after = url.searchParams.get("after") ?? "0";
        const limit = url.searchParams.get("limit") ?? "200";
        sendJson(res, 200, store.listAfter(after, limit));
        return;
      }

      // ── Actions ─────────────────────────────────────────────────────────
      if (method === "POST" && pathname === "/signal/send") {
        const body = await readJsonBody(req);
        const parsed = parseChatId(body.chatId);
        if (!parsed) {
          sendJson(res, 400, { error: "invalid_chat_id" });
          return;
        }
        const params = targetParams(parsed);
        if (typeof body.text === "string" && body.text.length > 0) {
          params.message = body.text;
        }
        if (body.quote && typeof body.quote === "object") {
          if (body.quote.timestamp != null) params.quoteTimestamp = body.quote.timestamp;
          if (body.quote.id != null && params.quoteTimestamp == null) params.quoteTimestamp = body.quote.id;
          if (body.quote.author) params.quoteAuthor = body.quote.author;
          if (body.quote.text) params.quoteMessage = body.quote.text;
        }
        if (body.sticker && typeof body.sticker === "object" && body.sticker.packId && body.sticker.stickerId != null) {
          params.sticker = `${body.sticker.packId}:${body.sticker.stickerId}`;
        }

        const materialized = [];
        try {
          if (Array.isArray(body.attachments) && body.attachments.length > 0) {
            const paths = [];
            for (const att of body.attachments) {
              const attId = typeof att === "string" ? att : att?.id;
              const mat = await store.materializeAttachmentPath(attId);
              if (!mat) {
                sendJson(res, 400, { error: `unknown_attachment:${attId}` });
                return;
              }
              materialized.push(mat);
              paths.push(mat.path);
            }
            params.attachment = paths;
          }

          const result = await rpc.call("send", params);
          const timestamp = result?.timestamp ?? Date.now();
          const saved = await store.append({
            kind: "message",
            account: linkState.account,
            chatId: body.chatId,
            sender: linkState.aci ?? linkState.account,
            fromMe: true,
            timestamp,
            text: typeof body.text === "string" ? body.text : null,
            quote: body.quote ?? null,
            attachments: materialized.map((m) => ({
              id: m.meta.id,
              mimeType: m.meta.mimeType,
              filename: m.meta.filename ?? null,
              size: m.meta.size,
              sha256: m.meta.sha256,
            })),
            sticker: body.sticker ?? null,
          });
          broadcast({ type: "event", event: saved });
          sendJson(res, 200, { timestamp, seq: saved.seq, event: saved });
        } finally {
          for (const mat of materialized) {
            await mat.cleanup().catch(() => {});
          }
        }
        return;
      }

      if (method === "POST" && pathname === "/signal/react") {
        const body = await readJsonBody(req);
        const parsed = parseChatId(body.chatId);
        if (!parsed || !body.emoji || !body.targetAuthor || !body.targetTimestamp) {
          sendJson(res, 400, { error: "invalid_react_params" });
          return;
        }
        const params = {
          ...targetParams(parsed),
          emoji: body.emoji,
          targetAuthor: body.targetAuthor,
          targetTimestamp: body.targetTimestamp,
          ...(body.remove ? { remove: true } : {}),
        };
        const result = await rpc.call("sendReaction", params);
        const timestamp = result?.timestamp ?? Date.now();
        const saved = await store.append({
          kind: "reaction",
          account: linkState.account,
          chatId: body.chatId,
          sender: linkState.aci ?? linkState.account,
          fromMe: true,
          timestamp,
          emoji: body.emoji,
          targetAuthor: body.targetAuthor,
          targetTimestamp: body.targetTimestamp,
          isRemove: Boolean(body.remove),
        });
        broadcast({ type: "event", event: saved });
        sendJson(res, 200, { timestamp, seq: saved.seq, event: saved });
        return;
      }

      if (method === "POST" && pathname === "/signal/edit") {
        const body = await readJsonBody(req);
        const parsed = parseChatId(body.chatId);
        if (!parsed || !body.targetTimestamp || typeof body.text !== "string") {
          sendJson(res, 400, { error: "invalid_edit_params" });
          return;
        }
        const params = {
          ...targetParams(parsed),
          editTimestamp: body.targetTimestamp,
          message: body.text,
        };
        const result = await rpc.call("send", params);
        const timestamp = result?.timestamp ?? Date.now();
        const saved = await store.append({
          kind: "edit",
          account: linkState.account,
          chatId: body.chatId,
          sender: linkState.aci ?? linkState.account,
          fromMe: true,
          timestamp,
          targetTimestamp: body.targetTimestamp,
          text: body.text,
        });
        broadcast({ type: "event", event: saved });
        sendJson(res, 200, { timestamp, seq: saved.seq, event: saved });
        return;
      }

      if (method === "POST" && pathname === "/signal/delete") {
        const body = await readJsonBody(req);
        const parsed = parseChatId(body.chatId);
        if (!parsed || !body.targetTimestamp) {
          sendJson(res, 400, { error: "invalid_delete_params" });
          return;
        }
        const params = {
          ...targetParams(parsed),
          targetTimestamp: body.targetTimestamp,
        };
        const result = await rpc.call("remoteDelete", params);
        const timestamp = result?.timestamp ?? Date.now();
        const saved = await store.append({
          kind: "delete",
          account: linkState.account,
          chatId: body.chatId,
          sender: linkState.aci ?? linkState.account,
          fromMe: true,
          timestamp,
          targetTimestamp: body.targetTimestamp,
        });
        broadcast({ type: "event", event: saved });
        sendJson(res, 200, { timestamp, seq: saved.seq, event: saved });
        return;
      }

      if (method === "POST" && pathname === "/signal/receipt") {
        const body = await readJsonBody(req);
        const parsed = parseChatId(body.chatId);
        if (!parsed) {
          sendJson(res, 400, { error: "invalid_chat_id" });
          return;
        }
        if (body.type === "typing") {
          await rpc.call("sendTyping", {
            ...targetParams(parsed),
            ...(body.stop ? { stop: true } : {}),
          });
        } else {
          const timestamps = Array.isArray(body.targetTimestamps)
            ? body.targetTimestamps
            : body.targetTimestamp != null
              ? [body.targetTimestamp]
              : [];
          if (timestamps.length === 0) {
            sendJson(res, 400, { error: "missing_target_timestamps" });
            return;
          }
          await rpc.call("sendReceipt", {
            ...targetParams(parsed),
            type: body.type || "read",
            targetTimestamp: timestamps,
          });
        }
        sendJson(res, 200, { ok: true });
        return;
      }

      // ── Media (all formats) ─────────────────────────────────────────────
      if (method === "POST" && pathname === "/signal/attachments") {
        const mimeType = (req.headers["content-type"] || "application/octet-stream").split(";")[0].trim();
        const filename = typeof req.headers["x-filename"] === "string" ? req.headers["x-filename"] : null;
        const stored = await store.putAttachmentStream(req, { mimeType, filename });
        sendJson(res, 201, stored);
        return;
      }

      if ((method === "GET" || method === "HEAD") && pathname.startsWith("/signal/attachments/")) {
        const id = pathname.slice("/signal/attachments/".length);
        if (!store.validateAttachmentId(id)) {
          sendJson(res, 400, { error: "invalid_attachment_id" });
          return;
        }
        const entry = await store.getAttachmentStream(id);
        if (!entry) {
          sendJson(res, 404, { error: "not_found" });
          return;
        }
        const headers = {
          "content-type": entry.meta.mimeType || "application/octet-stream",
          "content-length": String(entry.meta.size),
          "x-content-type-options": "nosniff",
          "cache-control": "private, no-store",
        };
        if (entry.meta.filename) {
          headers["content-disposition"] = `inline; filename="${sanitizeFilename(entry.meta.filename)}"`;
        }
        res.writeHead(200, headers);
        if (method === "HEAD") {
          entry.stream.destroy();
          res.end();
          return;
        }
        entry.stream.on("error", () => {
          if (!res.headersSent) res.writeHead(500);
          res.end();
        });
        entry.stream.pipe(res);
        return;
      }

      sendJson(res, 404, { error: "not_found" });
    } catch (err) {
      const status = typeof err?.statusCode === "number" ? err.statusCode : 500;
      sendJson(res, status, { error: err?.message || "internal_error" });
    }
  });

  // ── WebSocket live stream: WSS /signal/stream?after=<seq> ───────────────
  server.on("upgrade", (req, socket, head) => {
    const url = new URL(req.url || "/", `http://${req.headers.host || "localhost"}`);
    if (url.pathname !== "/signal/stream") {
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
    ws.on("error", () => clients.delete(ws));

    const afterParam = url.searchParams.get("after");
    if (afterParam !== null) {
      const replay = store.listAfter(afterParam, 1000);
      for (const ev of replay.events) {
        ws.sendJson({ type: "event", event: ev });
      }
    }
    ws.sendJson({ type: "ready", lastSeq: store.lastSeq(), linked: linkState.linked });
  });

  return {
    server,
    store,
    rpc,
    async start() {
      rpc.start();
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
      for (const ws of clients) ws.close(1001, "Server shutting down");
      clients.clear();
      rpc.close();
      await new Promise((resolve) => server.close(() => resolve()));
    },
  };
}

// CLI entrypoint when executed directly (`node relay.mjs`).
const isMain = process.argv[1] && fileURLToPath(import.meta.url) === process.argv[1];
if (isMain) {
  const host = process.env.SIGNAL_RELAY_HOST || "127.0.0.1";
  const port = Number(process.env.SIGNAL_RELAY_PORT || "8095");
  const dataDir = process.env.SIGNAL_DATA_DIR || "/data/signal/store";
  const signalCliHost = process.env.SIGNAL_CLI_HOST || "127.0.0.1";
  const signalCliPort = Number(process.env.SIGNAL_CLI_PORT || "7583");
  const signalCliAttachmentsDir = process.env.SIGNAL_CLI_ATTACHMENTS_DIR || join(dataDir, "signal-cli", "attachments");

  const relay = createRelayServer({
    host,
    port,
    dataDir,
    signalCliHost,
    signalCliPort,
    signalCliAttachmentsDir,
    strutApiKey: process.env.STRUT_API_KEY || null,
    relayToken: process.env.SIGNAL_RELAY_TOKEN || null,
    storageKey: process.env.SIGNAL_STORAGE_KEY || null,
    pushUrl: process.env.SIGNAL_PUSH_URL || null,
    pushToken: process.env.SIGNAL_PUSH_TOKEN || null,
    deviceName: process.env.SIGNAL_DEVICE_NAME || "Peel Home",
  });

  const bound = await relay.start();
  process.stdout.write(JSON.stringify({ event: "listening", host: bound.host, port: bound.port }) + "\n");

  const shutdown = async () => {
    await relay.stop();
    process.exit(0);
  };
  process.on("SIGTERM", shutdown);
  process.on("SIGINT", shutdown);

  // Mirrors RUNNER_EXIT_ON_STDIN_EOF for Mac local SignalSidecar: exit cleanly
  // if the parent Peel app dies and closes stdin.
  if (process.env.SIGNAL_EXIT_ON_STDIN_EOF === "1") {
    process.stdin.resume();
    process.stdin.on("end", shutdown);
    process.stdin.on("close", shutdown);
  }
}
