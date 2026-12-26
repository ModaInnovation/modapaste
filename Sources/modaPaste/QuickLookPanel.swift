import AppKit
import CoreGraphics
import Foundation
import ImageIO
import ModaAppCore
import ModaDesign
import SwiftUI

enum QuickLookContentMode: Equatable, Sendable {
    case json(formatted: String), code(String), plainText(String)
    case link(url: URL?, text: String), image(dimensions: String?), color(hex: String), files([String])
}

struct QuickLookLoadedImage: Sendable {
    let cgImage: CGImage, byteSize: Int64?, colorSpaceLabel: String?
}

struct QuickLookPreviewModel: Equatable, Sendable {
    let itemID: UUID, title: String, kindBadge: String, mode: QuickLookContentMode
    let metricSummary: String, sourceLabel: String, isTruncated: Bool

    static func make(for item: PasteItem, formatJSON: Bool = true) -> QuickLookPreviewModel {
        let source = item.sourceApp ?? tr("未知来源", "Unknown"), truncated = item.isPreviewTruncated
        switch item.kind {
        case .text:
            let metric = tr("\(item.charCount) 字符 · \(item.lineCount) 行", "\(item.charCount) chars · \(item.lineCount) ln")
            if formatJSON, !truncated, ClipboardTransforms.looksLikeJSON(item.text),
               case .success(let formatted) = ClipboardTransforms.prettyPrintJSON(item.text) {
                return .init(itemID: item.id, title: item.listDisplayTitle, kindBadge: "JSON", mode: .json(formatted: formatted), metricSummary: metric, sourceLabel: source, isTruncated: false)
            }
            let badge = item.looksLikeCode ? tr("代码", "Code") : item.kind.title
            let mode: QuickLookContentMode = item.looksLikeCode ? .code(item.previewText) : .plainText(item.previewText)
            return .init(itemID: item.id, title: item.listDisplayTitle, kindBadge: badge, mode: mode, metricSummary: metric, sourceLabel: source, isTruncated: truncated)
        case .link:
            return .init(itemID: item.id, title: item.linkDomainSummary ?? item.listDisplayTitle, kindBadge: item.kind.title, mode: .link(url: item.linkURL, text: item.previewText), metricSummary: tr("\(item.charCount) 字符", "\(item.charCount) chars"), sourceLabel: source, isTruncated: truncated)
        case .image:
            return .init(itemID: item.id, title: item.title, kindBadge: item.kind.title, mode: .image(dimensions: item.dimensionsLabel), metricSummary: item.dimensionsLabel ?? tr("图片", "Image"), sourceLabel: source, isTruncated: false)
        case .color:
            let hex = item.colorHex ?? item.text.trimmingCharacters(in: .whitespacesAndNewlines)
            return .init(itemID: item.id, title: hex, kindBadge: item.kind.title, mode: .color(hex: hex), metricSummary: hex, sourceLabel: source, isTruncated: false)
        case .file:
            let n = item.filePaths.count
            return .init(itemID: item.id, title: item.title, kindBadge: item.kind.title, mode: .files(item.filePaths), metricSummary: tr("\(n) 个文件", n == 1 ? "1 file" : "\(n) files"), sourceLabel: source, isTruncated: false)
        }
    }

    static func resolveImageURL(for item: PasteItem, store: HistoryStore) -> URL? {
        guard item.kind == .image, let path = item.imageBlobPath else { return nil }
        return store.blobURL(for: path)
    }

    static func loadImage(
        for item: PasteItem,
        store: HistoryStore,
        maxPixelSize: Int = ImageDownsampler.panelPreviewMaxPixelSize()
    ) async -> (loaded: QuickLookLoadedImage?, finishedID: UUID) {
        guard let url = resolveImageURL(for: item, store: store) else { return (nil, item.id) }
        let loaded = await Task.detached(priority: .userInitiated) {
            loadImagePreservingColorSpace(from: url, maxPixelSize: maxPixelSize)
        }.value
        return (loaded, item.id)
    }

    static func loadImagePreservingColorSpace(
        from url: URL,
        maxPixelSize: Int = ImageDownsampler.panelPreviewMaxPixelSize()
    ) -> QuickLookLoadedImage? {
        guard let cgImage = ImageDownsampler.downsampleCGImage(at: url, maxPixelSize: maxPixelSize) else { return nil }
        let size = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? NSNumber)?.int64Value
        return QuickLookLoadedImage(cgImage: cgImage, byteSize: size, colorSpaceLabel: formattedColorSpaceName(cgImage.colorSpace))
    }

    static func formattedColorSpaceName(_ colorSpace: CGColorSpace?) -> String? {
        guard let name = colorSpace?.name else { return nil }
        switch name {
        case CGColorSpace.displayP3: return "Display P3"
        case CGColorSpace.sRGB: return "sRGB"
        case CGColorSpace.extendedSRGB: return "Extended sRGB"
        case CGColorSpace.adobeRGB1998: return "Adobe RGB"
        default: return (name as String).replacingOccurrences(of: "kCGColorSpace", with: "")
        }
    }
}

struct QuickLookOverlayView: View {
    let item: PasteItem, controller: PasteController, library: ClipboardLibrary
    @ViewState private var loadedImage: QuickLookLoadedImage?
    @ViewState private var loadedImageID: UUID?
    @ViewState private var cachedModel: QuickLookPreviewModel?
    @ViewState private var cachedModelKey = ""

    private var modelKey: String {
        "\(item.id.uuidString)-\(item.contentHash)-\(ModaLocale.shared.language.rawValue)"
    }

    var body: some View {
        let currentKey = modelKey
        let preview = (cachedModelKey == currentKey ? cachedModel : nil)
            ?? QuickLookPreviewModel.make(for: item, formatJSON: false)
        ZStack {
            Color.black.opacity(0.28).ignoresSafeArea().onTapGesture { controller.dismissQuickLook() }
            VStack(spacing: 0) {
                header(preview)
                Rectangle().fill(ModaTheme.separator).frame(height: 1)
                contentBody(preview).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                Rectangle().fill(ModaTheme.separator).frame(height: 1)
                footer(preview)
            }
            .background(ModaTheme.surfaceElevated, in: RoundedRectangle(cornerRadius: ModaRadius.card, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: ModaRadius.card, style: .continuous).strokeBorder(ModaTheme.separator, lineWidth: 0.75))
            .shadow(color: .black.opacity(0.22), radius: 22, y: 10)
            .padding(16)
        }
        .task(id: currentKey) {
            let hydrated = await library.itemWithFullTextOffMain(item)
            guard !Task.isCancelled else { return }
            cachedModel = QuickLookPreviewModel.make(for: hydrated, formatJSON: false)
            cachedModelKey = currentKey
            let formatted = await Task.detached(priority: .userInitiated) {
                QuickLookPreviewModel.make(for: hydrated, formatJSON: true)
            }.value
            guard !Task.isCancelled else { return }
            cachedModel = formatted
            cachedModelKey = currentKey
        }
        .task(id: "\(library.persistsHistory)-\(item.id.uuidString)-\(item.imageBlobPath ?? "")") {
            loadedImage = nil; loadedImageID = nil
            guard item.kind == .image else { return }
            let result = await QuickLookPreviewModel.loadImage(for: item, store: library.activeStore)
            if !Task.isCancelled { loadedImage = result.loaded; loadedImageID = result.finishedID }
        }
    }

    private func header(_ preview: QuickLookPreviewModel) -> some View {
        HStack(spacing: 8) {
            Image(systemName: item.kind.symbol).font(.system(size: 12, weight: .medium)).foregroundStyle(ModaTheme.accentText)
            Text(verbatim: preview.title).font(.system(size: 13, weight: .semibold)).foregroundStyle(ModaTheme.textPrimary).lineLimit(1)
            badge(preview.kindBadge, tint: ModaTheme.accentText, fill: ModaTheme.selectedFill)
            if item.kind == .image, let cs = loadedImage?.colorSpaceLabel {
                badge(cs, tint: ModaTheme.textSecondary, fill: ModaTheme.surfaceWell, mono: true)
            }
            Spacer(minLength: 8)
            if item.kind == .text || item.kind == .link {
                ForEach(ClipboardTransformKind.allCases) { kind in
                    IconAction(title: "\(kind.title) (\(kind.shortcutDisplay))", symbol: kind.symbol) {
                        controller.dismissQuickLook(); controller.pasteTransformed(item, transform: kind)
                    }
                }
            }
            IconAction(title: tr("关闭快速预览 (Esc / ⌘Y / 空格)", "Close Quick Look (Esc / ⌘Y / Space)"), symbol: "xmark") { controller.dismissQuickLook() }
        }
        .padding(.horizontal, 12).frame(height: 38)
    }

    private func badge(_ text: String, tint: Color, fill: Color, mono: Bool = false) -> some View {
        Text(verbatim: text)
            .font(.system(size: 10.5, weight: mono ? .regular : .medium, design: mono ? .monospaced : .default))
            .foregroundStyle(tint).padding(.horizontal, 6).frame(height: 18)
            .background(fill, in: RoundedRectangle(cornerRadius: 4, style: .continuous))
    }

    @ViewBuilder
    private func contentBody(_ preview: QuickLookPreviewModel) -> some View {
        switch preview.mode {
        case .json(let formatted): scrollableText(formatted, mono: true, truncated: false)
        case .code(let code): scrollableText(code, mono: true, truncated: preview.isTruncated)
        case .plainText(let text): scrollableText(text, mono: false, truncated: preview.isTruncated)
        case .link(let url, let text):
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    Text(verbatim: text).font(.system(size: 12.5, design: .monospaced)).foregroundStyle(ModaTheme.accentText).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
                    if preview.isTruncated {
                        Text(tr("仅预览前 \(PasteItem.previewTextLimit) 个字符，粘贴时仍为全文。", "Showing the first \(PasteItem.previewTextLimit) characters. Pasting uses the full text."))
                            .font(.system(size: 11.5)).foregroundStyle(ModaTheme.textSecondary)
                    }
                    if url != nil { Button(tr("打开链接", "Open Link")) { controller.openLink(item) }.buttonStyle(ActionStyle(size: .small)) }
                }.padding(14)
            }
        case .image:
            ZStack {
                RoundedRectangle(cornerRadius: 8, style: .continuous).fill(ModaTheme.surfaceWell.opacity(0.7))
                if loadedImageID == item.id, let loadedImage { Image(decorative: loadedImage.cgImage, scale: 1.0).resizable().scaledToFit().padding(10) }
                else if loadedImageID != item.id { ProgressView().controlSize(.small) }
                else { Text(tr("无法加载图片预览", "Unable to load image preview")).font(.system(size: 12)).foregroundStyle(ModaTheme.textSecondary) }
            }.frame(maxWidth: .infinity, maxHeight: .infinity).padding(12)
        case .color(let hex):
            VStack(alignment: .leading, spacing: 12) {
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(ClipboardClassifier.nsColor(fromHex: hex).map { Color(nsColor: $0) } ?? ModaTheme.surfaceWell)
                    .frame(maxWidth: .infinity, minHeight: 160, maxHeight: 220)
                    .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(ModaTheme.separator, lineWidth: 0.75))
                if let f = ClipboardClassifier.colorFormats(fromHex: hex) {
                    Text(verbatim: "\(f.hex)  ·  \(f.rgb)  ·  \(f.hsl)").font(.system(size: 12, design: .monospaced)).foregroundStyle(ModaTheme.textSecondary).textSelection(.enabled)
                }
            }.padding(14)
        case .files(let paths):
            ScrollView {
                VStack(alignment: .leading, spacing: 6) {
                    ForEach(Array(paths.enumerated()), id: \.offset) { _, path in
                        Text(verbatim: path).font(.system(size: 11.5, design: .monospaced)).foregroundStyle(ModaTheme.textPrimary).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
                    }
                    if !paths.isEmpty { Button(tr("在访达中显示", "Reveal in Finder")) { controller.revealInFinder(item) }.buttonStyle(ActionStyle(size: .small)).padding(.top, 6) }
                }.padding(14)
            }
        }
    }

    private func scrollableText(_ text: String, mono: Bool, truncated: Bool) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 10) {
                Text(verbatim: text).font(mono ? .system(size: 12, design: .monospaced) : .system(size: 13))
                    .foregroundStyle(ModaTheme.textPrimary).lineSpacing(3).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .topLeading)
                if truncated {
                    Text(tr("仅预览前 \(PasteItem.previewTextLimit) 个字符，粘贴时仍为全文。", "Showing the first \(PasteItem.previewTextLimit) characters. Pasting uses the full text."))
                        .font(.system(size: 11.5)).foregroundStyle(ModaTheme.textSecondary)
                }
            }.padding(14)
        }
    }

    private func footer(_ preview: QuickLookPreviewModel) -> some View {
        HStack(spacing: 8) {
            Text(verbatim: preview.sourceLabel).font(.system(size: 11)).foregroundStyle(ModaTheme.textSecondary).lineLimit(1)
            Text("·").foregroundStyle(ModaTheme.textTertiary)
            Text(verbatim: preview.metricSummary).font(.system(size: 11)).monospacedDigit().foregroundStyle(ModaTheme.textTertiary).lineLimit(1)
            if let size = loadedImage?.byteSize {
                Text("·").foregroundStyle(ModaTheme.textTertiary)
                Text(verbatim: ByteCountFormatter.string(fromByteCount: size, countStyle: .file)).font(.system(size: 11)).monospacedDigit().foregroundStyle(ModaTheme.textTertiary).lineLimit(1)
            }
            Spacer(minLength: 8)
            Text(item.lastUsedAt, format: .dateTime.month().day().hour().minute()).font(.system(size: 11)).monospacedDigit().foregroundStyle(ModaTheme.textTertiary).lineLimit(1)
            Text(tr("Esc / ⌘Y / 空格 关闭", "Esc / ⌘Y / Space to close")).font(.system(size: 10.5)).foregroundStyle(ModaTheme.textTertiary).lineLimit(1)
        }.padding(.horizontal, 12).frame(height: 30)
    }
}
