[English](README.md) | **简体中文**

<div align="center">

# LogiBattery

**极简、零 Electron 的 macOS 原生罗技无线鼠标电量菜单栏 & 通知中心小组件**

[![macOS](https://img.shields.io/badge/macOS-14.0%2B-000000?logo=apple&logoColor=white)](https://www.apple.com/macos/)
[![Swift](https://img.shields.io/badge/Swift-IOKit%20%2B%20SwiftUI%20%2B%20WidgetKit-F05138?logo=swift&logoColor=white)](https://swift.org/)
[![Size](https://img.shields.io/badge/App%20Size-~1.0%20MB-34C759)](#实测性能与占用)
[![License](https://img.shields.io/badge/License-MIT-blue.svg)](LICENSE)

LogiBattery 用原生 Swift 和 IOKit 直连罗技 Lightspeed、Bolt 和 Unifying 接收器，在 macOS 菜单栏和小组件中显示电量与充电状态。

</div>

---

## 预览效果

### 通知中心 / 桌面小组件（2×1）与菜单栏实拍

<table>
  <tr>
    <td align="center" width="54%">
      <img src="assets/preview-widget-medium.png" alt="macOS Notification Center Medium Widget" width="100%" />
      <br />
      <sub>通知中心 2×1 原生毛玻璃小组件（点击卡片即可立即刷新）</sub>
    </td>
    <td align="center" width="46%">
      <img src="assets/preview-menubar.jpg" alt="macOS Menu Bar and Dropdown Menu" width="100%" />
      <br />
      <sub>顶部菜单栏实时图标 + 快捷设置菜单</sub>
    </td>
  </tr>
</table>

### 1×1 小号小组件动态状态

复刻 macOS 自带「电池」小组件圆环设计语言，自动根据鼠标状态切换视觉样式：

<p align="center">
  <img src="assets/preview-widget-states.png" alt="1x1 Small Widget States" width="100%" />
</p>

---

## 核心特性

- **纯原生、极致轻量**：纯 Swift（`IOKit` + `AppKit` + `SwiftUI` + `WidgetKit`），无 Electron、无 WebView、无第三方依赖。
- **零「输入监控」权限**：仅访问罗技私有厂商通道（`UsagePage 0xFF00`），不读取键盘/鼠标输入事件，无需授权「输入监控」。
- **硬件事件与缓存（v1.3.0）**
  - 全程复用**单个 `IOHIDManager`** 后台 RunLoop，设备握手一次后缓存设备名称、类型与电量 Feature 槽位，后续同步仅发 **1 条 20 字节报文**（6 包 → 1 包，显著降低延迟与无线射频功耗），并采用递增 `swId (1–15)` 彻底避免延迟回包错配；
  - 自动置位并在 Mac 休眠唤醒后重新自检接收器 HID++ 1.0 寄存器 `0x00` 的 `Wireless + Software Present (0x09)`（读-改-写），识别 `0x1D4B` 无线状态广播，拔插设备时安全注销 IOHID 回调并跨有线/无线实时同步最新电量缓存；
  - 收到鼠标 `0x1004` / `0x1000` / `0x1001` 电量广播帧时**直接解析更新，零额外 USB 查询包**；
  - 设备休眠时**自动停掉定时器（休眠期 0 USB 轮询）**，同时兼容接收器 `0x41` / `0x1D4B` 硬件唤醒推送与 Lightspeed 射频休眠的免权限 `IORegistry` 输入计数唤醒；
  - 每台设备独立刷新。充电、异常或状态未知时每 60 秒补查一次，充满或正常放电时每 15 分钟补查一次。读取超时保留上次电量，分别在 2、10、30 秒后重试。无线设备连续四次失败或收到断链事件后暂停定时查询。
- **防内存膨胀隔离弹窗**：原生毛玻璃悬浮横幅与提示音以独立一次性子进程（`--banner`）运行，5 秒淡出退出后由系统 100% 回收 CoreAudio 与 GPU 资源，主菜单栏进程长期稳守 **~13–16 MB**；菜单栏与 `DateFormatter` 全程对象复用零抖动。
- **多设备自动识别同屏**：通过 HID++ `0x0005` 自动识别鼠标 / 键盘 / 耳机 / 手柄图标，当同时连接多个罗技外设（如 Bolt / Unifying 接收器）时，1×1 小组件自动切为 2×2 网格，2×1 小组件自动横向并排多圆环（复刻苹果原生电池卡片）。
- **动态图标状态**：
  - 正常无线使用：绿色电量圆环 + 实心鼠标图标；
  - 插线充电中：绿色闪电图标 + 圆环顶部 12 点钟闪电缺口；
  - 低电量警示：低于阈值自动切为橙色（≤20%）/ 红色（≤10%）；
  - 鼠标休眠：自动保留上次电量缓存并切为空心鼠标提示「休眠中」，不闪白、不显示 `--%`。
- **电量提醒**。无线放电时可选 20%、15%、10% 或关闭。设备从充电转为已充满时，每个充电周期最多提醒一次。充电异常单独提示。
- **点击小组件即可刷新**：基于 `AppIntents` + Darwin 跨进程通知，点击通知中心 / 桌面小组件即可立刻刷新电量，不弹出多余主窗口。
- **开箱即用细节**：无 Dock 图标（`LSUIElement`）、菜单栏可切「图标 + 百分比 / 仅图标」、一键开关开机自启动。

---

## 旧版实测性能与占用

在 Apple Silicon Mac + **Logitech PRO X SUPERLIGHT 2 SE**（Lightspeed `0x046d:0xc547`）上实测：

| 指标 | 实测数据 |
| :--- | :--- |
| 应用总体积（主程序 + 小组件 + 图标） | **~1.2 MB**（原生单架构） |
| 物理内存占用（`footprint`） | **~13–16 MB**（弹窗子进程隔离，长期不膨胀） |
| 空闲 CPU 占用 | **0.0%** |
| 单次 HID++ 电量读取耗时 | 首次握手 ~60 ms / **缓存快查 ~20 ms（单包）** |
| 第三方依赖 / Electron | **0** |

---

## 支持设备与协议

底层直接实现罗技 **HID++ 2.0** 协议，支持以下连接方式与电量特性：

- **无线接收器**：
  - **Lightspeed**：`0xC547`、`0xC539`、`0xC53F`、`0xC541`、`0xC545`、`0xC54D`（已实测 **PRO X SUPERLIGHT 2 SE**）
  - **Logi Bolt**：`0xC548`
  - **Unifying / Nano**：`0xC52B`、`0xC52F`、`0xC532`、`0xC534`
- **USB 有线直连**。有线和无线记录可唯一匹配时，拔线后保留最新电量。充电状态按设备报告显示。
- **HID++ 2.0 电量 Feature 自动回退**：
  1. `0x1004` — Unified Battery（新一代 G 系列 / MX 系列精确百分比与充电状态，自动探测 SoC 能力并为仅报四档位的设备回退估算）
  2. `0x1000` — Battery Status（经典 HID++ 2.0 百分比与状态）
  3. `0x1001` — Battery Voltage（旧款电压上报设备自动按锂电放电曲线换算百分比）

---

## 电源管理

- 菜单与小组件中的 ≈ 表示档位或电压估算。电压读数采用最近三次的中位数，切换供电状态时重置。设备明确报告的百分比直接显示。
- 无线续航只使用本机记录的有效百分比下降量和时长，累计至少 2 小时且下降至少 5 个百分点后才显示。插线、休眠、读取异常和超过 20 分钟的采样间隔会中断计算。估算随使用习惯变化。
- PRO X SUPERLIGHT 2 SE 由固件管理充电。应用可提醒拔线，无法设置 70% 或 80% 停充。
- 在项目根目录运行 `./scripts/test-power.sh` 即可回放电源测试，无需连接鼠标。

## 快速安装（本地编译）

### 环境要求
- macOS 14.0+（已在 macOS 27 / Apple Silicon 上完整验证）
- Xcode（含 `xcodebuild`）

### 一键编译安装

```bash
git clone https://github.com/ieuforu/LogiBattery.git
cd LogiBattery
./scripts/build-and-install.sh
```

脚本会自动完成：
1. Release 模式原生编译 `LogiBattery.app` 及内嵌 `LogiBatteryWidget.appex`
2. 安装至 `/Applications/LogiBattery.app`
3. 向 macOS LaunchServices 与 `pluginkit` 注册小组件扩展
4. 自动启动菜单栏应用

### 添加通知中心 / 桌面小组件

1. 打开 macOS 右侧**通知中心**（或右键桌面空白处）→ 点击 **Edit Widgets（编辑小组件）**
2. 搜索 **`LogiBattery`** 或 **`鼠标电量`**
3. 选择 **小号（1×1）** 或 **中号（2×1）** 拖入即可

> **小提示**：点击菜单栏的鼠标图标 → **低电量提醒 → 发送测试提醒**，即可在屏幕右上角预览原生毛玻璃低电量提醒横幅（本地 ad-hoc 签名无需额外系统通知权限即可弹窗，不抢占输入焦点）。

---

## 项目结构

```text
LogiBattery/
├── Shared/
│   ├── BatteryModels.swift        # 共享数据模型、JSON 状态存储与 Darwin 跨进程刷新信号
│   ├── PowerManagement.swift      # 分设备刷新、提醒和续航估算
│   └── HIDPPBatteryReader.swift   # 纯 Swift IOKit HID++ 2.0 协议读写 & 硬件事件监听
├── App/
│   ├── LogiBatteryApp.swift       # 纯 AppKit 菜单栏主程序、低电量提醒、开机自启
│   ├── BatteryBanner.swift        # 原生毛玻璃右上角悬浮横幅提醒（ad-hoc 本地签名免权限回退）
│   ├── AppIcon.icns               # 原生图标
│   ├── Info.plist                 # LSUIElement 后台菜单栏配置
│   └── LogiBattery.entitlements
├── Widget/
│   ├── LogiBatteryWidget.swift    # SwiftUI WidgetKit 1×1 / 2×1 小组件 + AppIntent 点击刷新
│   ├── Info.plist
│   └── LogiBatteryWidget.entitlements
├── scripts/
│   └── build-and-install.sh       # 一键编译、安装、注册小组件脚本
└── assets/                        # README 预览截图
```

---

## 常见问题

**Q：为什么不直接把鼠标电量放进苹果自带的「电池」小组件里？**  
macOS 自带的「电池」小组件只读取系统电源、Apple 生态设备（AirPods、妙控键盘等）及标准蓝牙 GATT 电量服务，没有开放第三方写入接口；而罗技 2.4GHz Lightspeed 接收器通过私有 HID++ 协议通信，因此独立原生 WidgetKit 小组件是无需关闭 SIP、最干净稳定的方案。

**Q：本地自签名需要付费 Apple 开发者账号吗？**  
不需要。默认使用本地 ad-hoc 签名（`Sign to Run Locally`）即可在自己电脑上运行菜单栏与 WidgetKit 小组件；如需跨设备分发，可在 `LogiBattery.xcodeproj` 中切换自己的签名证书。

---

## License

[MIT](LICENSE)
