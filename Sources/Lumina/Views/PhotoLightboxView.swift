import SwiftUI
import AppKit
import ImageIO

enum PhotoLightboxDecoder {
    /// Decodes a photo safely downsampled to `maxPixelSize` (default 3840px for 4K/Retina displays)
    /// so 50MP+ photos use ~30 MB instead of ~200 MB+ uncompressed RGBA buffers.
    static func decodeDownsampledImage(from data: Data, maxPixelSize: Int = 3840) -> NSImage? {
        let sourceOpts: [CFString: Any] = [kCGImageSourceShouldCache: false]
        guard let src = CGImageSourceCreateWithData(data as CFData, sourceOpts as CFDictionary) else {
            return NSImage(data: data)
        }
        let thumbOpts: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceThumbnailMaxPixelSize: max(512, maxPixelSize),
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true
        ]
        if let cgImage = CGImageSourceCreateThumbnailAtIndex(src, 0, thumbOpts as CFDictionary) {
            return NSImage(cgImage: cgImage, size: NSSize(width: cgImage.width, height: cgImage.height))
        }
        return NSImage(data: data)
    }
}

/// Full-bleed Apple Photos style lightbox for Home Photos (local or user-space SMB).
struct PhotoLightboxView: View {
    @EnvironmentObject private var library: LibraryManager
    @ObservedObject private var vault = PrivateSpaceManager.shared

    let photos: [MediaItem]
    @State var currentIndex: Int
    let onClose: () -> Void
    var onDeletePhoto: ((MediaItem) -> Void)? = nil

    @State private var fullImage: NSImage?
    @State private var isLoading = true
    @State private var zoomScale: CGFloat = 1.0
    @State private var panOffset: CGSize = .zero
    @State private var dragBaseOffset: CGSize = .zero
    @State private var isDraggingPan = false
    @State private var pinchBaseZoom: CGFloat? = nil
    @State private var canvasSize: CGSize = .zero
    @State private var keyMonitor: Any?

    private var currentItem: MediaItem? {
        guard photos.indices.contains(currentIndex) else { return nil }
        return photos[currentIndex]
    }

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()

            if let fullImage {
                GeometryReader { geo in
                    Image(nsImage: fullImage)
                        .resizable()
                        .scaledToFit()
                        .frame(width: geo.size.width, height: geo.size.height)
                        .scaleEffect(zoomScale)
                        .offset(panOffset)
                        .contentShape(Rectangle())
                        .gesture(
                            DragGesture(coordinateSpace: .named("photoCanvas"))
                                .onChanged { val in
                                    guard zoomScale > 1.01 else { return }
                                    if !isDraggingPan {
                                        isDraggingPan = true
                                        dragBaseOffset = panOffset
                                    }
                                    let raw = CGSize(
                                        width: dragBaseOffset.width + val.translation.width,
                                        height: dragBaseOffset.height + val.translation.height
                                    )
                                    panOffset = clampedPanOffset(raw, in: geo.size, imageSize: fullImage.size, scale: zoomScale)
                                }
                                .onEnded { _ in
                                    isDraggingPan = false
                                }
                        )
                        .simultaneousGesture(
                            MagnificationGesture()
                                .onChanged { mag in
                                    let base = pinchBaseZoom ?? zoomScale
                                    if pinchBaseZoom == nil { pinchBaseZoom = zoomScale }
                                    let next = min(4.0, max(1.0, base * mag))
                                    zoomScale = next
                                    panOffset = next <= 1.01 ? .zero : clampedPanOffset(panOffset, in: geo.size, imageSize: fullImage.size, scale: next)
                                }
                                .onEnded { _ in
                                    pinchBaseZoom = nil
                                    if zoomScale <= 1.02 {
                                        withAnimation(.spring(response: 0.22)) {
                                            zoomScale = 1.0
                                            panOffset = .zero
                                        }
                                    }
                                }
                        )
                        .onTapGesture(count: 2) {
                            withAnimation(.spring(response: 0.25)) {
                                if zoomScale > 1.1 {
                                    zoomScale = 1.0
                                    panOffset = .zero
                                } else {
                                    zoomScale = 2.2
                                }
                            }
                        }
                        .onAppear { canvasSize = geo.size }
                        .onChange(of: geo.size) { _, newSize in
                            canvasSize = newSize
                            if zoomScale > 1.01 {
                                panOffset = clampedPanOffset(panOffset, in: newSize, imageSize: fullImage.size, scale: zoomScale)
                            }
                        }
                }
                .coordinateSpace(name: "photoCanvas")
                .padding(.vertical, 64)
                .clipped()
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
                            withAnimation(.spring(response: 0.22)) {
                                zoomScale = max(1.0, zoomScale - 0.5)
                                if zoomScale <= 1.01 {
                                    panOffset = .zero
                                } else if let img = fullImage, canvasSize.width > 0 && canvasSize.height > 0 {
                                    panOffset = clampedPanOffset(panOffset, in: canvasSize, imageSize: img.size, scale: zoomScale)
                                }
                            }
                        } label: {
                            Image(systemName: "minus.magnifyingglass")
                                .frame(width: 32, height: 32)
                                .background(.ultraThinMaterial, in: Circle())
                        }
                        .buttonStyle(.plain)
                        .pointingHandCursor()

                        if zoomScale > 1.02 {
                            Button {
                                withAnimation(.spring(response: 0.22)) {
                                    zoomScale = 1.0
                                    panOffset = .zero
                                }
                            } label: {
                                Text("\(Int((zoomScale * 100).rounded()))%")
                                    .font(.caption.monospacedDigit().weight(.semibold))
                                    .padding(.horizontal, 10)
                                    .frame(height: 32)
                                    .background(.ultraThinMaterial, in: Capsule())
                            }
                            .buttonStyle(.plain)
                            .pointingHandCursor()
                            .help("点击还原 100%")
                        }

                        Button {
                            withAnimation(.spring(response: 0.22)) {
                                zoomScale = min(4.0, zoomScale + 0.5)
                            }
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
            panOffset = .zero
            isDraggingPan = false
            await loadCurrentPhoto()
        }
        .onChange(of: vault.isUnlocked) { _, unlocked in
            if !unlocked && library.isPrivateMode {
                fullImage = nil
                isLoading = false
            }
        }
        .onChange(of: library.isPrivateMode) { _, _ in
            fullImage = nil
            isLoading = false
        }
        .onAppear { installKeyMonitor() }
        .onDisappear {
            fullImage = nil
            isLoading = false
            if let keyMonitor { NSEvent.removeMonitor(keyMonitor) }
            keyMonitor = nil
        }
    }

    private func step(_ delta: Int) {
        let next = currentIndex + delta
        guard photos.indices.contains(next) else { return }
        zoomScale = 1.0
        panOffset = .zero
        isDraggingPan = false
        currentIndex = next
    }

    private func clampedPanOffset(_ proposed: CGSize, in containerSize: CGSize, imageSize: CGSize, scale: CGFloat) -> CGSize {
        guard containerSize.width > 0, containerSize.height > 0,
              imageSize.width > 0, imageSize.height > 0 else {
            return .zero
        }
        // Compute exact aspect-fitted image rect inside `containerSize` so portrait/panorama images never pan into black bars
        let fitScale = min(containerSize.width / imageSize.width, containerSize.height / imageSize.height)
        let fittedW = imageSize.width * fitScale * scale
        let fittedH = imageSize.height * fitScale * scale
        let maxX = max(0, (fittedW - containerSize.width) / 2)
        let maxY = max(0, (fittedH - containerSize.height) / 2)
        return CGSize(
            width: min(maxX, max(-maxX, proposed.width)),
            height: min(maxY, max(-maxY, proposed.height))
        )
    }

    @MainActor private func loadCurrentPhoto() async {
        fullImage = nil
        isLoading = false
        guard let item = currentItem, let src = library.source(for: item) else { return }
        let targetId = item.id
        let access = library.remoteAccess(for: src)
        let isPriv = library.isPrivateMode
        let generation = isPriv ? PrivateSpaceManager.shared.currentSessionGeneration() : nil
        guard !isPriv || generation != nil else { return }
        isLoading = true
        @MainActor func stillCurrent() -> Bool {
            // A superseded task must not clear a newer photo.
            guard !Task.isCancelled, currentItem?.id == targetId else { return false }
            let valid = generation.map { PrivateSpaceManager.shared.isSessionValid(generation: $0) } ?? !isPriv
            guard valid, library.isPrivateMode == isPriv else {
                fullImage = nil
                isLoading = false
                return false
            }
            return true
        }
        let worker = Task.detached(priority: .userInitiated) { () -> NSImage? in
            if Task.isCancelled { return nil }
            guard let data = PhotoProbeService.loadFullPhotoData(item: item, access: access, isPrivate: isPriv) else {
                return nil
            }
            if Task.isCancelled { return nil }
            return PhotoLightboxDecoder.decodeDownsampledImage(from: data, maxPixelSize: 3840)
        }
        let loaded: NSImage? = await withTaskCancellationHandler {
            // Do not queue the original photo behind the thumbnail wall.
            if let path = item.thumbnailPath, !path.isEmpty {
                let thumbnail = await ThumbnailMemoryCache.load(path: path, generation: generation)
                guard stillCurrent() else { worker.cancel(); return nil }
                fullImage = thumbnail
            }
            return await worker.value
        } onCancel: {
            worker.cancel()
        }

        guard stillCurrent() else { return }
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
