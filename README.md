# Harness Pocket — dsh-Go 的 iOS 远程客户端（竖切实现）

[简体中文](README.md) | [English](README.en.md)

这是 [dsh-Go](https://github.com/ccch1mneyyy/dsh-Go) 迁移方案里"路径 1：伴生主机 + 隧道"的可运行竖切：
引擎留在 Mac / PC / 服务器上，iOS 客户端负责连接、会话列表与流式对话。

选它的原因很直接：iOS 不提供执行自带二进制、跨平台无障碍与长期后台驻留的能力，
所以"手机本机跑 Linux 引擎"这条路在 iOS 上不成立（上游路线图也写了同一句：
「iOS：只做远程客户端」）。远程客户端是唯一能 100% 对齐功能、且审核风险最低的形态。

---

## 操作工作流与流程图

```mermaid
flowchart LR
    A["1. 启动本地/远程引擎<br/>(node engine/mock-dsh.mjs 或真实 dsh web)"] --> B["2. 跑通 12 条协议一致性测试<br/>(node --test tests/protocol.test.mjs)"]
    B --> C["3. 在 Mac Xcode 16 建工程<br/>(导入 ios/HarnessPocket/*.swift + Info.plist)"]
    C --> D["4. 添加主机与 Token 登录<br/>(Cookie 绑定 + /api/remote.mux 流式对话)"]
```

## 1. 这里有什么

```
dsh-ios/
  engine/
    mock-dsh.mjs      模拟 DSH 引擎：登录、cookie、一元调用、mux、流式回合
    ws.mjs            极简 WebSocket（RFC6455）实现，避免依赖 npm
  tests/
    protocol.test.mjs 12 条协议一致性测试（node:test）
  ios/HarnessPocket/
    HarnessPocketApp.swift   入口 + 回前台重连
    Models.swift             主机、会话、消息、错误
    Keychain.swift           token / cookie 存储
    DshConnection.swift      token→cookie 登录、RPC 信封、健康检查
    DshMux.swift             /api/remote.mux：ready、代际、流
    DshClient.swift          会话列表、建会话、发送、取消、follow
    AppState.swift           状态与事件折叠（@MainActor）
    HostsView.swift         主机列表 + 添加主机
    SessionsView.swift      对话列表、搜索、刷新
    ChatView.swift          气泡、工具行、输入区
    SettingsView.swift      能力边界、断开
    Theme.swift / Info.plist
  preview/screens.html     四个界面的静态预览（可直接在浏览器打开）
```

---

## 2. 已经验证的部分（可以现在就跑）

环境要求：Node 22+。无需安装任何依赖。

```bash
# 1) 起模拟引擎，它会把启动 URL 打印出来
node engine/mock-dsh.mjs
# dsh web: http://127.0.0.1:3080/?token=xxxxxxxx

# 2) 跑协议测试
node --test --test-force-exit tests/protocol.test.mjs
```

实测结果（本机 Node v22.22.2）：

```
✔ 12 tests / pass 12 / fail 0
  ✔ 错误 token 返回 401
  ✔ 正确 token 返回 303 并下发 dsh-auth-* cookie
  ✔ 没有 cookie 的 RPC 返回 401
  ✔ session/list 返回 items，并按更新时间倒序
  ✔ 未知端点回 ok:false + METHOD_NOT_ALLOWED（HTTP 仍是 200）
  ✔ session/create 返回新的 sessionId
  ✔ $events 的首帧必须是 ready
  ✔ 没有 cookie 的升级被拒
  ✔ session/follow 首帧是快照，且带着历史消息
  ✔ session/prompt 之后按序推送工具行、增量与 turn-end
  ✔ session/cancel 让回合以 aborted 结束
  ✔ cancel 一条流之后，服务端不再向它推数据
```

测试覆盖的正是最容易出错、也最难在真机上定位的四件事：
**cookie 与 authority 的绑定、信封的 rpcId 回显、mux 的 ready 握手、取消流之后不再推数据。**

---

## 3. 没有验证的部分（务必先读）

**Swift 代码没有编译过。** 本机是 Windows，没有 Xcode / Swift 工具链，
所以 `ios/` 下 11 个文件只做了结构检查（括号平衡、API 可用性人工核对），
没有 `xcodebuild` 结果。第一次在你的 Mac 上构建时，预计需要处理少量编译错误。

**follow 帧的细粒度形状是本演示自定的。** 仓库里能核对的都照抄了：

| 项 | 状态 | 依据 |
|---|---|---|
| `GET /?token=` → 303 + `Set-Cookie: dsh-auth-*` | **照抄** | `docs/architecture.md`、`connection.dart` |
| cookie 与 `host:port` 绑定、30 天 | **照抄** | `connection.dart` 注释 |
| `POST /api/<endpoint>` 信封 `{type:rpcId:method:payload.args}` | **照抄** | `carrier.dart` L122-143 |
| 响应 `{type:"server-response", rpcId, result:{ok,value|error}}` | **照抄** | `rpc_envelope.dart` |
| 端点名 `session/list`、`session/create`、`session/prompt`、`session/cancel` | **照抄** | `session_api.dart` |
| `session/prompt` 的 `request.{requestId,sessionId,mode,content[]}` | **照抄** | `session_api.dart` L429 |
| `/api/remote.mux` 帧 `open/item/end/cancel/error` | **照抄** | `mux.dart` 顶部注释 |
| `$events` 首帧 `ready` 含 `clientId`、`host.home` | **照抄** | `mux.dart` |
| `session/follow` 的 `request.address` 形状 | **推断** | 只用到 `address.kind == "session"`；本实现用 `{kind, sessionId}`，接真机前需核对 `DshClient.sessionAddressOf` |
| `session-snapshot` / `assistant` / `turn-end` / 工具行事件 | **自定** | 需按 `transcript.dart` 的 `parseFollowFrame` 校准 |

接入真实主机时，建议先把 `DshMux.handle` 收到的未知帧打印出来（`onUnknownFrame` 已留钩子），
按真实形状改 `AppState.apply` 一个函数即可，其余不用动。

---

## 4. 在 Mac 上把它跑起来

1. Xcode 16 → New Project → iOS → App，名字 `HarnessPocket`，Interface 选 **SwiftUI**，Language 选 **Swift**。
2. 删除模板生成的 `ContentView.swift` 与 `*App.swift`，把 `ios/HarnessPocket/` 下的 11 个 `.swift` 拖进工程（勾选 Copy items if needed）。
3. Target → General → Deployment Info 设 **iOS 16.0**。
4. Target → Info：把 `Info.plist` 的内容并进去，或直接把 Build Settings 的 `INFOPLIST_FILE` 指向本目录的 `Info.plist`（同时关掉 `GENERATE_INFOPLIST_FILE`）。
5. 若在模拟器里连本机引擎，地址填 `http://127.0.0.1:3080`；真机连同一 Wi-Fi 的电脑，填电脑的局域网 IP，并在首次弹窗允许"本地网络"。
6. 运行 → 点"添加主机" → 粘贴 `mock-dsh` 或真实 `dsh web` 打印的 token。

真机连真实主机还有一步：DSH 的 webserver 只信任 loopback 或 `--trusted-host` 的主机名。
跨设备访问时，要么给 `dsh web` 加 `--trusted-host <你的地址>`，要么走 SSH 本地转发，
让手机看到的仍是 `127.0.0.1:<端口>`。**这一步没在真实主机上验证过**，属于待办。

---

## 5. 这一版有什么、没有什么

| 能力 | 状态 |
|---|---|
| 添加主机、Keychain 存 token/cookie、健康检查 | 有 |
| 回前台自动重连（代际语义） | 有 |
| 会话列表、搜索、下拉刷新、新建会话 | 有 |
| 打开会话、follow 快照、流式增量、工具行、停止 | 有 |
| 能力边界说明（本机引擎/手机操控不可用） | 有 |
| 断线原因提示 | 有（一句话） |
| 审批卡、提问卡 | 没有（需 `$events` 的 waterfall 帧） |
| 附件、图片、Markdown 渲染 | 没有（SwiftUI 侧需引入 Markdown 渲染） |
| 插件面板、终端、文件树、自动化 | 没有（按方案属 P1/P2） |
| 分享卡、分享链接 | 没有（复用 Worker + AES-256-GCM 即可） |
| 多主机并行、后台推送 | 没有（推送需要 APNs 与服务端） |

---

## 6. 下一步（按优先级）

1. 在 Mac 上编译，修掉首轮编译错误；把 `DshMux` 的 `receive` 回调换成 async 版本。
2. 用真实 `dsh web` 抓一帧 `session/follow`，校准 `parseFollowFrame` 的字段。
3. 接 `$events` 的 waterfall，补审批卡与提问卡（这是远程体验的关键缺口）。
4. 加 Markdown 渲染（`AttributedString(markdown:)` 够用，代码块需自绘）。
5. 断线重连加指数退避与"正在重连"横幅，避免用户以为消息丢了。
6. 附件：PhotosPicker + `session/uploadFileBinary`。
7. 分享：`RepaintBoundary` 等价物（`ImageRenderer`）+ `UIActivityViewController`。
8. iPad 分栏（`NavigationSplitView`）。
9. 上架前：`PrivacyInfo.xcprivacy`、账号删除（若加账号）、AGPL 与品牌授权确认。

---

## 7. 许可与署名

本目录的代码是**独立实现**，只参考了 dsh-Go 的公开文档与协议形状，没有复制其源码。
dsh-Go 本身以 AGPL-3.0 发布，`sdk/`、`examples/` 为 MIT，名称、标识、Deepy 与鲸娘形象不在开源授权内。
若你要发布这个客户端，请先读上游 `ASSETS.md` 与 README 的"授权范围与再发布"一节，
并注意 AGPL 与 App Store 条款的长期冲突（2011 年 VLC 因此下架）。
