# 蓝牙链路层（虚拟手机）

本文记录 Vela Studio 里 BLE 链路层的实现位置、状态机和当前边界。
目标只有一句话：**让固件相信有手机连上来了**，而不是在宿主侧伪造一个连接。

## 为什么之前连不上

公开源码里的 HCI 控制器是"哑控制器"：

```c
/* hw/arm/miband_hci_synthetic.c */
/* Generic offline HCI controller; intentionally no radio/link simulation. */
```

它会正确回答 HCI 命令、维护广播开关，但**从不建立链路**。
手环是 peripheral（广播方），必须由 central（手机）发起连接；
没有 central，固件就永远停在配对页。

之前在 Swift 侧用 chardev 伪造 `LE Connection Complete` 失败的三个原因：

| 问题 | 后果 |
| --- | --- |
| `role = 0x00`（central） | 手环明明在广播，角色自相矛盾，协议栈丢弃该事件 |
| 连接事件立即下发 | 固件的事件处理尚未就绪 |
| 从不下发 `Number of Completed Packets` | 手环 ACL 发送缓冲区不回收，GATT 响应发不出来 |

## 实现

新模块 `hw/arm/miband_hci_phone.c`（约 900 行）作为**虚拟 central**，
通过机器属性 `bt-virtual-phone=on` 打开：

```
-M bes1503,...,bt-virtual-phone=on
# 或者在运行期打开（开发者手动开关走的就是这条）：
#   qom-set /machine bt-virtual-phone true
```

`bt-virtual-phone` 现在是**运行期可写**属性：开启时如果控制器已经在广播，
虚拟手机会直接按当前广播状态建链（不会再等一条新的广播命令）；关闭时先发
断开事件再释放，让固件立刻回收连接而不是等监督超时。
app 默认不挂虚拟手机，由开发者在配对页自己打开。

它观察 AP→BT 的每个 H4 包，并按虚拟时间推进状态机：

```
IDLE ──LE Set Advertising Enable(1)──▶ CONNECTING ──(+700 ms)──▶ STARTING
                                                                  │
                                                        ATT Exchange MTU
                                                                  ▼
SERVICES ◀── Read By Group Type(0x2800) ────────────────────  MTU
    │  逐个服务读取 0x2803，记录 0x005e(RX)/0x005f(TX)
    ▼
DESCRIPTORS ──写 0x005f 的 CCCD──▶ READY ──▶ 向 0x005e 推送首帧
```

关键点：

- **角色是 peripheral**（`role = 0x01`），peer 地址是本地管理地址
  `02:00:00:20:00:01`（与手环自己的 `02:00:00:10:00:01` 区分开）。
- **广播开启后延迟 700 ms 再连**，可用 `MIBAND_PHONE_DELAY_MS` 覆盖。
- **GATT 表是发现的，不是写死的**：先 `Read By Group Type`，再对每个服务
  `Read By Type 0x2803`，最后按 UUID 选中 0x005e/0x005f（两者属性都是
  `notify + write-without-response`，只能靠 UUID 区分方向）。
- **补上了 `Number of Completed Packets`**：没有它，CCCD 写入拿不到应答，
  链路看似"通了"但 GATT 没有真正工作。
- **异步完成事件**：`LE Create Connection` / `LE Connection Update` /
  `LE Read Remote Features` / `LE Enable Encryption` / `Disconnect` 改为
  `Command Status` + 对应完成事件（原先一律回 `Command Complete`，不符合规范）。

### 时钟与休眠

- 本机构建里 `QEMU_CLOCK_VIRTUAL` 走得比墙钟快数倍，所以虚拟手机的定时器
  改用 `QEMU_CLOCK_REALTIME`。
- macOS 空闲休眠会**冻结 guest**：启动停在半路、UI 几分钟不出现。
  app 侧用 `ProcessInfo.beginActivity(.idleSystemSleepDisabled)` 顶住，
  脚本侧用 `caffeinate -is`。

## 拿到的 GATT 表（手环 10 Pro，p67cn 3.101.043）

| 服务 | 范围 | 说明 |
| --- | --- | --- |
| 0x1800 | 0001..0009 | Generic Access（含 0x2A00 设备名） |
| 0x1801 | 000a..0011 | GATT（handle 0x000c = Service Changed） |
| **0xFE95** | 0012..001a | 小米主服务：0x0050(读)、**0x005e(手机写)**、**0x005f(手环通知)** |
| 0xFDAB | 001b..0026 | 小米扩展：0x0001..0x0004，属性 02/14/14/12 |
| 0x180F | 0027..002a | 电池 0x2A19 |
| 0x1812 | 002b..002f | HID |
| 0x180A | 0030..0032 | Device Information |
| 0x3802 | 0033..0036 | 小米手环历史服务（0x4A02，属性 0x1a） |
| 0x6366 | 0037..003a | 未知，0xA188，属性 0x1a |
| 0x180D | 003b..003e | 心率 0x2A37 |
| 0xFD2D | 003f..0045 | 小米扩展，0x0000 ×2 |
| 0x2023 | 0046..0049 | 未知，0xF626 |

## SPP v2 会话层（已通）

0xFE95 这套特征（0x0050/0x005E/0x005F）走的是小米的 **SPP v2** 协议，
不是老的四层 `a5 a5` 裸帧。方向很容易搞反：

| 特征 | 方向 |
| --- | --- |
| **0x005E** | 手环 → 手机（通知） |
| **0x005F** | 手机 → 手环（写入） |

一帧是：

```
A5 A5 | type(4bit) | seq(u8) | payload_len(u16) | crc16(u16) | payload
type: 0=NACK 1=ACK 2=SESSION_CONFIG 3=DATA
crc16: 只覆盖 payload，CRC-16/ARC 再反转低 16 位
DATA payload: channel(u8, 低 4 位) | opcode(u8) | body
channel 1=protobuf 2=data 5=activity；opcode 1=明文 2=加密(AES-CTR)
```

**实测结果**（`artifacts/auth/phone.log`）：

```
V2 > type=2 seq=0 01 01 03 00 01 00 00 02 02 00 00 fc 03 02 00 20 00 04 02 00 10 27
V2 < session opcode=2 01 03 00 03 02 07 02 02 00 00 80 03 02 00 03 00 04 02 00 70 17
V2 > type=1 seq=0                       ← 对会话包的 ACK（回显对端序号）
```

手环回了 `START_SESSION_RESPONSE`，协商结果：协议版本 3.2.7、最大包 0x8000、
发送窗口 3、超时 6000 ms。之后我们发的每个 DATA 包都被逐个 `ack`，说明
帧格式、CRC、序列号（**从 0 开始**，会话包固定 0 且不占号）全部正确。

## 认证协议（已知，未通）

手环的 Command protobuf 编号（来自官方 App 的 proto 定义）：

```proto
Command { uint32 type = 1; uint32 subtype = 2; Account auth = 3; ... }
Account { string userId = 7; Auth.AppVerify appVerify = 30;
          Auth.DeviceVerify deviceVerify = 31; Auth.AppConfirm appConfirm = 32; }
Auth.AppVerify   { bytes nonce = 1; string deviceId = 2; }
Auth.DeviceVerify{ bytes nonce = 1; bytes hmac = 2; }
```

认证三步：手机发 `subtype=26`（nonce）→ 手环回 `deviceVerify{nonce,hmac}` →
手机用 HMAC-SHA256("miwear-auth" KDF) 派生密钥，回 `subtype=27`（appConfirm，
AES-CCM 加密设备信息）。密钥是设备的 16 字节 auth key。

**卡点**：`subtype=26` 发出去被 ack（含对会话包的 ACK 补齐后依然如此），但手环**不回 deviceVerify**；
换 `subtype=5`（明文 userId 握手）也一样。这不是编码问题（会话层已 ack），
更像是设备在未建立链路加密 / 未进入绑定态时不暴露认证服务。

探针现成：`scripts/auth-probe.py`（按 proto 编号遍历）、`bt-phone-send`
（任意帧直推）。`artifacts/auth/phone.log` 是这轮的完整证据。

## SMP 配对（进行中）

手环的「请在手机上确认配对」是**链路层配对**（BLE bonding），不是应用层握手：
真机上这一步由手机 OS 弹窗完成，小米运动健康只是确认它。开源宿主都不自己实现
SMP —— Gadgetbridge 要求你先在系统蓝牙里配对好，AstroBox 把配对交给 `bluest`
的 pairing agent（即 OS）。

模拟器里没有 OS 代劳，所以虚拟手机必须自己跑 SMP。目前进度：

| 步骤 | 结果 |
| --- | --- |
| Pairing Request (NoInputNoOutput, bonding) | ✅ 手环回 `02 03 00 01 10 00 00` |
| 计算 c1（AES-128） | ✅ 自己实现，已用 FIPS-197 向量校验 |
| 发 Pairing Confirm | ✅ 已发出，但手环**不回应**它的 Confirm |
| 提前发 Pairing Random | ❌ 手环回 `Pairing Failed (0x08)` |

补充事实：

- 本机构建的 QEMU **没有编译进 crypto 库**（`Unsupported cipher algorithm aes-128,
  no crypto library enabled in build`），所以 `qcrypto_cipher_*` 用不了；
  配对用的 AES-128 现在内嵌在 `miband_hci_phone.c` 里（已验证测试向量）。
- c1 按 BlueZ 的定义实现：`p1 = iat || rat || preq || pres`、`p2 = ra || ia || pad`、
  `c1 = e(k, e(k, r XOR p1) XOR p2)`，Just Works 时 k 为全 0。
- 手环自己的地址取自控制器（`02:00:00:10:00:01`，type=1 随机）。

**卡点**：手环收到我们的 Confirm 后不发它自己的 Confirm，也没有 Pairing Failed；
一旦我们把 Random 提前塞过去，它就明确失败。说明它的 SMP 状态机在等我们
尚未发出的某一步，或者对配对前提另有要求。

`MIBAND_PHONE_SMP=1` 打开这条路径（默认关闭，避免影响正常流程和 CI）。

## 当前边界（重要）

链路与 GATT 已经通了，但**绑定握手还没实现**：

- 手环停在配对页（"请在手机下载小米运动健康 App 以连接设备"）；
- 认证首帧已被手环接收并 ack，但拿不到 `deviceVerify` 应答（见上一节）；
- 绑定 (`apply new bind`) 在认证成功之后，因此暂时够不到。

因此本阶段的验收是：**链路建立 + 服务发现 + 进入配对/激活页**，
而不是"绑定成功"。绑定成功还需要 miwear 协议与设备密钥。

## 怎么复现

```bash
# 端到端验收（链路 + 激活页）
caffeinate -is python3 scripts/activation-check.py

# 交互式：自动等 OOBE、点语言、抓图、推任意字节
python3 scripts/oobe.py --tap 130:110 --send "16:0000"

# 只看链路
python3 scripts/phone-check.py --seconds 40
```

> 虚拟手机已从产品界面下线（2026-10-30）。`bt-virtual-phone` 仍保留在引擎里，
> 只供 `scripts/phone-check.py` / `scripts/toggle-check.py` / `scripts/activation-check.py`
> 这些 CI 脚本使用；app 不再有开关。

运行时接口（QMP）：

| 属性 | 方向 | 用途 |
| --- | --- | --- |
| `bt-virtual-phone` | 读写（运行期） | 开关虚拟手机，可在激活页再打开 |
| `bt-phone-log` | 读 | 完整会话日志（虚拟时间 / 墙钟 / 事件） |
| `bt-phone-send` | 写 | 向可写特征推字节；`HHHH:数据` 指定句柄 |
| `bt-phone-write` | — | 同上（历史名，保留兼容） |

日志每行前缀是 `虚拟秒 墙钟秒`，便于对齐固件进度与脚本动作。

---

# 激活绕过：不进 OOBE，直接进桌面

结论先说：**不需要 DID、工厂 Key、小米账号，也不需要完成 miwear 授权**，只要让固件相信
"已经绑定过"，开机就会跳过 `com.xiaomi.miwear.setupwizard` 直接跑 launcher / 表盘。

## 依据（静态）

`vela_ap.bin`（p67cn 3.101.043）里的持久化键表给出整套状态机：

```
persist.setup_wizard            // 0=NO_BOND, 1=BONDED, 2=BOND_NEW
  ↳ 表驱动日志串 SETUPWIZARTD_STATUS_NO_BOND / _BONDED / _BOND_NEW
persist.miwear_companion_device_{id,mac,ble_mac,name,type,region}
persist.midemo_mode / persist.mishow_mode          // 门店演示模式
persist.screen.dimmer_timeout / persist.launcher.guide
```

`bind_manager` 的 `device_boot_handle`（0x2c706438）开机就把
`persist.setup_wizard` 读成一个字节并 `switch 0..2`，0 只做可见性、1/2 才进绑定分支。

## 依据（镜像加载地址）

串口启动日志：

```
FLASH_BASE=0x2C000000   OTA_CODE_OFFSET=0xC0000
```

所以运行时地址 = **0x2C0C0000 + 文件偏移**（用 400 条字符串的指针统计反推，命中 310/400）。
`FILE_SIZE=0xD28190 (13,795,728)`。

## 机制：`/misc/factory.prop` → kvdb

开机顺序里有 `factory prop -> kvdb` / `nv prop -> kvdb`：固件把 NV 分区里 littlefs 的
`/misc/factory.prop` 逐条导入属性库，`persist.*` 再落进 kvdb（`/data/persist.db`）。
这个 NV 分区正是我们在 `SeedBuilder` 里生成的 128 KiB littlefs（0xFE0000）。

于是在 `factory.prop` 里多写一行就够：

```
persist.setup_wizard=1
```

## 证据

| 文件 | 内容 |
| --- | --- |
| `artifacts/bypass/bound4-wake56s.png` | 免绑定开机后的表盘（大号 14:03 + 步数圈） |
| `/tmp/bound4.journal` | 含 `persist.setup_wizard=1`；`[launcher] load_app_info ...`；`[home] on_create/on_resume` |
| `artifacts/bypass/nor-seed-bound.bin` | 带 override 的 16 MiB NOR 种子 |

对照：不写这一行时同一个种子会停在"请在手机下载小米运动健康 App"的激活页
（`artifacts/ci/activation/activation.png`）。

## 复现 / 验收

```bash
caffeinate -is python3 scripts/desktop-check.py
# → RESULT bypass=pass home=pass pixels=pass
```

`scripts/desktop-check.py` 用 app 自带的 `vela-probe --seed-prop/--seed-out`
（`SeedBuilder` + `CLittleFS`）生成种子，开机 62 s 后点一下唤醒、抓图，并在
`/tmp/oobe.journal` 里断言 `[home]` 与 `[launcher]` 日志。

## 逆向工具（work/re）

| 文件 | 作用 |
| --- | --- |
| `work/re/fwtool.py` | 裸镜像 helper：`BASE=0x2C0C0000`、字符串→xref、Thumb-2 反汇编、函数起点启发式 |
| `work/re/mkseed.c` | 用 `vela_build_nv()` 重新生成 NV 分区并拼回 16 MiB NOR |
| `work/re/bootprobe.py` | 指定种子开机、按时刻抓图 / 点屏唤醒、导出 UART 日志 |

> 需要 capstone：`python3 -m venv /tmp/re && /tmp/re/bin/pip install capstone`。

## 注意

- 屏会在开机数秒后熄灭（真机行为）。脚本靠"点一下再立刻抓图"取到亮屏帧；
  app 内如需常亮，后续可加"保持亮屏"（`persist.screen.dimmer_timeout`）。
- 该绕过只免去**激活门**；要在真机小米运动健康里完成绑定/同步仍需真机 DID + 工厂 Key
  走云端拿 AuthKey（见下文 SMP/认证章节）。

## 持久化与"关掉"语义

实例目录里的 `state/flash.journal` 会跨次启动保留，kvdb 里的 `persist.setup_wizard`
因此**粘住**：第一次用带 override 的种子启动过之后，即使换回原种子，设备仍然直接进桌面
（实测：`artifacts/bypass/keep-82s.png` 是第二次启动、原种子、同一 journal 的表盘）。

所以 `DeviceIdentity.propertiesText()` 对 `persist.*` **始终显式写值**：

| 开关 | 关掉时写入 | 效果 |
| --- | --- | --- |
| 跳过激活 | `persist.setup_wizard=0` | 下一次启动回到激活页 |
| 保持亮屏 | `persist.screen.dimmer_timeout=5000` | 恢复"几秒后熄屏" |

省略这两个键会让旧值留在 kvdb 里，UI 上的开关看起来"没反应"。

## 已绑定状态不广播（重要）

`persist.setup_wizard=1` 之后手环是"已绑定"状态，蓝牙模块**不再对外广播**：
虚拟手机打开后只会看到 `controller reset`，不会出现 `advertising on`
（实测 `scripts/phone-check.py` 在 bypass 种子上失败）。

- 要做配对/激活页演示：关闭「跳过激活」→ 重启，设备回激活页后才广播。
- app 里打开虚拟手机 3 秒仍无广播时，会直接在日志里提示这一点，避免"开关开了没反应"。
- CI 的 `ble-activation` / `virtual-phone-toggle` 用的是**原厂种子**（OOBE），所以仍全绿。
