# 口袋鱼实验室 Runner（自研手机操控）

按 Poki 路线自研，移除 iCTRL 依赖：

- **后端**：WebDriverAgent（BSD）XCUITest runner（Poki 在 iOS 27 上另有经配对 RSD 开发者服务的原生路径，无 XCTest 横幅；本版先落 WDA 路线并保留协议抽象，后续可切换原生服务而不改上层 API），构建脚本
  `scripts/build-runner.sh`，产物 `PocketFishLab-Runner-unsigned.ipa`。
- **主 App 客户端**：`app/DshIOS/PhoneRunner/PhoneRunnerClient.swift`
  先探自定义协议 `127.0.0.1:8200`，无响应时自动改说 WDA 协议
  `127.0.0.1:8100`（status/session/tap/keys/swipe/screenshot/source/
  launch/home），带 screen_changed 指纹校验、等待与重试、Vision OCR 兜底。
- **UI**：探索 → 操控手机状态中心 + 分步向导（设备检测 → 开发者模式/UI
  自动化 → 配对/挂 DDI/拉起 Runner → 回环自检 → 测试任务）+ 诊断日志；
  设置 → 手机 Runner。审批卡、操作录屏、灵动岛沿用现有体系。
- **launcher（需求 #18，自研）**：`launcher/` Rust 静态库（协议层复用 MIT
  的 jkcoxson/idevice，固定 rev，不含 Poki AGPL 代码）+ Swift 状态机
  `PhoneLauncher.swift`。流程：经本机回环 10.7.0.1（LocalDevVPN 类 packet
  tunnel）连接 remotepairing → RemotePairing 配对/验证（记录持久化、排除
  备份）→ TLS-PSK CDTunnel + RSD → mobile_image_mounter 挂载 Personalized
  DDI（已挂跳过，manifest 缺失走 Apple TSS；DDI 三件套由 App 下载缓存，
  约 100MB）→ testmanagerd 拉起 Runner → 8100/8200 转发到 127.0.0.1 →
  健康检查与保活重连（退避 2→30 秒）；冷启动首点等 ≥2.8 秒。

## 安装与首次设置（iOS 27）

1. 用全能签把主 IPA 与 Runner IPA 用**同一张证书**签名并安装。
2. 设置 → 隐私与安全性 → 开发者模式：打开并重启确认。
3. 打开 Wi-Fi 并连接 LocalDevVPN 类回环（10.7.0.1）；探索 → 操控手机 →
   开始设置，按向导走：下载 DDI → 启动 launcher（首次配对在设备上点信任；
   也可导入 RemotePairing/lockdown 配对文件）→ 回环自检 → 测试任务。
4. 显示「已连接」后即可在对话里让智能体操作其他 App；付款/删除/钱包
   仍停等审批，音量键可中止，过程录屏在对话里回看。

## 诚实边界

- **光装 Runner IPA 并点开它什么都不会发生**：XCUITest host 必须由
  testmanagerd 授权启动。本版 launcher 已活在主 App 里，经本机回环
  （10.7.0.1，经 LocalDevVPN/Shadowrocket 等外部 VPN 路由；内置 packet
  tunnel 需付费团队 entitlement，免费签名用外部回环）配对、挂 DDI、
  拉起并保活。**真机链路未验证**（iOS 27 + 免费开发签名）：lockdown 会话
  可能仍需 lockdown 配对文件（向导可导入），remotepairing 端口以
  Bonjour 公布为准（默认 49152，可在设置改）；失败原因如实显示在向导与
  诊断日志。电脑 devicectl 拉起仍可作协议验证退路。
- **全能签企业证书风险未验证**：Poki/WDA 的实测都是开发签名；testmanagerd
  是否接受企业证书签的 test runner、bundle id 是否被改写、entitlements
  是否被剥离，都必须真机实验。若不通，退路是免费 Apple ID 开发签名
  （7 天、占 2 个名额）或付费团队。向导里 Runner bundle id 可手填，
  以签名后的实际 id 为准。
- 动作无 ACK：超时/断连记为 unknown，禁止盲目自动重发（可能已生效）；
  每次操作后读屏校验，冷启动首点等 ≥2.8 秒或先读屏就绪；首版竖屏 only。

- 云端构建只验证编译与协议逻辑，真机链路需在你的 iPhone 上实测；
  DDI 与 iOS 大版本绑定，升级后删缓存重下；重启后 DDI 需重新挂载
  （launcher 启动时自动处理）。
- 免费证书 7 天过期后，主 App 与 Runner 都要重新签名安装。
- Runner 只监听 127.0.0.1；远程访问默认关闭，不要打开。
- 已知可靠性短板（Poki 验证文档同类）：冷启动约 3 秒内点击可能无效、
  悬浮栏附近点击可能丢失——客户端用画面变化校验 + 重试兜底，
  失败时保留截图与诊断日志。
