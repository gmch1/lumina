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

    private let primaryTabs: [SourceKind] = [.smb, .webdav, .local]
    private let moreProtocols: [SourceKind] = [.ftps, .ftp, .nfs]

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

    @State private var connectionTask: Task<Void, Never>?
    @State private var isTesting = false
    @State private var isApplyingQuickURL = false
    @State private var errorMessage: String?

    private var sheetTitle: String {
        if editingSource != nil {
            return library.isPrivateMode ? "编辑隐私媒体库" : "编辑媒体库"
        }
        return library.isPrivateMode ? "添加隐私媒体库" : "添加媒体库"
    }

    var body: some View {
        VStack(spacing: 0) {
            // Header
            HStack(spacing: 10) {
                Text(sheetTitle)
                    .font(.title2.weight(.semibold))
                if library.isPrivateMode {
                    HStack(spacing: 4) {
                        Image(systemName: "lock.shield.fill")
                            .font(.caption2)
                        Text("隐私空间")
                            .font(.caption2.weight(.semibold))
                    }
                    .foregroundStyle(.white)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(Color.indigo.opacity(0.75), in: Capsule())
                }
                Spacer()
                Button {
                    connectionTask?.cancel()
                    dismiss()
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.title3)
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .pointingHandCursor()
            }
            .padding(.horizontal, 24)
            .padding(.top, 20)
            .padding(.bottom, 14)

            if editingSource == nil {
                protocolSelectorBar
                    .padding(.horizontal, 24)
                    .padding(.bottom, 18)
            }

            Divider().opacity(0.25)

            if selectedKind == .local {
                localFolderView
            } else {
                remoteFormView
            }
        }
        .frame(width: 590, height: editingSource?.kind == .local ? 380 : 665)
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
            if editingSource?.kind != .local {
                bonjour.start()
            }
        }
        .onChange(of: library.isPrivateMode) { _, _ in
            connectionTask?.cancel()
            dismiss()
        }
        .onDisappear {
            connectionTask?.cancel()
            bonjour.stop()
        }
    }

    private var protocolSelectorBar: some View {
        HStack(spacing: 6) {
            ForEach(primaryTabs) { kind in
                let isSelected = (selectedKind == kind)
                Button {
                    selectProtocol(kind)
                } label: {
                    Text(kind == .local ? "本地文件夹" : kind.shortBadge)
                        .font(.callout.weight(isSelected ? .semibold : .medium))
                        .foregroundStyle(isSelected ? .white : .white.opacity(0.68))
                        .frame(maxWidth: .infinity, minHeight: 28, maxHeight: 28)
                        .background(
                            isSelected ? Color.white.opacity(0.18) : Color.clear,
                            in: RoundedRectangle(cornerRadius: 7, style: .continuous)
                        )
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .pointingHandCursor()
            }

            let isMoreSelected = moreProtocols.contains(selectedKind)
            Menu {
                ForEach(moreProtocols) { kind in
                    Button {
                        selectProtocol(kind)
                    } label: {
                        HStack {
                            Text(moreProtocolLabel(kind))
                            if selectedKind == kind {
                                Image(systemName: "checkmark")
                            }
                        }
                    }
                }
            } label: {
                Color.clear
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .pointingHandCursor()
            .frame(maxWidth: .infinity, minHeight: 28, maxHeight: 28)
            .background(
                HStack(spacing: 4) {
                    Text(isMoreSelected ? selectedKind.shortBadge : "更多协议")
                        .font(.callout.weight(isMoreSelected ? .semibold : .medium))
                    Image(systemName: "chevron.down")
                        .font(.system(size: 10, weight: .semibold))
                }
                .foregroundStyle(isMoreSelected ? .white : .white.opacity(0.68))
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(
                    isMoreSelected ? Color.white.opacity(0.18) : Color.clear,
                    in: RoundedRectangle(cornerRadius: 7, style: .continuous)
                )
                .allowsHitTesting(false)
            )
        }
        .padding(3)
        .background(.white.opacity(0.06), in: RoundedRectangle(cornerRadius: 9, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 9, style: .continuous).stroke(.white.opacity(0.1), lineWidth: 0.7))
    }

    private func moreProtocolLabel(_ kind: SourceKind) -> String {
        kind.shortBadge
    }

    private func selectProtocol(_ newKind: SourceKind) {
        let oldKind = selectedKind
        selectedKind = newKind
        errorMessage = nil
        let oldDefault = "\(oldKind.defaultPort)"
        if portText.isEmpty || portText == oldDefault || portText == "80" || portText == "443" || portText == "5006" || portText == "5005" {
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

    private var libraryClassificationSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("媒体库分类与名称")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)

            VStack(alignment: .leading, spacing: 6) {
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

            VStack(alignment: .leading, spacing: 5) {
                Text("媒体库名称（自定义）")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.secondary)
                TextField(
                    selectedKind == .local ? "可自由命名，留空用文件夹名" : "可自由命名，留空用目录名",
                    text: $displayName
                )
                .textFieldStyle(.roundedBorder)
            }
        }
        .padding(14)
        .background(.white.opacity(0.04), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).stroke(.white.opacity(0.08), lineWidth: 0.7))
    }

    /// Normalizes SMB share/subpath when a user enters `/download/Movies` into the Share field,
    /// and ensures NFS export paths always start with `/`.
    private var normalizedShareAndSubpath: (share: String, subpath: String) {
        let rawSub = subpath.trimmingCharacters(in: CharacterSet(charactersIn: "/\\ "))
        switch selectedKind {
        case .smb:
            let cleanedShare = shareOrExport
                .replacingOccurrences(of: "\\", with: "/")
                .trimmingCharacters(in: CharacterSet(charactersIn: "/ "))
            let parts = cleanedShare.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
            guard let first = parts.first else { return ("", rawSub) }
            let extraSub = parts.dropFirst().joined(separator: "/")
            if !extraSub.isEmpty {
                let mergedSub = rawSub.isEmpty ? extraSub : "\(extraSub)/\(rawSub)"
                return (first, mergedSub)
            }
            return (first, rawSub)
        case .nfs:
            let cleaned = shareOrExport.trimmingCharacters(in: .whitespacesAndNewlines)
            if cleaned.isEmpty { return ("", rawSub) }
            let withLeading = cleaned.hasPrefix("/") ? cleaned : "/\(cleaned)"
            let trimmed = withLeading.count > 1 && withLeading.hasSuffix("/") ? String(withLeading.dropLast()) : withLeading
            return (trimmed, rawSub)
        default:
            return ("", rawSub)
        }
    }

    private var effectivePortPlaceholder: String {
        if selectedKind == .webdav {
            return useTLS ? "5006" : "5005"
        }
        return String(selectedKind.defaultPort)
    }

    private var targetPreviewURL: String? {
        let h = host.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !h.isEmpty else { return nil }
        let defaultP = selectedKind == .webdav ? (useTLS ? 5006 : 5005) : selectedKind.defaultPort
        let p = Int(portText.trimmingCharacters(in: .whitespaces)) ?? defaultP
        let norm = normalizedShareAndSubpath
        switch selectedKind {
        case .smb:
            let portPart = p == 445 ? "" : ":\(p)"
            let sharePart = norm.share.isEmpty ? "<共享文件夹>" : norm.share
            let subPart = norm.subpath.isEmpty ? "" : "/\(norm.subpath)"
            return "smb://\(h)\(portPart)/\(sharePart)\(subPart)"
        case .webdav:
            let scheme = useTLS ? "https" : "http"
            let stdPort = useTLS ? 443 : 80
            let portPart = p == stdPort ? "" : ":\(p)"
            let subPart = norm.subpath.isEmpty ? "/" : "/\(norm.subpath)"
            return "\(scheme)://\(h)\(portPart)\(subPart)"
        case .ftps, .ftp:
            let scheme = selectedKind == .ftps ? "ftps" : "ftp"
            let portPart = p == 21 ? "" : ":\(p)"
            let subPart = norm.subpath.isEmpty ? "/" : "/\(norm.subpath)"
            return "\(scheme)://\(h)\(portPart)\(subPart)"
        case .nfs:
            let expPart = norm.share.isEmpty ? "/<导出路径>" : norm.share
            let subPart = norm.subpath.isEmpty ? "" : "/\(norm.subpath)"
            return "nfs://\(h)\(expPart)\(subPart)"
        case .local:
            return nil
        }
    }

    private var remoteFormView: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                // Section 1: Connection & Credentials
                VStack(alignment: .leading, spacing: 13) {
                    Text("连接地址与认证")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)

                    if !bonjour.servers.isEmpty && (selectedKind == .smb || editingSource == nil) {
                        VStack(alignment: .leading, spacing: 7) {
                            Label("局域网发现的设备", systemImage: "bonjour")
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(.secondary)
                            ScrollView(.horizontal, showsIndicators: false) {
                                HStack(spacing: 8) {
                                    ForEach(bonjour.servers) { srv in
                                        let isPicked = host.trimmingCharacters(in: .whitespaces) == srv.host
                                        Button {
                                            host = srv.host
                                            if selectedKind == .smb {
                                                portText = "\(srv.port)"
                                            }
                                            if displayName.isEmpty { displayName = srv.name }
                                        } label: {
                                            HStack(spacing: 6) {
                                                Image(systemName: isPicked ? "checkmark.circle.fill" : "server.rack")
                                                    .foregroundStyle(isPicked ? Color.cyan : .white.opacity(0.75))
                                                VStack(alignment: .leading, spacing: 1) {
                                                    Text(srv.name).font(.caption.weight(.medium))
                                                    Text(srv.host).font(.caption2).foregroundStyle(.secondary)
                                                }
                                            }
                                            .padding(.horizontal, 10)
                                            .padding(.vertical, 6)
                                            .background(
                                                isPicked ? Color.cyan.opacity(0.16) : Color.white.opacity(0.08),
                                                in: RoundedRectangle(cornerRadius: 8, style: .continuous)
                                            )
                                            .overlay(
                                                RoundedRectangle(cornerRadius: 8, style: .continuous)
                                                    .stroke(isPicked ? Color.cyan.opacity(0.65) : Color.white.opacity(0.1), lineWidth: isPicked ? 1.1 : 0.7)
                                            )
                                        }
                                        .buttonStyle(.plain)
                                        .pointingHandCursor()
                                    }
                                }
                            }
                        }
                    }

                    VStack(alignment: .leading, spacing: 5) {
                        Text("快速粘贴地址（可选）")
                            .font(.caption.weight(.medium))
                            .foregroundStyle(.secondary)
                        TextField(quickURLPlaceholder, text: $quickURL)
                            .textFieldStyle(.roundedBorder)
                            .onChange(of: quickURL) { _, newValue in
                                parseQuickURL(newValue)
                            }
                    }

                    HStack(spacing: 12) {
                        VStack(alignment: .leading, spacing: 5) {
                            Text("主机 / IP（必填）")
                                .font(.caption.weight(.medium))
                                .foregroundStyle(.secondary)
                            TextField("例如：192.168.1.100", text: $host)
                                .textFieldStyle(.roundedBorder)
                                .onChange(of: host) { _, newValue in
                                    if newValue.contains("://") {
                                        parseQuickURL(newValue)
                                    } else if !isApplyingQuickURL && !quickURL.isEmpty {
                                        quickURL = ""
                                    }
                                }
                        }
                        VStack(alignment: .leading, spacing: 5) {
                            Text("端口")
                                .font(.caption.weight(.medium))
                                .foregroundStyle(.secondary)
                            TextField(effectivePortPlaceholder, text: $portText)
                                .textFieldStyle(.roundedBorder)
                                .frame(width: 84)
                                .onChange(of: portText) { _, _ in
                                    if !isApplyingQuickURL && !quickURL.isEmpty { quickURL = "" }
                                }
                        }
                    }

                    if selectedKind == .smb {
                        HStack(spacing: 12) {
                            VStack(alignment: .leading, spacing: 5) {
                                Text("共享文件夹（必填）")
                                    .font(.caption.weight(.medium))
                                    .foregroundStyle(.secondary)
                                TextField("NAS 共享根名，如 download", text: $shareOrExport)
                                    .textFieldStyle(.roundedBorder)
                                    .onChange(of: shareOrExport) { _, _ in
                                        if !isApplyingQuickURL && !quickURL.isEmpty { quickURL = "" }
                                    }
                            }
                            VStack(alignment: .leading, spacing: 5) {
                                Text("子目录（可选）")
                                    .font(.caption.weight(.medium))
                                    .foregroundStyle(.secondary)
                                TextField("可选，如 Movies", text: $subpath)
                                    .textFieldStyle(.roundedBorder)
                                    .onChange(of: subpath) { _, _ in
                                        if !isApplyingQuickURL && !quickURL.isEmpty { quickURL = "" }
                                    }
                            }
                        }
                    } else if selectedKind == .nfs {
                        HStack(spacing: 12) {
                            VStack(alignment: .leading, spacing: 5) {
                                Text("导出路径（必填）")
                                    .font(.caption.weight(.medium))
                                    .foregroundStyle(.secondary)
                                TextField("如 /volume1/video", text: $shareOrExport)
                                    .textFieldStyle(.roundedBorder)
                                    .onChange(of: shareOrExport) { _, _ in
                                        if !isApplyingQuickURL && !quickURL.isEmpty { quickURL = "" }
                                    }
                            }
                            VStack(alignment: .leading, spacing: 5) {
                                Text("子目录（可选）")
                                    .font(.caption.weight(.medium))
                                    .foregroundStyle(.secondary)
                                TextField("可选", text: $subpath)
                                    .textFieldStyle(.roundedBorder)
                                    .onChange(of: subpath) { _, _ in
                                        if !isApplyingQuickURL && !quickURL.isEmpty { quickURL = "" }
                                    }
                            }
                        }
                        Text("需在 NAS 中开启 insecure 权限并放行本机 IP")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    } else {
                        VStack(alignment: .leading, spacing: 5) {
                            Text("远程目录（可选）")
                                .font(.caption.weight(.medium))
                                .foregroundStyle(.secondary)
                            TextField("可选，如 /download", text: $subpath)
                                .textFieldStyle(.roundedBorder)
                                .onChange(of: subpath) { _, _ in
                                    if !isApplyingQuickURL && !quickURL.isEmpty { quickURL = "" }
                                }
                        }
                    }

                    if let preview = targetPreviewURL {
                        HStack(spacing: 6) {
                            Text("目标地址")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                            Text(preview)
                                .font(.caption2.monospaced())
                                .foregroundStyle(.cyan.opacity(0.92))
                                .lineLimit(1)
                                .truncationMode(.middle)
                        }
                        .padding(.horizontal, 9)
                        .padding(.vertical, 5)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(.white.opacity(0.04), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                    }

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

                    if selectedKind != .nfs {
                        HStack(spacing: 12) {
                            VStack(alignment: .leading, spacing: 5) {
                                Text("用户名")
                                    .font(.caption.weight(.medium))
                                    .foregroundStyle(.secondary)
                                TextField(
                                    selectedKind == .smb ? "留空则访客登录" : "留空则匿名",
                                    text: $username
                                )
                                .textFieldStyle(.roundedBorder)
                            }
                            VStack(alignment: .leading, spacing: 5) {
                                Text(editingSource == nil ? "密码" : "新密码")
                                    .font(.caption.weight(.medium))
                                    .foregroundStyle(.secondary)
                                SecureField(
                                    editingSource == nil ? "输入密码" : "留空保持不变",
                                    text: $password
                                )
                                .textFieldStyle(.roundedBorder)
                            }
                        }
                    }
                }
                .padding(14)
                .background(.white.opacity(0.04), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).stroke(.white.opacity(0.08), lineWidth: 0.7))

                // Section 2: Library Classification & Display Name
                libraryClassificationSection

                if editingSource != nil {
                    Text("更换服务器、协议、端口、目录或用户名会重新建库，原播放进度和字幕关联不会保留。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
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
                    Button("取消") { connectionTask?.cancel(); dismiss() }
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
                .padding(.top, 4)
            }
            .padding(24)
        }
        .luminaOverlayScrollbar()
    }

    private var canSubmitRemote: Bool {
        let hasHost = !host.trimmingCharacters(in: .whitespaces).isEmpty
        guard hasHost else { return false }
        switch selectedKind {
        case .smb, .nfs:
            return !shareOrExport.trimmingCharacters(in: .whitespaces).isEmpty
        default:
            return true
        }
    }

    private var localFolderView: some View {
        VStack(spacing: 18) {
            if let existing = editingSource {
                VStack(alignment: .leading, spacing: 6) {
                    Text("文件夹路径")
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.secondary)
                    Text(existing.localPath ?? "")
                        .font(.caption.monospaced())
                        .foregroundStyle(.white.opacity(0.75))
                        .padding(10)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(.white.opacity(0.05), in: RoundedRectangle(cornerRadius: 8))
                }

                libraryClassificationSection

                Spacer()

                HStack {
                    Spacer()
                    Button("取消") { dismiss() }
                        .keyboardShortcut(.cancelAction)
                    Button("保存修改") {
                        library.updateLocalSource(existing: existing, name: displayName, contentType: contentType)
                        dismiss()
                    }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
                }
            } else {
                libraryClassificationSection

                Spacer()
                Image(systemName: contentType == .homeMedia ? "photo.on.rectangle.angled" : "folder.badge.plus")
                    .font(.system(size: LuminaUI.Icon.empty, weight: .light))
                    .foregroundStyle(.white.opacity(0.85))
                VStack(spacing: 6) {
                    Text(contentType == .homeMedia ? "选择家庭视频与照片目录" : "选择本地文件夹")
                        .font(.title3.weight(.semibold))
                    Text("本地磁盘或外接硬盘")
                        .font(.callout)
                        .foregroundStyle(.secondary)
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
        }
        .padding(24)
    }

    private func parseQuickURL(_ raw: String) {
        guard let parsed = RemoteURLParser.parse(raw) else { return }
        isApplyingQuickURL = true
        defer { DispatchQueue.main.async { isApplyingQuickURL = false } }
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
        let defaultP = selectedKind == .webdav ? (useTLS ? 5006 : 5005) : selectedKind.defaultPort
        let port = Int(portText.trimmingCharacters(in: .whitespaces)) ?? defaultP
        let norm = normalizedShareAndSubpath
        let cleanHost = host.trimmingCharacters(in: .whitespacesAndNewlines)

        connectionTask = Task {
            do {
                try Task.checkCancellation()
                if let existing = editingSource {
                    try await library.updateRemoteSource(
                        existing: existing,
                        name: displayName,
                        contentType: contentType,
                        host: cleanHost,
                        port: port,
                        shareOrExport: norm.share,
                        subpath: norm.subpath,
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
                        host: cleanHost,
                        port: port,
                        shareOrExport: norm.share,
                        subpath: norm.subpath,
                        username: username,
                        password: password,
                        useTLS: useTLS,
                        allowInsecureTLS: allowInsecureTLS
                    )
                }
                dismiss()
            } catch is CancellationError {
                dismiss()
            } catch {
                errorMessage = error.localizedDescription
            }
            isTesting = false
        }
    }

    private func chooseLocalFolder() {
        let wasPrivate = library.isPrivateMode
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.prompt = wasPrivate ? "添加到隐私空间" : "添加到媒体库"
        if panel.runModal() == .OK, let url = panel.url {
            guard library.isPrivateMode == wasPrivate else {
                dismiss()
                return
            }
            library.addLocalSource(url: url, name: displayName, contentType: contentType)
            dismiss()
        }
    }
}
