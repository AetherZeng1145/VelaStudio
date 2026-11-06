import SwiftUI
import UniformTypeIdentifiers
import VelaCore

/// Package management plus a read-only view of the device's watch faces.
struct PackagesView: View {
    @Environment(SessionStore.self) private var store
    @Environment(\.dismiss) private var dismiss

    @State private var showQuickApp = false
    @State private var errorText: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
            Divider().overlay(Color.primary.opacity(0.08))
            content
            Divider().overlay(Color.primary.opacity(0.08))
            footer
        }
        .frame(width: 560, height: 520)
        .background(.regularMaterial)
        .task { await store.refreshPackages() }
        .fileImporter(isPresented: $showQuickApp,
                      allowedContentTypes: [UTType(filenameExtension: "rpk") ?? .data],
                      allowsMultipleSelection: false) { result in
            handle(result)
        }
    }

    private func handle(_ result: Result<[URL], Error>) {
        switch result {
        case .success(let urls):
            guard let url = urls.first else { return }
            guard url.pathExtension.lowercased() == "rpk" else {
                errorText = "快应用需要 .rpk 文件（打包后的快应用）"
                return
            }
            errorText = nil
            store.installPackage(from: url)
        case .failure(let error):
            errorText = error.localizedDescription
        }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("应用与表盘")
                .font(.system(size: 15, weight: .semibold))
            Text("快应用通过固件自己的安装器写入设备；装完即出现在应用列表里，卸载同样走固件的卸载入口。")
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(20)
    }

    private var content: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                Button("安装 RPK…") { showQuickApp = true }
                    .buttonStyle(.bordered)
                    .disabled(store.isInstalling)
                Button("刷新") { Task { await store.refreshPackages() } }
                    .buttonStyle(.bordered)
                Button("重启设备") { store.resetDevice() }
                    .buttonStyle(.borderedProminent)
                Spacer()
            }
            .controlSize(.small)

            if let errorText {
                Text(errorText).font(.system(size: 11)).foregroundStyle(.red)
            }

            if let stage = store.installStage {
                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 6) {
                        ProgressView().controlSize(.small)
                        Text(stage).font(.system(size: 11))
                        Spacer()
                        if let fraction = store.installFraction {
                            Text("\(Int(fraction * 100))%")
                                .font(.system(size: 10, design: .monospaced))
                                .foregroundStyle(.secondary)
                        }
                    }
                    if let fraction = store.installFraction {
                        ProgressView(value: min(max(fraction, 0), 1))
                            .progressViewStyle(.linear)
                    }
                }
                .padding(8)
                .background(Color.accentColor.opacity(0.08), in: RoundedRectangle(cornerRadius: 8))
            }

            if !store.nativePackages.isEmpty {
                VStack(alignment: .leading, spacing: 4) {
                    Text("设备上已安装的快应用")
                        .font(.system(size: 11, weight: .semibold))
                    ForEach(store.nativePackages) { app in
                        HStack(spacing: 10) {
                            Image(systemName: "square.grid.2x2").foregroundStyle(.secondary)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(app.name).font(.system(size: 12, weight: .medium))
                                Text("\(app.package) · \(app.version)")
                                    .font(.system(size: 10, design: .monospaced))
                                    .foregroundStyle(.secondary)
                            }
                            Spacer()
                            Button("卸载") { store.uninstallNative(app) }
                                .buttonStyle(.bordered)
                                .controlSize(.small)
                                .disabled(store.isInstalling)
                                .help("通过固件自己的卸载入口删除，删除后应用列表里的图标会消失")
                        }
                        .padding(8)
                        .background(Color.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 8))
                    }
                }
            }

            watchfaceSection
        }
        .padding(20)
    }

    /// The firmware only accepts native calls from its event loop, and that
    /// loop stops running once the panel sleeps.  Writing a multi-megabyte
    /// face depended on catching it awake, so installing and removing faces
    /// from the app is switched off until there is a call path that does not.
    /// The list itself is read-only and still useful: it shows the real names.
    private var watchfaceSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Text("设备上的表盘").font(.system(size: 11, weight: .semibold))
                Text("只读").font(.system(size: 9, weight: .medium))
                    .padding(.horizontal, 5).padding(.vertical, 1)
                    .background(Color.secondary.opacity(0.15), in: Capsule())
                    .foregroundStyle(.secondary)
            }
            Text("安装/卸载已停用：固件在待机时不再响应写入通道。")
                .font(.system(size: 10))
                .foregroundStyle(.tertiary)

            if store.watchfaces.isEmpty {
                Text("设备上还没有可列出的表盘。")
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.vertical, 6)
            } else {
                ScrollView {
                    VStack(spacing: 6) {
                        ForEach(store.watchfaces) { face in
                            HStack(spacing: 10) {
                                Image(systemName: face.inUse ? "checkmark.circle.fill" : "circle")
                                    .foregroundStyle(face.inUse ? Color.accentColor : Color.secondary)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(face.name).font(.system(size: 12, weight: .medium))
                                    Text("id \(face.id)\(face.inUse ? " · 当前" : "")")
                                        .font(.system(size: 10, design: .monospaced))
                                        .foregroundStyle(.secondary)
                                }
                                Spacer()
                            }
                            .padding(8)
                            .background(Color.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 8))
                        }
                    }
                }
            }
        }
    }

    private var footer: some View {
        HStack {
            Text("包内容不会回传到界面，只显示类型、大小与摘要")
                .font(.system(size: 10))
                .foregroundStyle(.tertiary)
            Spacer()
            Button("关闭") { dismiss() }
                .keyboardShortcut(.defaultAction)
                .buttonStyle(.borderedProminent)
        }
        .padding(16)
    }
}
