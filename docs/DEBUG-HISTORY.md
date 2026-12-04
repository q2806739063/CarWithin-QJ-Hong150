# 调试全记录：钱江鸿150 适配分支

本文完整记录 CarWithin 钱江鸿150 定制分支从适配到结案的调试过程，包括每一个 bug 的现象、证据、推理和修复。按时间顺序排列，供后来者参考。

**实车**：QJMOTOR 鸿150（2024 款），7 寸 TFT 仪表，QJOS + HMI/MCU（TYW 方案）
**仪表版本**：`OS 20221006QJOS1.01` / `HMI 20230920QJV0.84` / `MCU V01.01.05TYW`
**投屏协议**：亿连 EasyConn / PXC，`modelid=38501`，800×480

---

## 阶段一：投屏适配（v1.0 之前 → v1.0）

### 问题 1：停在「仪表未完成媒体协商」

**现象**：探测通过、仪表反连、RSA 身份被接受，但 20 秒后报「仪表未完成媒体协商」，无法出画。

**日志关键行**：
```
探测#1 ← 0x70000011 {"status":true}
★ 仪表回连 TCP10922（来自 192.168.2.1）
仪表型号=爱车 channel=38501 sdkVersion=0.9.20.2
控制通道未命名命令 0x00010040（29 字节）     ← 卡在这里
20 秒后：仪表未完成媒体协商
```

**推理**：`channel=38501` 与投屏二维码里的 `modelid=38501` 吻合，RSA 身份也通过，说明连接和认证都正常。卡住的位置是仪表发来 `0x00010040`（查询手机能力）后没有应答。对照亿连 SDK 规范，这条需要回 `0x00010041`；随后的 `0x00010450`（时间同步）需要回时间 JSON。上游代码只对 NS125LA 变体实现了这两条应答。

**修复**：新增 `qjHong150` PXC 变体，补齐：
- `0x00010040` → `0x00010041`
- `0x00010450` → `queryTimeReply()` 时间 JSON
- 其余偶数未命名命令 → `cmd + 1`
- 媒体协商后补发 `0x000201D0 SWITCH_FRONT`

**验证**：出画成功，CarPlay 界面与仪表原生信息条正确叠加。

### 问题 2：出画 6–8 秒后 TCP reset

**现象**：能出画，但每 6～8 秒仪表主动 `TCP reset`（errno 54），画面消失。

**推理**：与上游 issue #96（升仕 368G）、#119（春风 450NK）、#114（五羊本田 NWT150 Pro）症状一致，属 EasyConn/PXC 固件通用行为。参照 MOTO-HUB 的 `ridedaemon-lib`：这类固件要求 **CAR_CTRL 与 CAR_DATA 两条 10922 连接都定期收到 `0x70000000` 心跳**，否则空闲超时即 reset。上游只在控制通道被动回应，媒体通道无主动保活。

**修复**：
- 10922 上收到 `0x00010000` 记为 CAR_CTRL，收到 `0x00020000` 记为 CAR_DATA
- 每 2 秒在两条连接各发一次 `0x70000000` 空帧
- socket 去重、断线清引用

**验证**：日志出现「双通道保活已开启（每 2 秒，CAR_CTRL/CAR_DATA）」，持续出画正常。

### 问题 3：断线后彻底停投

**现象**：上游对多数 EasyConn 档位「失败即停止」，一次 reset 后不再尝试。

**修复**：所有 PXC/EasyConn 输出在 TCP reset 后自动重连，连续 3 分钟无法恢复才停止。

**发布**：v1.0-qj-hong150。

---

## 阶段二：手把按键控制（v1.1 → v1.9，最终结案）

### 需求与期望

用手把上的 ENTER / SELECT 键操控 CarPlay 界面：光标移动、确认、返回。参照春风车型的 OpenCfMoto 实现（它用 AVRCP 媒体键 + Now Playing 抢占）。

### v1.1：初次实现

**做法**：新增 `HandlebarCapture.swift`，抢占 Now Playing（静音循环 + `.playback` 会话），注册 `MPRemoteCommandCenter`，把 ◀▶★ 映射到 CarPlay 旋钮/确认。

**结果**：按键无反应。

### v1.2：修复开关启用 bug

**现象**：日志里完全没有「手把按键捕获已开启」。

**根因**：三个会话启动点里，`startHandlebarCapture()` 在 `running = true` 之前调用，而函数内 `guard running else { return }`——会话启动时永远被跳过。

**修复**：把调用移到 `running = true` 之后。

**结果**：开关生效了（日志出现「手把按键捕获已开启」），但按键仍无反应。

### v1.3：加诊断日志

**做法**：记录每个原始 AVRCP 命令名（play/pause/nextTrack/previousTrack…）和音频路由。

**结果**：只看到开关打开后 3 秒出现一次 `play`。当时误判为真实按键（后来证明是静音循环自触发）。

**插曲**：当时注意到路由是 Speaker，怀疑「音频不走蓝牙导致 AVRCP 通道建不起来」，但因那次 `play` 的存在而未能定论。

### v1.5：全量抓包

**做法**：监听所有 MPRemoteCommand（含 seek/like/bookmark 等冷门命令）+ 音量变化（`outputVolume`）+ 路由变化。

**结果**：无真实按键。

### v1.6/v1.7：移植上游功能期间的插曲

这两个版本与按键功能无关，是移植上游 1.0.9 功能的产物，但期间暴露了两个独立 bug，一并记录（见阶段三）。

### v1.8/v1.9：最终定性

**v1.9 诊断日志的决定性统计**：

| 项目 | 数值 |
| --- | --- |
| 手把捕获开启 | 9 次 |
| `收到手把原始按键：play` | 6 次 |
| play 出现在开启后 3 秒 | 6/6（100%） |
| 真实按键事件 | 0 次 |

**另一条铁证**：整份日志里 `QJ-037AD0`（仪表蓝牙名）出现 **0 次**；声音路由只有 Speaker 和 AirPods(BluetoothA2DPOutput)。

**结论**：
```
按手把键 → 仪表蓝牙发出 → iPhone AVRCP 通道不存在 → App 收不到 → 无反应
```

iPhone 系统蓝牙列表虽显示已连 QJ-037AD0，但那只是基础配对（HFP 免提或 BLE），**仪表没有注册为 A2DP 音频输出设备**。iOS 只在音频经蓝牙 A2DP 输出时才向 Now Playing App 投递 AVRCP 媒体键。

检查代码确认不是 App 主动切走蓝牙：`overrideOutputAudioPort(.speaker)` 只在 `carAudio` 虚拟路由时触发，实测路由是普通 Speaker，未触发。

**为什么春风可以**：春风仪表蓝牙注册为 A2DP 输出，手把键走标准 AVRCP（next/previous/play-pause），OpenCfMoto-ios 文档 `docs/spec/input-controls.md` 有对应映射表。这是仪表固件能力差异，不是 App 实现差异。

**结案**：v1.9 后停止尝试。功能代码保留但默认关闭。

详见 [QJ-HANDLEBAR-KEYS-CONCLUSION.md](QJ-HANDLEBAR-KEYS-CONCLUSION.md)。

---

## 阶段三：移植上游功能引入的 bug（v1.6 → v1.8）

### v1.6：合并上游 1.0.9

**背景**：上游从 1.0.7 更新到 1.0.9，新增仪表自动启动、回连增强、快捷指令、实时活动、大量新车型。用户要求全部移植，同时保留钱江定制和 v1.5 抓包诊断。

**做法**：三方合并（BASE=纯上游 1.0.7，OURS=钱江分支，THEIRS=上游 main）。33 个差异文件，29 个干净合并，4 个有冲突（PxcConnection 9 处、MotorcycleProfile 5 处、ReceiverViewController 3 处、CfmotoOutput 1 处），逐个人工解决，原则是「qjHong150 分支与上游新车型都保留」。

**坑 1**：最初用 workspace 里的 `CarWithin-qj` 当 BASE，但它已经含钱江改动，导致合并后 qjHong150 丢失。改用 GitHub 下载的纯 1.0.7 source tar 才正确。

**坑 2**：编译报 `lstat LICENSES/KoveMirror-MIT.txt: No such file`——补上许可证文件。

**坑 3**：编译报 `CarPlayMediaSession` 引用 `ScreenStream.finish` 等不存在——上游改了 `Sources/TDSCarKitCore/ScreenStream.swift` 接口，我只合并了 `App/*.swift`，漏了 Sources。补同步后通过。

**发布**：v1.6-upstream-merge。

### v1.6 闪退

**现象**：点开 App 立即闪退回桌面。

**第一次误判**：怀疑是新加的实时活动 Widget 扩展在侧载环境下签名不匹配。做了 v1.7 移除 Widget。

**结果**：仍闪退。说明判断错误。

**真正根因**：合并冲突解决时，把 qjHong150 加进了 ReceiverViewController 的「钱江」车型分组（brands），但上游的 `menuOrder` 数组覆盖了我们的版本，漏了 qjHong150。而 `menuIndex` 用强制解包：
```swift
var menuIndex: Int { Self.menuOrder.firstIndex(of: self)! }
```
App 启动时构造车型分组，`map(\.menuIndex)` 对 qjHong150 返回 nil → `!` 崩溃。

**修复**：把 `.qjHong150` 加回 `menuOrder`。

**副作用**：合并后 qjHong150 的 raw value 从 31 变成 50，旧的选择记录会指向别的档位，需手动重选。

**发布**：v1.8-crashfix2。用户实测稳定运行近 2 小时，闪退修复确认。

---

## 阶段四：「锻炼后连不上」（v1.9）

**现象**：锻炼后回到车旁，无论如何都连不上投屏。

**日志证据**：
```
输出中断（仪表绑定 192.168.1.2:10922失败（49）），5.0 秒后自动重连（第 1 次）
... 连续失败 20 次 ...
连续 3 分钟无法连接仪表，已自动停止
```

**根因**：iPhone 重新连 Wi-Fi 后本机 IP 可能从 `192.168.2.20` 漂移到 `192.168.1.2`，但 `CfmotoOutput.swift` 重连循环里刷新本机 IP 的逻辑只对 `usesWakeProbe` 车型（ns150la/ns150gx25）生效，qjHong150 不在其中，一直用旧 IP 绑定 → `EADDRNOTAVAIL(49)`。

**修复**：在重连循环开头，对非 wakeProbe 车型（含 qjHong150）在 `disconnectedSince != nil` 时刷新 `wifiIPv4Address()`。不改 `usesWakeProbe`（那会改变握手协议行为）。

**验证**：日志出现「重连时检测到本机 IP 变化：192.168.1.2 → 192.168.2.20」，随后连接成功。

**发布**：v1.9-reconnect-fix。

**遗留**：仪表 10930 探测超时是仪表固件行为（停在骑行界面时该端口不监听），需在仪表上停在投屏二维码页，App 无法解决。

---

## 版本时间线

| 版本 | 核心内容 | 结果 |
| --- | --- | --- |
| v1.0-qj-hong150 | 钱江适配 + 双通道保活 + 断线重连 | 投屏成功 |
| v1.1-handlebar | 手把按键初次实现 | 按键无反应 |
| v1.2-handlebar-fix | 修复开关启用时机 bug | 开关生效，按键仍无反应 |
| v1.3-handlebar-diag | 原始命令 + 路由诊断 | 只看到自触发 play |
| v1.5-handlebar-probe | 全量抓包 | 无真实按键 |
| v1.6-upstream-merge | 合并上游 1.0.9 | 功能齐全，但启动闪退 |
| v1.7-crash-fix | 移除 Widget（误判） | 仍闪退 |
| v1.8-crashfix2 | 修复 menuOrder 强制解包 | 闪退解决 |
| v1.9-reconnect-fix | 修复重连 IP 漂移 | 锻炼后连不上解决 |

## 经验教训

1. **三方合并枚举要同步检查**：改了 enum case 必须检查 `menuOrder` / rawValue 一致性；`firstIndex!` 这类强制解包是启动崩溃高风险点。
2. **BASE 要用真正的共同祖先**：不能用已含本地改动的副本当 BASE。
3. **合并整个功能模块要检查依赖**：只合 `App/*.swift` 漏了 `Sources/` 的接口定义会编译失败。
4. **区分自触发与真实输入**：静音循环启动会触发 `play`，诊断时必须区分（看时间规律——全部在开启后 3 秒）。
5. **别急着下结论**：v1.7 误判 Widget 导致闪退，实际是 menuOrder；有证据才能定性。
6. **硬件限制要早识别**：手把按键折腾了 9 个版本才确认是仪表不注册 A2DP。遇到「按键完全无输入」时，应尽早抓包确认信号是否到达系统层，而不是在 App 侧反复试映射。
