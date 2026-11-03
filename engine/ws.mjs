// 极简 WebSocket（RFC 6455），仅覆盖本演示所需：文本帧、ping/pong、close。
// 不做分片重组与扩展协商。自己写的原因：本机无法保证能装 npm 包，
// 而 mux 只需要一条可靠的文本通道。
import { createHash, randomBytes } from "node:crypto";
import net from "node:net";

const GUID = "258EAFA5-E914-47DA-95CA-C5AB0DC85B11";

export function acceptKey(key) {
  return createHash("sha1").update(key + GUID).digest("base64");
}

export class WsConn {
  constructor(socket, { maskOutbound = false } = {}) {
    this.socket = socket;
    this.maskOutbound = maskOutbound;
    this.buffer = Buffer.alloc(0);
    this.closed = false;
    this.onmessage = null;
    this.onclose = null;
    socket.on("data", (chunk) => this.feed(chunk));
    socket.on("close", () => this.#fireClose());
    socket.on("error", () => this.#fireClose());
  }

  #fireClose() {
    if (this.closed) return;
    this.closed = true;
    this.onclose?.();
  }

  feed(chunk) {
    this.buffer = Buffer.concat([this.buffer, chunk]);
    for (;;) {
      const frame = this.#parse();
      if (!frame) return;
      const { opcode, payload } = frame;
      if (opcode === 0x8) return this.close();
      if (opcode === 0x9) {
        this.#write(0xa, payload);
        continue;
      }
      if (opcode === 0xa) continue;
      if (opcode === 0x1) this.onmessage?.(payload.toString("utf8"));
    }
  }

  #parse() {
    const b = this.buffer;
    if (b.length < 2) return null;
    const opcode = b[0] & 0x0f;
    const masked = (b[1] & 0x80) !== 0;
    let len = b[1] & 0x7f;
    let off = 2;
    if (len === 126) {
      if (b.length < 4) return null;
      len = b.readUInt16BE(2);
      off = 4;
    } else if (len === 127) {
      if (b.length < 10) return null;
      const big = b.readBigUInt64BE(2);
      if (big > 8n * 1024n * 1024n) throw new Error("frame too large");
      len = Number(big);
      off = 10;
    }
    let mask = null;
    if (masked) {
      if (b.length < off + 4) return null;
      mask = b.subarray(off, off + 4);
      off += 4;
    }
    if (b.length < off + len) return null;
    const payload = Buffer.from(b.subarray(off, off + len));
    if (mask) for (let i = 0; i < payload.length; i++) payload[i] ^= mask[i & 3];
    this.buffer = b.subarray(off + len);
    return { opcode, payload };
  }

  #write(opcode, payload) {
    if (this.closed) return;
    const len = payload.length;
    let header;
    if (len < 126) header = Buffer.from([0x80 | opcode, len]);
    else if (len < 65536) {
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
    if (!this.maskOutbound) {
      this.socket.write(Buffer.concat([header, payload]));
      return;
    }
    header[1] |= 0x80;
    const mask = randomBytes(4);
    const body = Buffer.from(payload);
    for (let i = 0; i < body.length; i++) body[i] ^= mask[i & 3];
    this.socket.write(Buffer.concat([header, mask, body]));
  }

  sendJSON(value) {
    this.#write(0x1, Buffer.from(JSON.stringify(value), "utf8"));
  }

  close() {
    if (this.closed) return;
    try {
      this.#write(0x8, Buffer.alloc(0));
    } catch {}
    this.socket.end();
    this.#fireClose();
  }
}

/** 在 http.Server 的 upgrade 事件里接管连接。 */
export function acceptUpgrade(req, socket, head) {
  const key = req.headers["sec-websocket-key"];
  if ((req.headers.upgrade || "").toLowerCase() !== "websocket" || !key) {
    socket.end("HTTP/1.1 400 Bad Request\r\n\r\n");
    return null;
  }
  socket.write(
    [
      "HTTP/1.1 101 Switching Protocols",
      "Upgrade: websocket",
      "Connection: Upgrade",
      `Sec-WebSocket-Accept: ${acceptKey(key)}`,
      "",
      "",
    ].join("\r\n"),
  );
  const conn = new WsConn(socket, { maskOutbound: false });
  if (head?.length) conn.feed(head);
  return conn;
}

/** 测试用客户端。 */
export function connectWs(url, headers = {}) {
  const u = new URL(url);
  const key = randomBytes(16).toString("base64");
  return new Promise((resolve, reject) => {
    const socket = net.connect({ host: u.hostname, port: Number(u.port || 80) }, () => {
      const lines = [
        `GET ${u.pathname}${u.search} HTTP/1.1`,
        `Host: ${u.host}`,
        "Upgrade: websocket",
        "Connection: Upgrade",
        `Sec-WebSocket-Key: ${key}`,
        "Sec-WebSocket-Version: 13",
      ];
      for (const [k, v] of Object.entries(headers)) lines.push(`${k}: ${v}`);
      socket.write(lines.join("\r\n") + "\r\n\r\n");
    });
    let buf = Buffer.alloc(0);
    const onData = (chunk) => {
      buf = Buffer.concat([buf, chunk]);
      const end = buf.indexOf("\r\n\r\n");
      if (end < 0) return;
      const head = buf.subarray(0, end).toString("latin1");
      if (!/^HTTP\/1\.1 101/.test(head)) {
        socket.destroy();
        reject(new Error(`upgrade refused: ${head.split("\r\n")[0]}`));
        return;
      }
      socket.off("data", onData);
      const conn = new WsConn(socket, { maskOutbound: true });
      const rest = buf.subarray(end + 4);
      if (rest.length) conn.feed(rest);
      resolve(conn);
    };
    socket.on("data", onData);
    socket.on("error", reject);
  });
}
