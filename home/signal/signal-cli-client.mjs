import { EventEmitter } from "node:events";
import { createConnection } from "node:net";

/**
 * JSON-RPC 2.0 client for `signal-cli daemon --tcp <host>:<port>`.
 *
 * Handles newline-delimited JSON-RPC requests/responses and server-pushed
 * `receive` notifications, with automatic reconnect when the daemon restarts.
 */
export class SignalCliClient extends EventEmitter {
  constructor({ host = "127.0.0.1", port = 7583, reconnectDelayMs = 1000, requestTimeoutMs = 30000 } = {}) {
    super();
    this.host = host;
    this.port = port;
    this.reconnectDelayMs = reconnectDelayMs;
    this.requestTimeoutMs = requestTimeoutMs;

    this._socket = null;
    this._connected = false;
    this._closed = false;
    this._nextId = 1;
    this._pending = new Map();
    this._buf = "";
    this._reconnectTimer = null;
  }

  get connected() {
    return this._connected;
  }

  start() {
    if (this._closed) return;
    this._connect();
  }

  close() {
    this._closed = true;
    if (this._reconnectTimer) {
      clearTimeout(this._reconnectTimer);
      this._reconnectTimer = null;
    }
    if (this._socket) {
      this._socket.destroy();
      this._socket = null;
    }
    this._connected = false;
    for (const [, p] of this._pending) {
      clearTimeout(p.timer);
      p.reject(new Error("signal-cli client closed"));
    }
    this._pending.clear();
  }

  _connect() {
    if (this._closed || this._socket) return;
    const socket = createConnection({ host: this.host, port: this.port });
    this._socket = socket;

    socket.on("connect", () => {
      this._connected = true;
      this.emit("connected");
    });

    socket.on("data", (chunk) => {
      this._buf += chunk.toString("utf8");
      let nl;
      while ((nl = this._buf.indexOf("\n")) !== -1) {
        const line = this._buf.slice(0, nl).trim();
        this._buf = this._buf.slice(nl + 1);
        if (!line) continue;
        this._handleLine(line);
      }
    });

    socket.on("error", () => {
      // Handled in close
    });

    socket.on("close", () => {
      const wasConnected = this._connected;
      this._connected = false;
      this._socket = null;
      this._buf = "";
      for (const [, p] of this._pending) {
        clearTimeout(p.timer);
        p.reject(new Error("signal-cli daemon disconnected"));
      }
      this._pending.clear();
      if (wasConnected) this.emit("disconnected");
      if (!this._closed) {
        this._reconnectTimer = setTimeout(() => {
          this._reconnectTimer = null;
          this._connect();
        }, this.reconnectDelayMs);
      }
    });
  }

  _handleLine(line) {
    let msg;
    try {
      msg = JSON.parse(line);
    } catch {
      return;
    }
    if (msg.id !== undefined && msg.id !== null && this._pending.has(msg.id)) {
      const pending = this._pending.get(msg.id);
      this._pending.delete(msg.id);
      clearTimeout(pending.timer);
      if (msg.error) {
        const err = new Error(msg.error.message || "signal-cli JSON-RPC error");
        err.code = msg.error.code;
        err.data = msg.error.data;
        pending.reject(err);
      } else {
        pending.resolve(msg.result);
      }
      return;
    }
    if (msg.method) {
      this.emit("notification", msg);
    }
  }

  call(method, params = {}, timeoutMs = this.requestTimeoutMs) {
    return new Promise((resolve, reject) => {
      if (!this._socket || !this._connected) {
        reject(new Error("signal-cli daemon is not connected"));
        return;
      }
      const id = this._nextId++;
      const payload = JSON.stringify({ jsonrpc: "2.0", id, method, params }) + "\n";
      const timer = setTimeout(() => {
        this._pending.delete(id);
        reject(new Error(`signal-cli RPC ${method} timed out after ${timeoutMs}ms`));
      }, timeoutMs);
      this._pending.set(id, { resolve, reject, timer });
      try {
        this._socket.write(payload);
      } catch (err) {
        clearTimeout(timer);
        this._pending.delete(id);
        reject(err);
      }
    });
  }

  async waitUntilConnected(timeoutMs = 10000) {
    if (this._connected) return;
    await new Promise((resolve, reject) => {
      const timer = setTimeout(() => {
        this.off("connected", onConn);
        reject(new Error("Timed out waiting for signal-cli daemon"));
      }, timeoutMs);
      const onConn = () => {
        clearTimeout(timer);
        resolve();
      };
      this.once("connected", onConn);
    });
  }
}
