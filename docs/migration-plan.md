# dsh-Go 项目解析与 iOS 版实现方案

> 分析对象：`https://github.com/ccch1mneyyy/dsh-Go`（main 分支，2026-11-03 快照，8e36cdb）
> 文档性质：前两章为对现有代码的事实性分析，第三章为工程方案建议（推断性内容已在文中标注）
> 说明方式：文中标注「实测」的条目来自对仓库文件树与源码的直接读取；标注「推断」的条目是方案判断，不是既成事实

---

## 0. 结论摘要

1. **dsh-Go 的实质是一个"壳 + 客户端 + 运行时打包器"的三段式产品**：Flutter 原生界面负责体验，纯 Dart 客户端负责协议，Android 侧用 PRoot 在应用私有目录里跑一个 Ubuntu + Node + `@deepseek-ai/dsh` 的 Linux 用户态，把 `dsh web` 起在 `127.0.0.1` 上，App 再当它的浏览器。
2. **代码的绝大部分与平台无关**：`app/lib` 有 765 个 Dart 文件、9.71 MB，其中真正依赖 Android 的只有 `runtime/`、`phone/`、`pets/`、`notify/`、`launch/` 等少数几个目录；协议层 `packages/dsh_client`（41 文件、0.62 MB）与远程层 `packages/dsh_remote`（17 文件、0.22 MB）是纯 Dart，可以在 iOS 上原样运行。
3. **iOS 无法复制"本机跑 Linux 引擎"这条主线**。iOS 禁止应用 fork/exec 任意可执行文件、禁止第三方 App 使用 JIT、不提供跨应用的无障碍注入能力。这不是工程难度问题，是平台规则问题。上游作者在自己的路线图里也写下了同一判断：「iOS：只做远程客户端（iOS 不允许本地运行 Linux 环境）」（ccch1mneyyy, "docs/roadmap.md"）。
4. **因此"功能对等"要重新定义**：远程主机路径（SSH / DSH Remote / 直连 HTTP）可以做到接近逐项对等；本机引擎与手机操控两条线在 iOS 上不可对等，只能给出替代形态。方案文档第 3.1 节给出对等矩阵。
5. **技术选型建议是"Flutter 复用 + Swift 平台层"，不是重写原生**。理由是 9.7 MB 的产品逻辑里，界面、状态、协议都是平台中立的；用 SwiftUI 重写等于从零复刻 765 个文件的行为细节，收益（原生手感）远小于成本（6–12 个月）。
6. **三个必须先解决的非技术风险**：AGPL-3.0 与 App Store 条款的长期冲突（VLC 2011 年被下架是公开先例）、品牌与吉祥物素材不在开源授权内、上游明确"暂不接受外部 PR"且要求改造前联系作者。

---

## 1. 我对这个项目的理解

### 1.1 定位：一个装在手机里的 DSH 宿主

dsh-Go 不是"DeepSeek 官方 App"，它是一个社区客户端。README 的自我描述是"DeepSeek Harness 的 Android 客户端。手机上直接跑，也能遥控你电脑上的 DSH"（ccch1mneyyy, "README.md"）。这句话定义了两种运行形态，而这两种形态在代码里是完全不同的两条路径，最后汇合到同一个 `DshClient` 接口：

| 形态 | 引擎位置 | 传输 | 能力边界 |
|---|---|---|---|
| 本机引擎 | 手机内 PRoot 中的 Ubuntu + Node + `@deepseek-ai/dsh` | `http://127.0.0.1:<port>` + WebSocket | 全功能，含手机操控、终端、本地文件 |
| 远程主机 | 电脑/服务器上的 DSH | SSH 本地端口转发，或 DSH Remote 的加密隧道 | 取决于主机；手机操控不可用，网页版入口受限 |

这个设计的巧妙之处在于：**UI 和状态层不需要知道引擎在哪里**。它只面对 `DshCarrier` 抽象，本机是 HTTP carrier，远程是隧道 carrier。

### 1.2 分层结构（实测，依据 `packages/dsh_client/lib/dsh_client.dart` 的库注释与源码）

```
┌───────────────────────────────────────────────────────────────┐
│ Flutter UI            app/lib/ui（513 文件，5.4 MB）           │
│ Riverpod 状态          app/lib/state（约 100 个 Provider 文件）│
├───────────────────────────────────────────────────────────────┤
│ ChatTranscript        packages/dsh_client/src/transcript.dart  │
│                       事件 → 聊天条目的 reducer（41 KB）        │
├───────────────────────────────────────────────────────────────┤
│ DshClient             会话/提示/历史/审批/模型/供应商           │
│                       session_api.dart 48 KB、models.dart 65 KB│
├───────────────────────────────────────────────────────────────┤
│ DshMux                /api/remote.mux 上的逻辑流复用            │
│                       代际(ready)、重连退避、待答请求账本        │
├───────────────────────────────────────────────────────────────┤
│ DshRpc                POST /api/<namespace>/<method>（一元调用）│
├───────────────────────────────────────────────────────────────┤
│ DshCarrier            可插拔传输：HTTP+WS / SSH / 加密隧道      │
└───────────────────────────────────────────────────────────────┘
```

`dsh_client.dart` 的注释把这条链写得很清楚：Carrier 负责搬字节，Rpc 负责一元调用，Mux 负责多路流，Client 负责业务语义，Transcript 负责把事件流折叠成聊天气泡（ccch1mneyyy, "packages/dsh_client/lib/dsh_client.dart"）。**这条分层的下半部分完全不依赖 Flutter，也不依赖 Android**，这是 iOS 迁移能省下大部分工作量的根本原因。

### 1.3 代码规模实测

我用 GitHub Trees API 拉取了全仓库 5191 个条目，按目录统计如下（实测，字节数来自 API 返回的 `size`）：

| 目录 | 文件数 | 体积 | 性质 |
|---|---|---|---|
| `app/lib` | 765 个 `.dart` | 9.71 MB | 界面 + 状态 + 本地化 |
| `app/test` | 835 个 `.dart` | 6.87 MB | Widget/单元测试，测试量约为源码的 0.7 倍 |
| `app/android`（Kotlin） | 286 个 `.kt` | 2.12 MB | 其中 `dsh_app` 包内 178 个 / 1.6 MB |
| `packages/dsh_client/lib` | 41 个 `.dart` | 0.62 MB | 纯 Dart 协议客户端 |
| `packages/dsh_remote/lib` | 17 个 `.dart` | 0.22 MB | 噪声握手 + 中继 + WebRTC |
| `runtime/bridge/dsh-go-bridge` | 15 个 `.js` | 0.20 MB | 引擎侧 HTTP/WS 桥 |
| `app/lib/l10n/parts` | 94 个 ARB 分片 | — | 中英双语，`l10n_merge.py` 生成 |

单文件体量也说明了复杂度分布：`ui/chat/chat_screen.dart` 96 KB、`state/sessions_state.dart` 与 `session_api.dart` 各约 48 KB、`models.dart` 65 KB、`dsh_go_api.dart` 54 KB。**聊天页一个文件就相当于一个小型 App**，这类文件在 iOS 上要重点做真机验证。

### 1.4 本机引擎：能跑起来的关键在"执行权限"，不在 Linux

这一节是理解"为什么 iOS 做不到"的关键，值得展开。

Android 侧的运行时启动链路（实测，依据 `app/android/.../runtime/` 下 30 个 Kotlin 文件与 `docs/architecture.md`）：

1. **安装**：App 内置一份 Ubuntu 24.04 的 rootfs 压缩包，用 `RuntimeInstaller.kt` + `TarExtractor.kt` + `ParallelXZInputStream.kt` 解压到应用私有目录，校验版本后写 `manifest.json`。
2. **可执行文件从哪来**：proot 及其依赖以 `lib*.so` 的形式放进 `jniLibs`，靠 `useLegacyPackaging = true` 让系统把它们解压到 `nativeLibraryDir`——**这个目录是 Android 上少数允许 `exec` 的应用私有路径**。
3. **为什么 `targetSdk = 28`**：Android 10 起禁止应用私有目录里的文件执行，把 targetSdk 钉在 28 是 Termux 同款规避手段（ccch1mneyyy, "docs/architecture.md"）。
4. **进程模型**：`DshProcess.kt` 用 `ProcessBuilder` 起 proot，proot 里再起 `dsh web`；`DshService.kt` 是前台服务，负责在切后台后继续存活；`RuntimeController.kt`（40 KB）是一个显式状态机，管 `notInstalled → installing → installed → starting → running → stopping → error`。
5. **怎么知道引擎好了**：从 stdout 里正则抓 `?token=...` 的启动 URL，再探测端口是否真的 accept，两个条件都满足才回调 `onReady`（`DshProcess.kt` 里的 `TOKEN_PARAM` 与 `failStart("token seen but port ... never accepted connections")`）。
6. **日志怎么不丢**：日志按约 100 ms 一批经 EventChannel 推送，每条带单调递增 `seq`；App 先订阅再取快照，只接 `seq > throughSeq` 的批次，保证快照与批次既不重叠也不漏行。这个设计比"直接 tail 日志"严谨得多，iOS 侧若做同类功能应照搬。
7. **收尾**：proot 忽略 SIGTERM，所以停止顺序是"先给 node 发信号，再给 proot 发 SIGQUIT 杀掉全部 tracee"；`RuntimeProcessOwnership.kt` 用 cwd 与标记识别自己拉起的进程，避免误杀。

**这条链路的每一环都建立在"应用可以创建进程并执行任意二进制"之上。** iOS 的沙盒从设计上就不提供这个能力。

### 1.5 通信协议：从 launch token 到多路复用

这是迁移时最值得原样保留的部分，我把它拆成四步（实测，依据 `connection.dart`、`mux.dart`、`carrier.dart`）：

**第一步，换取会话 cookie。** `dsh web` 启动后打印 `http://127.0.0.1:3080/?token=...`。App 用这个 token 发 `GET /?token=...`，主机回 `303` 并 `Set-Cookie: dsh-auth-<base64url(sha256(authority))>=v1....`。cookie 与 `host:port` 绑定，默认 30 天有效，签名密钥存在 `$DSH_HOME/.credentials.yaml`，所以只要 `DSH_HOME` 不变，重启引擎不需要重新登录。

**第二步，过"主机围栏"。** DSH 的 webserver 只接受 loopback 或 `--trusted-host` 的 Host 头，拒绝任何与 Host 不一致的 `Origin`，也拒绝 `sec-fetch-site: cross-site`。Dart 的 `HttpClient` 默认不发 `Origin`，所以客户端永远不添加它；穿隧道时用 `hostHeader` 覆盖，让主机看到的仍是 `127.0.0.1:<port>`。`ownUri()` 还做了一层防泄漏：只有确认"这个 URL 指向本引擎"时才允许带 cookie 去请求，避免把 cookie 发给任意地址。

**第三步，一元调用。** 所有业务方法都是 `POST /api/<namespace>/<method>`，返回 `{ok, value}` 或 `{ok: false, error}`。

**第四步，多路流。** 一条 WebSocket `/api/remote.mux`，帧格式极简：

```
client → host   {"type":"open","streamId":"<uuid>","endpoint":"session/follow","payload":{"args":{...}}}
                {"type":"item","streamId":"..","value":...}
                {"type":"end","streamId":".."} / {"type":"cancel","streamId":".."}
host → client   {"type":"item"|"end"|"error", ...}
```

每条连接的第一条流必须是 `$events`，它的首个 item 必须是 `{"type":"ready","clientId":"..","host":{"home":".."}}`。这个 `ready` 定义了一个"代际（generation）"。代际是整套重连语义的锚点：

- 连接断了以后，**什么都不重放**。断线期间的单向通知就丢了；未回答的审批/提问会带着同一个 `eventId` 重新投递；所有逻辑流必须在新的代际里重新打开，follow 类流会拿到一份新快照。
- 重连退避是 0.5 / 1 / 2 / 4 / 8 / 10 秒，末档循环，带 50–100% 抖动，与官方网页端一致。
- `pendingRequests` 维护"本代际内已送达但未答复"的审批与提问，按到达顺序排列——这是"断线后审批卡还在"的实现基础。

**这套语义对 iOS 尤其重要**：iOS 切后台会挂起进程，WebSocket 必断。已有的"代际 + 快照重开"设计天然适配"回前台重连"，不需要另造一套。

### 1.6 状态与界面的组织方式

`app/lib/state` 下约 100 个文件，几乎一个文件一个 Provider 家族，命名即职责：`sessions_state`、`chat_state`、`composer_insert`、`queue`（在 `compose_inbox.dart`）、`approvals`（分散在 chat 相关文件）、`models_state`、`providers_state`、`engine_settings_state`、`phone_state`、`hosts_state`。

界面按功能切分，`ui/` 下 513 个文件、5.4 MB，最大的几块是：

| 模块 | 文件数 | 说明 |
|---|---|---|
| `ui/chat` | 114（1.7 MB） | 聊天页、消息渲染、工具卡、`dsh_ui` 插件渲染器（26 文件）、`render`（11）、`dock`（6） |
| `ui/plugins` | 49 | 插件市场、详情、配置表单 |
| `ui/common` | 42 | 设计系统：玻璃卡片、动效、图标 |
| `ui/settings` | 33 | 设置信息架构（对应 `docs/design/settings-ia.md`，97 KB 的设计文档） |
| `ui/bots` | 29 | DS Bot 团队与会话 |
| `ui/shell` | 28 | 抽屉、三栏自适应、会话搜索 |
| `ui/theme` | 19 | 六套主题色、桌面图标、字体 |

值得注意的设计取向：**聊天界面不是官方 Web 的套壳，是重写的原生渲染**。Markdown 用 `gpt_markdown`，代码高亮用 `re_highlight`，公式用 `val_latex_flutter`，终端用 `xterm`，这些都是纯 Dart 包，iOS 上行为一致。官方网页版只作为"兜底入口"，靠注入脚本 `dsh_web_open.js` 模拟点击落到目标页面（`docs/official-parity.md` 最后一节详述了这套深链策略）。

### 1.7 插件体系：这是整个项目最有野心的部分

dsh-Go 的插件不是"网页 iframe"，而是**宿主侧插件 + App 侧原生渲染器**的两段式。协议在 2026-10-25 冻结为 v1，之后以 v1.1、v1.2 增量扩展（ccch1mneyyy, "docs/design/native-plugins-protocol.md"）。

三段结构：

1. **声明**：插件在 `package.json` 的 `dshGo` 字段里声明协议版本、显示名、图标、需要的内容（`wants: ["draft","clipboard","message"]`）和四类贡献点：`composer.actions`（输入框上方胶囊）、`message.actions`（消息长按菜单）、`composer.strip`（输入框上方状态条）、`panels`（面板）。
2. **宿主侧桥**：`runtime/bridge/dsh-go-bridge` 是一个零依赖的 Cordis 插件，往引擎里挂 `/dsh-go/v1/*` 路由：
   - `GET /contributions?v=1&locale=…` 拿全部贡献（带 ETag）
   - `GET /views/<pkg>/<id>?sessionId=…` 拿一个面板的视图 + 初始数据
   - `WS /stream` 按 `{pkg,id,scope}` 订阅数据，合并补丁、心跳、重连补拉，**推送上限 4 Hz**
   - `POST /invoke` 把点按交给插件 handler，返回白名单效果，**3 秒窗口**内由 App 执行，超时不执行
   - `GET /assets/<pkg>/<path>` 供图片组件取图
3. **视图协议**：视图是一棵 JSON 组件树，组件集由 App 定义，样式被限制在枚举内（允许的颜色、语义字号、跨度），**不允许任意 CSS、字体文件、尺寸、透明度、渐变和动画**，公式走受限求值器。这个约束让"跨平台渲染器"成为可能——Android 用它渲染，iOS 也能用它渲染。

从迁移角度看，**这是好消息**：视图协议是平台中立的，`app/lib/ui/chat/dsh_ui`（26 个文件）是 Flutter 代码，iOS 上直接复用；Swift 侧只需要补齐 `effects` 的动作映射（打开链接、复制、分享、toast）。

### 1.8 远程通道：三条路，一个抽象

`packages/dsh_remote` 解决的是"没有 HTTP 通道时怎么到主机"：

- **SSH**：用 `dartssh2` 建连接，在本地开一个端口转发，把远端 `dsh web` 映射到 `127.0.0.1:<转发端口>`，然后照常走 HTTP carrier。这是最省事的一条。
- **DSH Remote 中继**：账号登录、设备身份、主机列表带密钥钉扎，走 WebSocket 中继 + **Noise IK** 握手（`src/crypto/noise_ik.dart`，17 KB，纯 Dart 实现），之上再跑 `DshCarrier`。中继只看到密文。
- **直连（WebRTC）**：`WebRtcTransport` 走 LAN / P2P / TURN，由 `peerConnector` 选择性启用，为 `null` 时全程走中继。

三条路都收敛到 `DshCarrier`，所以"UI 不知道引擎在哪"这个性质在远程场景也成立。对 iOS 的意义：`cryptography`、`dartssh2` 都是纯 Dart；`flutter_webrtc` 有 iOS 实现。**远程这块在 iOS 上基本是免费复用**，只需处理后台挂起与本地网络权限。

### 1.9 服务端与周边

仓库里还有 `services/share-worker`（Cloudflare Worker，分享链接的存储与去重）、`site/`（官网）、`market/`（插件索引）、`infra/forum`（Discourse 部署）、`sdk/plugin-kit`（插件作者工具包，含 220 KB 的 JSON Schema）。

分享链路的加密设计值得单独说，因为它决定了 iOS 侧只需复用而不必重做（ccch1mneyyy, "docs/design/share-links.md"）：

- 明文 → gzip → **AES-256-GCM**（12 字节随机 IV、无 AAD、16 字节 tag），密钥 32 字节随机、base64url 无填充（43 字符）
- 密钥只出现在链接的 `#k=` 片段里，浏览器不会把 `#` 之后的内容发给服务器，Worker 也不记录片段的日志
- 每条链接一把新密钥，服务端只存密文和 `deleteToken`

### 1.10 值得继承的工程约束

`AGENTS.md` 里有几条硬规则，对 iOS 分支同样适用，我在方案里默认沿用它：

- 不接受外部 PR；不手改生成物（l10n、`dsh_ui` 产物、被补丁覆盖的引擎文件），改输入再跑生成器
- 界面文案中英同步（94 个 ARB 分片 + `l10n_merge.py --check`）
- 凭据不回显、不持久化明文、不外发未检查的日志
- 危险操作（删会话、改权限）以主机回答为准，失败要有稳定错误码，不静默吞掉
- 手机操控、PRoot、更新安装这类改动**必须在真机验证**，桌面端结果不能替代

---

## 2. 迁移思路

### 2.1 先把代码分成三堆

我不按"功能"分，按"能不能搬"分。这是整个方案的第一性判断（实测分类，依据目录与 import 关系）：

| 分类 | 内容 | 体量 | iOS 处理 |
|---|---|---|---|
| **A. 原样复用** | `packages/dsh_client`、`packages/dsh_remote`、`ui/chat` 的渲染层、`state/*`、`l10n`、`theme`、`share_hosted` 的加密、`ui/settings` 的非平台项 | 约 6.5 MB Dart | 不改代码，只做编译与真机验证 |
| **B. 换实现** | `runtime/`、`notify/`、`voice/`、`media/`、`links/`、`files` 相关、`plugins/native` 的平台调用 | 约 0.6 MB Dart + 2.1 MB Kotlin | Dart 侧抽接口，Swift 侧重写实现 |
| **C. 不可移植** | `phone/`（手机操控）、`pets/` 的跨应用悬浮、`launch` 的启动器图标/快捷方式、`update`（APK 自更新）、PRoot 运行时 | 1.6 MB Kotlin + 部分 Dart | 删除、降级或改语义 |

### 2.2 关键判断：iOS 上"本机跑引擎"不成立

这一节我给三条独立证据，而不是一句"苹果不允许"。

**证据一：iOS 应用不能创建进程、不能执行自带二进制。** iSH 项目在自己的技术说明里把限制讲得最清楚：iOS 沙盒不允许应用派生多个进程，也不允许执行新的原生代码，"操作系统禁止它"（"iSH, JIT, and EU"）。iSH 能做 Linux 是因为它自己实现了内核层翻译（把 Linux 进程映射成 iOS 线程组）和指令解释器，**不是因为它获得了执行权限**。

**证据二：第三方 App 拿不到 JIT。** 同一篇说明指出，Apple 不向普通第三方应用授予运行时生成机器码的权限；UTM SE 的遭遇也印证了这条边界（App Review 以 2.5.2 拒绝带 JIT 的模拟器）。Node.js 的移动版移植因此在 iOS 上以 **jitless V8** 运行，连 `WebAssembly` 全局对象都不存在（fogtape, "docs/FAQ.md"）。

**证据三：嵌入式 Node 无法派生 shell。** nodejs-mobile 系的 FAQ 明确写着：`child_process.spawn()`、`fork()` 等创建新进程的 API 在移动端会撞上权限问题；`process.exit()` 在 App Store 规则下也不允许（fogtape, "docs/FAQ.md"）。而 DSH 引擎的价值恰恰在于"执行命令、改文件、跑工具"——设置里就有"引擎参数 › 命令执行（超时、输出上限）"和终端页。**没有 `child_process`，本机引擎就退化成一个只能聊天、不能干活的壳。**

**再加上一条旁证**：上游作者在自己的路线图 P4 里写的是「iOS：只做远程客户端（iOS 不允许本地运行 Linux 环境）」（ccch1mneyyy, "docs/roadmap.md"）。这说明项目方对这条边界的判断与上面三条一致。

结论：**iOS 版的"本机引擎"只能是三种东西之一——轻引擎（受限能力）、模拟器（极慢且审核高风险）、或者根本不在手机上（远程/伴生）。**第 3.5.3 节展开比较。

### 2.3 于是，"功能对等"要这样定义

我把官方功能对照表（`docs/official-parity.md`，逐项核对过 DSH 0.2.1-rc.2 的网页端）当作需求基线，给每一行标 iOS 的落地方式：

| 能力簇 | Android 现状 | iOS 可达到 | 差距性质 |
|---|---|---|---|
| 对话、输入、插话、排队、审批、提问、工具卡、待办、目标、上下文环 | 原生 | **逐项对等** | 无 |
| 会话管理（搜索、文件夹、归档、待确认标记、未读） | 原生 | **逐项对等** | 无 |
| 模型与供应商、Agent 预设、引擎参数、权限预设 | 原生 | **逐项对等** | 无 |
| 插件（市场、安装、配置、原生面板、Cordis 列表） | 原生 | **对等，但"安装到本机"不可用** | 主机侧才执行插件，远程主机不受影响 |
| 工作区文件树、文档预览、终端、后台任务、子代理、智能体团队 | 原生 | **对等（限远程主机）** | 本地无引擎即无本地文件树与 pty |
| 自动化任务、会话导出、轨迹 | 原生 | **逐项对等** | 无 |
| 分享卡、分享链接、分享码、回放 | 原生 + Worker | **对等** | 需自有域名或复用作者域名 |
| 网页版兜底、深链 | WebView + 注入脚本 | **对等（需重做注入桥）** | WKWebView 的 cookie/存储隔离不同 |
| 手机操控（读屏、点按、悬浮条、三档确认） | 1.6 MB Kotlin + 无障碍 | **不可用** | 平台不提供跨应用自动化 |
| 本机引擎、本机终端、本机文件、桌面桌宠、图标切换、磁贴、APK 自更新 | 原生 | **不可用 / 需替代形态** | 平台规则 |
| 系统集成（分享进来、快捷方式、通知） | Intent / 前台服务 | **可做，方式不同** | Share Extension / App Intents / APNs |

**"功能对等"的诚实表述是**：远程路径 100% 对等；本机路径 0%；系统集成换形态对等；手机操控没有对等物。任何声称"iOS 完整复刻 dsh-Go"的方案都会在第一次 App Review 或第一次真机后台测试时破产。

### 2.4 复用策略：为什么是 Flutter，而不是 SwiftUI 重写

| 维度 | Flutter 复用（推荐） | SwiftUI 重写 |
|---|---|---|
| 起步成本 | 新增 `ios/` 平台层 + 平台抽象，界面基本不动 | 复刻 765 个 Dart 文件的行为，含 96 KB 的聊天页 |
| 协议一致性 | 与 Android 共用同一份客户端，bug 只修一次 | 协议要重写一遍，双端行为漂移 |
| 原生手感 | 中（自绘玻璃、自绘输入框，本来就不是 Material 原生） | 高（原生滚动、原生文本选择、原生转场） |
| 系统集成 | 需要桥（Widget、Live Activity、Share Extension 用 Swift 写扩展） | 直接 |
| 包体 | Flutter 引擎约增加 10–20 MB（推断） | 更小 |
| 长期维护 | 与上游同步成本低（同一套 Dart） | 上游每次改 UI 都要人工重做 |

这个项目的界面本来就是"自绘玻璃风格"，不是 Material 原生观感，所以 Flutter 在 iOS 上的"不像原生"劣势被削弱了；反过来，SwiftUI 重写要放弃 835 个已有测试。**我建议 Flutter 复用，并把系统集成面（Widget、Live Activity、Share Extension、App Intents）用 Swift 单独做扩展 target。**

### 2.5 分支与上游同步

- **建 fork，不改上游目录结构**，只新增 `app/ios/`、`app/lib/platform/`（平台接口层）、`app/ios_extensions/`（Swift 扩展）。
- **平台调用抽成接口**：把现在散落的 `MethodChannel('dsh/runtime')`、`phone_channel.dart`、`overlay_channel.dart` 收敛成 `PlatformHost` 接口族，Android 实现留在 `platform/android/`，iOS 实现放 `platform/ios/`。这样 `state/` 与 `ui/` 不再直接依赖 channel 名字，也便于写 fake 做测试。
- **跟进策略**：每月 rebase 一次上游 main；冲突热点预计在 `ui/chat`、`state/sessions_state.dart`、`l10n/parts`。l10n 是生成物，冲突时以上游 ARB 为准重新生成，不要手改。
- **测试策略**：`app/test` 的 835 个测试是 Dart VM 测试，与平台无关，**在 iOS 分支上应当继续全绿**；这是判断"迁移有没有改坏东西"的最低成本护栏。

### 2.6 合规前置（这一节建议在写第一行代码前处理）

1. **AGPL-3.0 与 App Store 的冲突是真实存在的**。GPL 系许可证要求"不得对接收者施加额外限制"，而 App Store 的使用条款与 DRM 被自由软件基金会认定为额外限制；2011 年 1 月 VLC 因此被苹果下架，直到版权方改为 MPL/LGPL 才回到商店（"Apple Pulls VLC Player from App Store Due to GPL"；"No GPL Apps for Apple's App Store"）。AGPL-3.0 比 GPLv2 更严格，**用商店分发修改版必须先取得版权方的另行许可**。
2. **品牌与素材不在开源授权内**。README 明确写着 DSH Go 的名称、标识、Deepy 与小鲸娘形象不在 AGPL 授权范围，再发布要换名换素材（`ASSETS.md`）。
3. **上游要求改造前联系作者**，并声明"暂不接受任何外部 PR"（`AGENTS.md`）。这不影响你 fork 自用，但影响你发布。
4. **App Review 的两条灰线**：2.5.2（下载/执行改变功能的代码）与 4.7（mini app、插件、模拟器）。远程执行命令属于"远程计算"，风险低；**在手机上安装并执行第三方插件属于高风险**。缓解办法很简单：iOS 版的插件安装只在远程主机侧发生，本机不提供"装插件"入口。
5. **UGC 义务**：仓库自带论坛原生客户端（Discourse）。带 UGC 的 App 需要过滤、举报、屏蔽、以及 24 小时响应承诺。若首版不想承担，iOS 版可以先移除论坛入口，只留"关于/社区"的静态页。

---

## 3. iOS 实现方案

### 3.1 功能范围

按"首发必须有 / 第二版 / 以后再说 / 不做"四档划分。分档依据是：修复成本、对日常使用的权重、审核风险。

**P0（首发，缺一不可）**

1. 引导与主机管理：添加远程主机（SSH 密码/密钥、DSH Remote 账号、手动 URL+token）、切换主机、健康检查、错误分类提示
2. 会话列表：搜索、文件夹、置顶、归档、待确认/未读标记、多选
3. 聊天：流式渲染、Markdown/代码/公式/图片、思考过程折叠、工具行、审批卡、提问卡、插话与排队、停止、重新回答、引用追问
4. 输入区：附件（相册/拍照/文件）、`/` 命令、`@` 引用、模型胶囊、上下文环、待办条、目标条
5. 会话详情：轨迹、改动/产物、文件（远程只读浏览 + 预览）、子代理列表
6. 设置：语言、外观（主题色/字号）、模型与密钥（Keychain）、权限预设、引擎参数（远程主机侧）、关于与诊断
7. 分享：分享卡（图片）、整段对话链接（AES-256-GCM + Worker）、导出会话日志
8. 网页版兜底（WKWebView + 深链注入）
9. 通知：应用内到达提醒（前台）+ 回复完成本地通知（后台短时）
10. 中英双语（ARB 已有，接入即可）

**P1（第二版）**

- 终端（xterm + 远程 pty）、后台任务、智能体团队、自动化任务编辑、Agent 预设编辑
- 插件：市场、安装（仅远程）、原生面板渲染（`dsh_ui`）、Cordis 列表
- 分享码（`.dshgo` 文件 + `dshgo://`）、Universal Link
- 语音输入（系统识别 + 引擎插件两条路）
- iPad 三栏、横屏、指针悬停
- Live Activity（任务进行中）、主屏小组件（最近会话）

**P2（以后再说）**

- 本机"轻引擎"实验（嵌入式 Node，能力受限，明确标注 Beta）
- 桌宠（仅 App 内，或灵动岛替代形态）
- 论坛/社区、DS Bot 的推送
- 用量统计与余额（依赖账号体系）
- 回放页、主题壁纸

**不做（并要在界面上给出解释，而不是静默消失）**

- 手机操控（读屏、点按、悬浮条、不打扰模式）
- 本机 PRoot 运行时、本机终端、本机文件树
- 桌面图标切换、快速设置磁贴、APK 自更新、无障碍自动恢复、Shizuku/ADB
- 浏览器侧栏（官方 Web 端默认也不启用）

### 3.2 技术选型

| 层 | 选型 | 理由 | 备选与风险 |
|---|---|---|---|
| UI 框架 | Flutter（沿用，`flutter create --platforms=ios` 补平台目录） | 复用 9.7 MB 产品代码与 835 个测试 | SwiftUI 重写：成本高、协议漂移（见 2.4） |
| 状态管理 | Riverpod 3（沿用） | 已有 100 个 Provider 的依赖图 | 无 |
| 协议客户端 | `dsh_client` 原样 | 纯 Dart，无平台依赖 | 无 |
| 远程传输 | `dsh_remote` + `dartssh2` + `flutter_webrtc` | 都是纯 Dart 或有 iOS 实现 | WebRTC 需 pods；仅数据通道时不需要摄像头权限 |
| 安全存储 | Keychain（`flutter_secure_storage` 的 iOS 实现） | 存 cookie、API Key、分享密钥 | 接入前核对该包当前版本 API，`kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly` |
| 本地数据库 | 沿用现有（`shared_preferences` + 文件缓存） | 设置与草稿量不大 | 若会话缓存变重，引入 SQLite（推断） |
| 网络明文 | ATS 例外 `NSAllowsLocalNetworking` | 本机/局域网 `http://` 需要它 | 不要用 `NSAllowsArbitraryLoads`，审核会问 |
| 局域网发现 | `NSLocalNetworkUsageDescription` + `NSBonjourServices` | iOS 14+ 访问局域网要授权 | 直连 LAN 主机会弹权限框，被拒要有手动 IP 兜底 |
| 后台任务 | `BGProcessingTask`（仅清理/补拉） | 不能长期跑 socket | 真正的"后台完成"要靠服务端会话 + 推送 |
| 推送 | APNs（自建或复用 Worker） | 唯一可靠的后台到达手段 | 需要服务端改造与证书；首版可先不做（推断） |
| 通知 | `UNUserNotificationCenter` + `UNNotificationCategory` | 替代 Android 通知渠道 | 动作按钮要重定义 |
| 实时活动 | ActivityKit（iOS 16.1+） | "任务进行中"的合理替代 | 需要 Widget Extension |
| 语音 | `SFSpeechRecognizer` + `AVAudioSession` | 系统识别优先，与 Android 策略一致 | 需 `NSSpeechRecognitionUsageDescription`；部分语言需联网 |
| 相册/文件 | PHPicker、UIDocumentPicker、QuickLook | 无需相册读权限（PHPicker 设计如此） | 保存图片需 `NSPhotoLibraryAddUsageDescription` |
| WebView | `webview_flutter_wkwebview` | 与 Android 同一套 Dart API | WKWebView cookie 与 app 的 HttpClient 不共享，登录态要单独注入 |
| 构建与分发 | Xcode + fastlane + TestFlight | 标准路径 | 需要 macOS 构建机（当前仓库 CI 只有 Linux runner，实测 `.github/workflows` 下 3 个文件） |
| 最低版本 | iOS 16.0（建议） | ActivityKit 16.1、SwiftUI 成熟度、覆盖率 | 若放弃 Live Activity 可降到 15；iOS 17 起才强制隐私清单（推断，接入前核对当年要求） |

### 3.3 模块划分

Dart 侧新增一层"平台接口"，把现有的 channel 调用收进去。目录建议：

```
app/
  lib/
    platform/                     ← 新增：平台接口层（Dart）
      platform_host.dart          抽象：RuntimeHost / NotifyHost / FilesHost
                                  / VoiceHost / ShareHost / DeviceHost
      android/                    现有 MethodChannel 实现的搬迁
      ios/                        iOS 实现（调用 Swift）
      fakes/                      测试替身（让 835 个测试继续跑）
    ui/ state/ l10n/ ...           ← 基本不动
  ios/
    Runner/
      AppDelegate.swift
      Platform/
        RuntimeBridge.swift       运行环境（iOS 版：远程/轻引擎）
        SecureStore.swift         Keychain 封装（cookie、key、分享密钥）
        FilesBridge.swift         文档选择器、security-scoped bookmark、QuickLook
        NotifyBridge.swift        UNUserNotificationCenter + 分类动作
        VoiceBridge.swift         Speech + AVAudioSession
        ShareBridge.swift         UIActivityViewController、图片导出
        WebBridge.swift           WKWebView 配置、cookie 注入、JS channel
        NetworkBridge.swift       NWPathMonitor、本地网络权限状态
      UI/                         启动屏、必要时的原生页面（如权限引导）
    Extensions/
      ShareExtension/             接收分享（文字/图片/文件 → 新对话）
      WidgetExtension/            主屏小组件 + Live Activity
    Intents/                      App Intents（新对话、最近会话、语音输入）
```

依赖方向必须是单向的：`ui → state → platform 接口 → (android|ios) 实现`。反向依赖一律禁止，否则 iOS 分支会退化成"到处 if (Platform.isIOS)"。

### 3.4 界面结构

**信息架构**（沿用 Android 的六分区设置，因为上游有 97 KB 的 `settings-ia.md` 设计过）：

```
启动
└─ 引导（选运行位置）
   ├─ 远程主机  → 添加主机（SSH / DSH Remote / 手动 URL）
   └─ 本机      → iOS 上改为说明页 + "连接到电脑"（不提供安装）

主界面
├─ 抽屉（左）
│  ├─ 工作区切换 / 主机切换
│  ├─ 搜索、筛选（全部 / 待确认 / 未读 / 归档）
│  ├─ 会话列表（文件夹、长按菜单：置顶/重命名/分享/多选/归档）
│  └─ 身份栏（设置、全部功能、DS Bot）
├─ 聊天页
│  ├─ 顶栏：标题胶囊（→ 会话详情）、模型胶囊、子代理/团队徽标、定时任务钟
│  ├─ 消息流：过程折叠、工具行、审批卡、提问卡、产物卡、分享/引用操作条
│  └─ 输入区：待办条、目标条、附件、@、/、麦克风、发送/插话
├─ 会话详情（宽屏为右栏，窄屏为底部面板）
│  └─ 页签：轨迹 / 进度 / 文件 / 插件 / 子代理 / 改动
├─ 设置（AI / 能力 / 外观 / 通用 / 主机 / 帮助与关于）
└─ 全部功能（功能汇总页，含"设置"快捷卡）
```

**iOS 特有的界面调整**（这些是必须做、且 Android 版本没有的）：

1. **返回手势与导航栈**：iOS 用户习惯右滑返回。Flutter 的 `CupertinoPageRoute` 提供该手势；现有代码若用自定义转场，需要按平台切换，否则会出现"右滑没反应"的差评级问题。
2. **键盘与安全区**：输入框必须跟随 `MediaQuery.viewInsets`，并处理 iOS 的键盘预测条与中文候选栏高度变化。现有 `composer` 是自绘的，这块需要真机逐个机型过。
3. **滚动阻尼**：iOS 用 `BouncingScrollPhysics`，长列表还要处理"点状态栏回到顶部"（`ScrollController` + `PrimaryScrollController`）。
4. **触觉反馈**：`HapticFeedback` 在 iOS 上映射到 Taptic Engine，审批、发送、长按三个节点给反馈，成本低、体感提升明显。
5. **动态字体**：iOS 用户会开"更大字体"，聊天正文要能用 `MediaQuery.textScaler` 缩放而不撑破气泡。
6. **iPad**：≥840 pt 三栏（抽屉 + 聊天 + 详情），支持指针悬停与键盘快捷键（⌘N 新对话、⌘F 搜索、⌘Enter 发送）。现有 `AdaptiveScaffold` 已有阈值逻辑，主要验证 iPad 分屏（Split View）下的宽度变化。
7. **权限引导页**：iOS 的权限是一次性弹窗，拒绝后只能去设置里开。通知、麦克风、语音识别、相册写入、本地网络五个权限，每个都要有"为什么需要 + 去设置"的原生引导，不能像 Android 那样随处申请。
8. **删除 Android 专属入口**：手机操控、桌面图标、磁贴、更新检查（改为跳 App Store）、无障碍恢复。

### 3.5 关键子系统设计

#### 3.5.1 连接、凭据与重连

**复用**：`DshConnection`（token 换 cookie、Host 头覆盖、`ownUri` 防泄漏）、`DshMux`（代际、退避、待答账本）、`DshCarrier`。

**iOS 侧新增**：

- **cookie 存 Keychain**，按主机键值分开存（因为 cookie 与 `host:port` 绑定，换端口就失效，不能全局共用一份）。
- **启动即重连**：`AppLifecycleState.resumed` 时检查 `mux.state`，不在 `connected` 就 `start()`；`connectivity_plus` 的网络变化也触发一次。
- **断线语义要在 UI 上说清楚**：iOS 切后台必然断，用户回来看到的应该是"正在重新连接 + 已恢复的会话快照"，而不是"消息丢了"。已有代际机制能保证快照正确，但**界面文案要改**——Android 版没有这么频繁的断线场景。
- **ATS 与局域网**：本机/局域网 `http://` 走 `NSAllowsLocalNetworking`；公网主机强制 `https`。这一点必须在"添加主机"表单里做校验，避免用户填 `http://1.2.3.4` 后被系统静默拦截。

#### 3.5.2 聊天渲染与性能

**复用**：`transcript.dart` 的 reducer、`gpt_markdown`、`re_highlight`、`val_latex_flutter`、`dsh_ui` 渲染器。

**需要专门处理的**：

- **长会话内存**：iOS 的 jetsam 比 Android 的 LMK 更早杀进程。建议聊天列表分页加载（如每次 50 条），图片统一 `cacheWidth` 降采样，Markdown 里的大代码块做折叠 + 按需高亮。
- **流式渲染节流**：token 级增量在 iOS 上会造成过多 layout。建议按 16–33 ms 合并一次 UI 更新（Android 侧可能已有类似逻辑，需核对 `chat_reveal.dart`）。
- **文本选择**：iOS 用户会大量使用长按选择、放大镜、拖拽手柄。自绘消息气泡要确保 `SelectableText` 或 `SelectionArea` 的行为与系统一致，否则"选不中、选一半"是最容易被差评的细节。
- **图片与灯箱**：`InteractiveViewer` 的双指缩放、双击放大、下滑关闭，三个手势要按 iOS 习惯调。

#### 3.5.3 本机引擎：三条路线的诚实比较

| 方案 | 做法 | 能做什么 | 不能做什么 | 我的判断 |
|---|---|---|---|---|
| **A. 远程/伴生引擎** | DSH 跑在 Mac/PC/服务器/容器，iOS 通过 SSH、DSH Remote 或 https 连 | 全功能：命令执行、终端、文件、插件、自动化 | 依赖另一台机器 | **推荐作为默认形态**，与上游路线图一致 |
| **B. 嵌入式 Node（轻引擎）** | 用 nodejs-mobile 系（官方到 Node 18.20.4，社区 fork 已到 Node 24.22 / 26 预览）把 libnode 嵌进 App，直接在 App 进程里跑 `@deepseek-ai/dsh` | 会话、模型调用、只读文件、部分内置工具；纯 JS 的插件可能能跑 | `child_process` 被禁 → 命令执行、终端、git、pnpm 装插件全部不可用；jitless V8 无 WebAssembly，性能低；原生模块需自备 iOS 构建 | **只能做"受限 Beta"**，且必须在界面上写明能力边界，不能宣称对等 |
| **C. ARM64 Linux 用户态模拟** | 移植 iSH 系（如 OpenMinis 的 `ish-arm64`）的 ARM64 分支，在进程内跑 Alpine/Ubuntu + Node | 完整 shell 与工具链 | 纯解释执行，iSH 自述比原生慢 5–100 倍；内存与发热吃紧；审核属 2.5.2/4.7 灰区；工程量以人年计 | **只做技术预研，不进产品路线** |

**方案 B 的最小可行定义**（如果确实要做）：把 `dsh` 以 npm 包形式预置在 App 资源里，用嵌入式 Node 起一个只监听 `127.0.0.1` 的 HTTP 服务，Dart 侧照常连；**在引擎侧禁用需要 spawn 的工具**（用配置关掉 shell 工具），UI 上把"终端""命令执行"标为不可用。这样能拿到"离线也能聊天、能读写 App 沙盒内的文件"，但拿不到"帮你干活"。

**我的建议是首版不做 B**。理由：它带来的能力增量（离线聊天）与它的维护成本（嵌入式 Node 的版本跟进、jitless 性能、原生模块）不成比例，而它带来的**预期落差**很大——用户会以为"和安卓一样"，然后发现跑不了命令。

#### 3.5.4 插件渲染与安装

- **渲染**：`dsh_ui`（26 个文件）是纯 Flutter，直接复用。iOS 只需确认 DshIcons 字体随包、图片组件走 `GET /dsh-go/v1/assets/...`、`effects` 映射到 iOS 动作（`open` → `UIApplication.open`；`copy` → `UIPasteboard`；`share` → `UIActivityViewController`；`toast` → 应用内浮层）。
- **安装**：插件装在**引擎所在的主机**上（远程主机用 pnpm），iOS 客户端只是触发器。所以"插件市场"在 iOS 上照常可用，只要主机是远程的；**"安装到本机"的入口在 iOS 上移除**。
- **风险点**：`invoke` 的 3 秒窗口是在 App 侧计时的，iOS 上要注意主线程阻塞导致的超时误判——建议用单调时钟而不是 `DateTime.now()`（如果现有实现用的是后者，这是一个可修的隐藏 bug）。

#### 3.5.5 分享链路

- **分享卡**：`RepaintBoundary` 截图 → PNG → `UIActivityViewController`。注意 iOS 的分享面板需要 `UIPopoverPresentationController` 锚点（iPad 上不给锚点会崩）。
- **分享链接**：Dart 侧 AES-256-GCM 加密不变，Worker 不变。**但 Universal Link 需要 `go.dshtui.com` 上的 `apple-app-site-association`**——这个域名属于原项目。fork 发布必须自建域名与 Worker，否则链接打不开自己的 App（会退化成浏览器回放页，功能仍在但不闭环）。
- **`.dshgo` 文件**：需要在 `Info.plist` 声明 `UTExportedTypeDeclarations` + `CFBundleDocumentTypes`，并实现 `application(_:open:options:)`。分享扩展可选，首版可以只做"从文件 App 打开"。

#### 3.5.6 通知与后台

这是 iOS 体验落差最大的地方，要说清楚"能做到什么程度"：

- **前台**：一切正常，本地通知即时。
- **刚切后台的几十秒**：iOS 会给一段"后台执行宽限期"，此时 WebSocket 可能还活着，回复完成能弹本地通知。这段窗口不可依赖。
- **长时间后台**：进程被挂起，socket 断开。**唯一的可靠方案是服务端推送**：主机侧检测到回合结束 → 调 APNs → App 收到通知 → 用户点开 → App 回前台重连、拉快照。
- **代价**：需要服务端组件（可以放在现有 Cloudflare Worker 里，配 APNs 密钥）与用户授权。**首版建议先不做 APNs**，只做"前台通知 + 回前台补拉"，并在设置里说明"iOS 不会在后台提醒你"，避免用户以为 App 坏了。

#### 3.5.7 文件、终端、语音

- **文件**：远程主机的文件树本来就是引擎侧 API，iOS 只需渲染 + 下载 + QuickLook 预览。**本地文件树随本机引擎一起消失**，不要留半残入口。
- **终端**：`xterm` 是纯 Dart 渲染器，pty 在主机侧。iOS 上软键盘会遮住半屏，需要自定义 `inputAccessoryView` 式的快捷键行（Esc、Tab、Ctrl、方向键），这是 iOS 终端类 App 的标配。
- **语音**：两条路都要保留——系统 `SFSpeechRecognizer`（快、免费、可能需联网）+ 引擎侧语音插件（准、走模型）。iOS 需要 `NSSpeechRecognitionUsageDescription` 与麦克风权限，且 `AVAudioSession` 要设成 `.playAndRecord` + `.measurement`，否则识别质量差。

#### 3.5.8 网页版兜底

Android 版靠 `dsh_web_open.js` 注入点击来"深链"到官方 Web 的某个页面（因为官方 Web 没有路由）。iOS 的差异在于：

- `WKWebView` 有独立的 cookie 存储，App 的 `HttpClient` 登录态**不会自动带过去**，必须用 `?token=...` 重新登录一次（本机/SSH 转发场景可行；DSH Remote 隧道没有 HTTP 通道，Android 版对此就是提示"去那台电脑上打开"，iOS 同样处理）。
- 注入脚本本身可复用，但 `window.__dshAppOpen` 的 JS channel 名称、时序（`didFinish` 之后注入）要重写。
- 建议 iOS 首版**只保留"打开网页版"这一个入口**，不做逐目标深链，减少维护面。

### 3.6 Android → iOS 差异对照表

| # | Android 能力 | iOS 现实 | 处理方式 |
|---|---|---|---|
| 1 | PRoot + Ubuntu + Node 本机引擎 | 不能 exec、不能 fork、无 JIT | 移除；改为远程/伴生（3.5.3） |
| 2 | 前台服务常驻，切后台不断连 | 进程挂起，socket 断 | 代际重连 + 回前台补拉；长期方案 APNs |
| 3 | 无障碍读屏 / 点按 / 悬浮条 | 无跨应用自动化 API | 移除"手机操控"，引导页说明 |
| 4 | 桌面悬浮桌宠 | 无跨应用悬浮窗 | 仅 App 内；或 Live Activity / 灵动岛替代（推断可行性） |
| 5 | 桌面图标四款切换 | 无运行时换图标（可用 `setAlternateIconName`，但需预置） | 若要做，预置 2–3 套 alternate icons |
| 6 | 快速设置磁贴 | 控制中心不开放第三方入口 | 用 App Intents + 快捷指令 + 小组件替代 |
| 7 | APK 自更新 | 商店更新 | 移除更新模块，改为"去 App Store" |
| 8 | Intent 接收分享 | Share Extension | 新建扩展 target，与主 App 用 App Group 通信 |
| 9 | `dshgo://` 深链 | URL Scheme + Universal Link | 两者都配；Universal Link 需域名 |
| 10 | MediaProjection 截屏 | ReplayKit 只能录本 App | 手机操控相关一律移除 |
| 11 | 全盘文件浏览 | 沙盒 + 文档选择器 | 只保留远程文件树 |
| 12 | 通知渠道 + 前台服务通知 | `UNNotificationCategory` + 本地通知 | 重写通知层，动作按钮重定义 |
| 13 | 权限随处申请 | 一次性弹窗，拒绝后去设置 | 每个权限做引导页（5 个） |
| 14 | `targetSdk 28` 换执行权限 | 不适用 | 无 |
| 15 | 更新包体积/ABI 分包 | App Store 自动切片（App Thinning） | 无需处理 |

### 3.7 风险登记

| ID | 风险 | 等级 | 影响 | 缓解 |
|---|---|---|---|---|
| R1 | AGPL-3.0 与 App Store 条款冲突（VLC 先例） | **高** | 无法上架或被下架 | 取得版权方书面许可 / 双许可；或改为非商店分发（自签、企业内部分发） |
| R2 | 品牌、吉祥物素材不在开源授权内 | **高** | 侵权投诉 | 换名换素材，保留上游署名（README 要求） |
| R3 | 审核认定"下载并执行代码"（2.5.2 / 4.7） | 中 | 拒审、反复沟通 | iOS 不提供本机插件安装；不内置任何可执行运行时；网页版仅作浏览 |
| R4 | UGC（论坛）合规义务 | 中 | 拒审或下架 | 首版移除论坛入口，或补齐过滤/举报/屏蔽/响应机制 |
| R5 | 隐私清单与数据披露（统计、诊断、崩溃） | 中 | 拒审 | 提供 `PrivacyInfo.xcprivacy`，逐项说明收集目的；统计默认关闭或明示 |
| R6 | 后台断连导致"回复中断"的观感 | **高** | 核心体验投诉 | 服务端会话不变 + 快速重连 + 明确文案 + 后续 APNs |
| R7 | 长会话内存（jetsam） | 中 | 崩溃 | 分页、图片降采样、按需高亮 |
| R8 | 中文输入法、候选栏、语音听写在自绘输入框里的兼容 | **高** | 打不出字 = 不可用 | 真机矩阵（iPhone SE / 数字系列 / iPad）+ 至少 3 种输入法 |
| R9 | 本地网络权限被拒后无提示 | 中 | 连不上主机 | 权限状态检测 + 手动 IP + 明确指引 |
| R10 | Flutter 玻璃模糊（`BackdropFilter`）在 iOS 上的性能 | 低-中 | 掉帧 | 低端机降级为半透明纯色 |
| R11 | 无 macOS 构建机 / 无签名流水线 | **高** | 发不出包 | 采购 macOS runner、fastlane、证书与描述文件管理 |
| R12 | 上游节奏快且不接受外部 PR | 中 | 合并冲突、功能落后 | 月度 rebase、平台接口隔离、冲突热点优先重构 |
| R13 | WKWebView 与原生登录态不共享 | 低 | 网页版要二次登录 | 用 token 重新登录；隧道主机提示不可用 |
| R14 | 终端在 iOS 的软键盘遮挡 | 低-中 | 不可用 | 自定义快捷键行 + 键盘避让 |
| R15 | iPad 分屏/台前调度下的布局抖动 | 低 | 排版错乱 | 用 `LayoutBuilder` 断点，不用设备型号判断 |

### 3.8 里程碑（以下为工作量估算，不是承诺）

| 阶段 | 交付物 | 验收标准 | 估算 |
|---|---|---|---|
| M0 骨架 | `ios/` 平台目录、Keychain、平台接口层、引导、主机管理、会话列表（只读） | 真机能添加 SSH 主机并列出会话 | 2–3 周 |
| M1 核心对话 | 流式聊天、输入区、审批/提问、模型切换、Markdown/代码/公式、设置核心、分享卡 | 与 Android 同一主机上对话行为一致 | 3–4 周 |
| M2 完整度 | 会话详情（轨迹/文件/子代理）、插件面板、终端、自动化、iPad 三栏、`.dshgo` 导入 | 官方功能对照表远程行全部可走通 | 4–6 周 |
| M3 系统集成 | Share Extension、Widget、Live Activity、App Intents、通知分类 | 从其他 App 分享进新对话可用 | 2–3 周 |
| M4 上架准备 | 隐私清单、可访问性、性能、TestFlight、审核材料 | 通过 TestFlight 内测 50 人 | 2–3 周 |
| M5（可选） | 本机轻引擎预研（嵌入式 Node） | 能离线聊天，命令执行不可用且已明示 | 2–4 周出结论，可能判定不做 |

关键路径是 **M1 的输入框与 M4 的审核**，不是功能数量。

### 3.9 测试与发布

- **继续跑**：`app/test` 的 835 个测试 + `packages/dsh_client` 的 59 个 + `dsh_remote` 的 12 个，都应在 iOS 分支全绿（它们跑在 Dart VM 上）。
- **新增**：`integration_test` 覆盖 5 条主路径（添加主机 → 发消息 → 审批 → 断线重连 → 分享），只在真机跑。
- **真机矩阵**：iPhone SE（小屏 + 老 CPU）、iPhone 数字系列（主流）、iPhone Pro Max（大屏 + 动态岛）、iPad（分屏）。iOS 版本覆盖最低版本 + 最新两个大版本。
- **发布**：TestFlight 内测 → 分阶段放量；准备好审核说明（尤其是"远程计算"与"AI 生成内容"两段），并在 App 描述里写明"iOS 版不包含本机运行环境"。

---

## 4. 需要你确认的问题

1. **分发方式**：上 App Store，还是自签/企业内部分发？这决定 AGPL 路线（R1）能否绕开，也决定要不要为审核删功能。
2. **是否接受"远程优先"**：如果必须"手机上直接跑"，那么本项目在 iOS 上不可能对等，需要重新定义产品（第 3.5.3 节的 C 方案，工程量以人年计）。
3. **域名与后端**：是否自有 `go.dshtui.com` 级别的域名与 Cloudflare Worker？没有的话，分享链接与 Universal Link 要改成自建。
4. **首版是否要 iPad 与横屏**：要，则 M2 的估算需上浮。
5. **是否保留论坛/社区**：保留就要承担 UGC 审核义务（R4）。
6. **最低 iOS 版本**：建议 16.0；若必须支持 15，Live Activity 与部分 SwiftUI 能力要放弃。
7. **与上游的关系**：是否需要作者书面许可（发布场景必需），是否愿意把 iOS 平台层以 patch 形式回馈（对方声明不收外部 PR，但可以先沟通）。

---

## 5. 参考引用（MLA）

"App Review Guidelines." *Apple Developer*, Apple Inc., developer.apple.com/app-store/review/guidelines/. Accessed 3 Nov. 2026.

"Apple Pulls VLC Player from App Store Due to GPL." *PCMag*, 2011, www.pcmag.com/article2/0,2817,2375476,00.asp.

ccch1mneyyy. *dsh-Go*. GitHub, 3 Nov. 2026, github.com/ccch1mneyyy/dsh-Go.

ccch1mneyyy. "docs/architecture.md." *dsh-Go*, GitHub, 2026, github.com/ccch1mneyyy/dsh-Go/blob/main/docs/architecture.md.

ccch1mneyyy. "docs/design/native-plugins-protocol.md." *dsh-Go*, GitHub, 2026, github.com/ccch1mneyyy/dsh-Go/blob/main/docs/design/native-plugins-protocol.md.

ccch1mneyyy. "docs/design/share-links.md." *dsh-Go*, GitHub, 2026, github.com/ccch1mneyyy/dsh-Go/blob/main/docs/design/share-links.md.

ccch1mneyyy. "docs/official-parity.md." *dsh-Go*, GitHub, 2026, github.com/ccch1mneyyy/dsh-Go/blob/main/docs/official-parity.md.

ccch1mneyyy. "docs/roadmap.md." *dsh-Go*, GitHub, 2026, github.com/ccch1mneyyy/dsh-Go/blob/main/docs/roadmap.md.

fogtape. *nodejs-mobile* (FAQ: "Are all Node.js APIs supported on mobile?"). GitHub, 2026, github.com/fogtape/nodejs-mobile/blob/main/docs/FAQ.md.

"iSH, JIT, and EU." *iSH*, ish.app/blog/ish-jit-and-eu. Accessed 3 Nov. 2026.

"Node.js for Mobile Apps." *nodejs-mobile*, nodejs-mobile.github.io. Accessed 3 Nov. 2026.

"No GPL Apps for Apple's App Store." *ZDNet*, 2011, www.zdnet.com/article/no-gpl-apps-for-apples-app-store/.

"Release: Node.js for Mobile Apps core library v18.17.2." *GitHub*, github.com/nodejs-mobile/nodejs-mobile/releases/tag/v18.17.2. Accessed 3 Nov. 2026.

---

## 6. 事实与推测的分离

**可验证的事实（本文第 1 章全部内容，及第 2.2、2.6 节引用的平台规则）**

- 仓库的目录结构、文件数量、字节数、依赖清单、协议字段、状态机取值、加密参数、路线图原文，均来自对 `ccch1mneyyy/dsh-Go` 仓库文件树与源码的直接读取，或该仓库自带文档。
- iOS 不允许应用执行自带二进制、不向第三方提供 JIT、不提供跨应用无障碍自动化，来自 iSH 官方技术说明、Apple 审核指南与 nodejs-mobile 的 FAQ。
- GPL 与 App Store 条款的冲突及 VLC 下架事件，来自 2011 年的公开报道。
- 上游路线图「iOS：只做远程客户端」是仓库文件里的原文。

**属于推断或建议的内容（第 3 章的设计选择、第 3.8 节的工作量）**

- 第 3 章的模块划分、接口命名、里程碑周数、包体增量、内存与性能判断，都是基于代码结构的工程估计，**没有经过 iOS 真机验证**。
- "Flutter 复用优于 SwiftUI 重写"是权衡结论，不是测量结果；若团队本身是 Swift 团队，结论可能相反。
- 第 3.5.3 节方案 B 的可行性以 nodejs-mobile 系的现有构建为前提，**具体能否跑通 `@deepseek-ai/dsh` 尚未验证**，必须先做 spike。
- 关于 iOS 版本要求、隐私清单适用范围、App Store 对"AI 生成内容"的具体裁量，会随时间变化，**接入前需以当年的官方文档为准**。

---

## 附录 A：其他实现路径的比较（回答"还有没有别的办法"）

先说结论：**要让 iPhone 本地跑起完整 DSH 并且能执行命令，只有三条路——另一台机器、解释执行、或者放弃 shell 工具。没有第四条。** 剩下的都是这三条路的变体。

### A.1 七条路径一览

| # | 路径 | 引擎在哪 | 能力对等度 | 主要代价 | 审核 | 判断 |
|---|---|---|---|---|---|---|
| 1 | 伴生主机 + 隧道 | Mac/PC/服务器 | 100% | 用户要有另一台机器 | 低 | **推荐，v1 主线** |
| 2 | 云端专属容器 | 云上每用户一容器 | 100% | 服务器成本、数据在云、需要账号体系 | 低-中 | 可选的商业形态 |
| 3 | 嵌入式 Node 轻引擎 + MCP 原生工具 | App 进程内 | 约 40%（无 shell、无插件安装） | 嵌入式 Node 维护、内存、后台仍被杀 | 中 | 值得做技术验证 |
| 4 | 全系统模拟（QEMU/ARM64 用户态） | 模拟的 Linux 里 | 100% | 慢一个数量级、内存与发热、包体巨大 | 高（灰区） | 不建议进产品 |
| 5 | 网页版 / PWA | 远端 | 依赖远端 | 无原生能力、无插件面板 | 无（不上架） | 兜底 |
| 6 | 越狱 / TrollStore / 自签带 entitlement | 本机 | 100% | 用户群极小、无法分发、安全风险 | 不适用 | 仅个人自用 |
| 7 | 用 Swift/Dart 重写引擎 | 本机 | 不可保证 | 等于重做一个 DSH，协议会漂移 | 中 | 不是迁移，是新物种 |

### A.2 路径 1 的变体（同一件事的四种接法）

| 接法 | 适用场景 | 要点 |
|---|---|---|
| SSH 本地端口转发 | 用户有服务器或开 SSH 的电脑 | `dartssh2` 建连接 + 本地转发，之后完全复用 HTTP carrier；实现成本最低 |
| DSH Remote 中继 | 主机在 NAT 后、没有公网 IP | Noise IK 握手 + WebSocket 中继，端到端加密；依赖上游的中继服务 |
| 组网 VPN（如 Tailscale 一类） | 家里有常开的 Mac/mini | iOS 侧用 Network Extension 接虚拟网卡，直连内网 IP；不需要公网暴露端口 |
| 反向隧道（frp / Cloudflare Tunnel） | 自己有域名与服务器 | 主机主动外连，手机走 https；证书与鉴权要自己维护 |

这四条可以同时支持，对用户表现为"主机列表里不同连接方式"，对代码表现为不同 `DshCarrier`。**这也是 Android 版已有的结构，iOS 只需搬。**

### A.3 路径 3 值得单独说：不搬运行时，改搬"工具"

这是唯一一条能在"没有 `child_process`"的前提下仍然让模型"干活"的思路，而且项目自己已经用过一次：手机操控就是把原生能力做成 **MCP 服务**接进引擎（经 abstract unix socket，回落 loopback TCP；见 `McpServer.kt` 与路线图 P3 第 5 条）。

所以 iOS 轻引擎的形态应该是：

```
嵌入式 Node（jitless）
  └─ @deepseek-ai/dsh（关闭 shell 工具、禁用插件安装）
       └─ MCP 客户端 ──► Swift 实现的 MCP 服务
                          ├─ 文件：App 沙盒内读写、iCloud Drive
                          ├─ 相册：读图、选图
                          ├─ 剪贴板、日历、提醒、通讯录
                          ├─ HTTP 抓取（原生 URLSession）
                          └─ 分享、打开链接
```

这样得到的不是"半个 DSH"，而是**一个能力取向不同的移动端 Agent**：它不能 `npm run build`，但能整理照片、读文档、写备忘、查网页、把结果做成一封邮件草稿。对手机场景，这未必比 shell 更没用。

必须提前承认的限制（都属于推断，需 spike 验证）：

- `@deepseek-ai/dsh` 对 Node 版本与原生模块的要求未知；社区 fork 已把 iOS 构建推到 Node 24.22（另有 26 预览），官方 `nodejs-mobile` 止于 18.20.4（"Release: Node.js for Mobile Apps core library v18.17.2"；fogtape, "README.md"）。
- jitless V8 没有 `WebAssembly`，任何依赖 wasm 的依赖链会直接失败。
- 后台挂起会杀掉 Node 进程，**轻引擎同样只在前台有效**，这一点和路径 1 的"服务端继续跑"有本质差别。
- iOS 的 jetsam 上限随机型变化，长会话 + Node 常驻要控制常驻内存。

### A.4 路径 4 为什么"能，但不该"

2024 年 4 月苹果放宽模拟器条款后，UTM SE 在 7 月以 **QEMU TCTI 解释器（无 JIT）** 通过审核上架，被称为首个通用 PC 模拟器，官方自己把 SE 解释为 "Slow Edition"（"First PC emulator arrives on iOS App Store"）。这说明"iPhone 里跑一个完整 Linux"在审核上不是死路。

但把它当成 DSH 的运行时，代价是：

- **性能**：UTM SE 的定位就是"慢"；iSH 自述其解释器比原生慢 5–100 倍（"iSH, JIT, and EU"）。Node 启动、`pnpm install`、跑测试这类操作会从秒级变成分钟级。
- **内存与热**：模拟层 + 客户机内核 + Node 常驻，长时间运行会触发降频与后台回收。
- **包体**：UTM SE 安装包约 1.7 GB（中文报道口径），再加一份 Ubuntu rootfs。
- **审核不稳定**：UTM SE 第一次被拒的理由是"PC 不是游戏主机"，后来才以"复古 PC 模拟器"的定位过关（"苹果拒绝上架 PC 模拟器应用"）。把同样的技术用于"AI 工具链"是否被接受，**没有先例可依**。

顺带回答一个常见想法：**不能让用户装 iSH，再由 DSH App 去连它**。iSH 的网络栈在它自己的进程内，端口不对系统其他进程暴露（据其架构说明推断，未实测）。

### A.5 路径 5、6、7 的定位

- **路径 5（网页/PWA）**：零客户端成本，适合"先让 iOS 用户能用"。缺点是拿不到原生插件面板、通知、分享卡，也没有离线。
- **路径 6（越狱/自签）**：技术上能拿到执行权限与 entitlement，但用户群以千计、无法商店分发，且与"做一个产品"的目标冲突。仅适合开发者自用验证。
- **路径 7（重写引擎）**：DSH 引擎本身在快速迭代（0.2.1-rc.4，补丁集 16 个 diff），重写等于承诺永远追平一个移动目标。除非目标是"做一个自己的 Agent 运行时"，否则不该走。

### A.6 组合建议

| 阶段 | 组合 | 目的 |
|---|---|---|
| v1 | 路径 1（SSH + DSH Remote + 手动 URL） | 覆盖 90% 日常使用，审核风险最低 |
| v1.5 | 路径 1 + 路径 5（网页版兜底） | 覆盖"只想在手机上看一眼"的用户 |
| v2（可选） | 路径 2（云端容器） | 把"本机"叙事换成"专属实例"，做成订阅 |
| 实验 | 路径 3（轻引擎 + MCP 工具） | 差异化能力，但必须先做 4 周 spike 判定 |
| 不做 | 路径 4、6、7 | 投入产出比不成立 |

**一句话总结**：想在 iPhone 上得到"和安卓一样"的体验，办法是让引擎待在别处；想让引擎待在手机里，办法是接受它变慢或变残。这两句话之间没有第三种选择。
