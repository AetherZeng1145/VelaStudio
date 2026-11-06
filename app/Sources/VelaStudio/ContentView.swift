import SwiftUI

struct ContentView: View {
    @Environment(SessionStore.self) private var store
    @State private var inspectorVisible = true

    var body: some View {
        HStack(spacing: 0) {
            stage
            if inspectorVisible {
                Divider().overlay(Color.primary.opacity(0.08))
                InspectorView()
                    .frame(width: 340)
                    .transition(.move(edge: .trailing).combined(with: .opacity))
            }
        }
        .background(background)
        .task {
            if ProcessInfo.processInfo.environment["VELA_AUTOSTART"] != "0", store.phase == .idle {
                store.boot()
            }
        }
        .sheet(isPresented: Bindable(store).showPackages) {
            PackagesView()
                .environment(store)
        }
        .sheet(isPresented: Bindable(store).showIdentity) {
            IdentityView()
                .environment(store)
        }
        .toolbar {
            ToolbarItemGroup(placement: .primaryAction) {
                Button {
                    withAnimation(.snappy(duration: 0.22)) { inspectorVisible.toggle() }
                } label: {
                    Image(systemName: inspectorVisible ? "sidebar.trailing" : "sidebar.leading")
                }
                .help("显示/隐藏检查器")

                Button {
                    store.runOOBE()
                } label: {
                    Image(systemName: "wand.and.stars")
                }
                .help("走过 OOBE（自动点语言页）")
                .disabled(!store.phase.isRunning)

                Button {
                    store.showPackages = true
                } label: {
                    Image(systemName: "square.and.arrow.down")
                }
                .help("应用与表盘（安装 / 卸载）")
                .disabled(!store.phase.isRunning)

                Button {
                    store.toggleRecording()
                } label: {
                    Image(systemName: store.isRecording ? "record.circle.fill" : "record.circle")
                }
                .help(store.isRecording ? "停止录制" : "录制到 artifacts/recordings")
                .disabled(!store.phase.isRunning)

                Button {
                    store.quickScreenshot()
                } label: {
                    Image(systemName: "camera")
                }
                .help("截图到 artifacts/screenshots")

                Button {
                    store.togglePause()
                } label: {
                    Image(systemName: store.phase == .paused ? "play.circle" : "pause.circle")
                }
                .help(store.phase == .paused ? "继续" : "暂停")
                .disabled(!store.phase.isRunning)

                Button {
                    store.showIdentity = true
                } label: {
                    Image(systemName: store.identity.isBindable ? "person.badge.key.fill" : "person.badge.key")
                }
                .help("设备身份（DID / 工厂 Key）")

                Button {
                    store.restart()
                } label: {
                    Image(systemName: "arrow.clockwise")
                }
                .help("重启整机")
                .disabled(store.phase.isBusy)

                Button {
                    store.resetDeviceStorage()
                } label: {
                    Image(systemName: "trash.slash")
                }
                .help("重置设备（清空文件系统，恢复到干净状态）")
                .disabled(store.phase.isBusy)

                Button {
                    store.phase.isRunning ? store.shutdown() : store.boot()
                } label: {
                    Image(systemName: store.phase.isRunning ? "stop.fill" : "play.fill")
                }
                .help(store.phase.isRunning ? "停止" : "启动")
                .disabled(store.phase.isBusy)
            }
        }
    }

    private var background: some View {
        LinearGradient(
            colors: [Color(white: 0.07), Color(white: 0.11)],
            startPoint: .top, endPoint: .bottom
        )
        .ignoresSafeArea()
    }

    private var stage: some View {
        VStack(spacing: 0) {
            header
            Spacer(minLength: 0)
            device
            Spacer(minLength: 0)
            footer
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var header: some View {
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                Text(store.deviceName)
                    .font(.system(size: 15, weight: .semibold))
                Text(store.deviceSubtitle)
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
            }
            Spacer()
            statusPill
        }
        .padding(.horizontal, 22)
        .padding(.top, 18)
    }

    private var statusPill: some View {
        HStack(spacing: 6) {
            Circle()
                .fill(indicatorColor)
                .frame(width: 7, height: 7)
            Text(store.phase.label)
                .font(.system(size: 11, weight: .medium))
                .lineLimit(1)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 5)
        .background(.ultraThinMaterial, in: Capsule())
    }

    private var indicatorColor: Color {
        switch store.phase {
        case .running, .paused: .green
        case .booting: .yellow
        case .failed: .red
        case .idle: .secondary
        }
    }

    private var device: some View {
        // 1:1 point mapping keeps the 336x480 raster on integer device pixels.
        let scale: CGFloat = 1
        let width = store.panelSize.width * scale
        let height = store.panelSize.height * scale
        return ZStack {
            RoundedRectangle(cornerRadius: 46, style: .continuous)
                .fill(Color.black)
                .overlay(
                    RoundedRectangle(cornerRadius: 46, style: .continuous)
                        .strokeBorder(Color.white.opacity(0.12), lineWidth: 1)
                )
                .shadow(color: .black.opacity(0.55), radius: 26, y: 16)
                .shadow(color: .green.opacity(store.phase.isRunning ? 0.10 : 0), radius: 40)
                .overlay(bootRing(width: width, height: height))

            DeviceScreenView(
                frame: store.frame,
                pixels: store.framePixels,
                pixelSize: store.frameSize,
                onPointer: { x, y, down in
                    store.pointer(x: x, y: y, down: down)
                }
            )
            .frame(width: width - 20, height: height - 20)
            .clipShape(RoundedRectangle(cornerRadius: 34, style: .continuous))

            if store.frame == nil {
                placeholder(width: width, height: height)
            }
        }
        .frame(width: width, height: height)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(.horizontal, 32)
    }

    /// Animated ring while the firmware is still coming up. The panel itself
    /// only shows a static logo during the ~50 s cold boot, so this carries the
    /// sense of progress without covering the real framebuffer.
    @ViewBuilder
    private func bootRing(width: CGFloat, height: CGFloat) -> some View {
        if store.phase == .booting && !store.hasContent {
            TimelineView(.animation(minimumInterval: 1.0 / 30.0)) { context in
                let elapsed = context.date.timeIntervalSince(store.bootStartedAt ?? context.date)
                RoundedRectangle(cornerRadius: 54, style: .continuous)
                    .strokeBorder(
                        AngularGradient(
                            gradient: Gradient(colors: [.clear, .orange.opacity(0.9), .clear, .clear]),
                            center: .center,
                            angle: .degrees(elapsed * 140)
                        ),
                        lineWidth: 2.5
                    )
                    .frame(width: width + 12, height: height + 12)
                    .blur(radius: 0.4)
                    .opacity(0.9)
            }
            .allowsHitTesting(false)
        }
    }

    private func placeholder(width: CGFloat, height: CGFloat) -> some View {
        VStack(spacing: 14) {
            Image(systemName: store.phase.isBusy ? "hourglass" : "applewatch.side.right")
                .font(.system(size: 34, weight: .light))
                .foregroundStyle(.secondary)
            Text(store.phase.isBusy ? "正在启动固件…" : "设备未运行")
                .font(.system(size: 13))
                .foregroundStyle(.secondary)
            if store.phase.isBusy {
                Text("TCG 全速模拟，冷启动约 50 秒；不是卡死。")
                    .font(.system(size: 11))
                    .foregroundStyle(.tertiary)
            }
            if !store.phase.isBusy {
                Button("启动") { store.boot() }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
            }
        }
        .frame(width: width - 22, height: height - 22)
        // Opaque: otherwise the panel's layer shows through around the text
        // and the idle state looks like screen garbage.
        .background(
            RoundedRectangle(cornerRadius: 30, style: .continuous)
                .fill(Color.black.opacity(0.94))
        )
    }

    private var footer: some View {
        HStack(spacing: 16) {
            if store.phase == .booting {
                TimelineView(.periodic(from: .now, by: 1)) { context in
                    let elapsed = Int(context.date.timeIntervalSince(store.bootStartedAt ?? context.date))
                    Label("启动中 \(elapsed)s / ~50s", systemImage: "hourglass")
                        .monospacedDigit()
                }
            } else {
                Label("\(store.frameCount) 帧", systemImage: "rectangle.on.rectangle")
            }
            Label("336 × 480", systemImage: "aspectratio")
            Spacer()
            Picker("旋转", selection: Binding(
                get: { store.rotation },
                set: { store.rotation = $0; store.restart() }
            )) {
                Text("0°").tag(0); Text("90°").tag(90); Text("180°").tag(180); Text("270°").tag(270)
            }
            .pickerStyle(.segmented)
            .frame(width: 160)
            .controlSize(.mini)

            Label(store.identity.isBindable ? "身份已配置" : "身份未配置",
                  systemImage: store.identity.isBindable ? "checkmark.seal" : "person.badge.key")
                .labelStyle(.titleAndIcon)
        }
        .font(.system(size: 11))
        .foregroundStyle(.secondary)
        .padding(.horizontal, 22)
        .padding(.bottom, 16)
    }
}
