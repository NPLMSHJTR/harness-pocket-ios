// mock-dsh：按 dsh-Go 仓库中可核对的线格式实现的模拟引擎，用于在没有 DSH 的机器上
// 跑通"登录 → 一元调用 → mux → 流式回复"整条链路。
//
// 已按源码复刻的部分：
//   · GET /?token=… → 303 + Set-Cookie: dsh-auth-<base64url(sha256(authority))>
//   · POST /api/<endpoint>，信封 {type:"client-request", rpcId, method, payload:{args}}
//   · 响应 {type:"server-response", rpcId, result:{ok:true,value}|{ok:false,error}}
//   · WS /api/remote.mux，帧 open/item/end/cancel/error，$events 首帧必须是 ready
//   · 端点名：session/list、session/create、session/prompt、session/cancel
//
// 属于本演示自定的部分（真实主机需按 transcript.dart 的 parseFollowFrame 校准）：
//   · session/follow 的具体事件形状，见下面 emit* 函数与 README「follow 帧约定」
import { createHash, randomBytes, randomUUID } from "node:crypto";
import { createServer } from "node:http";
import { acceptUpgrade } from "./ws.mjs";

const PORT = Number(process.env.PORT || 3080);
const HOST = "127.0.0.1";
const AUTHORITY = `${HOST}:${PORT}`;
const TOKEN = randomBytes(18).toString("base64url");
const COOKIE_NAME = `dsh-auth-${createHash("sha256").update(AUTHORITY).digest("base64url").slice(0, 22)}`;
const COOKIE_VALUE = `v1.${randomBytes(12).toString("base64url")}.${randomBytes(16).toString("base64url")}`;
const COOKIE = `${COOKIE_NAME}=${COOKIE_VALUE}`;

// ---------------------------------------------------------------- 状态
let seq = 0;
const nextSeq = () => ++seq;

const sessions = new Map();
const muxes = new Set();

function seed() {
  const now = Date.now();
  const mk = (id, title, minutesAgo, messages) => {
    const s = { id, title, updatedAt: now - minutesAgo * 60000, messages };
    sessions.set(id, s);
    return s;
  };
  mk("s-01", "整理本周工作记录", 12, [
    { id: "m1", role: "user", text: "帮我把这周的笔记整理成一份周报。" },
    { id: "m2", role: "assistant", text: "我先看一下你的笔记目录，再按项目分组。" },
  ]);
  mk("s-02", "排查登录接口 401", 95, [
    { id: "m3", role: "user", text: "线上登录偶尔返回 401，帮我定位。" },
  ]);
  mk("s-03", "iOS 客户端协议笔记", 240, [
    { id: "m4", role: "user", text: "把 mux 的代际语义写成一段说明。" },
    { id: "m5", role: "assistant", text: "代际（generation）是每次 ready 握手建立的连接身份。" },
  ]);
}

// ---------------------------------------------------------------- follow 事件
function emit(stream, value) {
  stream.send({ type: "item", streamId: stream.streamId, value });
}

function snapshotOf(session) {
  return {
    type: "session-snapshot",
    seq: seq,
    session: { id: session.id, title: session.title },
    messages: session.messages.map((m) => ({ id: m.id, role: m.role, text: m.text })),
  };
}

function broadcast(session, value) {
  for (const stream of session.streams ?? []) {
    if (!stream.closed) emit(stream, value);
  }
}

function attachStream(stream, endpoint, args) {
  if (endpoint !== "session/follow") {
    stream.send({
      type: "error",
      streamId: stream.streamId,
      error: { code: "METHOD_NOT_ALLOWED", message: `stream ${endpoint} is not served by this mock` },
    });
    return;
  }
  const address = args?.request?.address ?? {};
  const sessionId = address.sessionId ?? address.id;
  const session = sessions.get(sessionId);
  if (!session) {
    stream.send({
      type: "error",
      streamId: stream.streamId,
      error: { code: "session/not-found", message: `no session ${sessionId}` },
    });
    return;
  }
  session.streams ??= new Set();
  session.streams.add(stream);
  stream.session = session;
  emit(stream, snapshotOf(session));
}

function detachStream(stream) {
  if (!stream.session) return;
  stream.session.streams?.delete(stream);
  stream.session = null;
}

// ---------------------------------------------------------------- 回合模拟
const CHUNKS = [
  "我先把这条消息拆成几步。",
  "第一步，读取工作区里的文件清单；",
  "第二步，按日期把内容归到对应的项目下；",
  "第三步，把结果写进 weekly.md，并保留原始链接。",
  "如果你希望直接发到群里，我可以再补一个发送步骤。",
];

async function runTurn(session, text) {
  const run = (session.run = { attempt: randomUUID(), aborted: false });
  const push = (event, extra = {}) => {
    const value = { type: "session-event", seq: nextSeq(), event, ...extra };
    broadcast(session, value);
  };

  const userMessage = { id: randomUUID(), role: "user", text };
  session.messages.push(userMessage);
  session.updatedAt = Date.now();
  push({ type: "message", role: "user", text });

  await sleep(220);
  if (run.aborted) return;

  push({ type: "tool-call", name: "file/list", status: "running", summary: "列出工作区文件" });
  await sleep(420);
  if (run.aborted) return;
  push({ type: "tool-call", name: "file/list", status: "ok", summary: "12 个文件" });

  let accumulated = "";
  for (let i = 0; i < CHUNKS.length; i++) {
    if (run.aborted) return;
    await sleep(240);
    accumulated += CHUNKS[i];
    broadcast(session, { type: "assistant", attempt: run.attempt, revision: i + 1, delta: CHUNKS[i] });
  }

  session.messages.push({ id: randomUUID(), role: "assistant", text: accumulated });
  session.updatedAt = Date.now();
  broadcast(session, { type: "turn-end", reason: "completed" });
  notifySessionsChanged();
}

const sleep = (ms) => new Promise((r) => setTimeout(r, ms));

// ---------------------------------------------------------------- RPC
const rpcHandlers = {
  "session/list": () => ({
    value: {
      items: [...sessions.values()]
        .sort((a, b) => b.updatedAt - a.updatedAt)
        .map((s) => ({
          id: s.id,
          title: s.title,
          updatedAt: s.updatedAt,
          messageCount: s.messages.length,
          archived: false,
        })),
    },
  }),
  "session/create": (_args, res) => {
    const id = `s-${randomBytes(3).toString("hex")}`;
    sessions.set(id, { id, title: "新对话", updatedAt: Date.now(), messages: [] });
    notifySessionsChanged();
    res({ value: { sessionId: id, agentPreset: null } });
  },
  "session/prompt": (args, res) => {
    const request = args?.request ?? {};
    const session = sessions.get(request.sessionId);
    if (!session) return res({ error: { code: "session/not-found", message: String(request.sessionId) } });
    const text = (request.content ?? [])
      .filter((c) => c?.type === "text")
      .map((c) => c.text)
      .join("\n");
    res({ value: null });
    void runTurn(session, text);
  },
  "session/cancel": (args, res) => {
    const request = args?.request ?? {};
    const session = sessions.get(request.sessionId);
    if (session?.run) {
      session.run.aborted = true;
      broadcast(session, { type: "turn-end", reason: "aborted" });
    }
    res({ value: { accepted: true } });
  },
};

function notifySessionsChanged() {
  for (const mux of muxes) {
    if (!mux.events) continue;
    mux.events.send({
      type: "item",
      streamId: mux.events.streamId,
      value: { type: "emit", name: "sessions/changed", payload: {} },
    });
  }
}

// ---------------------------------------------------------------- HTTP
function parseCookie(header = "") {
  const found = header.split(";").map((p) => p.trim()).find((p) => p.startsWith(`${COOKIE_NAME}=`));
  return found ? found.slice(COOKIE_NAME.length + 1) : null;
}

const authed = (req) => parseCookie(req.headers.cookie) === COOKIE_VALUE;

function send(res, status, body, headers = {}) {
  const payload = typeof body === "string" ? body : JSON.stringify(body);
  res.writeHead(status, {
    "content-type": typeof body === "string" ? "text/html; charset=utf-8" : "application/json; charset=utf-8",
    "content-length": Buffer.byteLength(payload),
    ...headers,
  });
  res.end(payload);
}

const server = createServer(async (req, res) => {
  const url = new URL(req.url, `http://${AUTHORITY}`);

  if (req.method === "GET" && url.pathname === "/") {
    if (url.searchParams.has("token")) {
      if (url.searchParams.get("token") !== TOKEN) {
        return send(res, 401, "launch token rejected");
      }
      return send(res, 303, "", {
        location: "./",
        "set-cookie": `${COOKIE}; Max-Age=2592000; Path=/; HttpOnly; SameSite=Strict`,
      });
    }
    if (!authed(req)) return send(res, 401, "not authenticated");
    return send(res, 200, "<!doctype html><title>dsh web (mock)</title><p>mock engine is up");
  }

  if (req.method === "POST" && url.pathname.startsWith("/api/")) {
    if (!authed(req)) return send(res, 401, { error: "not authenticated" });
    const endpoint = url.pathname.slice("/api/".length);
    const raw = await readBody(req);
    let envelope;
    try {
      envelope = JSON.parse(raw || "{}");
    } catch {
      return send(res, 400, { error: "invalid json" });
    }
    if (envelope.type !== "client-request" || typeof envelope.rpcId !== "string") {
      return send(res, 400, { error: "invalid envelope" });
    }
    const handler = rpcHandlers[envelope.method];
    if (!handler) {
      return send(res, 200, {
        type: "server-response",
        rpcId: envelope.rpcId,
        result: { ok: false, error: { code: "METHOD_NOT_ALLOWED", message: `no endpoint ${envelope.method}` } },
      });
    }
    let finished = false;
    const reply = (result) => {
      if (finished) return;
      finished = true;
      send(res, 200, { type: "server-response", rpcId: envelope.rpcId, result: { ok: true, ...result } });
    };
    const fail = (error) => {
      if (finished) return;
      finished = true;
      send(res, 200, { type: "server-response", rpcId: envelope.rpcId, result: { ok: false, error } });
    };
    try {
      const returned = handler(envelope.payload?.args ?? {}, reply, fail);
      if (returned !== undefined && !finished) reply(returned);
    } catch (error) {
      fail({ code: "internal", message: String(error?.message ?? error) });
    }
    return;
  }

  send(res, 404, "not found");
});

server.on("upgrade", (req, socket, head) => {
  const url = new URL(req.url, `http://${AUTHORITY}`);
  if (url.pathname !== "/api/remote.mux") return socket.end("HTTP/1.1 404 Not Found\r\n\r\n");
  if (!authed(req)) return socket.end("HTTP/1.1 401 Unauthorized\r\n\r\n");

  const ws = acceptUpgrade(req, socket, head);
  if (!ws) return;
  const mux = { ws, streams: new Map(), events: null, clientId: randomUUID() };
  muxes.add(mux);
  ws.mux = mux;
  ws.onclose = () => {
    muxes.delete(mux);
    for (const s of mux.streams.values()) detachStream(s);
    mux.streams.clear();
  };

  ws.onmessage = (text) => {
    let frame;
    try {
      frame = JSON.parse(text);
    } catch {
      return;
    }
    const { type, streamId } = frame;

    if (type === "open") {
      const stream = {
        streamId,
        endpoint: frame.endpoint,
        closed: false,
        send: (value) => ws.sendJSON(value),
        session: null,
      };
      mux.streams.set(streamId, stream);
      if (frame.endpoint === "$events") {
        mux.events = stream;
        emit(stream, { type: "ready", clientId: mux.clientId, host: { home: "/root/.dsh" } });
      } else {
        attachStream(stream, frame.endpoint, frame.payload?.args ?? {});
      }
      return;
    }

    if (type === "cancel" || type === "end") {
      const stream = mux.streams.get(streamId);
      if (stream) {
        detachStream(stream);
        stream.closed = true;
        mux.streams.delete(streamId);
      }
      if (type === "end") ws.sendJSON({ type: "end", streamId });
      return;
    }

    if (type === "item") {
      // 上行帧：本演示不接受业务上行数据
      return;
    }
  };
});

function readBody(req) {
  return new Promise((resolve, reject) => {
    const chunks = [];
    req.on("data", (c) => chunks.push(c));
    req.on("end", () => resolve(Buffer.concat(chunks).toString("utf8")));
    req.on("error", reject);
  });
}

seed();
server.listen(PORT, HOST, () => {
  console.log(`dsh web: http://${AUTHORITY}/?token=${TOKEN}`);
  console.log(`cookie: ${COOKIE_NAME}=…（30 天，绑定 ${AUTHORITY}）`);
  console.log("用 Ctrl+C 停止；重启后 token 变化，cookie 也会失效（本模拟器不落盘签名密钥）");
});

export { server, COOKIE, TOKEN, sessions };
