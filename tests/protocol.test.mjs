// 协议一致性测试：把 mock 引擎当成真实主机，按 dsh-Go 仓库里的线格式走一遍。
// 运行：node --test tests/
import assert from "node:assert/strict";
import { spawn } from "node:child_process";
import { after, before, describe, it } from "node:test";
import { fileURLToPath } from "node:url";
import { connectWs } from "../engine/ws.mjs";

const PORT = 3181;
const BASE = `http://127.0.0.1:${PORT}`;
let child;
let token;
let cookie;

function waitForLaunch(proc) {
  return new Promise((resolve, reject) => {
    let out = "";
    const timer = setTimeout(() => reject(new Error(`engine did not start: ${out}`)), 8000);
    proc.stdout.on("data", (chunk) => {
      out += chunk.toString();
      const m = out.match(/token=([A-Za-z0-9_-]+)/);
      if (m) {
        clearTimeout(timer);
        resolve(m[1]);
      }
    });
    proc.stderr.on("data", (c) => (out += c.toString()));
    proc.on("exit", (code) => reject(new Error(`engine exited ${code}: ${out}`)));
  });
}

before(async () => {
  child = spawn(process.execPath, [fileURLToPath(new URL("../engine/mock-dsh.mjs", import.meta.url))], {
    env: { ...process.env, PORT: String(PORT) },
    stdio: ["ignore", "pipe", "pipe"],
  });
  token = await waitForLaunch(child);
});

after(() => child?.kill());

async function login(t = token) {
  return fetch(`${BASE}/?token=${t}`, { redirect: "manual" });
}

function setCookieOf(res) {
  const raw = res.headers.get("set-cookie") ?? "";
  return raw.split(";")[0];
}

async function rpc(path, args, { cookie: c = cookie } = {}) {
  const rpcId = crypto.randomUUID();
  const res = await fetch(`${BASE}/api/${path}`, {
    method: "POST",
    headers: { "content-type": "application/json", ...(c ? { cookie: c } : {}) },
    body: JSON.stringify({ type: "client-request", rpcId, method: path, payload: { args } }),
  });
  return { status: res.status, body: res.status === 200 ? await res.json() : null, rpcId };
}

/** 收集一条流的帧，直到 predicate 命中或超时。 */
function collect(conn, streamId, { until, timeout = 8000 }) {
  return new Promise((resolve, reject) => {
    const frames = [];
    const timer = setTimeout(() => reject(new Error(`timeout, got ${JSON.stringify(frames)}`)), timeout);
    conn.onmessage = (text) => {
      const frame = JSON.parse(text);
      if (frame.streamId !== streamId) return;
      frames.push(frame.value ?? frame);
      if (until(frame)) {
        clearTimeout(timer);
        resolve(frames);
      }
    };
  });
}

const open = (conn, streamId, endpoint, args) =>
  conn.sendJSON({ type: "open", streamId, endpoint, payload: { args } });

describe("登录与 cookie", () => {
  it("错误 token 返回 401", async () => {
    const res = await login("wrong-token");
    assert.equal(res.status, 401);
  });

  it("正确 token 返回 303 并下发 dsh-auth-* cookie", async () => {
    const res = await login();
    assert.equal(res.status, 303);
    const raw = res.headers.get("set-cookie");
    assert.match(raw, /^dsh-auth-[A-Za-z0-9_-]+=v1\./);
    assert.match(raw, /Max-Age=2592000/);
    assert.match(raw, /HttpOnly/);
    cookie = setCookieOf(res);
  });

  it("没有 cookie 的 RPC 返回 401", async () => {
    const { status } = await rpc("session/list", { _request: {} }, { cookie: null });
    assert.equal(status, 401);
  });
});

describe("一元调用", () => {
  it("session/list 返回 items，并按更新时间倒序", async () => {
    const { status, body, rpcId } = await rpc("session/list", { _request: {} });
    assert.equal(status, 200);
    assert.equal(body.type, "server-response");
    assert.equal(body.rpcId, rpcId);
    assert.equal(body.result.ok, true);
    const items = body.result.value.items;
    assert.ok(items.length >= 3);
    assert.ok(items[0].updatedAt >= items[1].updatedAt);
    assert.ok(items.every((s) => typeof s.id === "string" && typeof s.title === "string"));
  });

  it("未知端点回 ok:false + METHOD_NOT_ALLOWED，而不是 HTTP 错误", async () => {
    const { status, body } = await rpc("session/nope", {});
    assert.equal(status, 200);
    assert.equal(body.result.ok, false);
    assert.equal(body.result.error.code, "METHOD_NOT_ALLOWED");
  });

  it("session/create 返回新的 sessionId", async () => {
    const { body } = await rpc("session/create", { request: {} });
    assert.equal(body.result.ok, true);
    assert.match(body.result.value.sessionId, /^s-[0-9a-f]{6}$/);
  });
});

describe("mux 与流", () => {
  it("$events 的首帧必须是 ready", async () => {
    const conn = await connectWs(`ws://127.0.0.1:${PORT}/api/remote.mux`, { Cookie: cookie });
    const frames = collect(conn, "evt", { until: (f) => f.value?.type === "ready" });
    open(conn, "evt", "$events", {});
    const [first] = await frames;
    assert.equal(first.type, "ready");
    assert.equal(typeof first.clientId, "string");
    assert.equal(typeof first.host.home, "string");
    conn.close();
  });

  it("没有 cookie 的升级被拒", async () => {
    await assert.rejects(
      () => connectWs(`ws://127.0.0.1:${PORT}/api/remote.mux`),
      /upgrade refused: HTTP\/1\.1 401/,
    );
  });

  it("session/follow 首帧是快照，且带着历史消息", async () => {
    const conn = await connectWs(`ws://127.0.0.1:${PORT}/api/remote.mux`, { Cookie: cookie });
    const done = collect(conn, "s1", { until: (f) => f.value?.type === "session-snapshot" });
    open(conn, "s1", "session/follow", { request: { address: { kind: "session", sessionId: "s-01" }, assistantStream: true } });
    const [snapshot] = await done;
    assert.equal(snapshot.session.id, "s-01");
    assert.equal(snapshot.messages.length, 2);
    assert.equal(snapshot.messages[0].role, "user");
    conn.close();
  });

  it("session/prompt 之后按序推送工具行、增量与 turn-end", async () => {
    const conn = await connectWs(`ws://127.0.0.1:${PORT}/api/remote.mux`, { Cookie: cookie });
    const frames = collect(conn, "s2", {
      until: (f) => f.value?.type === "turn-end",
      timeout: 12000,
    });
    open(conn, "s2", "session/follow", { request: { address: { kind: "session", sessionId: "s-02" } } });
    await rpc("session/prompt", {
      request: {
        requestId: crypto.randomUUID(),
        sessionId: "s-02",
        mode: "queue",
        content: [{ type: "text", text: "整理一下这周的记录" }],
      },
    });
    const got = await frames;
    assert.equal(got[0].type, "session-snapshot");

    const events = got.filter((v) => v.type === "session-event").map((v) => v.event);
    assert.equal(events[0].type, "message");
    assert.equal(events[0].role, "user");
    assert.ok(events.some((e) => e.type === "tool-call" && e.status === "ok"));

    const seqs = got.filter((v) => v.type === "session-event").map((v) => v.seq);
    for (let i = 1; i < seqs.length; i++) assert.equal(seqs[i], seqs[i - 1] + 1, "seq 必须连续");

    const deltas = got.filter((v) => v.type === "assistant");
    assert.equal(deltas.length, 5);
    assert.deepEqual(deltas.map((d) => d.revision), [1, 2, 3, 4, 5]);
    assert.equal(new Set(deltas.map((d) => d.attempt)).size, 1, "同一回合的 attempt 必须一致");

    assert.equal(got.at(-1).type, "turn-end");
    assert.equal(got.at(-1).reason, "completed");
    conn.close();
  });

  it("session/cancel 让回合以 aborted 结束", async () => {
    const conn = await connectWs(`ws://127.0.0.1:${PORT}/api/remote.mux`, { Cookie: cookie });
    const frames = collect(conn, "s3", { until: (f) => f.value?.type === "turn-end", timeout: 12000 });
    open(conn, "s3", "session/follow", { request: { address: { kind: "session", sessionId: "s-03" } } });
    await rpc("session/prompt", {
      request: { requestId: crypto.randomUUID(), sessionId: "s-03", mode: "queue", content: [{ type: "text", text: "长任务" }] },
    });
    await new Promise((r) => setTimeout(r, 400));
    await rpc("session/cancel", { request: { sessionId: "s-03" } });
    const got = await frames;
    assert.equal(got.at(-1).reason, "aborted");
    conn.close();
  });

  it("cancel 一条流之后，服务端不再向它推数据", async () => {
    const conn = await connectWs(`ws://127.0.0.1:${PORT}/api/remote.mux`, { Cookie: cookie });
    let afterCancel = 0;
    const ready = new Promise((resolve) => {
      conn.onmessage = (text) => {
        const frame = JSON.parse(text);
        if (frame.value?.type === "session-snapshot") resolve();
        else if (frame.value?.type === "assistant") afterCancel++;
      };
    });
    open(conn, "s4", "session/follow", { request: { address: { kind: "session", sessionId: "s-01" } } });
    await ready;
    conn.sendJSON({ type: "cancel", streamId: "s4" });
    await new Promise((r) => setTimeout(r, 120));
    await rpc("session/prompt", {
      request: { requestId: crypto.randomUUID(), sessionId: "s-01", mode: "queue", content: [{ type: "text", text: "再说一句" }] },
    });
    await new Promise((r) => setTimeout(r, 1200));
    assert.equal(afterCancel, 0);
    conn.close();
  });
});
