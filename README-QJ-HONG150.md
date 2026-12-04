# CarWithin — 钱江鸿150 适配分支

基于 [xmz28/CarWithin](https://github.com/xmz28/CarWithin) **v1.0.7** 源码的社区分支，为钱江鸿150（QJMOTOR 鸿150）7 寸 TFT 仪表提供投屏适配，并修复 EasyConn/PXC 协议族仪表的连接稳定性问题。

> 本仓库不是上游官方仓库。上游更新较快时，请优先使用官方版本。本分支仅增加协议适配与稳定性修复，不改动上游的功能逻辑。

## 背景

鸿150 的 7 寸仪表使用**亿连（EasyConn / Carbit）** 的 PXC 投屏方案。仪表投屏二维码里的内容可直接确认这一点：

```text
http://www.carbit.com.cn/downsdk/661/662/_sdk?modelid=38501&sn=xxxxxxxx&action=1&ssid=QJ-xxxxxx&pwd=********&auth=WPA-PSK
```

`carbit.com.cn` 是武汉卡比特（亿连）的域名，`modelid=38501` 是钱江这套仪表的定制型号。因此它与 CarWithin 已适配的春风、极核、钱江 SRT550 等属于同一协议族，可以复用既有实现。

## 适配过程中定位到的三个问题

### 一、协议应答缺失 → 停在「仪表未完成媒体协商」

原始 CarWithin 1.0.7 与该仪表的握手前两步是成功的：

```text
探测#1 ← 0x70000011 {"status":true}          ← 10930 探测通过
★ 仪表回连 TCP10922（来自 192.168.2.1）      ← 仪表反向连回手机
★ 仪表自报身份 {... "HUID":"6000320240...", "HUName":"爱车", ...}
仪表型号=爱车 channel=38501 sdkVersion=0.9.20.2
控制通道未命名命令 0x00010040（29 字节）     ← 卡在这里
20 秒后：仪表未完成媒体协商
```

`channel=38501` 与二维码里的 `modelid=38501` 完全吻合，RSA 身份也被仪表接受。真正的问题是仪表随后发出的两类命令**没有收到应答**：

| 仪表发出 | 期望应答 | 上游实现 |
| --- | --- | --- |
| `0x00010040`（查询手机能力） | `0x00010041` | 仅 NS125LA 变体有应答 |
| `0x00010450`（时间同步） | `queryTimeReply()` JSON | 仅 NS125LA 变体有应答 |

仪表按亿连 SDK 规范等待这两个应答，收不到就不进入媒体配置，日志里因此始终没有「媒体配置 command=16」。

### 二、固件看门狗 → 出画 6–8 秒后被 reset

握手补齐后画面能出来，但每 6～8 秒仪表会主动 `TCP reset`（errno 54）。这与作者仓库里的 issue #96（升仕 368G）、#119（春风 450NK）、#114（五羊本田 NWT150 Pro）症状一致，属于 EasyConn/PXC 固件的通用行为，与车型和画面内容无关。

参照 MOTO-HUB 的 `ridedaemon-lib` 实现，这类固件要求 **CAR_CTRL 与 CAR_DATA 两条 10922 连接都定期收到 `0x70000000` 心跳**，否则空闲超时即断开连接。上游只在控制通道被动回应心跳，媒体通道没有主动保活。

### 三、断线后彻底停投 → 只能手动重启

上游对多数 EasyConn 档位采用「失败即停止」策略，一次 reset 之后就不再尝试，画面彻底消失。NS150LA 档位有自动重连，所以用它时表现为「一会断一会好」。

## 本分支的改动

### 1. 新增钱江鸿150 预设

`App/MotorcycleProfile.swift`：

```swift
case qjHong150
```

- 菜单显示「钱江鸿150 7 寸（实验）」，归入「钱江」品牌分组
- 投屏窗口 800×480（与仪表自报尺寸一致）
- `discoversEasyConn = true`，仪表 IP 留空走网关

### 2. 新增 PXC 变体并补齐应答

`App/PxcConnection.swift`：

```swift
enum Variant: Equatable {
    case standard, ns150la, ns125la, qjHong150
}
```

`qjHong150` 变体相对 `standard` 增加：

- `0x00010040` → 回复 `0x00010041`
- `0x00010450` → 回复 `queryTimeReply()` 的时间 JSON
- 其余偶数未命名命令 → 按规则回 `cmd + 1`
- 记录 P2C 通道（收到 `0x00020000` 的那条 10922 连接）
- 媒体配置完成后补发 `0x000201D0 SWITCH_FRONT`

日志中会出现：

```text
仪表下发 0x00010040：...
→ 已回 0x00010041
仪表请求同步时间
```

### 3. 全系 PXC 档位启用双通道主动保活

`App/PxcConnection.swift`：

- 10922 上收到 `0x00010000` 的连接记为 **CAR_CTRL**，收到 `0x00020000` 的记为 **CAR_DATA**
- 每 2 秒在所有已登记的连接上各发送一次 `0x70000000` 空帧（与 MOTO-HUB 的 `PxcHeartbeat` 取值一致）
- 同一 socket 被多条逻辑通道引用时自动去重
- 连接断开或会话结束时取消定时器并清空引用，不向已关闭的 socket 写入

日志中会出现：

```text
双通道保活已开启（每 2 秒，CAR_CTRL/CAR_DATA）
```

这项修复对**所有 EasyConn/PXC 档位**生效，而不只钱江鸿150。

### 4. 全系 PXC 档位断线自动重连

`App/CfmotoOutput.swift`：

- 所有 PXC/EasyConn 输出在 TCP reset 后自动重连
- 连续 3 分钟无法恢复才停止尝试
- 浏览器、AirPlay、CarLife 等非 PXC 输出不受影响

### 5. 不受影响的部分

- 各车型原有的握手、包名、RSA 身份处理保持不变
- P2C 与 `0x201D0 SWITCH_FRONT` 仍只发给原本需要它的 NS125LA / 钱江鸿150 变体
- 探查包名、`phoneOs`、媒体协商流程均未改动

## 使用方法

1. iPhone 在系统「设置 → 无线局域网」加入仪表热点（名称与密码见仪表投屏二维码）
2. 仪表停在投屏二维码 / 手机互联页面
3. 强制退出「钱江智行」App，避免它占用投屏端口
4. CarWithin →「当前输出」选「钱江 → 钱江鸿150 7 寸（实验）」
5. 「输出设置」中仪表 IP 留空，走网关（该车实测为 `192.168.2.1`）
6. 启动本机 CarPlay

声音与触控仍在 iPhone 上完成。

### 手把按键控制投屏（实验）—— 已结案：鸿150 不可用

设置里的「手把按键控制投屏（实验）」开关在本车型上**无法实现预期功能**，请保持关闭。经过 v1.1 至 v1.9 的多次实测与抓包，结论是：钱江鸿150 的仪表蓝牙没有注册为 iPhone 的 A2DP 音频输出，iOS 因此不会向 App 投递 AVRCP 媒体键，手把的 ENTER / SELECT 按键永远到不了 App。这是仪表固件/硬件限制，不是 App 缺陷。

完整的调查过程、证据与替代方案见 [docs/QJ-HANDLEBAR-KEYS-CONCLUSION.md](docs/QJ-HANDLEBAR-KEYS-CONCLUSION.md)。替代方案：Siri 语音控制，或独立蓝牙遥控器（模拟标准媒体键）。

### 常见问题

**连不上，日志报 `Network.NWError -65555 NoAuth`**
这是 iOS 本地网络权限被重置，不是协议问题。到「设置 → 隐私与安全性 → 本地网络」允许 CarWithin；覆盖安装或重新签名后常见。若列表里没有 CarWithin，删除重装并接受首次弹窗。

**停在「仪表未完成媒体协商」**
确认选的是「钱江鸿150 7 寸（实验）」档位。若选的是其他车型档位，握手应答不会按亿连规范回复，现象与此一致。

**能出画但几秒后断开**
日志里若没有「双通道保活已开启」，说明安装的是旧版本，需更新到本分支构建的 IPA。

## 调试记录

本分支从投屏适配到手把按键结案的完整调试过程（含每个 bug 的现象、日志证据、推理与修复）见 [docs/DEBUG-HISTORY.md](docs/DEBUG-HISTORY.md)。手把按键为何在本车型不可行的最终结论见 [docs/QJ-HANDLEBAR-KEYS-CONCLUSION.md](docs/QJ-HANDLEBAR-KEYS-CONCLUSION.md)。

## 编译

本仓库提供 GitHub Actions 一键构建，见 [README-GITHUB-BUILD.md](README-GITHUB-BUILD.md)。本地 macOS + Xcode 编译请按上游 `SOURCE-BUILD.md`，并按 [`App/BundledIdentity/README.md`](App/BundledIdentity/README.md) 准备配件认证身份。

## 实车验证记录

| 项目 | 值 |
| --- | --- |
| 车型 | QJMOTOR 鸿150（2024 款） |
| 仪表 | 7 寸 TFT，QJOS + HMI/MCU（TYW 方案） |
| 仪表版本 | `OS 20221006QJOS1.01`、`HMI 20230920QJV0.84`、`MCU V01.01.05TYW`、`QHCU HW 01` |
| 投屏协议 | 亿连 EasyConn / PXC，`modelid=38501` |
| 会话参数 | `channel=38501`、`sdkVersion=0.9.20.2`、800×480 |
| 探测 | `0x70000011 {"status":true}`，仪表反连 10922 成功 |
| 出画 | 已确认，CarPlay 界面与仪表原生信息条正确叠加 |

单台实车验证结果，其他年款与固件需对应实测。

## 许可

沿用上游 AGPL-3.0-only；第三方声明见 `LICENSE`、`THIRD_PARTY_NOTICES.txt`、`LICENSES`。本分支仅添加协议适配代码与构建脚本，未包含任何上游未授权分发的身份或签名材料。

协议实现参考了 [MOTO-HUB / ridedaemon-lib](https://github.com/vincenzobpt/ridedaemon-lib) 的双通道心跳处理思路。
