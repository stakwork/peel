import { randomBytes } from "node:crypto";
import { normalizeRelayUrl } from "./normalize.mjs";

const CONNECT_TIMEOUT_MS = 8000;
const PUBLISH_TIMEOUT_MS = 8000;
const RECONNECT_DELAY_MS = 3000;

/**
 * Lightweight WebSocket relay pool built on Node's native WebSocket.
 * Manages persistent relay connections, event publishing (`EVENT`/`OK`),
 * live subscriptions (`REQ`/`EVENT`/`EOSE`/`CLOSE`), and one-shot queries.
 */
export class NostrRelayPool {
  constructor({ WebSocketImpl = globalThis.WebSocket } = {}) {
    this.WebSocketImpl = WebSocketImpl;
    this._sockets = new Map(); // relayUrl -> { ws, readyPromise, subs: Map<subId, { filters, onEvent, onEose }>, pendingOk: Map<eventId, Set<resolve>>, closed, reconnectTimer }
    this._destroyed = false;
  }

  _ensureRelay(rawUrl) {
    const url = normalizeRelayUrl(rawUrl);
    if (!url) return null;
    let entry = this._sockets.get(url);
    if (entry && !entry.closed) return entry;

    entry = {
      url,
      ws: null,
      ready: false,
      readyPromise: null,
      subs: new Map(),
      pendingOk: new Map(),
      closed: false,
      reconnectTimer: null,
    };
    this._sockets.set(url, entry);
    this._connectEntry(entry);
    return entry;
  }

  _connectEntry(entry) {
    if (this._destroyed || entry.closed) return;
    const WS = this.WebSocketImpl;
    if (!WS) return;

    let resolveReady;
    let rejectReady;
    entry.ready = false;
    entry.readyPromise = new Promise((resolve, reject) => {
      resolveReady = resolve;
      rejectReady = reject;
    });
    // Prevent unhandled rejections if nobody is awaiting readyPromise.
    entry.readyPromise.catch(() => {});

    let ws;
    try {
      ws = new WS(entry.url);
    } catch (err) {
      rejectReady(err);
      this._scheduleReconnect(entry);
      return;
    }
    entry.ws = ws;

    const timer = setTimeout(() => {
      if (!entry.ready) {
        rejectReady(new Error(`Timed out connecting to relay ${entry.url}`));
        try {
          ws.close();
        } catch {}
      }
    }, CONNECT_TIMEOUT_MS);

    ws.addEventListener("open", () => {
      clearTimeout(timer);
      if (entry.ws !== ws) return;
      entry.ready = true;
      resolveReady();
      // Replay active subscriptions after reconnect.
      for (const [subId, sub] of entry.subs) {
        this._sendRaw(entry, ["REQ", subId, ...sub.filters]);
      }
    });

    ws.addEventListener("message", (evt) => {
      if (entry.ws !== ws) return;
      let msg;
      try {
        const text = typeof evt.data === "string" ? evt.data : Buffer.from(evt.data).toString("utf8");
        msg = JSON.parse(text);
      } catch {
        return;
      }
      if (!Array.isArray(msg) || msg.length < 2) return;
      const type = msg[0];
      if (type === "EVENT" && msg.length >= 3) {
        const subId = msg[1];
        const event = msg[2];
        const sub = entry.subs.get(subId);
        if (sub && event && typeof event === "object") {
          try {
            sub.onEvent(event, entry.url);
          } catch {}
        }
      } else if (type === "EOSE") {
        const subId = msg[1];
        const sub = entry.subs.get(subId);
        if (sub?.onEose) {
          try {
            sub.onEose(entry.url);
          } catch {}
        }
      } else if (type === "OK" && msg.length >= 3) {
        const eventId = msg[1];
        const accepted = Boolean(msg[2]);
        const message = typeof msg[3] === "string" ? msg[3] : "";
        const waiters = entry.pendingOk.get(eventId);
        if (waiters) {
          entry.pendingOk.delete(eventId);
          for (const resolve of waiters) {
            resolve({ relay: entry.url, ok: accepted, message });
          }
        }
      }
    });

    const handleClose = () => {
      clearTimeout(timer);
      if (entry.ws !== ws) return;
      entry.ready = false;
      rejectReady(new Error(`Relay ${entry.url} disconnected`));
      for (const [, waiters] of entry.pendingOk) {
        for (const resolve of waiters) {
          resolve({ relay: entry.url, ok: false, message: "disconnected" });
        }
      }
      entry.pendingOk.clear();
      if (!this._destroyed && !entry.closed && entry.subs.size > 0) {
        this._scheduleReconnect(entry);
      }
    };

    ws.addEventListener("close", handleClose);
    ws.addEventListener("error", () => {
      // Close event follows error; rejectReady handled there.
    });
  }

  _scheduleReconnect(entry) {
    if (this._destroyed || entry.closed || entry.reconnectTimer) return;
    entry.reconnectTimer = setTimeout(() => {
      entry.reconnectTimer = null;
      if (!this._destroyed && !entry.closed && entry.subs.size > 0) {
        this._connectEntry(entry);
      }
    }, RECONNECT_DELAY_MS);
    entry.reconnectTimer.unref?.();
  }

  _sendRaw(entry, frame) {
    if (!entry.ws || !entry.ready) return false;
    try {
      entry.ws.send(JSON.stringify(frame));
      return true;
    } catch {
      return false;
    }
  }

  async publish(relayUrls, event, { timeoutMs = PUBLISH_TIMEOUT_MS } = {}) {
    const urls = [...new Set((relayUrls ?? []).map(normalizeRelayUrl).filter(Boolean))];
    if (urls.length === 0) return [];

    const results = await Promise.all(
      urls.map(async (url) => {
        const entry = this._ensureRelay(url);
        if (!entry) return { relay: url, ok: false, message: "invalid url" };
        try {
          if (!entry.ready) {
            await entry.readyPromise;
          }
        } catch (err) {
          return { relay: url, ok: false, message: err?.message ?? "connect failed" };
        }

        return await new Promise((resolve) => {
          let settled = false;
          const finish = (res) => {
            if (settled) return;
            settled = true;
            clearTimeout(timer);
            const set = entry.pendingOk.get(event.id);
            if (set) {
              set.delete(finish);
              if (set.size === 0) entry.pendingOk.delete(event.id);
            }
            resolve(res);
          };
          const timer = setTimeout(() => {
            finish({ relay: url, ok: false, message: "timeout" });
          }, timeoutMs);

          let set = entry.pendingOk.get(event.id);
          if (!set) {
            set = new Set();
            entry.pendingOk.set(event.id, set);
          }
          set.add(finish);

          if (!this._sendRaw(entry, ["EVENT", event])) {
            finish({ relay: url, ok: false, message: "send failed" });
          }
        });
      })
    );
    return results;
  }

  subscribe(relayUrls, filters, { onEvent, onEose = null } = {}) {
    const urls = [...new Set((relayUrls ?? []).map(normalizeRelayUrl).filter(Boolean))];
    const subId = `sub_${randomBytes(6).toString("hex")}`;
    const seen = new Set();
    const entries = [];

    for (const url of urls) {
      const entry = this._ensureRelay(url);
      if (!entry) continue;
      entries.push(entry);
      const wrapped = {
        filters,
        onEvent: (event, relayUrl) => {
          if (event?.id) {
            if (seen.has(event.id)) return;
            seen.add(event.id);
          }
          onEvent?.(event, relayUrl);
        },
        onEose: (relayUrl) => onEose?.(relayUrl),
      };
      entry.subs.set(subId, wrapped);
      if (entry.ready) {
        this._sendRaw(entry, ["REQ", subId, ...filters]);
      }
    }

    return {
      subId,
      close: () => {
        for (const entry of entries) {
          if (entry.subs.delete(subId) && entry.ready) {
            this._sendRaw(entry, ["CLOSE", subId]);
          }
        }
      },
    };
  }

  async queryOnce(relayUrls, filters, { timeoutMs = 4000 } = {}) {
    const urls = [...new Set((relayUrls ?? []).map(normalizeRelayUrl).filter(Boolean))];
    if (urls.length === 0) return [];
    const events = [];
    const eoseRelays = new Set();

    return await new Promise((resolve) => {
      let settled = false;
      let handle = null;
      const done = () => {
        if (settled) return;
        settled = true;
        clearTimeout(timer);
        handle?.close();
        resolve(events);
      };
      const timer = setTimeout(done, timeoutMs);

      handle = this.subscribe(urls, filters, {
        onEvent: (event) => {
          events.push(event);
        },
        onEose: (relayUrl) => {
          eoseRelays.add(relayUrl);
          if (eoseRelays.size >= urls.length) {
            done();
          }
        },
      });
    });
  }

  close() {
    this._destroyed = true;
    for (const entry of this._sockets.values()) {
      entry.closed = true;
      if (entry.reconnectTimer) {
        clearTimeout(entry.reconnectTimer);
        entry.reconnectTimer = null;
      }
      entry.subs.clear();
      try {
        entry.ws?.close();
      } catch {}
    }
    this._sockets.clear();
  }
}
