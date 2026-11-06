# Vela Band Studio — 规划与实施记录

> 目标：在 macOS 上原生地跑起小米手环 10 Pro（p67cn / 3.101.043）原厂固件，
> 并且把参考项目 MiBand Studio 的四个短板补掉。

---

## 0. 边界（先说清楚）

| 事项 | 结论 |
|---|---|
| 破解 MiBand Studio 的激活 | **不做**。 |
| 替代方案 | 基于 **GPL-2.0** 的开源同源项目 `DDlhy/Miband-qemu-simulator`（QEMU 11.1.50 + BES 机型模型）自行构建。开源版本本身没有激活环节，"绕开激活"这个需求自然消失。 |
| 固件 | 用户自有的 OTA 包（`miwear.watch.p67cn_v3.101.043_full`）。四个镜像 SHA-256 与参考项目 manifest **逐字节一致**，可直接冷启动。 |
| 分发 | 若将来分发，QEMU 及其派生部分按 GPL-2.0 提供源码；我们的 App 只通过进程边界与 QEMU 通信。 |

**已核验**（本次会话）：

```
5193076…756ec  vela_ap.bin        (13,795,728)
e80a877…bc6c78 vela_resource.bin  (171,755,520)
fcc7798…eca7b62 vela_ota.bin       (655,360)
d5cb97b…ba964b2 vela_bl2.bin       (451,468)
```
与 `firmware/band10pro/manifest.json` 完全一致。→ **不需要 tee/sensor/cp/audio 分卷**，AP 单镜像即可启动。

---

## 1. 参考实现是怎么工作的（已读源码确认）

```
qemu-system-arm -M bes1503,hardware-config=config/hardware.json,
                           resource-image=firmware/vela_resource.bin,
                           nor-fs-image=config/factory/nor-seed.bin,
                           flash-state=userdata/flash.journal,
                           gpu-scanout-bridge=off,display-rotation=0
  -kernel firmware/vela_ap.bin -S
  -chardev socket,id=uartN,... -serial chardev:uartN     # ×2，宿主先监听，QEMU 反连
  -qmp tcp:127.0.0.1:PORT,server=on,wait=off
```

* **机器模型**：`hw/arm/miband*.c` —— LCDC、触摸、表冠按键、传感器（加速度/陀螺/磁力/PPG/环境光）、充电器、PMU、GPU、NOR/NAND/PSRAM/eMMC、蓝牙（HCI 桥 + GATT + 合成对端）、绑定鉴权。
* **显示**：模型直接产出 framebuffer，宿主用 `screendump`（慢）或 SDL 窗口。
* **输入/传感器**：全部走 QMP `qom-set` / 自定义命令（`sensors`、`touch`、`gesture`、`charging`、`gnss`、`rotation`、`uart`）。
* **串口**：QEMU 作为 TCP 客户端连到宿主监听端口，宿主拿到裸 UART 字节流。
* **身份**：`factory.prop` → LittleFS(8K×16, name_max=96) → `nv.img`，贴到 16MB NOR 的 `0xFE0000`，得到 `nor-seed.bin`。
  > 我已在本机复现：`nor_seed_sha256=b46d2a36…`，`original_firmware_modified=false`。

---

## 2. 我们的架构

```
┌──────────────────────────── Swift App (SwiftUI + Metal) ────────────────────────────┐
│  DeviceWindow  │  Inspector(Sensors/Files/Apps/Console)  │  MenuBar / Settings      │
│        ▲ RFB (VNC)                ▲ QMP (JSON)              ▲ TCP (UART/VT100)      │
└────────┼──────────────────────────┼────────────────────────┼───────────────────────┘
         │                          │                        │
    ┌────┴──────────────────────────┴────────────────────────┴────┐
    │              VelaEngine (独立进程, 每实例一份)               │
    │   qemu-system-arm  (自编译, GPL, 只做 SoC 模拟)              │
    └──────────────────────────────────────────────────────────────┘
                                  │
    ┌─────────────────────────────┴──────────────────────────────┐
    │  虚拟手机 (QEMU 内, miband_hci_phone.c)                     │
    │  LE central + ATT client + 小米协议驱动                     │
    └────────────────────────────────────────────────────────────┘
```

* **为什么 QEMU 用独立进程**：GPL 边界干净；崩溃隔离；可多实例；可用 `-S` + QMP 精确控制。
* **为什么不用 SDL**：SDL 窗口无法与 SwiftUI 融合；改用 **QEMU 内建 VNC**，Swift 侧写一个最小 RFB 客户端（Raw/CopyRect/DesktopSize），直接用 Metal 画。
  > 备选：自建 `-display` 后端写共享内存 + Unix socket 通知（更快，但要改 QEMU 源码，二期再做）。

---

## 3. 四个改进点

### ① 授权/激活
开源底座 = 无激活。UI 里不做任何 license 检查；仓库自带 GPL 声明与来源说明。

### ② 用虚拟手机过 OOBE
Windows 方案是 WinUSB 独占 Intel 控制器发原始 HCI；macOS 不可行。
真正的难点不是"发 HCI"，而是**手环是 peripheral，必须有人当 central**。

| 层 | 方案 | 状态 |
|---|---|---|
| L0 | `diag-skip-binding=on` | 公开表为空，对 p67cn 直接 abort |
| L1 | `bt-backend=synthetic` | 只回答命令，不建链路（源码注释写明） |
| L2 | 宿主侧伪造连接（chardev + Swift） | 失败：角色错、时序错、缺 ACL 流控 |
| **L3** | **QEMU 内建虚拟 central**：`bt-virtual-phone=on` | **已通**，见 `BLE-LINK.md` |

L3 在引擎里完成 LE 连接、ATT 客户端、GATT 表发现与订阅，宿主只读日志。
这样做的前提是：链路状态要跟 guest 的虚拟时间对齐，跨进程 socket 做不到稳定。

剩余：miwear 绑定握手（protobuf 首帧）未实现，见 `BLE-LINK.md` 的"当前边界"。

### ③ NSH/串口稳定性
参考实现的问题：单线程 `recv` + 无流控 + 只在文本层去重，长命令/大量输出会卡死。

我们的做法：
1. **每 UART 独立 actor**，环形缓冲区 + 背压（高水位暂停 `FramebufferUpdateRequest` 之外的写入）。
2. **结构化通道**：`Frame(seq, dir, ts, bytes)`，UI 与日志订阅同一事件流，避免"读一次就丢"。
3. **VT100 完整解析**（光标/清屏/滚回/宽字符），不再用正则猜 prompt。
4. **命令事务**：发送前等待 prompt 空闲，超时重试 + 幂等 token；失败降级到 VFS 直连（GDB 空闲时）。
5. **健康检查**：连续 N 秒无输出且无 prompt → 自动重连 chardev（QEMU `chardev-change`）。

### ④ UI 重做
现有：网页 + Golden Layout 面板堆叠，配色与信息层级混乱。
新版：**macOS 原生**
* 主窗：`NavigationSplitView`，中间是设备（Metal 渲染，圆角边框、呼吸阴影），右侧 Inspector 可折叠。
* 顶栏：电源/重启、GDB 租约、截图/录屏、实例切换。
* Inspector 分页：概览 · 传感器（3D 姿态）· 表冠 · 音频 · 蓝牙 · 文件 · 应用/表盘 · 控制台 · 日志。
* 设计语言：SF Symbols、系统材质、动态色、键盘全操作、深色优先但自适应。

---

## 4. 里程碑

| # | 内容 | 验收 |
|---|---|---|
| M0 | 工具链：QEMU 11.1.50 在 macOS/arm64 编译通过 | `qemu-system-arm -M help` 出现 `bes1503` |
| M1 | 裸启动：命令行拉起固件，VNC 出画面 | 336×480 首帧非黑 |
| M2 | Swift 壳：进程管理 + QMP + RFB 渲染 | 窗口里能看能点 |
| M3 | 串口/控制台稳定版 | 连续 1 万行输出不丢字、不卡 |
| M4 | 传感器/表冠/文件/应用面板 | 与参考实现功能对齐 |
| M5 | BLE：QEMU 内虚拟手机（central + ATT client） | 链路通、进激活页；绑定握手待做 |
| M6 | 打包：`.app` + 首次运行向导 + 固件导入 | 双击即用 |

---

## 5. 风险

1. **QEMU 在 macOS 的编译**：需 glib/pixman（已用 micromamba 拉取，避免污染系统）。
2. **显示链路**：VNC 有 ~1 帧延迟；若不够，二期自建共享内存显示后端。
3. **BLE 协议**：Mi 的绑定鉴权在固件，CB 只做传输；但 GATT 表需先逆向（可从固件字符串/参考实现的 `miband_hci_gatt.c` 拿到）。
4. **GPL**：分发时必须给 QEMU 源码；我们的 Swift 代码保持独立进程边界。

---

## 6. 当前进度

- [x] 固件四镜像哈希核验（与参考 manifest 一致）
- [x] 参考源码全量拉取（758 文件）+ 三个 vendor 包 SHA-256 校验通过
- [x] QEMU 源码展开（11,648 文件，band10pro overlay 校验通过）
- [x] `nor-seed.bin` / `nv.img` 本地生成成功
- [x] 工具链（micromamba + TUNA conda-forge：glib 2.90 / pixman 0.46 / ninja / meson）
- [x] **QEMU 11.1.50 在 macOS/arm64 编译通过** → `-M bes1503` 可用
- [x] **冷启动成功**：HyperOS 开机动画 → 约 52 秒进入「选择语言」页
      （证据：`artifacts/boot/frame.png`）
- [x] Swift 包编译通过，`build/VelaStudio.app` 可生成
- [x] **VNC → Swift 渲染链路实测通过**（`vela-probe`，帧落盘 `artifacts/probe/`）
- [x] **触摸注入打通**：QMP `input-send-event`（abs+btn）→ 语言页 → 配对页
- [x] 身份面板（DID/PSN/Key/MAC/SKU，0600 落盘，支持导入 factory.prop）
- [ ] 串口 / 控制台稳定化
- [ ] 蓝牙（CoreBluetooth 外设）

### 6.1 关键发现：`diag-skip-binding` 在公开源码里是空的

`hw/arm/bes_runtime_config.c` 里这些表都是占位：

```c
MiBandBindingUiProfile  miband_binding_ui_profiles[1]  = {{.id = ""}};
MiBandBindingAuthProfile miband_binding_auth_profiles[1] = {{.id = ""}};
MiBandAudioProfile      miband_audio_profiles[1]        = {{.id = ""}};
```

真正的补丁数据（AP 哈希 + 指令守卫 + 替换字节）由外部 runtime config 注入，公开仓库没有。
所以 `diag-skip-binding=on` 会直接报
`binding UI adapter: unavailable for p67cn-3.101.043-local`。

**结论**：OOBE 不能靠"打补丁跳过"，只能**老老实实点过去 + 用蓝牙完成绑定**——
这正好和用户选的 CoreBluetooth 路线一致，也避免了我们去做固件补丁工具。

### 6.2 启动时序（实测）

| 时刻 | 现象 |
|---|---|
| 0 s | QEMU 启动，`-S` 暂停 |
| 2–4 s | 首帧（全黑，面板初始化） |
| 6 s | HyperOS logo（非黑像素 4.8%） |
| 52 s | 语言选择页（非黑 68.7%） |

> 52 秒是 TCG 全模拟 Cortex-M33 的代价。后续可评估 `-icount`、多线程 TCG（MTTCG）、
> 或只在该机型上加速；也可用快照（QMP `savevm`）把二次启动压到几秒。

---

## 7. 设备矩阵（按用户要求）

固件来源：[小米穿戴固件档案馆](https://hrk666666.github.io/firmware-archives-public/)，57 个设备 / 111 个版本。

| 设备 | 代号 | 固件版本示例 | 现有 QEMU 机型 | 优先级 |
|---|---|---|---|---|
| 小米手环 10 Pro | `miwear.watch.p67cn` | v3.101.043 | **bes1503 ✅ 已跑通** | P0 |
| 小米手环 11 / 11 NFC | `q66cn` / `q66nfc` | v4.100.179 | bes1503（board q66nfc 参考已适配） | P0 |
| 小米手环 10 / NFC | `o66cn` / `o66nfc` | v3.1.28 | 需 best1502p 适配 | P1 |
| 小米手环 9 / NFC | `n66cn` / `n66nfc` | v3.1.32 | 需 best1502p 适配 | P1 |
| 小米手环 9 Pro | `n67cn` | v3.1.190 | 需 best15xx 适配 | P1 |
| 小米手环 8 Pro | `lchz.watch.m67` | v1.6.113 | **不同厂商 SoC，需全新机型** | P2 |
| 小米手表 S3 | `mijia.watch.n62` | v4.8.0 | 需 62 系机型 | P2 |
| 小米手表 S4 / S5 | `o62` / `p62` | v3.102.036 | 需 62 系机型 | P2 |
| REDMI Watch 5 / 6 | `o65` / `p65` | v3.100.043 | 需 65 系机型 | P2 |

> 代号里的 `n/o/p/q` 是**代次**，66/67 是手环、62/65 是手表。
> 这不是"加个 JSON 就能支持"——每个代次都要一份 SoC 外设模型（LCDC/触摸/充电/传感器/蓝牙）。
> 所以先按 P0 把一个族打通，再把模型参数化复用。

---

## 8. 设备身份（DID / 工厂 Key）—— 蓝牙绑定的前提

参考实现 `device_tools.py` + `factory.js` 确认了字段与语义：

```
ro.factory.did   = 10 位数字（设备 ID）
ro.factory.psn   = 序列号
ro.factory.key   = 原始工厂 Key（PSK，不是 Studio 激活码，也不是蓝牙 AuthKey）
ro.factory.mac_bt= 蓝牙 MAC
ro.factory.sku   = 例如 BHR08WICN
```

* 这些字段写进 **LittleFS 的 NV 分区**（NOR `0xFE0000`，128 KB），再拼成 `nor-seed.bin`；
  固件启动时从 `/misc/factory.prop` 读。
* 手机（小米运动健康）绑定时做的是**基于 PSK 的挑战-应答**；DID/MAC/PSK 不匹配就绑不上。
* Studio 的"写入固件"只允许改 **DID / PSN**；`key` 只能"保存"，因为它必须来自真实设备。

**结论：要满足"能在小米运动健康里完成绑定并同步"，必须要有一台真实手环的
DID + PSK（最好连同 PSN / SKU / MAC）。** 这只能从你自己的设备里取（工厂分区 / 全片 dump）。

---

## 9. 跨平台（Android / Windows 预留）

三条边界从一开始就按"可移植"设计：

| 边界 | 形式 | 可复用性 |
|---|---|---|
| 引擎 | `qemu-system-arm` 独立进程 | 三平台各自编译，协议不变 |
| 控制 | **QMP**（JSON over TCP） | 标准协议，Kotlin/C# 直接实现 |
| 画面 | **RFB 3.8**（VNC） | 标准协议，三平台各写一个客户端 |
| 串口 | 裸 TCP（QEMU chardev socket） | 同上 |
| 设备目录 | `catalog.json`（设备/机型/身份字段） | 纯数据，三端共享 |

外壳（SwiftUI / WinUI 3 / Jetpack Compose）只做 UI 与本地进程管理，
不承载业务逻辑——所以 90% 的工作量在引擎与协议层，天然跨平台。

---

## 10. TODO

- [ ] **P0** VNC → Swift 渲染链路打通（在窗口里看到语言页并点击）
- [ ] **P0** 设备身份面板：导入 `factory.prop` / 手填 DID+PSK → 生成 `nor-seed.bin`
      （需要原生 LittleFS 写入，计划 vendor `littlefs` C 源码做成 SwiftPM C target，
      保证 .app 不依赖 Python）
- [ ] **P0** 串口稳定化（VT100 + 事务 + 背压）
- [ ] **P0** 蓝牙：synthetic → CoreBluetooth 外设 → 小米运动健康绑定实测
- [ ] **P1** 手环 11（q66nfc）接入；手环 9/10（best1502p）接入
- [ ] **P1** 快照加速（QMP `savevm`），把 52s 冷启动压到几秒
- [ ] **P2** 手表 S3/S4/S5、REDMI Watch 5/6、手环 8 Pro 的 SoC 模型
- [ ] **P2** Android / Windows 外壳（复用 QMP/RFB/UART 协议）
- [ ] 打包：`.app` + 首次运行向导 + 固件导入


---

## 11. 2026-10-30 夜间修复记录

| 问题 | 根因 | 处理 | 证据 |
|---|---|---|---|
| NSH 乱码 | 每块 `recv` 独立 `String(decoding:)`，跨块的多字节被截断；CRLF/ANSI 直接进 UI | `TerminalScreen`：有状态 UTF-8 解码 + VT100（CR/LF/BS/CSI K/J/H）+ 刷新节流 | `app/Tests/.../TerminalScreenTests.swift`（5 例） |
| 闪退 | `CGContext(data:)` 的 `makeImage()` 可能引用外部缓冲；缓冲随局部变量释放 → 换屏即 UAF | 改为 `CGDataProvider` 持有 `Data` | `FrameImageTests`（生命周期回归） |
| 字体模糊 | 视图尺寸与 336×480 非整数倍，图层用默认滤波 | 1:1 point 映射 + nearest + `contentsScale` 跟随屏幕 | 代码路径 |
| 开机动画缺失 | **固件在该机型上只有 5 帧**（1.0s 黑 → 6.0/6.4/6.8/7.2s logo → 51.4s 语言页），中间 44s 画面静止 | 真机画面之上加 host 侧启动环 + 计时；不遮挡真实帧 | `artifacts/diag/timeline.json` |
| 启动太慢 | TCG 全模拟，51.4s；`tb-size`/`icount`/`lcdc-worker`/`gpu-worker` 均无改善（52s±1） | 引擎常驻（关窗不退进程）+ 启动进度；迁移快照因 QEMU 断言（`tlb_reset_dirty_range_all`）不可用 | `scripts/bench-boot.py` 6 组对比 |

### 新增能力

* **原生 LittleFS**：vendor `littlefs` C 源码做 SwiftPM C target，`SeedBuilder` 直接产出 16 MiB NOR
  （8 KiB×16 block、`name_max=96`），**不再依赖 Python**。
  用 Swift 生成的 seed 冷启动 → 51.7s 到语言页，与参考实现一致。
* `FrameImage`：把帧转换从 UI 层抽到 VelaCore，可单测。
* `scripts/diagnose.py`（帧时间线 + UART 抓包）、`scripts/bench-boot.py`（启动耗时对比）。
* 10 个单元测试全绿。
