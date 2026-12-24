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

    private let protocolTabs: [SourceKind] = [.smb, .webdav, .ftps, .ftp, .nfs, .local]

    @State private var selectedKind: SourceKind = .smb
    @State private var contentType: LibraryContentType = .mixed

    // Unified remote form fields
    @State private var quickURL = ""
    @State private var displayName = ""
    @State private var host = ""
    @State private var portText = "445"
    @State private var shareOrExport = ""
    @State private var subpath = ""
    @State private var username = ""
    @State private var password = ""
    @State private var useTLS = true
    @State private var allowInsecureTLS = true

    @State private var isTesting = false
    @State private var errorMessage: String?

    var body: some View {
        VStack(spacing: 0) {
            // Header
            HStack {
                VStack(alignment: .leading, spacing: 3) {
                    Text(editingSource == nil ? "添加媒体库" : "编辑 \(selectedKind.shortBadge) 连接")
                        .font(.title2.weight(.semibold))
                    Text(headerSubtitle)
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
                Picker("", selection: $selectedKind) {
                    ForEach(protocolTabs) { kind in
                        Text(kind.shortBadge).tag(kind)
                    }
                }
                .pickerStyle(.segmented)
                .padding(.horizontal, 24)
                .padding(.bottom, 18)
                .onChange(of: selectedKind) { oldKind, newKind in
                    errorMessage = nil
                    let oldDefault = "\(oldKind.defaultPort)"
                    if portText.isEmpty || portText == oldDefault || portText == "80" || portText == "443" {
                        if newKind == .webdav {
                            portText = useTLS ? "5006" : "5005"
                        } else if newKind != .local {
                            portText = "\(newKind.defaultPort)"
                        }
                    }
                    if newKind == .ftps || newKind == .webdav {
                        useTLS = true
                    } else if newKind == .ftp {
                        useTLS = false
                    }
                }
            }

            Divider().opacity(0.25)

            if selectedKind == .local {
                localFolderView
            } else {
                remoteFormView
            }
        }
        .frame(width: 590, height: 650)
        .background(Color(red: 0.09, green: 0.095, blue: 0.115))
        .onAppear {
            if let existing = editingSource {
                selectedKind = existing.kind
                contentType = existing.contentType
                displayName = existing.name
                host = existing.smbHost ?? ""
                portText = "\(existing.smbPort)"
                shareOrExport = existing.smbShare ?? ""
                subpath = existing.smbSubpath
                username = existing.smbUsername ?? ""
                password = ""
                useTLS = existing.useTLS
                allowInsecureTLS = existing.allowInsecureTLS
            }
            bonjour.start()
        }
        .onDisappear { bonjour.stop() }
    }

    private var headerSubtitle: String {
        if editingSource != nil {
            return "修改连接信息不会丢失已刮削封面与观看进度"
        }
        switch selectedKind {
        case .smb: return "内置用户态 SMB2/3 协议直连 NAS，不会在访达中挂载磁盘"
        case .webdav: return "直连 HTTP / HTTPS WebDAV 服务，支持局域网自签名证书与断点续传"
        case .ftps: return "通过显式 / 隐式 TLS (FTPS) 加密直连 NAS，自动适配 21 / 990 端口"
        case .ftp: return "内置 FTP 协议直连局域网服务器，支持断点拖动与中文目录"
        case .nfs: return "内置用户态 NFSv3 / NFSv4 协议直连，不会在访达挂载磁盘"
        case .local: return "直接扫描 Mac 本地文件夹或外接硬盘"
        }
    }

    private var quickURLPlaceholder: String {
        switch selectedKind {
        case .smb: return "例如：smb://192.168.1.100/download"
        case .webdav: return "例如：https://192.168.1.100:5006/download"
        case .ftps: return "例如：ftps://192.168.1.100:21/download"
        case .ftp: return "例如：ftp://192.168.1.100:21/download"
        case .nfs: return "例如：nfs://192.168.1.100/fs/1000/nfs"
        case .local: return ""
        }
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

    private var remoteFormView: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                contentTypePickerView

                // Bonjour discovered NAS list (helpful for SMB and quickly grabbing LAN NAS IP for any protocol)
                if !bonjour.servers.isEmpty && (selectedKind == .smb || editingSource == nil) {
                    VStack(alignment: .leading, spacing: 8) {
                        Label("局域网发现的设备", systemImage: "bonjour")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.secondary)
                        ScrollView(.horizontal, showsIndicators: false) {
                            HStack(spacing: 8) {
                                ForEach(bonjour.servers) { srv in
                                    Button {
                                        host = srv.host
                                        if selectedKind == .smb {
                                            portText = "\(srv.port)"
                                        }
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

                // Smart universal URL paste field
                VStack(alignment: .leading, spacing: 5) {
                    Text("快速粘贴地址（自动识别 SMB / WebDAV / FTPS / FTP / NFS）")
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.secondary)
                    TextField(quickURLPlaceholder, text: $quickURL)
                        .textFieldStyle(.roundedBorder)
                        .onChange(of: quickURL) { _, newValue in
                            parseQuickURL(newValue)
                        }
                }

                // Host + Port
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
                        TextField("\(selectedKind.defaultPort)", text: $portText)
                            .textFieldStyle(.roundedBorder)
                            .frame(width: 84)
                    }
                }

                // Protocol-specific Path / Share / Export fields
                if selectedKind == .smb {
                    HStack(spacing: 12) {
                        VStack(alignment: .leading, spacing: 5) {
                            Text("共享名 (Share)")
                                .font(.caption.weight(.medium))
                                .foregroundStyle(.secondary)
                            TextField("download", text: $shareOrExport)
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
                } else if selectedKind == .nfs {
                    HStack(spacing: 12) {
                        VStack(alignment: .leading, spacing: 5) {
                            Text("导出路径 (Export Path)")
                                .font(.caption.weight(.medium))
                                .foregroundStyle(.secondary)
                            TextField("/fs/1000/nfs", text: $shareOrExport)
                                .textFieldStyle(.roundedBorder)
                        }
                        VStack(alignment: .leading, spacing: 5) {
                            Text("子目录（可选）")
                                .font(.caption.weight(.medium))
                                .foregroundStyle(.secondary)
                            TextField("download", text: $subpath)
                                .textFieldStyle(.roundedBorder)
                        }
                    }
                    HStack(spacing: 6) {
                        Image(systemName: "info.circle")
                            .font(.caption2)
                            .foregroundStyle(.cyan)
                        Text("免挂载 NFS 无需密码；若服务器拒绝访问，请在 NAS 的 NFS 共享设置中开启「允许非特权端口 / insecure」。")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                } else {
                    // WebDAV / FTPS / FTP directory path
                    VStack(alignment: .leading, spacing: 5) {
                        Text(selectedKind == .webdav ? "目录路径（留空则扫描根目录，建议填如 download）" : "初始目录（留空则扫描根目录，建议填如 download）")
                            .font(.caption.weight(.medium))
                            .foregroundStyle(.secondary)
                        TextField("download", text: $subpath)
                            .textFieldStyle(.roundedBorder)
                    }
                }

                // TLS options for WebDAV & FTPS
                if selectedKind == .webdav || selectedKind == .ftps {
                    HStack(spacing: 18) {
                        if selectedKind == .webdav {
                            Toggle("使用 HTTPS 加密", isOn: $useTLS)
                                .toggleStyle(.switch)
                                .controlSize(.small)
                                .onChange(of: useTLS) { _, isHTTPS in
                                    if portText == "5006" || portText == "5005" || portText == "443" || portText == "80" {
                                        portText = isHTTPS ? "5006" : "5005"
                                    }
                                }
                        }
                        if selectedKind == .ftps || useTLS {
                            Toggle("允许局域网自签名证书", isOn: $allowInsecureTLS)
                                .toggleStyle(.switch)
                                .controlSize(.small)
                        }
                    }
                    .font(.caption)
                }

                // Credentials (not needed for NFS)
                if selectedKind != .nfs {
                    HStack(spacing: 12) {
                        VStack(alignment: .leading, spacing: 5) {
                            Text("用户名")
                                .font(.caption.weight(.medium))
                                .foregroundStyle(.secondary)
                            TextField(selectedKind == .smb ? "留空则访客登录" : "输入账号", text: $username)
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
                }

                VStack(alignment: .leading, spacing: 5) {
                    Text("媒体库显示名称（可选）")
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.secondary)
                    TextField("例如：客厅 NAS（\(selectedKind.shortBadge)）", text: $displayName)
                        .textFieldStyle(.roundedBorder)
                }

                if let errorMessage {
                    HStack(alignment: .top, spacing: 8) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .foregroundStyle(.orange)
                        Text(errorMessage)
                            .font(.caption)
                            .foregroundStyle(.orange)
                            .fixedSize(horizontal: false, vertical: true)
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
                        connectAndSaveRemote()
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
                    .disabled(!canSubmitRemote || isTesting)
                    .keyboardShortcut(.defaultAction)
                }
                .padding(.top, 8)
            }
            .padding(24)
        }
    }

    private var canSubmitRemote: Bool {
        let hasHost = !host.trimmingCharacters(in: .whitespaces).isEmpty
        guard hasHost else { return false }
        switch selectedKind {
        case .smb:
            return !shareOrExport.trimmingCharacters(in: .whitespaces).isEmpty
        case .nfs:
            return !shareOrExport.trimmingCharacters(in: .whitespaces).isEmpty
        default:
            return true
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

    private func parseQuickURL(_ raw: String) {
        guard let parsed = RemoteURLParser.parse(raw) else { return }
        if editingSource == nil {
            selectedKind = parsed.kind
        }
        host = parsed.host
        portText = "\(parsed.port)"
        useTLS = parsed.useTLS
        if !parsed.shareOrExport.isEmpty {
            shareOrExport = parsed.shareOrExport
        }
        subpath = parsed.subpath
        if !parsed.username.isEmpty {
            username = parsed.username
        }
        if displayName.isEmpty {
            displayName = parsed.suggestedName
        }
    }

    private func connectAndSaveRemote() {
        isTesting = true
        errorMessage = nil
        let port = Int(portText.trimmingCharacters(in: .whitespaces)) ?? selectedKind.defaultPort

        Task {
            do {
                if let existing = editingSource {
                    try await library.updateRemoteSource(
                        existing: existing,
                        name: displayName,
                        contentType: contentType,
                        host: host,
                        port: port,
                        shareOrExport: shareOrExport,
                        subpath: subpath,
                        username: username,
                        password: password,
                        useTLS: useTLS,
                        allowInsecureTLS: allowInsecureTLS
                    )
                } else {
                    try await library.addRemoteSource(
                        kind: selectedKind,
                        name: displayName,
                        contentType: contentType,
                        host: host,
                        port: port,
                        shareOrExport: shareOrExport,
                        subpath: subpath,
                        username: username,
                        password: password,
                        useTLS: useTLS,
                        allowInsecureTLS: allowInsecureTLS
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
