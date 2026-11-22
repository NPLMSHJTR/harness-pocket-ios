# Harness Pocket — iOS Remote Client for dsh-Go (Vertical Slice)

[简体中文](README.md) | [English](README.en.md)

A runnable vertical slice of **"Option 1: Companion Host + Tunnel"** from the [dsh-Go](https://github.com/ccch1mneyyy/dsh-Go) migration plan: the agent engine remains on Mac / PC / server, while the iOS SwiftUI app handles host pairing, session management, and streaming conversation over `/api/remote.mux`.

## Workflow Diagram

```mermaid
flowchart LR
    A["1. Start Mock or Real Engine<br/>(node engine/mock-dsh.mjs or dsh web)"] --> B["2. Run 12 Protocol Tests<br/>(node --test tests/protocol.test.mjs)"]
    B --> C["3. Create Xcode 16 iOS Project<br/>(Import ios/HarnessPocket/*.swift + Info.plist)"]
    C --> D["4. Pair Host & Stream Sessions<br/>(Token -> Cookie + /api/remote.mux)"]
```

## 1. Repository Layout

- `engine/mock-dsh.mjs` & `engine/ws.mjs`: Zero-dependency mock DSH engine + minimal RFC6455 WebSocket server.
- `tests/protocol.test.mjs`: 12 protocol conformance tests (`node:test`).
- `ios/HarnessPocket/`: 11 SwiftUI files (`HarnessPocketApp`, `Models`, `Keychain`, `DshConnection`, `DshMux`, `DshClient`, `AppState`, `HostsView`, `SessionsView`, `ChatView`, `SettingsView`) + `Theme.swift` + `Info.plist`.
- `preview/screens.html`: Static HTML preview of the four screens viewable directly in any browser.

## 2. Verified Now (Zero-Dependency Node 22+)

```bash
# Start mock DSH engine (prints http://127.0.0.1:3080/?token=...)
node engine/mock-dsh.mjs

# Run all 12 protocol tests (auth, cookie binding, rpcId, mux ready, follow, cancel)
node --test --test-force-exit tests/protocol.test.mjs
```

Tested locally on Node `v22.22.2`: **12 / 12 tests passing**.

## 3. Unverified / Important Caveats

- **Swift code has not been compiled with Xcode yet** (authored on Windows; structural checks done, expect minor compile adjustments on first Xcode build).
- Fine-grained `session/follow` payload frames (`session-snapshot`, `assistant`, `turn-end`, tool items) are mocked and should be calibrated against a live `dsh web` capture via `DshMux`'s `onUnknownFrame` hook.

## 4. Running on Mac (Xcode 16, iOS 16.0+)

1. Create a new SwiftUI iOS App named `HarnessPocket` in Xcode 16 and replace default Swift files with the 11 files in `ios/HarnessPocket/`.
2. Point `INFOPLIST_FILE` to `ios/HarnessPocket/Info.plist` (or merge its contents).
3. Connect simulator to `http://127.0.0.1:3080` (or real device over LAN / SSH tunnel with `--trusted-host`) and paste the printed token.

## 5. License & Attribution

Independent implementation referencing public dsh-Go protocol specs without copying upstream AGPL-3.0 source code. Refer to upstream `ASSETS.md` and AGPL / App Store licensing considerations before distributing.
