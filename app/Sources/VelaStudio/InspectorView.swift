import SwiftUI

struct InspectorView: View {
    @Environment(SessionStore.self) private var store
    @State private var tab: Tab = .overview

    enum Tab: String, CaseIterable, Identifiable {
        case overview = "概览"
        case sensors = "传感器"
        case console = "控制台"
        case log = "日志"

        var id: String { rawValue }
        var icon: String {
            switch self {
            case .overview: "info.circle"
            case .sensors: "gyroscope"
            case .console: "terminal"
            case .log: "list.bullet.rectangle"
            }
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            picker
            Divider().overlay(Color.primary.opacity(0.08))
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    switch tab {
                    case .overview: overview
                    case .sensors: sensors
                    case .console: console
                    case .log: log
                    }
                }
                .padding(20)
            }
        }
        .background(.ultraThinMaterial)
    }

    private var picker: some View {
        Picker("", selection: $tab) {
            ForEach(Tab.allCases) { item in
                Label(item.rawValue, systemImage: item.icon).tag(item)
            }
        }
        .pickerStyle(.segmented)
        .labelsHidden()
        .padding(12)
    }

    // MARK: - Panels

    private var overview: some View {
        VStack(alignment: .leading, spacing: 18) {
            section("设备") {
                row("型号", "小米手环 10 Pro")
                row("板型", "p67cn")
                row("固件", "3.101.043")
                row("分辨率", "336 × 480")
                row("状态", store.phase.label)
            }
            section("引擎") {
                row("QEMU", "qemu-system-arm (bes1503)")
                row("显示", "VNC / RFB 3.8")
                row("串口", "UART1 · UART2")
                row("帧数", "\(store.frameCount)")
            }
            section("动作") {
                HStack(spacing: 8) {
                    Button("启动") { store.boot() }
                        .disabled(store.phase.isBusy || store.phase.isRunning)
                    Button("重启") { store.restart() }
                    Button("停止") { store.shutdown() }
                        .disabled(!store.phase.isRunning)
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }
        }
    }

    private var sensors: some View {
        VStack(alignment: .leading, spacing: 18) {
            section("姿态") {
                RoundedRectangle(cornerRadius: 12)
                    .fill(Color.black.opacity(0.25))
                    .frame(height: 160)
                    .overlay(
                        Text("3D 姿态（待接入 QMP 传感器模型）")
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                    )
            }
            section("充电") {
                row("当前电量", "\(store.reportedLevel)%")
                Toggle("充电中", isOn: Bindable(store).isCharging)
                    .toggleStyle(.switch)
                    .controlSize(.mini)
                Text("固件的电量只跟着充电状态走（插电即 100%），单独设电量会被忽略，所以这里只给充电开关。")
                    .font(.system(size: 10))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                Button("应用") { store.applyCharger() }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
            }
            section("输入") {
                row("加速度", "0.00, 0.00, 9.81")
                row("陀螺仪", "0, 0, 0")
                row("磁场", "30, 0, 40 µT")
                row("环境光", "100 lux")
            }
            Text("传感器的实际写入走 QMP 的 qom-set / 自定义命令，下一步接入。")
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
        }
    }

    private var console: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("UART1 · NSH")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(.secondary)
            ScrollView {
                Text(store.console.isEmpty ? "（等待串口输出）" : store.console)
                    .font(.system(size: 11, design: .monospaced))
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(height: 260)
            .padding(8)
            .background(Color.black.opacity(0.35), in: RoundedRectangle(cornerRadius: 8))

            HStack {
                Button("发送回车") { store.send(text: "\r") }
                Button("清屏") { store.send(text: "clear\r") }
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
        }
    }

    private var log: some View {
        VStack(alignment: .leading, spacing: 6) {
            if store.logLines.isEmpty {
                Text("暂无事件")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
            } else {
                ForEach(Array(store.logLines.enumerated()), id: \.offset) { _, line in
                    Text(line)
                        .font(.system(size: 10.5, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                }
            }
        }
    }

    // MARK: - Building blocks

    private func section<Content: View>(_ title: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title.uppercased())
                .font(.system(size: 10, weight: .semibold))
                .tracking(0.8)
                .foregroundStyle(.tertiary)
            VStack(alignment: .leading, spacing: 6) { content() }
        }
    }

    private func row(_ key: String, _ value: String) -> some View {
        HStack(alignment: .firstTextBaseline) {
            Text(key)
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
            Spacer(minLength: 12)
            Text(value)
                .font(.system(size: 12, weight: .medium))
                .multilineTextAlignment(.trailing)
        }
    }
}
