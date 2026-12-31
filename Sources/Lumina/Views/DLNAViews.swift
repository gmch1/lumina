import SwiftUI

struct DLNASettingsView: View {
    @EnvironmentObject private var library: LibraryManager
    @ObservedObject private var host = DLNAHost.shared
    @ObservedObject private var server = RemoteWebServer.shared
    @State private var name = ""

    private func settingsCard<Content: View>(@ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            content()
        }
        .padding(16)
        .background(.white.opacity(0.05), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).stroke(.white.opacity(0.1), lineWidth: 0.8))
    }

    var body: some View {
        if !library.isPrivateMode {
            VStack(alignment: .leading, spacing: 16) {
                // Card 1: Main switch & options
                settingsCard {
                    HStack(alignment: .center, spacing: 12) {
                        Image(systemName: "airplayvideo")
                            .font(.title2)
                            .foregroundStyle(host.endpoint != nil ? Color.green : .secondary)
                            .frame(width: 30)

                        VStack(alignment: .leading, spacing: 3) {
                            HStack(spacing: 8) {
                                Text("投屏与局域网共享")
                                    .font(.headline)
                                if host.endpoint != nil {
                                    Text("运行中")
                                        .font(.caption2.weight(.semibold))
                                        .foregroundStyle(.black)
                                        .padding(.horizontal, 7)
                                        .padding(.vertical, 2)
                                        .background(Color.green, in: Capsule())
                                }
                            }
                            Text(host.enabled ? host.status : "支持 DLNA 投屏与局域网浏览（隐私空间始终不共享）")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .textSelection(.enabled)
                        }

                        Spacer()

                        Toggle("开启投屏", isOn: Binding(get: { host.enabled }, set: host.setEnabled))
                            .labelsHidden()
                            .toggleStyle(.switch)
                    }

                    Divider().opacity(0.2)

                    HStack(spacing: 12) {
                        Text("设备名称")
                            .font(.callout.weight(.medium))
                        TextField("Lumina", text: $name)
                            .textFieldStyle(.roundedBorder)
                            .onSubmit {
                                host.rename(name)
                                name = host.name
                            }
                        Button("保存") {
                            host.rename(name)
                            name = host.name
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .disabled(name.trimmingCharacters(in: .whitespacesAndNewlines) == host.name)
                        .pointingHandCursor()
                    }

                    Divider().opacity(0.2)

                    HStack(alignment: .center, spacing: 12) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("插电时防止空闲睡眠")
                                .font(.callout.weight(.medium))
                            Text("外接屏合盖使用时可保持服务。系统睡眠时暂停，唤醒后自动恢复。")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        Toggle("", isOn: $server.preventSystemSleep)
                            .labelsHidden()
                            .toggleStyle(.switch)
                            .controlSize(.small)
                    }

                    Divider().opacity(0.2)

                    HStack(alignment: .center, spacing: 12) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("允许局域网网页控制投屏")
                                .font(.callout.weight(.medium))
                            Text("在手机或电脑浏览器中直接控制投屏播放")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        Toggle("", isOn: Binding(get: { host.webControl }, set: host.setWebControl))
                            .labelsHidden()
                            .toggleStyle(.switch)
                            .controlSize(.small)
                            .disabled(!host.enabled)
                    }
                }

                // Card 2: Shared libraries
                settingsCard {
                    HStack {
                        Text("共享媒体库")
                            .font(.headline)
                        Spacer()
                        Text("已选 \(host.selected.count) 个")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Text("仅勾选的普通媒体库可被同局域网设备免密浏览或投屏。")
                        .font(.caption)
                        .foregroundStyle(.secondary)

                    if library.sources.isEmpty {
                        Text("暂无普通媒体库，请先在首页添加。")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                            .padding(.vertical, 4)
                    } else {
                        VStack(spacing: 10) {
                            ForEach(library.sources) { source in
                                HStack {
                                    Text(source.name)
                                        .font(.callout)
                                        .lineLimit(1)
                                    Spacer()
                                    Toggle("", isOn: Binding(
                                        get: { host.selected.contains(source.id) },
                                        set: { host.select(source.id, $0) }
                                    ))
                                    .labelsHidden()
                                    .toggleStyle(.switch)
                                    .controlSize(.small)
                                }
                            }
                        }
                    }

                    if host.activeID != nil {
                        Text("修改共享范围或设备名称会中断当前投屏。")
                            .font(.caption)
                            .foregroundStyle(.orange)
                    }
                }

                // Card 3: Discovered devices
                settingsCard {
                    HStack {
                        Text("可用投屏设备")
                            .font(.headline)
                        Spacer()
                        Button {
                            host.refresh()
                        } label: {
                            Label("重新搜索", systemImage: "arrow.clockwise")
                                .font(.caption)
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .disabled(!host.enabled)
                        .pointingHandCursor()
                    }

                    if host.devices.isEmpty {
                        Text("未找到设备，请确认电视或投影仪已开启投屏接收，并与 Mac 处于同一局域网。")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    } else {
                        VStack(spacing: 8) {
                            ForEach(host.devices) { device in
                                HStack(spacing: 10) {
                                    Image(systemName: "tv")
                                        .foregroundStyle(device.id == host.activeID ? Color.green : .secondary)
                                    Text(device.name)
                                        .font(.callout)
                                        .lineLimit(1)
                                    Spacer()
                                    if device.id == host.activeID {
                                        Text("投放中")
                                            .font(.caption2.weight(.semibold))
                                            .foregroundStyle(.black)
                                            .padding(.horizontal, 7)
                                            .padding(.vertical, 2)
                                            .background(Color.green, in: Capsule())
                                    }
                                    Text(device.address)
                                        .font(.caption.monospacedDigit())
                                        .foregroundStyle(.secondary)
                                }
                                .padding(.horizontal, 10)
                                .padding(.vertical, 7)
                                .background(.white.opacity(0.04), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                            }
                        }
                    }
                }

                if host.activeID != nil {
                    settingsCard {
                        Text("正在投屏")
                            .font(.headline)
                        DLNATransportView()
                    }
                }
            }
            .onAppear { name = host.name }
        }
    }
}

struct DLNACastView: View {
    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject private var library: LibraryManager
    @ObservedObject private var host = DLNAHost.shared
    let item: MediaItem
    var position: Double = 0
    var onPlaying: () -> Void = {}
    @State private var mode = "auto"
    @State private var message = ""
    @State private var subtitles: [DLNASubtitleOption] = []
    @State private var selectedSubtitle: Int = -1
    @State private var loadingSubtitles = false

    private var needsSetup: Bool {
        !host.enabled || !host.selected.contains(item.sourceId)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Label(host.activeID == nil ? "投屏" : "投屏遥控器", systemImage: "airplayvideo")
                    .font(.title3.weight(.semibold))
                Spacer()
                Button {
                    dismiss()
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.title3)
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .keyboardShortcut(.cancelAction)
                .pointingHandCursor()
            }

            if !library.isPrivateMode && host.activeID != nil {
                DLNATransportView()
                    .padding(14)
                    .background(LuminaUI.mint.opacity(0.08), in: RoundedRectangle(cornerRadius: 14))
            }
            if host.activeItemID != item.id {
                Text(item.title)
                    .font(.headline)
                    .lineLimit(2)
                    .help(item.title)
            }

            if library.isPrivateMode {
                Text("隐私空间不支持投屏。")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            } else if needsSetup {
                VStack(alignment: .leading, spacing: 12) {
                    Text("开启后，同局域网的电视或投影仪可免密播放当前媒体库内容（隐私空间始终不共享）。")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    Button {
                        message = ""
                        host.enableAndShare(sourceID: item.sourceId)
                    } label: {
                        Text(host.enabled ? "将此媒体库加入投屏共享" : "开启投屏并共享此媒体库")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.large)
                    .pointingHandCursor()
                }
                .padding(14)
                .background(.white.opacity(0.05), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).stroke(.white.opacity(0.1), lineWidth: 0.8))
            } else {
                HStack {
                    Text(host.activeID == nil ? "选择设备" : "切换设备")
                        .font(.callout.weight(.medium))
                    Text("· \(host.status)")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                    Spacer()
                    Button {
                        host.refresh()
                    } label: {
                        Label("重新搜索", systemImage: "arrow.clockwise")
                            .font(.caption)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .pointingHandCursor()
                }

                if host.devices.isEmpty {
                    Text("未找到设备，请确认电视或投影仪已开启投屏接收，并与 Mac 处于同一局域网。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(12)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(.white.opacity(0.04), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                } else {
                    ScrollView {
                        LazyVStack(spacing: 8) {
                            ForEach(host.devices) { device in
                                let isActive = device.id == host.activeID
                                Button {
                                    message = "正在连接 \(device.name)…"
                                    let chosenSub: Int? = selectedSubtitle >= 0 ? selectedSubtitle : nil
                                    Task {
                                        do {
                                            try await host.control(deviceID: device.id, action: "cast", itemID: item.id,
                                                                   fingerprint: item.fileFingerprint, mode: mode,
                                                                   seconds: position, subtitleIndex: chosenSub)
                                            message = ""
                                            onPlaying()
                                        } catch {
                                            message = error.localizedDescription
                                        }
                                    }
                                } label: {
                                    HStack(spacing: 10) {
                                        Image(systemName: "tv")
                                            .font(.title2)
                                            .foregroundStyle(LuminaUI.mint)
                                            .frame(width: 34)
                                        VStack(alignment: .leading, spacing: 3) {
                                            Text(device.name)
                                                .font(.body.weight(.semibold))
                                                .lineLimit(1)
                                            Text(device.address)
                                                .font(.caption.monospacedDigit())
                                                .foregroundStyle(.secondary)
                                        }
                                        Spacer()
                                        Text(isActive ? "投屏中" : device.id == host.lastDeviceID ? "上次使用" : "投屏")
                                            .font(.callout.weight(.medium))
                                            .foregroundStyle(LuminaUI.mint)
                                        Image(systemName: "chevron.right")
                                            .font(.caption)
                                            .foregroundStyle(.secondary)
                                    }
                                    .padding(.horizontal, 12)
                                    .padding(.vertical, 10)
                                    .background(
                                        (isActive ? Color.green.opacity(0.12) : Color.white.opacity(0.06)),
                                        in: RoundedRectangle(cornerRadius: 10, style: .continuous)
                                    )
                                    .overlay(
                                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                                            .stroke(isActive ? Color.green.opacity(0.45) : Color.white.opacity(0.1), lineWidth: 0.8)
                                    )
                                }
                                .buttonStyle(.plain)
                                .disabled(host.busy)
                                .pointingHandCursor()
                            }
                        }
                    }
                    .frame(height: min(host.activeID == nil ? 202 : 130, CGFloat(host.devices.count) * 66))
                }

                if !message.isEmpty {
                    Text(message)
                        .font(.caption)
                        .foregroundStyle(.orange)
                        .fixedSize(horizontal: false, vertical: true)
                }

                VStack(alignment: .leading, spacing: 6) {
                    Picker("播放方式", selection: $mode) {
                        Text("自动").tag("auto")
                        Text("原画").tag("direct")
                        Text("兼容").tag("compat")
                    }
                    .pickerStyle(.segmented)
                    .controlSize(.large)
                    .labelsHidden()
                    Text("黑屏或没有声音时，选择「兼容」后重新投屏。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                if !subtitles.isEmpty || loadingSubtitles {
                    HStack(spacing: 10) {
                        Text("投屏字幕")
                            .font(.callout.weight(.medium))
                        Spacer()
                        if loadingSubtitles && subtitles.isEmpty {
                            ProgressView()
                                .controlSize(.small)
                        } else {
                            Picker("投屏字幕", selection: $selectedSubtitle) {
                                Text("关闭").tag(-1)
                                ForEach(subtitles) { sub in
                                    Text(sub.label).tag(sub.id)
                                }
                            }
                            .labelsHidden()
                            .frame(maxWidth: 260)
                        }
                    }
                }
            }
        }
        .padding(22)
        .frame(width: 464)
        .background(LuminaUI.canvas)
        .onAppear {
            if !library.isPrivateMode && host.enabled {
                host.refresh()
                loadSubtitlesIfNeeded()
            }
        }
        .onChange(of: host.selected) { _, _ in
            if !library.isPrivateMode && host.enabled && host.selected.contains(item.sourceId) {
                loadSubtitlesIfNeeded()
            }
        }
        .onChange(of: library.isPrivateMode) { _, _ in dismiss() }
    }

    private func loadSubtitlesIfNeeded() {
        guard !loadingSubtitles, subtitles.isEmpty, host.selected.contains(item.sourceId), item.mediaKind != .photo else { return }
        loadingSubtitles = true
        Task {
            let found = await host.previewSubtitles(for: item)
            loadingSubtitles = false
            subtitles = found
            if selectedSubtitle < 0, let preferred = found.first(where: { $0.language == "zh" }) ?? found.first {
                selectedSubtitle = preferred.id
            }
        }
    }
}

struct DLNATransportView: View {
    @ObservedObject private var host = DLNAHost.shared
    @State private var dragTarget = 0.0
    @State private var isDragging = false
    @State private var errorText = ""

    private var displayedPosition: Double {
        let raw = isDragging ? dragTarget : host.position
        guard host.duration > 0 else { return max(0, raw) }
        return min(max(0, raw), host.duration)
    }

    private func send(_ action: String, seconds: Double = 0) {
        guard let id = host.activeID else { return }
        Task {
            do {
                try await host.control(deviceID: id, action: action, seconds: seconds)
                errorText = ""
            } catch {
                errorText = error.localizedDescription
            }
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Text(host.playingTitle)
                    .font(.callout.weight(.medium))
                    .lineLimit(1)
                Spacer()
                Text(host.compatible ? "兼容" : "原画")
                    .font(.caption2.weight(.medium))
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(.white.opacity(0.08), in: Capsule())
            }

            HStack(spacing: 6) {
                Circle()
                    .fill(host.paused || host.reconnecting ? Color.orange : Color.green)
                    .frame(width: 6, height: 6)
                Text("\(host.activeDeviceName) · \(host.reconnecting ? "正在重连…" : host.paused ? "已暂停" : "播放中")")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                Spacer()
                Text(UPnP.time(displayedPosition))
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
                if host.duration > 1 {
                    Text("/ \(UPnP.time(host.duration))")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary.opacity(0.75))
                }
            }

            if host.duration > 1 {
                Slider(
                    value: Binding(
                        get: { displayedPosition },
                        set: { dragTarget = $0 }
                    ),
                    in: 0...host.duration,
                    onEditingChanged: { editing in
                        if editing {
                            dragTarget = displayedPosition
                            isDragging = true
                        } else {
                            let target = dragTarget
                            host.beginOptimisticSeek(to: target)
                            isDragging = false
                            send("seek", seconds: target)
                        }
                    }
                )
                .tint(LuminaUI.mint)
            }

            if !host.activeSubtitles.isEmpty {
                HStack(spacing: 8) {
                    Text("字幕")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Picker("投屏字幕", selection: Binding(
                        get: { host.activeSubtitleIndex ?? -1 },
                        set: { newVal in
                            guard let id = host.activeID else { return }
                            Task {
                                do {
                                    try await host.control(deviceID: id, action: "subtitle", subtitleIndex: newVal)
                                    errorText = ""
                                } catch {
                                    errorText = error.localizedDescription
                                }
                            }
                        }
                    )) {
                        Text("关闭").tag(-1)
                        ForEach(host.activeSubtitles) { sub in
                            Text(sub.label).tag(sub.id)
                        }
                    }
                    .labelsHidden()
                    .controlSize(.small)
                }
            }

            if let next = host.nextEpisode {
                HStack(spacing: 10) {
                    Button { send("next") } label: {
                        Label("下一集", systemImage: "forward.end.fill")
                    }.buttonStyle(.bordered).help(next.title).pointingHandCursor()
                    Spacer()
                    Toggle("自动连播", isOn: Binding(get: { host.autoNext },
                        set: { send($0 ? "autoOn" : "autoOff") })).toggleStyle(.switch)
                }
                .disabled(host.busy)
            }

            HStack(spacing: 8) {
                Button {
                    send(host.paused ? "play" : "pause")
                } label: {
                    Label(host.paused ? "继续播放" : "暂停", systemImage: host.paused ? "play.fill" : "pause.fill")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.regular)
                .pointingHandCursor()

                Button(role: .destructive) {
                    send("stop")
                } label: {
                    Label("停止投屏", systemImage: "stop.fill")
                }
                .buttonStyle(.bordered)
                .controlSize(.regular)
                .pointingHandCursor()
            }

            if !errorText.isEmpty {
                Text(errorText)
                    .font(.caption)
                    .foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .disabled(host.busy)
        .onChange(of: host.playingTitle) { _, _ in
            isDragging = false
            dragTarget = 0
            errorText = ""
        }
        .onChange(of: host.duration) { _, newDuration in
            if dragTarget > newDuration { dragTarget = max(0, newDuration) }
        }
    }
}
