# HANDOFF

> **接手点（2026-10-30）** —— 上一位 agent 停在这里，下面这些是继续干需要的最小信息。

## 现在在哪一步

**激活已绕过：固件不绑定也能直接进桌面/表盘**（2026-10-30 完成）。
链路层同样完工并纳入 CI。仍卡在"真机绑定"的认证应答（只有要在小米运动健康里
完成绑定/同步才需要，进桌面不再需要它）。

已实测：
- `bt-virtual-phone=on` → 手环广播后建链（role=peripheral）→ ATT 客户端跑完 12 个服务发现 → 订阅 → 进配对/激活页
- SPP v2 会话层通：手环回 `START_SESSION_RESPONSE`（3.2.7 / 0x8000 / win3 / 6000ms），我们发的每个 DATA 包都被逐个 ack
- 认证 protobuf 编号已还原（`Command{1:type,2:subtype,3:auth}`、`Account{7:userId,30:appVerify,31:deviceVerify,32:appConfirm}`）

卡点（仅真机绑定）：发 `subtype=26`（nonce）只拿到 ack，**手环不回 `deviceVerify`**；
换 `subtype=5`（明文 userId）同样静默。会话层能 ack 说明不是编码问题，
疑似设备侧前置条件（链路加密 / 绑定态）。

绕开办法（已落地）：不碰认证，直接用固件自己的 `factory.prop -> kvdb` 通道把
`persist.setup_wizard=1` 写进持久化状态 → 开机即 launcher/表盘。
详见 `BLE-LINK.md`「激活绕过」。

## 关键路径（注意 /tmp 可能被清）

- 仓库内源码为准：`work/qemu-src/hw/arm/`（`miband_hci_phone.c` 是新模块）
- 实际编译树在 **`/tmp/qemu-src` + `/tmp/qemu-build`**，工具链 `/tmp/vela-env`
  —— `/tmp` 一旦被清，按下面重建：

```bash
# 1. 复制源码到无空格路径
cp -R work/qemu-src /tmp/qemu-src
# 2. 配置（已验证过的一组开关）
mkdir -p /tmp/qemu-build && cd /tmp/qemu-build
PATH=/tmp/vela-env/bin:$PATH PKG_CONFIG_PATH=/tmp/vela-env/lib/pkgconfig \
  /tmp/qemu-src/configure --target-list=arm-softmmu --enable-vnc --enable-pixman \
  --disable-sdl --disable-tools --disable-docs --disable-guest-agent \
  --disable-werror --disable-strip
# 3. 编译 + 安装（安装必须重签，否则内核直接 SIGKILL）
PATH=/tmp/vela-env/bin:$PATH PKG_CONFIG_PATH=/tmp/vela-env/lib/pkgconfig ninja qemu-system-arm
cp qemu-system-arm "<repo>/runtime/engine/qemu-system-arm"
"<repo>/scripts/sign-engine.sh" "<repo>/runtime/engine/qemu-system-arm"
```

## 验收与调试

```bash
caffeinate -is ./scripts/ci.sh                        # 6 项必须全绿
caffeinate -is python3 scripts/desktop-check.py       # bypass=pass home=pass pixels=pass
caffeinate -is python3 scripts/activation-check.py    # link=pass activation=pass（关掉跳过激活时）
caffeinate -is python3 scripts/auth-probe.py          # 认证探针（按 proto 编号遍历）
```

运行时接口（QMP，`path=/machine`）：

| 属性 | 用途 |
| --- | --- |
| `bt-virtual-phone` | 运行期开关虚拟手机（激活页再打开即可） |
| `bt-phone-log` | 全量会话日志（虚拟秒 + 墙钟秒） |
| `bt-phone-send` | 任意字节直推可写特征；`HHHH:hex` 指定句柄 |

## 本轮已修（2026-10-30）

- **虚拟手机下线**（用户要求）：界面 + Swift 侧删干净，QEMU 属性只留给 CI 脚本。
- **开机耗时实测**：冷 52.3 s / 热 50.7 s，全部耗在 TCG 执行 guest 代码；
  `tb-size`、`guest_errors`、GNSS/demo/log 相关 prop 全部无收益。
  检查点方案 `migrate` + `-incoming` 能 0.3 s 存、1.8 s 恢复，但**恢复后 guest 卡死**
  （板级设备没有 vmstate）。详见 `TODO.md`「开机耗时」。

- **激活绕过（本批重点）**：`DeviceIdentity.skipBinding`（默认开）→ 生成种子时写入
  `persist.setup_wizard=1`；`DeviceIdentity.keepAwake`（默认开）→
  `persist.screen.dimmer_timeout=100000000` 让面板常亮。app 每次启动都生成出厂分区，
  没填身份时用 `DeviceIdentity.demo`。验收 `scripts/desktop-check.py`。
  逆向基址：**运行时地址 = 0x2C0C0000 + 文件偏移**（串口日志 FLASH_BASE 0x2C000000 +
  OTA_CODE_OFFSET 0xC0000；字符串指针统计命中 310/400）。工具在 `work/re/`。

- 花屏：Metal 层无 drawable 时显示残留 → 设不透明黑底 + 无帧显式 clear + 不复用旧像素
- 刷新闪退：真因是 `dataWithJSONObject` 对顶层字符串抛 ObjC 异常（`try?` 抓不到 → SIGABRT），
  编码/解码都加 `.fragmentsAllowed`；另修 `readLine()` 超时死循环、日志截断、状态归纳纯函数化
- 连接应答：补 SPP 会话包 ACK（回显对端序号，不占自己的发送号）
- 虚拟手机改成运行期开关（`qom-set bt-virtual-phone true/false`），app 默认不挂；
  `scripts/toggle-check.py` 验证「先无链路 → 开开关 → 1 秒内建链」
- CI 扩到 5 项全绿（新增 `virtual-phone-toggle`）

## 下一步（按优先级）

0. ~~激活门~~ —— 已完成；现在可以在桌面上继续做面板/应用/表盘相关功能
1. **确认认证前置条件**（只有要在真机小米运动健康里绑定时才需要）：认证前做一次 SMP/链路加密，或先发 `Message`/版本类指令，观察手环是否开始回 `deviceVerify`
2. **抓真实流量比对**：安卓 + 小米运动健康 + 手环，抓 `0x005F` 首帧，和 `artifacts/auth/phone.log` 逐字节比
3. **反编译固件**：REA 的 Ghidra provider 需要 `GHIDRA_INSTALL_DIR`（本机未装）；装上后从
   `"recv WearPacket type:%d, id:%d"`(0xaf0b78) / `"recv apply new bind"`(0xac6a54) 的字符串引用切入
4. 绑定通了以后：`系统操作 → 恢复出厂设置`，再交给用户验收

## 约定

- 目标未完成前不要响铃叫用户；完成一批再响 20 秒（`afplay /System/Library/Sounds/Glass.aiff`）
- 报告只写实测结论，不写"应该可以"；失败要说失败


## 已完成
- 自编译 QEMU 11.1.50 (bes1503) → macOS arm64，冷启动 ~51s 到语言页
- Swift 端：QMP / RFB / UART / DeviceSession / TerminalScreen / FrameImage / SeedBuilder
- 修复：串口乱码、选语言闪退(CGImage UAF)、字体模糊、启动环动画、QEMU stdout 静默
- 原生 littlefs (CLittleFS) 生成 nor-seed.bin，已用 Swift seed 冷启动验证
- 自包含 .app（231MB，双击可用），CI 全绿：`scripts/ci.sh` → artifacts/ci/report.json
- **蓝牙链路层通了**（`BLE-LINK.md`）：QEMU 内建虚拟 central，手环广播后建链、
  跑完 ATT 客户端、发现 12 个服务（含 0xFE95 / 0x005e / 0x005f）、写 CCCD、推首帧；
  手环从语言页进到配对/激活页且链路保持。`scripts/activation-check.py` → `link=pass activation=pass`
- 修掉两个"看起来像崩溃"的真问题：宿主休眠冻结 guest（app 用 beginActivity）、
  复制引擎导致 ad-hoc 签名失效被内核 SIGKILL（`scripts/sign-engine.sh`）

## 下一步
1. **认证应答**（当前卡点）：SPP v2 会话层已通（手环回 response、逐包 ack），
   认证首帧 `subtype=26` 只拿到 ack、拿不到 `deviceVerify`；`subtype=5` 同样静默。
   下一步：验证是否需要在认证前建立链路加密（SMP），或抓一次真实 App 流量比对。
   工具：`scripts/auth-probe.py`、`bt-phone-send`（任意帧直推）、`bt-phone-log`（全量回读）
2. 握手通了 → 手环出现"确认绑定" → 再做恢复出厂（用户验收的最后一步）
3. 面板：传感器(QMP adc/sensors)、表冠、文件(VFS)、应用(RPK)
4. 首次运行向导

## 关键命令
- 构建 app：`VELA_BUNDLE_RUNTIME=1 ./scripts/make-app.sh`
- 冒烟：`./scripts/ci.sh`
- 诊断：`./.venv/bin/python scripts/diagnose.py --seconds 75`
- 蓝牙验收：`caffeinate -is python3 scripts/activation-check.py`
- 蓝牙交互：`caffeinate -is python3 scripts/oobe.py --tap 130:110`
- 认证探针：`caffeinate -is python3 scripts/auth-probe.py --seconds 120`
- 探针：`./app/.build/out/Products/Release/vela-probe --runtime runtime --engine runtime/engine/qemu-system-arm`
