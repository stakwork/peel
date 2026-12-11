import { createHash } from "node:crypto";
import { EventEmitter } from "node:events";

const WS_GUID = "258EAFA5-E914-47DA-95CA-C5AB0DC85B11";
const MAX_FRAME_BYTES = 1024 * 1024; // 1 MB max control/client message

/**
 * Minimal RFC 6455 WebSocket connection over a raw Node.js net.Socket.
 * Zero external dependencies so signal-relay runs on any Node 22+ runtime.
 */
export class WebSocketConnection extends EventEmitter {
  constructor(socket) {
    super();
    this.socket = socket;
    this.closed = false;
    this._buffer = Buffer.alloc(0);

    socket.on("data", (chunk) => this._onData(chunk));
    socket.on("close", () => this._finish());
    socket.on("end", () => this._finish());
    socket.on("error", (err) => {
      this.emit("error", err);
      this._finish();
    });
  }

  sendText(text) {
    if (this.closed || this.socket.destroyed) return;
    this._sendFrame(0x1, Buffer.from(String(text), "utf8"));
  }

  sendJson(obj) {
    this.sendText(JSON.stringify(obj));
  }

  ping(payload = Buffer.alloc(0)) {
    if (this.closed || this.socket.destroyed) return;
    this._sendFrame(0x9, payload);
  }

  close(code = 1000, reason = "") {
    if (this.closed) return;
    if (!this.socket.destroyed) {
      const reasonBuf = Buffer.from(reason, "utf8").subarray(0, 123);
      const body = Buffer.alloc(2 + reasonBuf.length);
      body.writeUInt16BE(code, 0);
      reasonBuf.copy(body, 2);
      this._sendFrame(0x8, body);
      this.socket.end();
    }
    this._finish();
  }

  _sendFrame(opcode, payload) {
    const len = payload.length;
    let header;
    if (len < 126) {
      header = Buffer.alloc(2);
      header[0] = 0x80 | opcode;
      header[1] = len;
    } else if (len < 65536) {
      header = Buffer.alloc(4);
      header[0] = 0x80 | opcode;
      header[1] = 126;
      header.writeUInt16BE(len, 2);
    } else {
      header = Buffer.alloc(10);
      header[0] = 0x80 | opcode;
      header[1] = 127;
      header.writeBigUInt64BE(BigInt(len), 2);
    }
    try {
      this.socket.write(Buffer.concat([header, payload]));
    } catch {
      this._finish();
    }
  }

  _onData(chunk) {
    this._buffer = Buffer.concat([this._buffer, chunk]);
    while (this._buffer.length >= 2) {
      const b0 = this._buffer[0];
      const b1 = this._buffer[1];
      const opcode = b0 & 0x0f;
      const masked = (b1 & 0x80) !== 0;
      let payloadLen = b1 & 0x7f;
      let offset = 2;

      if (payloadLen === 126) {
        if (this._buffer.length < 4) return;
        payloadLen = this._buffer.readUInt16BE(2);
        offset = 4;
      } else if (payloadLen === 127) {
        if (this._buffer.length < 10) return;
        const big = this._buffer.readBigUInt64BE(2);
        if (big > BigInt(MAX_FRAME_BYTES)) {
          this.close(1009, "Message too large");
          return;
        }
        payloadLen = Number(big);
        offset = 10;
      }

      if (payloadLen > MAX_FRAME_BYTES) {
        this.close(1009, "Message too large");
        return;
      }

      const maskLen = masked ? 4 : 0;
      const frameLen = offset + maskLen + payloadLen;
      if (this._buffer.length < frameLen) return;

      let payload = this._buffer.subarray(offset + maskLen, frameLen);
      if (masked) {
        const mask = this._buffer.subarray(offset, offset + 4);
        const unmasked = Buffer.allocUnsafe(payloadLen);
        for (let i = 0; i < payloadLen; i++) {
          unmasked[i] = payload[i] ^ mask[i & 3];
        }
        payload = unmasked;
      }

      this._buffer = this._buffer.subarray(frameLen);

      if (opcode === 0x8) {
        this.close(1000);
        return;
      } else if (opcode === 0x9) {
        this._sendFrame(0xa, payload);
      } else if (opcode === 0x1) {
        this.emit("message", payload.toString("utf8"));
      }
    }
  }

  _finish() {
    if (this.closed) return;
    this.closed = true;
    this.emit("close");
  }
}

/**
 * Completes an HTTP Upgrade handshake to RFC 6455 WebSocket.
 */
export function upgradeToWebSocket(req, socket, head) {
  const key = req.headers["sec-websocket-key"];
  if (!key || typeof key !== "string") {
    socket.write("HTTP/1.1 400 Bad Request\r\nConnection: close\r\n\r\n");
    socket.destroy();
    return null;
  }
  const accept = createHash("sha1").update(key.trim() + WS_GUID).digest("base64");
  socket.write(
    "HTTP/1.1 101 Switching Protocols\r\n" +
      "Upgrade: websocket\r\n" +
      "Connection: Upgrade\r\n" +
      `Sec-WebSocket-Accept: ${accept}\r\n` +
      "\r\n"
  );
  const ws = new WebSocketConnection(socket);
  if (head && head.length > 0) {
    ws._onData(head);
  }
  return ws;
}
