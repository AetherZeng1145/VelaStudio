# TODO

## 待修 bug（先行）

- [x] **未启动时模拟器花屏**
      原因：`CAMetalLayer` 在没有 drawable 时会显示合成器残留像素，且占位层是透明的。
      修法：Metal 层设不透明黑底、无帧时显式 clear 成黑、`frame == nil` 时不再复用旧像素、
      占位层改成不透明底色。
- [x] **虚拟手机的连接应答缺失**
      已补：收到手环的 `SESSION_CONFIG` 后回 SPP ACK（此前只 ack 数据包，会话包没回），
      ACK 回显对端序列号、不占自己的发送序号。
      ⚠️ 认证仍无应答（`deviceVerify` 依旧拿不到），见「认证未通」，两者可能同源。
- [x] **刷新虚拟手机状态会闪退**
      根因（由崩溃报告确认，`VelaStudio-2026-10-30-105007.ips`）：
      `QMPClient.callRaw` → `+[NSJSONSerialization dataWithJSONObject:]` 抛 **ObjC 异常** →
      `SIGABRT`。`qom-get bt-phone-log` 的返回值是顶层**字符串**，而 `dataWithJSONObject`
      不接受顶层 fragment；Swift 的 `try?` 抓不到 ObjC 异常，所以直接 abort。
      修法：编码加 `.fragmentsAllowed` 并显式放行字符串/数字（`QMPClient.encodeReturn`）；
      解码同样允许 fragment（`decodeReturn`），否则字符串会被解成 nil；
      顺带修掉 `readLine()` 超时死循环、日志截断（`PhoneTrace.clamp`）、
      状态归纳抽成纯函数（`PhoneTrace.summarise`）。新增 14 个用例覆盖这两处。

## 包管理 / 文件管理（进行中）

- [x] **电量滑块去掉**：固件只跟着充电状态走（插电即 100%，主设电量被忽略），
      「传感器」页现在只有「充电中」开关 + 回读的当前电量，走 `charger-state` 的
      `charging` 字段，读回 `level` 只做显示。
- [x] **应用与表盘面板**：工具栏下载按钮 → `PackagesView`
      （安装 .rpk / 安装 .bin / 刷新 / 重启设备 / 卸载），走引擎的
      `install-file`、`install-meta`、`remove-file`、`install-catalog`、`system_reset`。
      卸载是写删除墓碑（按 sha256 校验），重启后生效。
- [x] **引擎侧元数据通道**：新增 `install-meta`（`<type>:<json 路径>`），
      以 MASS 记录 `type+0x80` 落进 flash journal，随包一起持久化；
      NAND 覆盖层会顺带写 `/data/app/quickapp/rpk_info.json` 与 `/quickapp/<fileName>`。
- [x] **找到安装 RPK/表盘的正解（研究结论）**：MiBand Studio 自己的实现就在
      `~/Downloads/MiBandStudio/open-support/debugger/`（可读 Python）：
      `native_quickapp.py` / `native_watchface.py` / `native_filesystem.py`。
      它**不走 BLE、也不改固件**，而是用 **GDB 调试口直接调用固件自己的函数**：
      1. 用 guest 的 `fopen/fwrite/fclose`（NuttX libc）把包写进 `/data/mass/<md5>`；
      2. 用 `call()` 把 PC 指到固件的安装入口（`quickapp_install_*`、
         `set_current` + `refresh_watchface` 等），`lr` 设成 safe_context，
         在返回地址下条件断点校验返回，恢复寄存器；
      3. 装完由固件自己写 `rpk_info.json` / `watchface_list.json`。
      这也是为什么"只往 /data 造文件"永远装不上：注册逻辑在固件里。
      AstroBox / BandBurg / Gadgetbridge 走的是 BLE + 授权那条路（需要 AuthKey），
      在我们这台模拟器上走不通；GDB 原生调用这条才可行。
- [x] **GDB 调试口打通**：引擎带 gdbstub，`-gdb tcp::11555`；
      自己写的 RSP 客户端（`work/re/rsp.py`）已验证 `m/H` 内存读写、
      `g` 寄存器、断点、`c/s`：读 0x2C0C0000 与镜像逐字节一致。
- [x] **已定位的固件入口（p67cn 3.101.043）**：
      `fopen=0x2C1EADCD`、`fclose=0x2C1EAEA1`、
      `quickapp_install_prepare=0x2C546C48`、`quickapp_install_start=0x2C546D64`、
      `quickapp_rpk_install_cleanup=0x2C5469B6`、`rpk_install_result=0x2C54A560`。
- [x] **GDB 通道细节摸清**：`g` = r0-r12/sp/lr/pc，`p19`(0x19) = xpsr（0x210f0000），
      `p` 16..24 返回非 hex（FPU 区），QEMU 这个 build 不答 `qXfer:features:read`
      所以拿不到寄存器名表；`Z0/z0` 断点、`c`、0x03 halt、`M/m`、`P` 全部可用。
- [ ] **原生调用的「安全停止点」**：第一次 `fopen` 调用没返回——停在了
      `hal_uart_dma_send`（日志任务持临界区/互斥），FS 调用在里面自锁。
      MiBand Studio 用 profile 里的 `safe_context` + `current_tcb` 校验来选点，
      还带一个注入到 guest 的小任务（`tools/guest/nuttx_uart.json`）来保证上下文干净。
      下一步：先用 `p` 读出 primask/basepri 找到「中断干净 + 任务态」的停止点，
      再复用它们的调用/返回校验流程。
- [ ] **RPK 真正被固件安装**：实测日志仍是
      `[qapp] quickapp_scan_and_install: /quickapp/rpk_info.json not exists`。
      原因：**`/quickapp` 不是 /data 这个 YAFFS 分区**（固件把它当独立挂载点：
      先读 `/quickapp/rpk_info.json`，再复制到 `/data/app/quickapp/`）。
      往 /data 里造页面对它无效。真路子是走 BLE 的 MASS 传输（手机把 rpk 推给手表，
      固件自己写 /quickapp + 生成 rpk_info.json 并安装）。引擎侧已有
      `miband_bt_set_mass_commit`，下一步要把「虚拟手机推包」这条流量做出来。
- [ ] **表盘真正被固件安装**：`install-file 16:` 之后 `market/<id>/resource.bin`
      已经写进 /data，但手表仍显示默认表盘；日志有
      `[wf] sort_all_watchface: watchface list order failed`。
      表盘管理器会扫 `market/`、`builtin/`、`aod/` 目录并维护
      `watchface_list.json` / `watchface_order_list_file.json`，
      还需要补「market 目录结构 + 列表文件」或同样走 MASS 传输。
- [ ] **设备文件管理**：/data 是 **YAFFS2**（16 字节 tag，QEMU 已经会按页造目录项）。
      可行方案：在引擎里加 YAFFS2 只读解析（按 tag 的 object/chunk 聚合对象头
      `+0/+4 名字 +292 大小`），暴露 `list-files` / `export-file`；
      写入/删除继续走现有的 MASS 通道。尚未实现。

## 虚拟手机（已下线）

- [x] **按用户要求下线**：产品界面与 Swift 侧全部移除
      （`InspectorView` 蓝牙区、`SessionStore` 的开关/日志/发送、`DeviceSession` 的
      `setVirtualPhone`/`virtualPhoneLog`/`virtualPhoneEnabled`/`virtualPhoneSend`、
      `QEMUProcess` 的 `virtualPhone`/`hciPort` 启动参数、`PhoneTrace` 与其 12 个单测）。
      QEMU 侧 `bt-virtual-phone` 属性保留，只给 `scripts/phone-check.py`、
      `scripts/toggle-check.py`、`scripts/activation-check.py` 这些 CI 脚本用，
      产品界面不再暴露。单测由 44 降到 35。

## 已完成（本轮）

- [x] **激活绕过：免绑定直接进桌面**
      手段：给 `/misc/factory.prop`（我们自己的 littlefs NV 分区）加一行
      `persist.setup_wizard=1`。固件开机 `factory prop -> kvdb` 把它导进 kvdb，
      `device_boot_handle`（0x2c706438）看到 BONDED 就不再起 `setupwizard`，
      直接跑 launcher / 表盘。不需要 DID、Key、蓝牙配对或小米账号。
      证据：`artifacts/bypass/awake-75s.png`（表盘）、`artifacts/bypass/bound4-wake56s.png`、
      `/tmp/bound4.journal`（含 `persist.setup_wizard=1` 与 `[home] on_resume`）。
      验收：`scripts/desktop-check.py` → `RESULT bypass=pass home=pass pixels=pass`。
      代码：`DeviceIdentity.skipBinding`（默认开）+ `SeedBuilder`；
      详见 `BLE-LINK.md`「激活绕过」。
- [x] **开关语义**：`persist.*` 始终显式写值（关掉时写 `0` / `5000`），
      因为实例的 flash journal 跨次保留、kvdb 会粘住旧值；否则 UI 开关像没反应。
      实测第二次启动沿用旧 journal、换回原种子仍停在表盘（`artifacts/bypass/keep-82s.png`）。
- [x] **保持亮屏**：`persist.screen.dimmer_timeout=100000000`（`DeviceIdentity.keepAwake`，
      默认开）。实机几秒就熄屏，模拟器里根本看不清；这一行让面板一直亮着
      （实测 95 s 仍在表盘）。关掉即还原真机行为。
- [x] **每次启动都生成出厂分区**：以前只有填了完整身份才生成种子；现在固定生成，
      没填身份就用内置演示身份（`DeviceIdentity.demo`），跳过激活因此对所有实例生效。
- [x] **虚拟手机"连不上"复查**：不是回归。`scripts/phone-check.py` 40 s 内 `link ready`
      （8.9 s 建链、MTU 247、12 个服务），`scripts/toggle-check.py` →
      `RESULT off=pass link=pass activation=pass`。上次失败是旧 `.app`／旧引擎。
- [x] **逆向工具链落库**：`work/re/fwtool.py`（镜像基址 0x2C0C0000、字符串 xref、
      Thumb-2 反汇编）、`work/re/mkseed.c`、`work/re/bootprobe.py`。

- [x] **已绑定态不广播的提示**：`skipBinding` 打开后手环不广播，虚拟手机收不到
      `advertising on`。开关打开 3 s 仍无广播时日志里提示"关闭跳过激活后重启可做配对演示"；
      `PhoneTrace.summarise` 对只有 reset 的日志返回"等待链路"（含单测）。

## 新增需求

- [x] **虚拟手机改为开发者手动开关**
      已实现：`bt-virtual-phone` 变成运行期可写入的 QOM 属性；开启时若控制器已在广播，
      直接按当前广播状态建链（不需要新的广播命令）；关闭时先发断开事件再释放。
      UI 换成开关；app 启动不再自动挂虚拟手机。
      验收：`scripts/toggle-check.py` → `RESULT off=pass link=pass activation=pass`
      （先确认没链路，再开开关，1 秒内建链并且屏幕在激活页）

## 正在进行

- [x] **VNC → Swift 渲染**：RFB 客户端 + Metal/CALayer 呈现（`vela-probe` 已验证）
- [x] **触摸注入**：QMP `input-send-event`（abs+btn），已从语言页点进配对页
- [x] **设备身份面板**：导入 `factory.prop` / 手填 DID / PSN / PSK / MAC / SKU（0600 落盘）
- [x] **原生 LittleFS 写入**：`CLittleFS` + `SeedBuilder`，Swift 直接生成 `nor-seed.bin`（无 Python）
- [x] **串口解析**：`TerminalScreen`（流式 UTF-8 + VT100）
- [x] **串口事务**：`SerialTransaction`（分片限速 64B/4ms、静默判定、谓词匹配、超时）+ 2 个单测
- [ ] **串口重连**：chardev 断开后自动重连（QEMU `reconnect=` 或宿主侧重连）
- [x] **蓝牙链路层（QEMU 内虚拟 central）**：`bt-virtual-phone=on`
      —— 手环广播后 700 ms 接入 LE 链路（role=peripheral），跑完整 ATT 客户端：
      Exchange MTU → 服务发现 → 逐服务特征发现 → 写 CCCD → 推首帧。
      证据：`artifacts/ci/activation/phone.log`（12 个服务、0xFE95/0x005e/0x005f）
      实现：`hw/arm/miband_hci_phone.c`，说明见 `BLE-LINK.md`
- [x] **HCI 合规修正**：连接类命令改为 `Command Status` + 异步完成事件；
      补 `Number of Completed Packets`（否则 CCCD 写入无应答、GATT 不工作）
- [x] **激活页可达**：语言页 → 配对页，且链路保持
      —— `scripts/activation-check.py` → `RESULT link=pass activation=pass`
- [x] **休眠冻结修复**：macOS 空闲休眠会冻结 guest（启动卡住/UI 不来）
      —— app 用 `ProcessInfo.beginActivity`，脚本/CI 用 `caffeinate -is`
- [x] **引擎签名修复**：`rsync/cp` 带上 FinderInfo 会让内核 SIGKILL 掉 ad-hoc 签名的
      QEMU（表现成"静默闪退"）—— `scripts/sign-engine.sh` 清 xattr 后重签
- [x] **移除失效的宿主侧 BLE 栈**：`HCIController` / `BLEBridge` / `BLEAttBridge` /
      `VirtualPhone`（CoreBluetooth 只能连真机，连不了模拟器）
- [x] **SPP v2 会话层**：`A5 A5 | type | seq | len | crc16 | payload`，
      0x005E=手环通知 / 0x005F=手机写入（方向之前搞反了，这是关键）
      手环回 `START_SESSION_RESPONSE`（3.2.7 / 0x8000 / win 3 / 6000ms），
      之后每个 DATA 包都被 ack —— 帧、CRC、序列号全对
- [x] **认证协议已还原**：`Command{1:type,2:subtype,3:auth}`、
      `Account{7:userId,30:appVerify,31:deviceVerify,32:appConfirm}`、
      HMAC-SHA256("miwear-auth") 派生 + AES-CCM 的 appConfirm
- [ ] **SMP 配对未完成**（只影响"真机绑定"，不再影响进桌面）：手环明确要求 bonding（回 Pairing Response），
      我们发 Confirm 后它不再发自己的 Confirm；提前发 Random 会被 `Pairing Failed(0x08)` 拒绝。
      c1 已按 BlueZ 实现、AES-128 已内嵌并过 FIPS 向量。开关：`MIBAND_PHONE_SMP=1`
- [ ] **认证未通**（同上，仅真机绑定需要）：`subtype=26`（nonce）发出后只拿到 ack，没有 `deviceVerify`；
      `subtype=5`（明文 userId）同样静默。**大概率被 SMP 卡住**——链路没加密时认证服务不开门
      - 诊断改进（codex，2026-10-30）：收到 protobuf DATA 时记录外层字段号 / wire type /
        短字段内容，不再把任意 DATA 包当成 `deviceVerify`；未协商密钥时不再谎报 LE 加密成功。
        **注意：这两处只改了源码、没有编译运行**，`runtime/engine` 仍是旧二进制，
        下次要先按 `HANDOFF.md` 重建再验证。
- [ ] **miwear 绑定握手**：认证之后才轮到 `apply new bind`，目前够不到
- [ ] **绑定成功**：握手通了之后才会出现"确认绑定"，再谈恢复出厂
- [x] **OOBE 绕过（固件级）**：没有走改 `vela_ap.bin` 的指令补丁，而是用固件自己的
      `factory.prop -> kvdb` 导入通道注入 `persist.setup_wizard=1`（见上）。
      `diag-skip-binding` / `diag-bypass-binding-auth` 仍是空表，保持禁用。
- [x] **OOBE 引导（宏）**：`Macro` / `MacroRunner`，`Macro.oobe` 自动点语言页 → 配对页

## 设备支持

- [ ] 手环 10 Pro（p67cn）— 已跑通启动，待补身份/绑定
- [ ] 手环 11 / 11 NFC（q66cn / q66nfc）— 机器模型同族，需 board profile
- [ ] 手环 10 / 10 NFC、9 / 9 NFC、9 Pro（o66 / n66 / n67）— 需 best1502p 适配
- [ ] 手环 8 Pro（lchz.watch.m67）— 不同厂商 SoC，需全新机型
- [ ] 手表 S3 / S4 / S5（n62 / o62 / p62）— 需 62 系机型
- [ ] REDMI Watch 5 / 6（o65 / p65）— 需 65 系机型
- [ ] 排除：REDMI Watch 6 活力版

## 高级功能（对照 MiBand Studio）

- [x] 传感器面板：电量滑块 + 充电开关（QMP `qom-set /machine charger-state`，实测回读 `{"charging":true,"level":82}`）
- [ ] 温度 / 加速度 / 陀螺仪 / 磁场（QOM 结构未探明）
- [ ] 环境光 / 自动亮度通道
- [ ] GNSS 注入（经纬度、海拔、速度、航向、卫星数）
- [ ] 表冠：单击 / 双击 / 长按 / 旋转
- [ ] 音频：麦克风 16kHz 送入、设备录音导出
- [ ] 文件管理器：VFS 列表/上传/下载/删除
- [x] RPK / 表盘安装：`qom-set /machine install-file "64:<abs>"`（实测 OK，payload 进 flash journal）
- [ ] 卸载 / 列表
- [ ] 工厂信息：DID / PSN / Key / MAC / SKU 读写
- [x] 截图（工具栏 + 首帧自动存 `artifacts/screenshots`）
- [ ] 截图转 PNG（当前 QEMU 只输出 PPM）
- [x] 录屏（5fps PPM 序列到 `artifacts/recordings`）
- [x] 屏幕旋转 0/90/180/270（已实测 90° 时 framebuffer 变 480×336）
- [x] 暂停 / 继续、会话日志导出
- [ ] 多实例管理（多台虚拟设备并行）

## 性能

- [x] Metal 直通：`MetalFrameRenderer` + `CAMetalLayer`，离屏单测验证像素；`VELA_RENDER=coregraphics` 可回退
- [ ] 帧率实测（GUI 无法截屏，需人工确认）
- [ ] 启动：引擎常驻 + 预热（已完成常驻）；评估快照替代方案
- [ ] 内存：帧缓冲复用，避免每帧 645 KB 拷贝

## 体验

- [ ] 快照加速：QMP `savevm`，二次启动从 52s 降到个位数
- [ ] 传感器面板（3D 姿态 / GNSS / 充电 / 光感）
- [ ] 表冠、按键、双击/长按手势
- [ ] 文件管理（固件 VFS 原生操作）
- [ ] 表盘 / 快应用（RPK）安装与卸载
- [ ] 截图 / 录屏 / 导出

## 跨平台（后续）

- [ ] 抽出 `velad` 本地守护进程（QMP/RFB/UART 协议已在，只需加一层 JSON-RPC）
- [ ] **Android 原生外壳**（Kotlin + Compose，复用同一协议）
- [ ] **Windows 原生外壳**（WinUI 3 / C#，复用同一协议）
- [ ] 三端共享 `catalog.json` 与固件导入流程

## 工程

- [x] CI 冒烟：`scripts/ci.sh`（单测 16 + 启动到 UI + seed 生成 + 蓝牙广播），4/4 绿
- [ ] 打包：`.app` + 首次运行向导
- [ ] GPL 合规：随包提供 QEMU 源码获取方式与修改说明

## 开机耗时（2026-10-30 实测，未解决）

| 场景 | 到界面耗时 |
| --- | --- |
| 冷启动（新 flash-state） | **52.3 s** |
| 热启动（复用 flash-state） | **50.7 s** |
| 任何一次采样 | 屏幕在 6.6 s 出现 HyperOS logo，51 s 才画完桌面 |

结论：**不是首次分区格式化，也不是日志写盘**，而是 guest 真的在跑 50 秒代码。

工具：`work/re/uitime.py`（screendump 轮询，0.7 s 一次，判据亮像素比例 ≥ 0.32）。

已证伪的加速手段（均无收益）：

- `-d guest_errors -D …`（app 原本就带）→ 51.4 s
- `-accel tcg,tb-size=1024` → 52.2 s
- `persist.gnss_mode=0` → 52.0 s（GNSS 握手失败重试不是主要成本）
- `persist.midemo_mode=1` + `persist.mishow_mode=1` → 52.1 s
- `persist.dfx.collect=0` + `dfx.upload=0` + `system.upload_log_pref=0` → 52.1 s

profile 结果（`sample` + `work/re/hotmem.py` 的 PC 直方图）：

- CPU 全程 ~100%，时间在 `CPU 0/TCG` 线程里执行 guest 代码；
- 热 PC：`hal_uart_dma_send`（~18%）、`mem_copy_dma_start`（~15%）、
  一个未定位的 RAM 代码块（~32%，PC 0x0029d3e2，不在镜像映射内）。

### 检查点/快照（最有希望，但缺板级 vmstate）

QMP `migrate exec:cat > state` + 启动参数 `-incoming exec:cat state`：

- 保存：27 MB / **0.3 s**；恢复：**1.8 s**（`work/re/snaptest.py`）
- 但恢复后 **guest 卡死在 0x0c0c1e18、屏幕全黑**，触摸/旋转/`gpu-scanout-bridge`
  都救不回来；`info registers` 连续采样 PC 不变（`work/re/snaprestore.py`）

原因：`bes1503` 机器与板级设备（NAND/flash-state、LCDC、触摸、BT、PMU）**没有 vmstate**，
迁移只带走 RAM + CPU，设备状态全丢。要吃到这 2 秒，必须给这些设备补 `VMStateDescription`，
属于 QEMU 侧的中等工程量（估计 1-2 天），做完才谈「秒开」。
