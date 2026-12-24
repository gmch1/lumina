import SwiftUI
import AppKit

struct AddSourceSheet: View {
    @EnvironmentObject private var library: LibraryManager
    @Environment(\.dismiss) private var dismiss
    @StateObject private var bonjour = SMBBonjourBrowser()

    let editingSource: MediaSource?

    init(editingSource: MediaSource? = nil) {
        self.editingSource = editingSource
    }

    enum Tab: String, CaseIterable {
        case smb = "SMB 共享（免挂载）"
        case local = "本地文件夹"
    }

    @State private var selectedTab: Tab = .smb
    @State private var contentType: LibraryContentType = .mixed

    // SMB form fields
    @State private var quickURL = ""
    @State private var displayName = ""
    @State private var host = ""
    @State private var portText = "445"
    @State private var share = ""
    @State private var subpath = ""
    @State private var username = ""
    @State private var password = ""

    @State private var isTesting = false
    @State private var errorMessage: String?

    var body: some View {
        VStack(spacing: 0) {
            // Header
            HStack {
                VStack(alignment: .leading, spacing: 3) {
                    Text(editingSource == nil ? "添加媒体库" : "编辑 SMB 连接")
                        .font(.title2.weight(.semibold))
                    Text(editingSource == nil
                         ? "直接通过内置 SMB2/3 协议连接 NAS，不会在访达中挂载磁盘"
                         : "修改连接信息不会丢失已刮削封面与观看进度")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button {
                    dismiss()
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.title3)
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
            }
            .padding(.horizontal, 24)
            .padding(.top, 22)
            .padding(.bottom, 16)

            if editingSource == nil {
                Picker("", selection: $selectedTab) {
                    ForEach(Tab.allCases, id: \.self) { tab in
                        Text(tab.rawValue).tag(tab)
                    }
                }
                .pickerStyle(.segmented)
                .padding(.horizontal, 24)
                .padding(.bottom, 18)
            }

            Divider().opacity(0.25)

            if selectedTab == .smb {
                smbFormView
            } else {
                localFolderView
            }
        }
        .frame(width: 560, height: 610)
        .background(Color(red: 0.09, green: 0.095, blue: 0.115))
        .onAppear {
            if let existing = editingSource {
                selectedTab = .smb
                contentType = existing.contentType
                displayName = existing.name
                host = existing.smbHost ?? ""
                portText = "\(existing.smbPort)"
                share = existing.smbShare ?? ""
                subpath = existing.smbSubpath
                username = existing.smbUsername ?? ""
                password = ""
            }
            bonjour.start()
        }
        .onDisappear { bonjour.stop() }
    }

    private var contentTypePickerView: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("内容类型（决定刮削与隐私策略）")
                .font(.caption.weight(.medium))
                .foregroundStyle(.secondary)
            Picker("", selection: $contentType) {
                ForEach(LibraryContentType.allCases) { ct in
                    Text(ct.label).tag(ct)
                }
            }
            .pickerStyle(.segmented)

            HStack(spacing: 6) {
                Image(systemName: contentType == .homeMedia ? "lock.shield" : "sparkles")
                    .font(.caption2)
                    .foregroundStyle(contentType == .homeMedia ? .green : .cyan)
                Text(contentType.descriptionText)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
        }
    }

    private var smbFormView: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                contentTypePickerView
                // Bonjour discovered NAS list
                if !bonjour.servers.isEmpty {
                    VStack(alignment: .leading, spacing: 8) {
                        Label("局域网发现的设备", systemImage: "bonjour")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.secondary)
                        ScrollView(.horizontal, showsIndicators: false) {
                            HStack(spacing: 8) {
                                ForEach(bonjour.servers) { srv in
                                    Button {
                                        host = srv.host
                                        portText = "\(srv.port)"
                                        if displayName.isEmpty { displayName = srv.name }
                                    } label: {
                                        HStack(spacing: 6) {
                                            Image(systemName: "server.rack")
                                            VStack(alignment: .leading, spacing: 1) {
                                                Text(srv.name).font(.caption.weight(.medium))
                                                Text(srv.host).font(.caption2).foregroundStyle(.secondary)
                                            }
                                        }
                                        .padding(.horizontal, 10)
                                        .padding(.vertical, 6)
                                        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 8))
                                    }
                                    .buttonStyle(.plain)
                                }
                            }
                        }
                    }
                }

                // Quick smb:// URL paste field
                VStack(alignment: .leading, spacing: 5) {
                    Text("快速粘贴 SMB 地址（可选）")
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.secondary)
                    TextField("例如：smb://192.168.1.100/media", text: $quickURL)
                        .textFieldStyle(.roundedBorder)
                        .onChange(of: quickURL) { _, newValue in
                            parseQuickSMBURL(newValue)
                        }
                }

                HStack(spacing: 12) {
                    VStack(alignment: .leading, spacing: 5) {
                        Text("主机 / IP")
                            .font(.caption.weight(.medium))
                            .foregroundStyle(.secondary)
                        TextField("192.168.1.100", text: $host)
                            .textFieldStyle(.roundedBorder)
                    }
                    VStack(alignment: .leading, spacing: 5) {
                        Text("端口")
                            .font(.caption.weight(.medium))
                            .foregroundStyle(.secondary)
                        TextField("445", text: $portText)
                            .textFieldStyle(.roundedBorder)
                            .frame(width: 78)
                    }
                }

                HStack(spacing: 12) {
                    VStack(alignment: .leading, spacing: 5) {
                        Text("共享名 (Share)")
                            .font(.caption.weight(.medium))
                            .foregroundStyle(.secondary)
                        TextField("download", text: $share)
                            .textFieldStyle(.roundedBorder)
                    }
                    VStack(alignment: .leading, spacing: 5) {
                        Text("子目录（可选）")
                            .font(.caption.weight(.medium))
                            .foregroundStyle(.secondary)
                        TextField("Movies", text: $subpath)
                            .textFieldStyle(.roundedBorder)
                    }
                }

                HStack(spacing: 12) {
                    VStack(alignment: .leading, spacing: 5) {
                        Text("用户名")
                            .font(.caption.weight(.medium))
                            .foregroundStyle(.secondary)
                        TextField("留空则访客登录", text: $username)
                            .textFieldStyle(.roundedBorder)
                    }
                    VStack(alignment: .leading, spacing: 5) {
                        Text(editingSource == nil ? "密码（应用本地加密保存）" : "新密码（留空则保持原密码）")
                            .font(.caption.weight(.medium))
                            .foregroundStyle(.secondary)
                        SecureField(editingSource == nil ? "输入密码" : "留空不修改", text: $password)
                            .textFieldStyle(.roundedBorder)
                    }
                }

                VStack(alignment: .leading, spacing: 5) {
                    Text("媒体库显示名称（可选）")
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.secondary)
                    TextField("例如：客厅 NAS 下载", text: $displayName)
                        .textFieldStyle(.roundedBorder)
                }

                if let errorMessage {
                    HStack(spacing: 8) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .foregroundStyle(.orange)
                        Text(errorMessage)
                            .font(.caption)
                            .foregroundStyle(.orange)
                    }
                    .padding(10)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Color.orange.opacity(0.12), in: RoundedRectangle(cornerRadius: 8))
                }

                HStack {
                    Spacer()
                    Button("取消") { dismiss() }
                        .keyboardShortcut(.cancelAction)

                    Button {
                        connectAndAddSMB()
                    } label: {
                        HStack(spacing: 6) {
                            if isTesting {
                                ProgressView().controlSize(.small)
                            }
                            Text(isTesting ? "正在连接..." : (editingSource == nil ? "连接并添加" : "保存并连接"))
                        }
                        .padding(.horizontal, 8)
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(host.trimmingCharacters(in: .whitespaces).isEmpty || share.trimmingCharacters(in: .whitespaces).isEmpty || isTesting)
                    .keyboardShortcut(.defaultAction)
                }
                .padding(.top, 8)
            }
            .padding(24)
        }
    }

    private var localFolderView: some View {
        VStack(spacing: 18) {
            contentTypePickerView
                .padding(.top, 6)
            Spacer()
            Image(systemName: contentType == .homeMedia ? "photo.on.rectangle.angled" : "folder.badge.plus")
                .font(.system(size: 50))
                .foregroundStyle(.white.opacity(0.85))
            VStack(spacing: 6) {
                Text(contentType == .homeMedia ? "添加本地家庭视频与照片目录" : "添加本地影视文件夹")
                    .font(.title3.weight(.semibold))
                Text(contentType.descriptionText)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 380)
            }
            Button {
                chooseLocalFolder()
            } label: {
                Label("选择文件夹...", systemImage: "folder")
                    .padding(.horizontal, 16)
                    .padding(.vertical, 6)
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.large)
            Spacer()
        }
        .padding(24)
    }

    private func parseQuickSMBURL(_ raw: String) {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.lowercased().hasPrefix("smb://"),
              let url = URL(string: trimmed) else { return }
        if let h = url.host, !h.isEmpty { host = h }
        if let p = url.port { portText = "\(p)" }
        if let u = url.user, !u.isEmpty { username = u }
        let comps = url.pathComponents.filter { $0 != "/" && !$0.isEmpty }
        if let first = comps.first {
            share = first
            if comps.count > 1 {
                subpath = comps.dropFirst().joined(separator: "/")
            } else {
                subpath = ""
            }
            if displayName.isEmpty {
                displayName = comps.last ?? first
            }
        }
    }

    private func connectAndAddSMB() {
        isTesting = true
        errorMessage = nil
        let port = Int(portText.trimmingCharacters(in: .whitespaces)) ?? 445

        Task {
            do {
                if let existing = editingSource {
                    try await library.updateSMBSource(
                        existing: existing,
                        name: displayName,
                        contentType: contentType,
                        host: host,
                        port: port,
                        share: share,
                        subpath: subpath,
                        username: username,
                        password: password
                    )
                } else {
                    try await library.addSMBSource(
                        name: displayName,
                        contentType: contentType,
                        host: host,
                        port: port,
                        share: share,
                        subpath: subpath,
                        username: username,
                        password: password
                    )
                }
                dismiss()
            } catch {
                errorMessage = error.localizedDescription
            }
            isTesting = false
        }
    }

    private func chooseLocalFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.prompt = "添加到媒体库"
        if panel.runModal() == .OK, let url = panel.url {
            library.addLocalSource(url: url, contentType: contentType)
            dismiss()
        }
    }
}
