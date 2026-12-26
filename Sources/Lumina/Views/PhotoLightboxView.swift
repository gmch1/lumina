import SwiftUI
import AppKit

/// Full-bleed Apple Photos style lightbox for Home Photos (local or user-space SMB).
struct PhotoLightboxView: View {
    @EnvironmentObject private var library: LibraryManager

    let photos: [MediaItem]
    @State var currentIndex: Int
    let onClose: () -> Void
    var onDeletePhoto: ((MediaItem) -> Void)? = nil

    @State private var fullImage: NSImage?
    @State private var isLoading = true
    @State private var zoomScale: CGFloat = 1.0
    @State private var keyMonitor: Any?

    private var currentItem: MediaItem? {
        guard photos.indices.contains(currentIndex) else { return nil }
        return photos[currentIndex]
    }

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()

            if let fullImage {
                ScrollView([.horizontal, .vertical], showsIndicators: false) {
                    Image(nsImage: fullImage)
                        .resizable()
                        .scaledToFit()
                        .scaleEffect(zoomScale)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .onTapGesture(count: 2) {
                            withAnimation(.spring(response: 0.25)) {
                                zoomScale = zoomScale > 1.1 ? 1.0 : 2.2
                            }
                        }
                }
                .padding(.vertical, 64)
            } else if isLoading {
                ProgressView()
                    .controlSize(.large)
                    .tint(.white)
            } else {
                VStack(spacing: 10) {
                    Image(systemName: "photo")
                        .font(.largeTitle)
                        .foregroundStyle(.secondary)
                    Text("无法加载原图")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
            }

            // Left / Right nav arrows
            HStack {
                if currentIndex > 0 {
                    Button { step(-1) } label: {
                        Image(systemName: "chevron.left")
                            .font(.title2.weight(.semibold))
                            .frame(width: 44, height: 44)
                            .background(.ultraThinMaterial, in: Circle())
                    }
                    .buttonStyle(.plain)
                    .pointingHandCursor()
                    .padding(.leading, 24)
                }
                Spacer()
                if currentIndex + 1 < photos.count {
                    Button { step(1) } label: {
                        Image(systemName: "chevron.right")
                            .font(.title2.weight(.semibold))
                            .frame(width: 44, height: 44)
                            .background(.ultraThinMaterial, in: Circle())
                    }
                    .buttonStyle(.plain)
                    .pointingHandCursor()
                    .padding(.trailing, 24)
                }
            }

            // Top bar with EXIF metadata & zoom controls
            VStack {
                HStack(spacing: 12) {
                    Button(action: onClose) {
                        HStack(spacing: 6) {
                            Image(systemName: "chevron.left")
                            Text("返回")
                        }
                        .font(.callout.weight(.medium))
                        .padding(.horizontal, 14)
                        .padding(.vertical, 7)
                        .background(.ultraThinMaterial, in: Capsule())
                    }
                    .buttonStyle(.plain)
                    .pointingHandCursor()

                    if let item = currentItem {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(item.title)
                                .font(.callout.weight(.semibold))
                                .lineLimit(1)
                            HStack(spacing: 8) {
                                Text("\(currentIndex + 1) / \(photos.count)")
                                if let cap = item.capturedAt {
                                    Text("· \(cap.formatted(date: .abbreviated, time: .shortened))")
                                }
                                if item.width > 0 && item.height > 0 {
                                    Text(verbatim: "· \(item.width)×\(item.height)")
                                }
                                if let cam = item.cameraModel {
                                    Text("· \(cam)")
                                }
                            }
                            .font(.caption)
                            .foregroundStyle(.white.opacity(0.7))
                        }
                    }

                    Spacer()

                    HStack(spacing: 8) {
                        Button {
                            withAnimation { zoomScale = max(1.0, zoomScale - 0.5) }
                        } label: {
                            Image(systemName: "minus.magnifyingglass")
                                .frame(width: 32, height: 32)
                                .background(.ultraThinMaterial, in: Circle())
                        }
                        .buttonStyle(.plain)
                        .pointingHandCursor()

                        Button {
                            withAnimation { zoomScale = min(4.0, zoomScale + 0.5) }
                        } label: {
                            Image(systemName: "plus.magnifyingglass")
                                .frame(width: 32, height: 32)
                                .background(.ultraThinMaterial, in: Circle())
                        }
                        .buttonStyle(.plain)
                        .pointingHandCursor()

                        if let onDeletePhoto, let item = currentItem {
                            Button {
                                onDeletePhoto(item)
                            } label: {
                                Image(systemName: "trash")
                                    .foregroundStyle(Color(red: 1.0, green: 0.45, blue: 0.43))
                                    .frame(width: 32, height: 32)
                                    .background(.ultraThinMaterial, in: Circle())
                            }
                            .buttonStyle(.plain)
                            .pointingHandCursor()
                            .help("删除这张照片")
                        }
                    }
                }
                .padding(.horizontal, 24)
                .padding(.top, 20)
                Spacer()
            }
        }
        .onChange(of: photos.count) { _, newCount in
            if newCount > 0 && currentIndex >= newCount {
                currentIndex = newCount - 1
            }
        }
        .task(id: currentItem?.id) {
            zoomScale = 1.0
            await loadCurrentPhoto()
        }
        .onAppear { installKeyMonitor() }
        .onDisappear {
            if let keyMonitor { NSEvent.removeMonitor(keyMonitor) }
            keyMonitor = nil
        }
    }

    private func step(_ delta: Int) {
        let next = currentIndex + delta
        guard photos.indices.contains(next) else { return }
        zoomScale = 1.0
        currentIndex = next
    }

    private func loadCurrentPhoto() async {
        guard let item = currentItem, let src = library.source(for: item) else { return }
        isLoading = true
        if let thumbPath = item.thumbnailPath, !thumbPath.isEmpty {
            if thumbPath.hasSuffix(".enc") {
                fullImage = PrivateSpaceManager.shared.loadDecryptedThumbnail(at: thumbPath)
            } else {
                fullImage = ThumbnailMemoryCache.shared.image(for: thumbPath) ?? NSImage(contentsOfFile: thumbPath)
            }
        } else {
            fullImage = nil
        }
        let access = library.remoteAccess(for: src)
        let isPriv = library.isPrivateMode

        let loaded = await Task.detached(priority: .userInitiated) {
            guard let data = PhotoProbeService.loadFullPhotoData(item: item, access: access, isPrivate: isPriv) else {
                return nil as NSImage?
            }
            return NSImage(data: data)
        }.value

        if let loaded {
            fullImage = loaded
        }
        isLoading = false
    }

    private func installKeyMonitor() {
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            // Do not intercept keys while a confirmation sheet (e.g. DeleteMediaSheet) is presented over the lightbox
            if library.pendingDeleteRequest != nil || event.window?.sheetParent != nil {
                return event
            }
            switch event.keyCode {
            case 53: onClose(); return nil
            case 123: step(-1); return nil
            case 124: step(1); return nil
            default: return event
            }
        }
    }
}
