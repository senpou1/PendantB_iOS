# 遥控器B型 · iOS 版（PendantB iOS）

Android「遥控器B型」(com.crane.pendantb) 的 iOS 移植版：同一套 HTML 界面 + 同一套 51 字节帧协议，
**只有网络 TCP 一种接法**（iPhone 没有可用 USB 串口，串口相关代码与界面已删除）。

## 结构

- `PendantB/App/PendantBApp.swift` — SwiftUI 入口，`UIViewControllerRepresentable` 包 WebView
- `PendantB/App/WebViewController.swift` — WKWebView 加载 bundle 内 `index.html`；
  注入 `window.Native` shim（对应安卓 `addJavascriptInterface`），事件回推 `window.PendantNative.onEvent(...)`
- `PendantB/Core/PendantProtocol.swift` — 帧构造 / 切帧 / 日文·中文编码判定（与 `PendantProtocol.java` 对齐）
- `PendantB/Core/TcpLink.swift` — POSIX socket；**400ms 纯轮询**发帧（唯一发送源），读线程收帧
- `PendantB/Core/ClickPlayer.swift` — 按键音 + 轻触震动
- `PendantB/Resources/index.html`、`click.wav` — 与安卓同一套界面与按键音

## 构建

XcodeGen 工程 + GitHub Actions macOS runner，产出**未签名 IPA**（需自备签名/侧载工具）。

```bash
xcodegen generate
xcodebuild -project PendantB.xcodeproj -scheme PendantB -configuration Release \
  -sdk iphoneos -destination "generic/platform=iOS" CODE_SIGNING_ALLOWED=NO build
```

Win 主机改完直接推仓库，Actions 里 `Build unsigned IPA` 手动触发即可。