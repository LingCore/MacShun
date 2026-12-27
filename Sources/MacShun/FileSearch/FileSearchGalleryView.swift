// SPDX-License-Identifier: MIT

import AppKit
import SwiftUI

enum FileSearchExpandedViewMode: String, CaseIterable, Codable {
    case list
    case gallery

    var title: String {
        switch self {
        case .list: L("列表视图")
        case .gallery: L("画廊视图")
        }
    }

    var symbol: String {
        switch self {
        case .list: "list.bullet"
        case .gallery: "square.grid.2x2"
        }
    }
}

/// 展开面板的图片与文件画廊视图：自适应列数、安全缩略图加载、缩放滑块与二维方向键导航。
struct FileSearchGalleryView: View {
    @ObservedObject var model: FileSearchModel
    let viewportWidth: CGFloat

    @Environment(\.colorScheme) private var colorScheme

    private let gridPadding: CGFloat = 10
    private let gridSpacing: CGFloat = 10

    private var tileWidth: CGFloat {
        min(max(model.galleryTileSize, 96), 220)
    }

    private var columnCount: Int {
        let usable = max(1, viewportWidth - gridPadding * 2)
        return max(2, Int(floor((usable + gridSpacing) / (tileWidth + gridSpacing))))
    }

    private var columns: [GridItem] {
        Array(repeating: GridItem(.flexible(minimum: 84), spacing: gridSpacing, alignment: .top), count: columnCount)
    }

    private var imageResultCount: Int {
        model.rows.reduce(0) { count, row in
            guard let file = row.file else { return count }
            return count + (FileThumbnailCache.isSupportedImage(path: file.path, isDirectory: file.isDirectory) ? 1 : 0)
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            galleryToolbar
            Divider().opacity(0.6)
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVGrid(columns: columns, spacing: gridSpacing) {
                        ForEach(Array(model.rows.enumerated()), id: \.element.id) { position, row in
                            if case .file(let result) = row {
                                galleryTile(result, position: position)
                                    .id(row.id)
                                    .onAppear { model.approachPageEnd(position, id: row.id) }
                                    .background {
                                        // 只跟随真正被惰性网格创建的末项，不能在网格外常驻触发翻页。
                                        if model.hasMoreResults && position == model.rows.count - 1 {
                                            FileSearchLoadMoreSentinel(model: model)
                                        }
                                    }
                            }
                        }
                    }
                    .padding(gridPadding)
                }
                .onChange(of: model.selection) { _, _ in
                    if let id = model.selectedRow?.id {
                        proxy.scrollTo(id)
                    }
                    if model.hasMoreResults && !model.rows.isEmpty && model.selection >= model.rows.count - 1 {
                        model.approachLastRow()
                    }
                }
            }
        }
        .onAppear { model.galleryColumns = columnCount }
        .onChange(of: columnCount) { _, newValue in
            if model.galleryColumns != newValue { model.galleryColumns = newValue }
        }
    }

    private var galleryToolbar: some View {
        HStack(spacing: 10) {
            let imagesOnly = model.appliedPanelOptions.kinds == [.images]
            if imageResultCount > 0 {
                Text(L("%ld 张图片", imageResultCount))
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            if !imagesOnly && !model.rows.isEmpty {
                Button {
                    model.toggleFileKind(.images)
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "photo")
                            .font(.system(size: 10, weight: .medium))
                        Text(L("仅看图片"))
                            .font(.caption)
                    }
                    .padding(.horizontal, 8)
                    .frame(minHeight: 22)
                }
                .buttonStyle(.chip())
                .fixedSize()
            }
            Spacer(minLength: 8)
            HStack(spacing: 6) {
                Image(systemName: "photo")
                    .font(.system(size: 10))
                    .foregroundStyle(.secondary)
                Slider(value: $model.galleryTileSize, in: 96...220, step: 16)
                    .frame(width: 96)
                    .controlSize(.small)
                    .accessibilityLabel(L("缩略图大小"))
                Image(systemName: "photo")
                    .font(.system(size: 14))
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.horizontal, 12)
        .frame(height: 30)
    }

    private func galleryTile(_ result: FileSearchResult, position: Int) -> some View {
        let selected = position == model.selection
        let isRenaming = model.renamingPath == result.path
        let thumbHeight = max(72, tileWidth * 0.72)
        let ext = (result.path as NSString).pathExtension.uppercased()

        return HoverReader { hovering in
            VStack(alignment: .leading, spacing: 6) {
                ZStack(alignment: .topTrailing) {
                    GalleryTileThumbnail(
                        model: model,
                        result: result,
                        targetPoints: tileWidth,
                        height: thumbHeight
                    )
                    .frame(maxWidth: .infinity)
                    .frame(height: thumbHeight)
                    .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                    .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))

                    if hovering && !isRenaming {
                        Button {
                            model.selection = position
                            model.toggleQuickLook()
                        } label: {
                            Image(systemName: "eye")
                                .font(.system(size: 10, weight: .semibold))
                                .frame(width: 22, height: 22)
                                .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 5, style: .continuous))
                        }
                        .buttonStyle(.plain)
                        .padding(5)
                        .help(L("快速查看（⌘Y）"))
                        .accessibilityLabel(L("快速查看"))
                    } else if !result.isDirectory && !ext.isEmpty && ext.count <= 5 {
                        Text(ext)
                            .font(.system(size: 9, weight: .semibold, design: .rounded))
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1.5)
                            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 4, style: .continuous))
                            .padding(5)
                    }
                }

                if isRenaming {
                    InlineRenameField(
                        text: Binding(get: { model.renameDraft }, set: { model.renameDraft = $0 }),
                        stemLength: FileRename.stemUTF16Length(
                            for: (result.path as NSString).lastPathComponent,
                            isDirectory: result.isDirectory,
                            isPackage: result.isDirectory && !result.canSearchInside
                        ),
                        focusToken: model.renameFocusToken,
                        fontSize: 12,
                        onCommit: { model.commitRename() },
                        onCancel: { model.cancelRename() },
                        onFocusLost: { model.cancelRename(refocus: false) }
                    )
                } else {
                    Text(TextHighlight.attributed(
                        result.name,
                        terms: model.nameHighlightTerms,
                        fontSize: 12,
                        highlightColor: TextHighlight.highlightColor(for: colorScheme, selected: selected),
                        weight: .semibold,
                        includePinyin: true
                    ))
                    .font(.system(size: 12))
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }

                Text((((result.path as NSString).deletingLastPathComponent as NSString).lastPathComponent))
                    .font(.system(size: 10.5))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
            .padding(6)
            .background(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(selected ? Color.accentColor.opacity(0.16) : Color.primary.opacity(hovering ? 0.05 : 0.02))
            )
            .overlay {
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder(selected ? Color.accentColor.opacity(0.65) : Color.primary.opacity(0.08), lineWidth: selected ? 1.5 : 0.5)
            }
            .contentShape(Rectangle())
            .help(result.path)
            .onChange(of: hovering) { _, inside in
                if inside {
                    model.hoveredPath = result.path
                } else if model.hoveredPath == result.path {
                    model.hoveredPath = nil
                }
            }
        }
        .onTapGesture(count: 2) {
            guard !isRenaming else { return }
            if model.isRenaming { model.cancelRename(refocus: false) }
            model.selectRow(at: position)
            model.openSelected(clicked: result)
        }
        .simultaneousGesture(TapGesture().onEnded {
            guard !isRenaming else { return }
            if model.isRenaming { model.cancelRename(refocus: false) }
            model.selectRow(at: position)
        })
        .onDrag { NSItemProvider(object: result.fileURL as NSURL) }
        .overlay(ContextMenuArea { isRenaming ? nil : model.contextMenu(for: result) })
    }
}

@MainActor
private final class GalleryThumbLoader: ObservableObject {
    @Published var image: NSImage?
    private var loadedKey: String?
    private var token: FileThumbnailCache.Token?

    func ensureLoaded(cache: FileThumbnailCache, path: String, isDirectory: Bool, maxPixelSize: Int) {
        let key = "\(maxPixelSize)|\(path)"
        guard loadedKey != key else { return }
        token?.cancel()
        token = nil
        loadedKey = key
        guard FileThumbnailCache.isSupportedImage(path: path, isDirectory: isDirectory) else {
            image = nil
            return
        }
        if let hit = cache.cachedImage(for: path, maxPixelSize: maxPixelSize) {
            image = hit
            return
        }
        image = nil
        token = cache.requestThumbnail(for: path, maxPixelSize: maxPixelSize) { [weak self] resolved in
            guard let self, self.loadedKey == key else { return }
            self.image = resolved
        }
    }

    func cancel() {
        if token != nil || image == nil {
            loadedKey = nil
        }
        token?.cancel()
        token = nil
    }
}

private struct GalleryTileThumbnail: View {
    let model: FileSearchModel
    let result: FileSearchResult
    let targetPoints: CGFloat
    let height: CGFloat
    @StateObject private var loader = GalleryThumbLoader()

    private var maxPixelSize: Int {
        FileThumbnailCache.bucketPixelSize(for: targetPoints)
    }

    var body: some View {
        Group {
            if let thumb = loader.image {
                Image(nsImage: thumb)
                    .resizable()
                    .interpolation(.high)
                    .aspectRatio(contentMode: .fit)
                    .padding(4)
            } else {
                FileResultIcon(model: model, result: result, size: min(44, height * 0.5))
            }
        }
        .onAppear {
            loader.ensureLoaded(cache: model.thumbnailCache, path: result.path, isDirectory: result.isDirectory, maxPixelSize: maxPixelSize)
        }
        .onChange(of: result.path) { _, _ in
            loader.ensureLoaded(cache: model.thumbnailCache, path: result.path, isDirectory: result.isDirectory, maxPixelSize: maxPixelSize)
        }
        .onChange(of: maxPixelSize) { _, _ in
            loader.ensureLoaded(cache: model.thumbnailCache, path: result.path, isDirectory: result.isDirectory, maxPixelSize: maxPixelSize)
        }
        .onDisappear { loader.cancel() }
    }
}
