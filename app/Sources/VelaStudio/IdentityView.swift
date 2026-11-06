import SwiftUI
import UniformTypeIdentifiers
import VelaCore

/// "Reserved for the user" identity form, mirroring MiBand Studio's factory page.
struct IdentityView: View {
    @Environment(SessionStore.self) private var store
    @Environment(\.dismiss) private var dismiss

    @State private var identity = DeviceIdentity()
    @State private var imported = false
    @State private var errorText: String?
    @State private var showImporter = false

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
            Divider().overlay(Color.primary.opacity(0.08))
            form
            Divider().overlay(Color.primary.opacity(0.08))
            footer
        }
        .frame(width: 460)
        .background(.regularMaterial)
        .onAppear { identity = store.identity }
        .fileImporter(isPresented: $showImporter,
                      allowedContentTypes: [UTType(filenameExtension: "prop") ?? .plainText, .plainText]) { result in
            switch result {
            case .success(let url):
                do {
                    _ = url.startAccessingSecurityScopedResource()
                    defer { url.stopAccessingSecurityScopedResource() }
                    identity = try store.importIdentity(from: url)
                    imported = true
                    errorText = nil
                } catch {
                    errorText = error.localizedDescription
                }
            case .failure(let error):
                errorText = error.localizedDescription
            }
        }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("设备身份")
                .font(.system(size: 15, weight: .semibold))
            Text("绑定小米运动健康需要真机的 DID 与工厂 Key；留空则用演示身份离线运行。")
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(20)
    }

    private var form: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                field("DID", text: $identity.did, placeholder: "10 位数字，例如 1000000010", secret: false)
                field("工厂 Key（PSK）", text: $identity.key, placeholder: "真机工厂 Key，不是激活码", secret: true)
                field("序列号 PSN", text: $identity.psn, placeholder: "例如 00000/DEMO10P000001", secret: false)
                field("蓝牙 MAC", text: $identity.mac, placeholder: "AA:BB:CC:DD:EE:FF", secret: false)
                field("SKU", text: $identity.sku, placeholder: "例如 BHR08WICN", secret: false)

                VStack(alignment: .leading, spacing: 4) {
                    Toggle("跳过激活，直接进桌面", isOn: $identity.skipBinding)
                        .toggleStyle(.switch)
                        .controlSize(.small)
                    Text("写入 persist.setup_wizard=1。设备开机即进表盘／桌面，不需要蓝牙配对、DID/Key 或小米账号；关掉则回到原厂激活页。")
                        .font(.system(size: 10))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    Toggle("保持亮屏", isOn: $identity.keepAwake)
                        .toggleStyle(.switch)
                        .controlSize(.small)
                        .padding(.top, 6)
                    Text("写入 persist.screen.dimmer_timeout。关掉则还原真机行为：开机几秒后自动熄屏。")
                        .font(.system(size: 10))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }

                HStack(spacing: 8) {
                    Button("导入 factory.prop…") { showImporter = true }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                    if imported {
                        Label("已导入", systemImage: "checkmark.circle.fill")
                            .font(.system(size: 11))
                            .foregroundStyle(.green)
                    }
                }

                if let errorText {
                    Text(errorText)
                        .font(.system(size: 11))
                        .foregroundStyle(.red)
                }

                HStack(spacing: 6) {
                    Image(systemName: statusIcon)
                        .foregroundStyle(identity.isBindable || identity.skipBinding ? .green : .orange)
                    Text(statusText)
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                }
            }
            .padding(20)
        }
    }

    private var footer: some View {
        HStack {
            Text("仅保存在本机实例目录，权限 0600")
                .font(.system(size: 10))
                .foregroundStyle(.tertiary)
            Spacer()
            Button("取消") { dismiss() }
                .keyboardShortcut(.cancelAction)
            Button("保存") {
                store.saveIdentity(identity)
                dismiss()
            }
            .keyboardShortcut(.defaultAction)
            .buttonStyle(.borderedProminent)
        }
        .padding(16)
    }

    private var statusIcon: String {
        if identity.isBindable { return "checkmark.seal.fill" }
        return identity.skipBinding ? "checkmark.seal.fill" : "exclamationmark.triangle.fill"
    }

    private var statusText: String {
        if identity.isBindable { return "身份完整，可以进行绑定" }
        if identity.skipBinding { return "未填身份：使用演示身份跳过激活进桌面" }
        return "缺少 DID 或 Key，绑定将失败"
    }

    private func field(_ title: String, text: Binding<String>, placeholder: String, secret: Bool) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title)
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(.secondary)
            Group {
                if secret {
                    SecureField(placeholder, text: text)
                } else {
                    TextField(placeholder, text: text)
                }
            }
            .textFieldStyle(.roundedBorder)
            .font(.system(size: 12, design: .monospaced))
        }
    }
}
