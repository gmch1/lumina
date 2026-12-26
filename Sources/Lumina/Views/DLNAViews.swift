import SwiftUI

struct DLNASettingsView: View {
    @EnvironmentObject private var library: LibraryManager
    @ObservedObject private var host = DLNAHost.shared
    @ObservedObject private var server = RemoteWebServer.shared
    @State private var name = ""

    var body: some View {
        if !library.isPrivateMode {
            VStack(alignment: .leading, spacing: 14) {
                HStack {
                    Image(systemName: "tv.and.mediabox").font(.title2).foregroundStyle(.cyan)
                    VStack(alignment: .leading, spacing: 4) {
                        Text("DLNA 家庭共享").font(.headline)
                        Text(host.status).font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
                    }
                    Spacer()
                    Toggle("开启共享", isOn: Binding(get: { host.enabled }, set: host.setEnabled))
                        .labelsHidden().toggleStyle(.switch)
                }
                Text("同一局域网内的设备无需密码即可浏览和播放勾选的内容。只在可信网络使用，隐私空间始终不共享。")
                    .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                HStack {
                    TextField("设备名称", text: $name).onSubmit { host.rename(name); name = host.name }
                    Button("应用名称") { host.rename(name); name = host.name }.disabled(name == host.name)
                }
                Toggle("插电时阻止系统休眠（与网页服务共用）", isOn: $server.preventSystemSleep)
                Toggle("允许局域网网页控制投屏", isOn: Binding(get: { host.webControl }, set: host.setWebControl))
                    .disabled(!host.enabled)
                Divider()
                Text("共享媒体库").font(.headline)
                if library.sources.isEmpty { Text("请先添加普通媒体库").foregroundStyle(.secondary) }
                ForEach(library.sources) { source in
                    Toggle(source.name, isOn: Binding(get: { host.selected.contains(source.id) },
                                                      set: { host.select(source.id, $0) }))
                }
                Text("修改共享范围或设备名称会重启 DLNA，正在投放的内容将断开。").font(.caption).foregroundStyle(.secondary)
                Divider()
                HStack {
                    Text("播放设备").font(.headline)
                    Spacer()
                    Button("重新搜索", systemImage: "arrow.clockwise") { host.refresh() }.disabled(!host.enabled)
                }
                ForEach(host.devices) { device in
                    Label("\(device.name) · \(device.address)", systemImage: "videoprojector")
                }
                Text("小米投影仪请打开「无线投屏」或「投屏接收」。也可在投影仪的媒体播放器中寻找上面的设备名称。仅支持浏览的设备不会出现在投屏列表。")
                    .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                if host.activeID != nil { DLNATransportView() }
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

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                Label("投放到设备", systemImage: "airplayvideo").font(.title3.bold())
                Spacer()
                Button("完成") { dismiss() }.keyboardShortcut(.cancelAction).pointingHandCursor()
            }
            Text(item.title).lineLimit(1).foregroundStyle(.secondary)
            if library.isPrivateMode || !host.enabled || !host.selected.contains(item.sourceId) {
                Text("请在偏好设置的「投屏」中开启 DLNA 并勾选此普通媒体库。")
            } else {
                Picker("播放方式", selection: $mode) {
                    Text("自动").tag("auto")
                    Text("原画").tag("direct")
                    Text("兼容").tag("compat")
                }.pickerStyle(.segmented)
                Text("无声或黑屏时选兼容模式（H.264 + AAC，最高 1080p，从头播放）。")
                    .font(.caption).foregroundStyle(.secondary)
                HStack {
                    Text(host.status).font(.caption).foregroundStyle(.secondary)
                    Spacer()
                    Button("重新搜索", systemImage: "arrow.clockwise") { host.refresh() }
                }
                if host.devices.isEmpty {
                    Text("请确认投影仪已打开 DLNA 投屏接收，并与 Mac 连接同一局域网。").foregroundStyle(.secondary)
                }
                if !host.devices.isEmpty {
                    ScrollView {
                        LazyVStack(spacing: 8) {
                            ForEach(host.devices) { device in
                                Button {
                                    message = "正在连接…"
                                    Task {
                                        do {
                                            try await host.control(deviceID: device.id, action: "cast", itemID: item.id,
                                                                   fingerprint: item.fileFingerprint, mode: mode, seconds: position)
                                            message = ""
                                            onPlaying()
                                        } catch { message = error.localizedDescription }
                                    }
                                } label: {
                                    HStack {
                                        Label(device.name, systemImage: "videoprojector").lineLimit(1)
                                        Spacer()
                                        Text(device.address).font(.caption).foregroundStyle(.secondary)
                                        Image(systemName: "play.fill")
                                    }.padding(8)
                                }.disabled(host.busy).pointingHandCursor()
                            }
                        }
                    }
                    .frame(height: min(220, CGFloat(host.devices.count) * 50))
                }
                if !message.isEmpty { Text(message).foregroundStyle(.orange) }
                if host.activeID != nil { Divider(); DLNATransportView() }
            }
        }
        .padding(24)
        .frame(width: 460)
        .onAppear { if !library.isPrivateMode { host.refresh() } }
        .onChange(of: library.isPrivateMode) { _, _ in dismiss() }
    }
}

private struct DLNATransportView: View {
    @ObservedObject private var host = DLNAHost.shared
    @State private var target = 0.0
    @State private var errorText = ""

    private func send(_ action: String) {
        guard let id = host.activeID else { return }
        Task {
            do {
                try await host.control(deviceID: id, action: action, seconds: target)
                errorText = ""
            } catch { errorText = error.localizedDescription }
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("\(host.playingTitle) · \(host.compatible ? "兼容" : "原画")").lineLimit(1)
            Text("\(host.paused ? "已暂停" : "播放中") · \(UPnP.time(host.position))")
                .font(.caption).foregroundStyle(.secondary).monospacedDigit()
            HStack {
                Button("播放", systemImage: "play.fill") { send("play") }
                Button("暂停", systemImage: "pause.fill") { send("pause") }
                Button("停止", systemImage: "stop.fill") { send("stop") }
            }
            if !host.compatible && host.duration > 1 {
                HStack {
                    Slider(value: $target, in: 0...host.duration)
                    Button("跳至 \(UPnP.time(target))") { send("seek") }.monospacedDigit()
                }
            }
            if !errorText.isEmpty { Text(errorText).font(.caption).foregroundStyle(.orange) }
        }
        .disabled(host.busy)
        .onAppear { if target > host.duration { target = host.duration } }
        .onChange(of: host.playingTitle) { _, _ in target = 0; errorText = "" }
        .onChange(of: host.duration) { _, newDuration in
            if target > newDuration { target = max(0, newDuration) }
        }
    }
}
