# VelaStudio

小米手环 10 Pro（p67cn，固件 3.101.043）的 macOS 模拟器前端。内置 QEMU（`bes1503` 机器模型）引擎，提供设备面板、VNC/RFB 显示、UART 控制台，以及通过固件自身接口完成的快应用安装与卸载。

## 目录

| 路径 | 内容 |
|---|---|
| `app/` | SwiftPM 包：`VelaCore`（引擎驱动、显示、原生通道）、`VelaStudio`（SwiftUI app）、`VelaProbe`（命令行探测工具）、`CLittleFS`（littlefs 绑定） |
| `scripts/` | 构建、启动自检与验收脚本 |
| `catalog/` | 设备清单（`catalog.json`），含各机型支持状态 |
| `artifacts/` | 测试用小型快应用包 |
| `runtime/` | 运行资源（引擎、固件、实例状态）——**未入仓**，见下 |

## 构建

需要 macOS 15+ 与 Swift 6。

```bash
./scripts/make-app.sh                 # 仅构建 app（使用已有的 runtime/）
VELA_BUNDLE_RUNTIME=1 ./scripts/make-app.sh   # 把 runtime/ 一并打进 .app
open build/VelaStudio.app
```

打包好运行资源的 app 是自包含的：直接双击即可启动设备。

## 未入仓的文件

GitHub 单文件上限 100 MB，且固件与引擎不适合进版本库，因此以下内容需要自行放到对应路径：

| 路径 | 大小 | 说明 |
|---|---|---|
| `runtime/engine/qemu-system-arm` | ~33 MB | 带 `bes1503` 机器模型的 QEMU |
| `runtime/firmware/vela_ap.bin` | ~14 MB | 固件应用镜像（3.101.043） |
| `runtime/firmware/vela_resource.bin` | ~171 MB | 固件资源镜像（超过 GitHub 限制） |
| `runtime/factory/nor-seed.bin` | ~16 MB | 出厂分区种子（可由 `SeedBuilder` 重新生成） |
| `runtime/models/band10pro/hardware.json` | 4 KB | 板级参数（**已入仓**） |

`runtime/instances/` 是模拟设备的可写状态（flash journal），运行时生成。

## 当前状态

- **快应用**：安装与卸载走固件自己的安装器，可用。
- **表盘**：列表是只读的，显示固件里的真实名称（`name` / `name_translation`）。
  安装、卸载、切换已停用：固件只在事件循环帧（`r4 == *(0x2012567C)`）接受原生调用，
  面板待机后该帧不再出现，多兆字节写入会长时间卡在等待中。相关分析与后续方案见
  `PLAN.md`、`TODO.md`。

## 说明

仓库内代码按“单机型（band10pro）+ 单固件（3.101.043）”验证。换机型或换固件版本时，
原生通道的入口地址与缓冲区必须重新标定，详见 `HANDOFF.md`。
