import AppKit
import Darwin
import Foundation
import PDFKit
import CryptoKit
import ImageIO
import UniformTypeIdentifiers

// MARK: - Small JSON helpers

typealias JSON = [String: Any]

func processingTimeText(_ duration: TimeInterval) -> String {
    let seconds = Int(min(315_576_000, max(0, duration.isFinite ? duration : 0)))
    let hours = seconds / 3600, minutes = seconds % 3600 / 60
    return "已处理 " + (hours > 0 ? "\(hours)小时 " : "")
        + (hours > 0 || minutes > 0 ? "\(minutes)分钟 " : "") + "\(seconds % 60)秒"
}

func processingDuration(from turn: JSON) -> TimeInterval? {
    if let milliseconds = turn["durationMs"] as? NSNumber,
       milliseconds.doubleValue.isFinite, milliseconds.doubleValue >= 0 {
        return milliseconds.doubleValue / 1000
    }
    if let start = turn["startedAt"] as? NSNumber, let end = turn["completedAt"] as? NSNumber,
       start.doubleValue.isFinite, end.doubleValue.isFinite, end.doubleValue >= start.doubleValue {
        return end.doubleValue - start.doubleValue
    }
    return nil
}

func imageGenerationToolContent(_ urls: [URL]) -> [JSON] {
    urls.map { url in
        ["type": "inputText", "text": "图片已成功生成并保存到：\(url.path)"]
    }
}

private func canonicalHistoryWorkspace(_ path: String?) -> String {
    let general = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("CodexGLM/GeneralWorkspace").standardizedFileURL.path
    guard let path, !path.isEmpty, path != "通用会话" else { return general }
    return URL(fileURLWithPath: path).standardizedFileURL.path
}

private let defaultModel = "gpt-6.1-sol"
private let availableModels: [(id: String, title: String)] = [
    (defaultModel, "GPT 6.1 Sol"),
    ("gpt-5.6-sol", "GPT 5.6 Sol"),
    ("gpt-6-astra", "GPT 6 Astra")
]

private func restoreSelectedModel(from defaults: UserDefaults) -> String {
    let key = "selectedModel"
    if !defaults.bool(forKey: "didMigrateDefaultModel") {
        if defaults.string(forKey: key) == "glm-5.3-flash" {
            defaults.set(defaultModel, forKey: key)
        }
        defaults.set(true, forKey: "didMigrateDefaultModel")
    }
    guard let saved = defaults.string(forKey: key), !saved.isEmpty,
          !saved.contains(where: { $0.isWhitespace }) else { return defaultModel }
    return saved
}

private let defaultAPIOrigin = "https://toapis.cn"
private let reasoningEffortOptions: [(id: String, title: String)] = [("low", "低"), ("medium", "中"), ("high", "高"), ("xhigh", "极高")]
private let defaultReasoningEffort = "medium"

private func normalizedAPIOrigin(_ rawValue: String) -> String? {
    var value = rawValue.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !value.isEmpty else { return nil }
    if !value.contains("://") { value = "https://" + value }
    guard let parsed = URLComponents(string: value),
          let scheme = parsed.scheme?.lowercased(),
          scheme == "https" || scheme == "http",
          let host = parsed.host, !host.isEmpty,
          parsed.user == nil, parsed.password == nil,
          parsed.query == nil, parsed.fragment == nil,
          parsed.path.isEmpty || parsed.path == "/" || parsed.path == "/v1" || parsed.path == "/v1/" else { return nil }
    var origin = URLComponents()
    origin.scheme = scheme
    origin.host = host
    origin.port = parsed.port
    return origin.string
}

private enum ExecutionMode: String {
    case ask, full
    var approvalPolicy: String { self == .full ? "never" : "on-request" }
    var sandbox: String { self == .full ? "danger-full-access" : "workspace-write" }
    var title: String { self == .full ? "完全访问" : "按需确认" }
    func sandboxPolicy(workspace: String) -> JSON {
        self == .full ? ["type": "dangerFullAccess"]
            : ["type": "workspaceWrite", "writableRoots": [workspace], "networkAccess": false]
    }
}

private enum HistoryDisplayEntry {
    case message(role: String, text: String)
    case activity(title: String, detail: String?, error: Bool, expandable: Bool)
    case reasoning(String)
    case viewedImage(URL)
    case userImage(URL)
    case duration(TimeInterval)
}

private final class TurnDurationView: NSView {
    let duration: TimeInterval
    init(duration: TimeInterval) {
        self.duration = duration
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        let label = RoundedLabel(processingTimeText(duration), color: .secondaryLabelColor, size: 12)
        let separator = NSBox()
        separator.boxType = .separator
        separator.translatesAutoresizingMaskIntoConstraints = false
        addSubview(label)
        addSubview(separator)
        NSLayoutConstraint.activate([
            heightAnchor.constraint(equalToConstant: 32),
            label.leadingAnchor.constraint(equalTo: leadingAnchor),
            label.topAnchor.constraint(equalTo: topAnchor, constant: 2),
            label.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor),
            separator.leadingAnchor.constraint(equalTo: leadingAnchor),
            separator.trailingAnchor.constraint(equalTo: trailingAnchor),
            separator.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -1)
        ])
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
}

private struct ImageEditKey: Equatable {
    let source: SHA256.Digest
    let prompt: String
    let quality: String
    let marks: [ImageMark]
}

private struct PendingDirection {
    var edit: ImageEditKey? = nil
    let id = UUID()
    let items: [JSON]
    let displayText: String
    let imageURLs: [URL]
}

// Keep a recoverable copy when an image is first displayed, including tool screenshots.
private func archivedImageURL(_ original: URL) -> URL {
    guard let base = try? FileManager.default.url(for: .applicationSupportDirectory,
        in: .userDomainMask, appropriateFor: nil, create: true) else { return original }
    let directory = base.appendingPathComponent("CodexGLM/ImageHistory", isDirectory: true)
    if original.deletingLastPathComponent().standardizedFileURL == directory.standardizedFileURL { return original }
    let key = SHA256.hash(data: Data(original.standardizedFileURL.path.utf8))
        .map { String(format: "%02x", $0) }.joined()
    let saved = directory.appendingPathComponent(key + "." + (original.pathExtension.isEmpty ? "png" : original.pathExtension))
    if FileManager.default.fileExists(atPath: saved.path) { return saved }
    guard FileManager.default.fileExists(atPath: original.path) else { return original }
    do {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: original, to: saved)
        return saved
    } catch { return original }
}

private func localImageURL(path: String?, workspace: URL?) -> URL? {
    guard let path, !path.isEmpty else { return nil }
    if path.hasPrefix("file://") {
        guard let url = URL(string: path), url.isFileURL,
              url.host == nil || url.host == "" || url.host == "localhost" else { return nil }
        return archivedImageURL(url.standardizedFileURL)
    }
    guard !path.contains("://") else { return nil }
    let expanded = (path as NSString).expandingTildeInPath
    if expanded.hasPrefix("/") { return archivedImageURL(URL(fileURLWithPath: expanded).standardizedFileURL) }
    return workspace.map { archivedImageURL($0.appendingPathComponent(expanded).standardizedFileURL) }
}

// Rows share the same bounded pixel data. AppKit receives the decoded thumbnail on the main queue.
private final class ImageThumbnails {
    static let shared = ImageThumbnails()

    private let sizes = NSCache<NSURL, NSValue>()
    private let cache = NSCache<NSURL, NSImage>()
    private let queue = DispatchQueue(label: "cn.codexglm.thumbnails", qos: .userInitiated)
    private var pending: [URL: [(NSImage?) -> Void]] = [:]

    private init() {
        sizes.countLimit = 256
        cache.totalCostLimit = 48 * 1024 * 1024
        cache.countLimit = 96
    }

    func displaySize(for url: URL) -> NSSize? {
        if let size = sizes.object(forKey: url as NSURL) { return size.sizeValue }
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? CGFloat,
              let height = properties[kCGImagePropertyPixelHeight] as? CGFloat,
              width > 0, height > 0 else { return nil }
        let orientation = properties[kCGImagePropertyOrientation] as? Int ?? 1
        let rotated = (5...8).contains(orientation)
        let original = rotated ? NSSize(width: height, height: width) : NSSize(width: width, height: height)
        let scale = min(1, 360 / original.width, 280 / original.height)
        let size = NSSize(width: max(1, original.width * scale), height: max(1, original.height * scale))
        sizes.setObject(NSValue(size: size), forKey: url as NSURL)
        return size
    }

    func load(_ url: URL, size: NSSize, completion: @escaping (NSImage?) -> Void) {
        if let image = cache.object(forKey: url as NSURL) {
            completion(image)
            return
        }
        if pending[url] != nil {
            pending[url, default: []].append(completion)
            return
        }
        pending[url] = [completion]
        let pixels = Int(ceil(2 * max(size.width, size.height)))
        queue.async {
            let image = autoreleasepool { () -> CGImage? in
                guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
                return CGImageSourceCreateThumbnailAtIndex(source, 0, [
                    kCGImageSourceCreateThumbnailFromImageAlways: true,
                    kCGImageSourceCreateThumbnailWithTransform: true,
                    kCGImageSourceShouldCacheImmediately: true,
                    kCGImageSourceThumbnailMaxPixelSize: pixels
                ] as CFDictionary)
            }
            DispatchQueue.main.async {
                let thumbnail = image.map { NSImage(cgImage: $0, size: size) }
                if let image, let thumbnail {
                    self.cache.setObject(thumbnail, forKey: url as NSURL, cost: image.bytesPerRow * image.height)
                }
                self.pending.removeValue(forKey: url)?.forEach { $0(thumbnail) }
            }
        }
    }
}

/// Thumbnail that forwards right-clicks to a context menu supplied by its owner.
private final class ThumbnailImageView: NSImageView {
    var contextMenuProvider: (() -> NSMenu)?

    override func menu(for event: NSEvent) -> NSMenu? {
        if let menu = contextMenuProvider?() { return menu }
        return super.menu(for: event)
    }
}

/// Shared target and menu builder for image right-click actions in the chat.
final class ImageContextMenuTarget: NSObject {
    let url: URL
    private let onView: (() -> Void)?
    private let onCopy: ((URL) -> Bool)?

    init(url: URL, onView: (() -> Void)? = nil, onCopy: ((URL) -> Bool)? = nil) {
        self.url = url
        self.onView = onView
        self.onCopy = onCopy
        super.init()
    }

    func menu() -> NSMenu {
        let menu = NSMenu()
        let copy = NSMenuItem(title: "复制图片", action: #selector(copyImage), keyEquivalent: "")
        copy.target = self
        menu.addItem(copy)
        let save = NSMenuItem(title: "另存为…", action: #selector(saveImageAs), keyEquivalent: "")
        save.target = self
        menu.addItem(save)
        if onView != nil {
            let view = NSMenuItem(title: "查看图片", action: #selector(viewImage), keyEquivalent: "")
            view.target = self
            menu.addItem(view)
        }
        let reveal = NSMenuItem(title: "在访达中显示", action: #selector(revealImage), keyEquivalent: "")
        reveal.target = self
        menu.addItem(reveal)
        return menu
    }

    @objc func copyImage() {
        if onCopy?(url) == true { return }
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        if let image = NSImage(contentsOf: url), pasteboard.writeObjects([image]) { return }
        if let data = try? Data(contentsOf: url) {
            pasteboard.setData(data, forType: .png)
        }
    }

    @objc func viewImage() { onView?() }

    @objc func revealImage() {
        NSWorkspace.shared.activateFileViewerSelecting([url])
    }

    @objc func saveImageAs() {
        let panel = NSSavePanel()
        panel.canCreateDirectories = true
        panel.nameFieldStringValue = url.lastPathComponent
        panel.begin { response in
            guard response == .OK, let target = panel.url, target != self.url else { return }
            do {
                if FileManager.default.fileExists(atPath: target.path) {
                    try FileManager.default.removeItem(at: target)
                }
                try FileManager.default.copyItem(at: self.url, to: target)
            } catch {
                let alert = NSAlert(error: error)
                alert.messageText = "保存图片失败"
                alert.runModal()
            }
        }
    }
}

private func addImageThumbnail(_ url: URL, to stack: NSStackView, target: AnyObject, action: Selector,
                               menuProvider: (() -> NSMenu)? = nil) {
    let thumbnailer = ImageThumbnails.shared
    func showMissingImage(in stack: NSStackView) {
        let missing = NSTextField(wrappingLabelWithString: "图片文件已失效，无法恢复原图：" + url.lastPathComponent)
        missing.textColor = .secondaryLabelColor
        missing.translatesAutoresizingMaskIntoConstraints = false
        stack.addArrangedSubview(missing)
        missing.widthAnchor.constraint(lessThanOrEqualToConstant: 360).isActive = true
        missing.widthAnchor.constraint(lessThanOrEqualTo: stack.widthAnchor).isActive = true
    }

    guard let size = thumbnailer.displaySize(for: url) else {
        showMissingImage(in: stack)
        return
    }

    let imageView = ThumbnailImageView()
    imageView.contextMenuProvider = menuProvider
    imageView.imageScaling = .scaleProportionallyUpOrDown
    imageView.imageFrameStyle = .none
    imageView.toolTip = url.path
    imageView.setAccessibilityLabel("图片：" + url.lastPathComponent)
    imageView.translatesAutoresizingMaskIntoConstraints = false
    imageView.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
    imageView.setContentCompressionResistancePriority(.defaultLow, for: .vertical)
    stack.addArrangedSubview(imageView)
    let preferredWidth = imageView.widthAnchor.constraint(equalToConstant: size.width)
    preferredWidth.priority = .defaultHigh
    NSLayoutConstraint.activate([
        preferredWidth,
        imageView.widthAnchor.constraint(lessThanOrEqualToConstant: size.width),
        imageView.widthAnchor.constraint(lessThanOrEqualTo: stack.widthAnchor),
        imageView.heightAnchor.constraint(equalTo: imageView.widthAnchor, multiplier: size.height / size.width)
    ])
    imageView.addGestureRecognizer(NSClickGestureRecognizer(target: target, action: action))
    thumbnailer.load(url, size: size) { [weak stack, weak imageView] image in
        guard let stack, let imageView else { return }
        if let image {
            imageView.image = image
        } else {
            imageView.removeFromSuperview()
            showMissingImage(in: stack)
        }
    }
}

final class AttachmentTextView: NSTextView {
    var pasteAttachment: ((NSPasteboard) -> Bool)?

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        if event.type == .keyDown,
           flags == .command,
           event.charactersIgnoringModifiers?.lowercased() == "v",
           pasteAttachment?(.general) == true {
            return true
        }
        return super.performKeyEquivalent(with: event)
    }

    override func paste(_ sender: Any?) {
        if pasteAttachment?(.general) == true { return }
        super.paste(sender)
    }
}

final class AttachmentDropBox: NSBox {
    var onDropFiles: (([URL]) -> Void)?
    private var dropActive = false

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        registerForDraggedTypes([.fileURL])
    }

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        guard !droppedFileURLs(sender.draggingPasteboard).isEmpty else { return [] }
        dropActive = true
        borderColor = .controlAccentColor
        return .copy
    }

    override func draggingExited(_ sender: NSDraggingInfo?) { restoreDropBorder() }

    override func prepareForDragOperation(_ sender: NSDraggingInfo) -> Bool {
        !droppedFileURLs(sender.draggingPasteboard).isEmpty
    }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        let urls = droppedFileURLs(sender.draggingPasteboard)
        restoreDropBorder()
        guard !urls.isEmpty else { return false }
        onDropFiles?(urls)
        return true
    }

    override func concludeDragOperation(_ sender: NSDraggingInfo?) { restoreDropBorder() }

    private func droppedFileURLs(_ pasteboard: NSPasteboard) -> [URL] {
        let objects = pasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) ?? []
        return objects.compactMap { object in
            guard let url = object as? NSURL, url.isFileURL else { return nil }
            return (url as URL).standardizedFileURL
        }
    }

    private func restoreDropBorder() {
        guard dropActive else { return }
        dropActive = false
        borderColor = NSColor(calibratedWhite: 0.22, alpha: 1)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
}

final class AttachmentCardView: NSBox {
    var onRemove: (() -> Void)?

    init(url: URL) {
        super.init(frame: .zero)
        titlePosition = .noTitle
        boxType = .custom
        borderType = .noBorder
        fillColor = DesktopTheme.surface
        cornerRadius = 7
        contentViewMargins = NSSize(width: 9, height: 7)
        translatesAutoresizingMaskIntoConstraints = false

        let icon = NSImageView()
        let type = try? url.resourceValues(forKeys: [.contentTypeKey]).contentType
        if type?.conforms(to: .image) == true, let image = NSImage(contentsOf: url) {
            icon.image = image
            icon.imageScaling = .scaleProportionallyUpOrDown
        } else {
            icon.image = NSWorkspace.shared.icon(forFile: url.path)
            icon.imageScaling = .scaleProportionallyUpOrDown
        }
        icon.translatesAutoresizingMaskIntoConstraints = false

        let name = RoundedLabel(url.lastPathComponent, color: .labelColor, size: 11, weight: .medium)
        name.maximumNumberOfLines = 1
        name.lineBreakMode = .byTruncatingMiddle
        name.toolTip = url.path
        name.translatesAutoresizingMaskIntoConstraints = false

        let remove = NSButton(title: "", target: self, action: #selector(removeCard))
        remove.image = NSImage(systemSymbolName: "xmark.circle.fill", accessibilityDescription: "移除附件")
        remove.imagePosition = .imageOnly
        remove.isBordered = false
        remove.contentTintColor = .secondaryLabelColor
        remove.toolTip = "移除 \(url.lastPathComponent)"
        remove.translatesAutoresizingMaskIntoConstraints = false

        contentView!.addSubview(icon)
        contentView!.addSubview(name)
        contentView!.addSubview(remove)
        NSLayoutConstraint.activate([
            widthAnchor.constraint(equalToConstant: 150),
            heightAnchor.constraint(equalToConstant: 76),
            icon.leadingAnchor.constraint(equalTo: contentView!.leadingAnchor),
            icon.topAnchor.constraint(equalTo: contentView!.topAnchor),
            icon.trailingAnchor.constraint(equalTo: contentView!.trailingAnchor),
            icon.heightAnchor.constraint(equalToConstant: 43),
            name.leadingAnchor.constraint(equalTo: contentView!.leadingAnchor),
            name.trailingAnchor.constraint(equalTo: contentView!.trailingAnchor),
            name.bottomAnchor.constraint(equalTo: contentView!.bottomAnchor),
            remove.trailingAnchor.constraint(equalTo: contentView!.trailingAnchor, constant: 4),
            remove.topAnchor.constraint(equalTo: contentView!.topAnchor, constant: -4),
            remove.widthAnchor.constraint(equalToConstant: 20),
            remove.heightAnchor.constraint(equalToConstant: 20)
        ])
    }

    @objc private func removeCard() { onRemove?() }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
}

final class FlippedDocumentView: NSView {
    override var isFlipped: Bool { true }
}

private final class ConversationScrollView: NSScrollView {
    private var scheduledScroll: DispatchWorkItem?

    override func scrollWheel(with event: NSEvent) {
        cancelScheduledScroll()
        super.scrollWheel(with: event)
    }

    @objc func cancelScheduledScroll() {
        scheduledScroll?.cancel()
        scheduledScroll = nil
    }

    func scheduleScroll(_ nextOrigin: @escaping (NSView, NSClipView) -> NSPoint?) {
        guard scheduledScroll == nil else { return }
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.scheduledScroll = nil
            self.superview?.layoutSubtreeIfNeeded()
            guard let document = self.documentView,
                  let origin = nextOrigin(document, self.contentView) else { return }
            self.contentView.scroll(to: origin)
            self.reflectScrolledClipView(self.contentView)
        }
        scheduledScroll = work
        RunLoop.main.perform(inModes: [.common]) {
            if !work.isCancelled { work.perform() }
        }
    }

    func preserveAnchor(in stack: NSStackView) {
        guard scheduledScroll == nil, let document = documentView else { return }
        let top = contentView.bounds.minY
        guard let row = stack.arrangedSubviews.first(where: {
            $0.convert($0.bounds, to: document).maxY > top
        }) else { return }
        let offset = top - row.convert(row.bounds, to: document).minY
        scheduleScroll { [weak row] document, clip in
            guard let row, row.superview != nil else { return nil }
            return NSPoint(x: clip.bounds.minX, y: row.convert(row.bounds, to: document).minY + offset)
        }
    }
}

private func stringValue(_ value: Any?) -> String? {
    if let value = value as? String { return value }
    if let value = value as? NSNumber { return value.stringValue }
    return nil
}

private func prettyJSON(_ value: Any?) -> String {
    guard let value,
          JSONSerialization.isValidJSONObject(value),
          let data = try? JSONSerialization.data(withJSONObject: value, options: [.prettyPrinted, .sortedKeys]),
          let text = String(data: data, encoding: .utf8) else {
        return String(describing: value ?? "")
    }
    return text
}

struct ContextWindowSettings: Codable, Equatable {
    static let defaults = ContextWindowSettings(modelContextWindow: 128_000,
                                                modelAutoCompactTokenLimit: 112_000,
                                                modelContextLimits: [:])
    static let maximumSupportedWindow = 2_000_000

    let modelContextWindow: Int
    let modelAutoCompactTokenLimit: Int
    let modelContextLimits: [String: Int]

    enum CodingKeys: String, CodingKey {
        case modelContextWindow = "model_context_window"
        case modelAutoCompactTokenLimit = "model_auto_compact_token_limit"
        case modelContextLimits = "model_context_limits"
    }

    init(modelContextWindow: Int, modelAutoCompactTokenLimit: Int, modelContextLimits: [String: Int] = [:]) {
        self.modelContextWindow = modelContextWindow
        self.modelAutoCompactTokenLimit = modelAutoCompactTokenLimit
        self.modelContextLimits = modelContextLimits
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        modelContextWindow = try container.decode(Int.self, forKey: .modelContextWindow)
        modelAutoCompactTokenLimit = try container.decode(Int.self, forKey: .modelAutoCompactTokenLimit)
        modelContextLimits = try container.decodeIfPresent([String: Int].self, forKey: .modelContextLimits) ?? [:]
    }

    func validate(for model: String) throws {
        guard (1_024...Self.maximumSupportedWindow).contains(modelContextWindow) else {
            throw NSError(domain: "筑手上下文配置", code: 1,
                          userInfo: [NSLocalizedDescriptionKey: "model_context_window 必须在 1024 到 2000000 之间"])
        }
        guard modelAutoCompactTokenLimit > 0,
              modelAutoCompactTokenLimit < modelContextWindow else {
            throw NSError(domain: "筑手上下文配置", code: 2,
                          userInfo: [NSLocalizedDescriptionKey: "model_auto_compact_token_limit 必须大于 0 且小于 model_context_window"])
        }
        if let modelLimit = modelContextLimits[model] {
            guard (1_024...Self.maximumSupportedWindow).contains(modelLimit),
                  modelContextWindow <= modelLimit,
                  modelAutoCompactTokenLimit < modelLimit else {
                throw NSError(domain: "筑手上下文配置", code: 3,
                              userInfo: [NSLocalizedDescriptionKey: "当前模型 \(model) 的上下文上限为 \(modelLimit)，配置窗口不能超过它，压缩阈值必须更小"])
            }
        }
    }
}

final class ContextWindowSettingsStore {
    private let fileURL: URL

    init(directory: URL) {
        fileURL = directory.appendingPathComponent("context-settings.json")
    }

    func read(for model: String) throws -> ContextWindowSettings {
        try FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(),
                                                withIntermediateDirectories: true)
        if !FileManager.default.fileExists(atPath: fileURL.path) {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            try encoder.encode(ContextWindowSettings.defaults).write(to: fileURL, options: .atomic)
        }
        let data = try Data(contentsOf: fileURL)
        let settings = try JSONDecoder().decode(ContextWindowSettings.self, from: data)
        try settings.validate(for: model)
        return settings
    }
}

// MARK: - Local API settings

final class LocalAPISettingsStore {
    struct Settings: Codable {
        let apiOrigin: String
        let apiKey: String
    }

    private let fileURL: URL

    init(directory: URL? = nil) {
        let root = directory ?? ((try? FileManager.default.url(for: .applicationSupportDirectory,
                                                                in: .userDomainMask,
                                                                appropriateFor: nil,
                                                                create: true))
            ?? FileManager.default.temporaryDirectory)
            .appendingPathComponent("CodexGLM", isDirectory: true)
        fileURL = root.appendingPathComponent("api-settings.plist")
    }

    func read() -> Settings? {
        guard let data = try? Data(contentsOf: fileURL),
              let settings = try? PropertyListDecoder().decode(Settings.self, from: data),
              !settings.apiKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        return settings
    }

    @discardableResult
    func save(apiOrigin: String, apiKey: String) -> Bool {
        do {
            try FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(),
                                                    withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
            let encoder = PropertyListEncoder()
            encoder.outputFormat = .binary
            let data = try encoder.encode(Settings(apiOrigin: apiOrigin, apiKey: apiKey))
            try data.write(to: fileURL, options: .atomic)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: fileURL.path)
            return true
        } catch {
            return false
        }
    }
}

// MARK: - App Server JSONL client

protocol AppServerClientDelegate: AnyObject {
    func appServerDidStart()
    func appServerDidStop(_ reason: String)
    func appServerDidCreateThread(_ threadID: String)
    func appServerDidUpdateHistory(_ threads: [JSON])
    func appServerDidResumeThread(_ threadID: String, thread: JSON)
    func appServerDidDeleteThread(_ threadID: String, error: String?)
    func appServerDidBeginTurn()
    func appServerDidCompleteTurn(_ status: String)
    func appServerDidUpdateConnection(_ message: String)
    func appServerDidStartAgentMessage()
    func appServerDidReceiveAgentDelta(_ delta: String)
    func appServerDidReceiveReasoningSummary(_ delta: String)
    func appServerDidReceiveActivity(_ title: String, detail: String?, isError: Bool)
    func appServerDidUpdateCommand(itemID: String, command: String, output: String, completed: Bool)
    func appServerDidGenerateImage(_ url: URL)
    func appServerDidReceiveServerRequest(id: Any, method: String, params: JSON)
}

// MARK: - ToAPIs image generation

private let imageAspectRatios = ["1:1", "1:4", "4:1", "1:8", "8:1", "2:3", "3:2", "3:4", "4:3", "4:5", "5:4", "9:16", "16:9", "21:9"]
private func closestImageRatio(_ width: Double, _ height: Double) -> String {
    imageAspectRatios.min { a, b in
        func distance(_ value: String) -> Double {
            let parts = value.split(separator: ":").compactMap { Double($0) }
            return abs(log((width / height) / (parts[0] / parts[1])))
        }
        return distance(a) < distance(b)
    } ?? "1:1"
}

// Separate image credentials use the same owner-only store as chat API settings.
private func imageProviderStore() -> LocalAPISettingsStore {
    let root = FileManager.default.urls(for: .applicationSupportDirectory,in: .userDomainMask)[0]
        .appendingPathComponent("CodexGLM/ImageAPI",isDirectory: true)
    return LocalAPISettingsStore(directory: root)
}
private func imageProviderKey(fallback: String) -> String {
    imageProviderStore().read()?.apiKey ?? fallback
}
final class ImageGenerationService {
    private let session: URLSession
    init(session: URLSession = .shared) { self.session = session }
    struct ImageError: LocalizedError {
        let message: String
        init(_ message: String) { self.message = message }
        var errorDescription: String? { message }
    }
    func generate(arguments: JSON, apiKey: String, apiOrigin: String, outputRoot: URL,
                  progress: @escaping (String, String?) -> Void,
                  completion: @escaping (Result<[URL], Error>) -> Void) {
        let reportProgress = progress, deliverResult = completion
        let progress: (String, String?) -> Void = { title, detail in DispatchQueue.main.async { reportProgress(title, detail) } }
        let completion: (Result<[URL], Error>) -> Void = { result in DispatchQueue.main.async { deliverResult(result) } }
        var arguments = arguments
        if let prompt = arguments["prompt"] as? String, let data = prompt.data(using: .utf8),
           let envelope = try? JSONSerialization.jsonObject(with: data) as? JSON,
           envelope["prompt"] is String, envelope["image_paths"] is [String] {
            arguments.merge(envelope) { _, new in new }
        }
        Task {
            do {
                let key = imageProviderKey(fallback: apiKey)
                guard !key.isEmpty else { throw ImageError("请在 ImageAPI/api-settings.plist 中填写 apiKey") }
                let prompt = (arguments["prompt"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                guard !prompt.isEmpty else { throw ImageError("请填写图片描述") }
                let inputDirectory = FileManager.default.temporaryDirectory.appendingPathComponent("zhushou-image-" + UUID().uuidString)
                defer { try? FileManager.default.removeItem(at: inputDirectory) }
                let prepared = try normalizeInputs(arguments["image_paths"] as? [String] ?? [], maskPath: arguments["mask_path"] as? String, directory: inputDirectory)
                let paths = prepared.0
                var references = arguments["image_urls"] as? [String] ?? []
                let maskPath = prepared.1
                let maskRemote = arguments["mask_url"] as? String
                guard references.count + paths.count <= ((maskPath != nil || maskRemote != nil) ? 13 : 14) else {
                    throw ImageError("参考图最多 14 张；局部修改最多 13 张")
                }
                let endpoint = URL(string: defaultAPIOrigin)!.appendingPathComponent("v1/images/generations")
                var size = arguments["size"] as? String ?? "auto"
                if !imageAspectRatios.contains(size) { size = "auto" }
                if size == "auto", let path = paths.first,
                   let source = CGImageSourceCreateWithURL(URL(fileURLWithPath: path) as CFURL, nil),
                   let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
                   let width = properties[kCGImagePropertyPixelWidth] as? Double,
                   let height = properties[kCGImagePropertyPixelHeight] as? Double {
                    let rotated = (5...8).contains(properties[kCGImagePropertyOrientation] as? Int ?? 1)
                    size = closestImageRatio(rotated ? height : width, rotated ? width : height)
                }
                for path in paths {
                    progress("正在上传参考图", URL(fileURLWithPath: path).lastPathComponent)
                    references.append(try await upload(URL(fileURLWithPath: path), key: key))
                }
                let quality = (arguments["quality"] as? String ?? arguments["resolution"] as? String ?? "1K").uppercased()
                guard ["1K", "2K", "4K", "8K"].contains(quality) else { throw ImageError("清晰度需为1K、2K、4K或8K") }
                var body: JSON = ["model": "gemini-nano-banana-3-official", "prompt": prompt,
                    "quality": quality, "size": size, "n": 1]
                if !references.isEmpty { body["image_urls"] = references }
                if let maskPath { body["mask_url"] = try await upload(URL(fileURLWithPath: maskPath), key: key) }
                else if let maskRemote { body["mask_url"] = maskRemote }
                if body["mask_url"] != nil && references.isEmpty { throw ImageError("局部修改需要原图") }
                if let background = arguments["background"] as? String, ["transparent", "opaque", "auto"].contains(background) { body["background"] = background }
                progress("正在提交生图任务", "Gemini Nano Banana 3 · \(size) · \(body["quality"]!)")
                let submitted = try await request(endpoint, key: key, body: body)
                guard let id = submitted["id"] as? String else { throw ImageError("接口未返回任务 ID") }
                let deadline = Date().addingTimeInterval(600)
                var result = submitted
                while Date() < deadline {
                    let status = result["status"] as? String ?? "queued"
                    if status == "completed" { break }
                    if ["failed", "cancelled"].contains(status) {
                        throw ImageError((result["error"] as? JSON)?["message"] as? String ?? "生图任务失败")
                    }
                    progress("图片正在生成", "进度：\(result["progress"] ?? 0)%")
                    try await Task.sleep(nanoseconds: UInt64(Double.random(in: 5...7) * 1_000_000_000))
                    result = try await request(endpoint.appendingPathComponent(id), key: key)
                }
                guard result["status"] as? String == "completed" else { throw ImageError("等待超过 10 分钟，任务 ID：\(id)，请稍后查询，避免重复提交") }
                let data = (result["result"] as? JSON)?["data"] as? [JSON] ?? []
                var files: [URL] = []
                let directory = outputRoot.appendingPathComponent(".codex-glm/generated-images")
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                for entry in data {
                    guard let address = entry["url"] as? String, let url = URL(string: address),
                          ["http", "https"].contains(url.scheme?.lowercased() ?? "") else { continue }
                    let (bytes, response) = try await session.data(from: url)
                    guard let response = response as? HTTPURLResponse, (200..<300).contains(response.statusCode),
                          CGImageSourceCreateWithData(bytes as CFData, nil) != nil else { throw ImageError("生成结果下载失败或不是有效图片") }
                    let ext = response.mimeType == "image/jpeg" ? "jpg" : response.mimeType == "image/webp" ? "webp" : "png"
                    let file = directory.appendingPathComponent("image-\(UUID().uuidString).\(ext)")
                    try bytes.write(to: file, options: .atomic); files.append(file)
                }
                guard !files.isEmpty else { throw ImageError("任务完成但没有返回有效图片") }
                completion(.success(files))
            } catch { completion(.failure(error)) }
        }
    }
    private func request(_ url: URL, key: String, body: JSON? = nil) async throws -> JSON {
        var req = URLRequest(url: url); req.timeoutInterval = 90
        req.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        if let body { req.httpMethod = "POST"; req.setValue("application/json", forHTTPHeaderField: "Content-Type"); req.httpBody = try JSONSerialization.data(withJSONObject: body) }
        for attempt in 0..<5 {
            let (data, response) = try await session.data(for: req)
            let http = response as? HTTPURLResponse
            if http?.statusCode == 429, attempt < 4 {
                let delay = min(60, max(5, Double(http?.value(forHTTPHeaderField: "Retry-After") ?? "") ?? 10))
                try await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000)); continue
            }
            return try decode(data, response)
        }
        throw ImageError("图片接口繁忙，请稍后重试")
    }
    private func decode(_ data: Data, _ response: URLResponse) throws -> JSON {
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard let json = try? JSONSerialization.jsonObject(with: data) as? JSON else { throw ImageError("图片接口响应无效（HTTP \(status)）") }
        guard (200..<300).contains(status) else { throw ImageError((json["error"] as? JSON)?["message"] as? String ?? json["message"] as? String ?? "图片接口 HTTP \(status)") }
        return json
    }
    private func normalizeInputs(_ paths: [String], maskPath: String?, directory: URL) throws -> ([String], String?) {
        guard paths.count <= (maskPath == nil ? 14 : 13) else { throw ImageError("参考图过多") }
        func read(_ path: String) throws -> CGImage {
            guard let source = CGImageSourceCreateWithURL(URL(fileURLWithPath: path) as CFURL, nil),
                  let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [kCGImageSourceCreateThumbnailFromImageAlways: true,
                    kCGImageSourceCreateThumbnailWithTransform: true, kCGImageSourceThumbnailMaxPixelSize: 16384] as CFDictionary) else {
                throw ImageError("无法读取参考图：" + URL(fileURLWithPath: path).lastPathComponent)
            }
            return image
        }
        var mask: CGImage?
        if let maskPath {
            guard let source = CGImageSourceCreateWithURL(URL(fileURLWithPath: maskPath) as CFURL, nil),
                  CGImageSourceGetType(source) as String? == UTType.png.identifier else { throw ImageError("遮罩必须为 PNG") }
            mask = try read(maskPath)
            guard !paths.isEmpty else { throw ImageError("本地遮罩编辑需要本地原图") }
        }
        try FileManager.default.createDirectory(at: directory,withIntermediateDirectories: true)
        func write(_ image: CGImage, width: Int, height: Int, binary: Bool, name: String) throws -> String {
            let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil,pixelsWide: width,pixelsHigh: height,bitsPerSample: 8,samplesPerPixel: 4,hasAlpha: true,isPlanar: false,colorSpaceName: .deviceRGB,bytesPerRow: 0,bitsPerPixel: 0)!
            let ctx = NSGraphicsContext(bitmapImageRep: bitmap)!.cgContext
            ctx.interpolationQuality = binary ? .none : .high
            ctx.draw(image,in: CGRect(x: 0,y: 0,width: width,height: height))
            if binary {
                var white = false
                for y in 0..<height { for x in 0..<width {
                    let pixel = bitmap.bitmapData!.advanced(by: y * bitmap.bytesPerRow + x * 4)
                    let value: UInt8 = (Int(pixel[0]) + Int(pixel[1]) + Int(pixel[2])) / 3 > 127 ? 255 : 0
                    pixel[0] = value; pixel[1] = value; pixel[2] = value; pixel[3] = 255
                    if value == 255 { white = true }
                } }
                guard white else { throw ImageError("遮罩为空，请先标注修改区域") }
            }
            let file = directory.appendingPathComponent(name + ".png")
            guard let data = bitmap.representation(using: .png,properties: [:]),data.count <= 20*1024*1024 else { throw ImageError("单张参考图不能超过20 MB") }
            try data.write(to: file); return file.path
        }
        var normalized: [String] = [], savedMask: String?
        for (index,path) in paths.enumerated() {
            let image = try read(path)
            var width = image.width, height = image.height
            if index == 0, let mask {
                guard image.width == mask.width && image.height == mask.height else { throw ImageError("遮罩与方向校正后的原图尺寸不一致") }
                let ratio = Double(width)/Double(height)
                guard ratio >= 0.125,ratio <= 8 else { throw ImageError("原图比例需在1:8到8:1之间") }
                let area = Double(width)*Double(height), scale = sqrt(min(2048*2048,max(512*512,area))/area)
                width = max(1,Int(Double(width)*scale)); height = max(1,Int(Double(height)*scale))
                savedMask = try write(mask,width: width,height: height,binary: true,name: "mask")
            }
            normalized.append(try write(image,width: width,height: height,binary: false,name: "reference-\(index)"))
        }
        return (normalized,savedMask)
    }
    private func upload(_ file: URL, key: String) async throws -> String {
        let bytes = try Data(contentsOf: file)
        guard bytes.count <= 20 * 1024 * 1024 else { throw ImageError("单张参考图不能超过 20 MB") }
        let boundary = UUID().uuidString
        let mime = file.pathExtension.lowercased() == "png" ? "image/png" : file.pathExtension.lowercased() == "webp" ? "image/webp" : "image/jpeg"
        var body = Data("--\(boundary)\r\nContent-Disposition: form-data; name=\"file\"; filename=\"image.\(file.pathExtension)\"\r\nContent-Type: \(mime)\r\n\r\n".utf8)
        body.append(bytes); body.append(Data("\r\n--\(boundary)--\r\n".utf8))
        var req = URLRequest(url: URL(string: defaultAPIOrigin + "/v1/uploads/images")!)
        req.httpMethod = "POST"; req.timeoutInterval = 90; req.httpBody = body
        req.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        req.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
        let (data, response) = try await session.data(for: req)
        let json = try decode(data, response)
        guard let url = json["url"] as? String ?? (json["data"] as? JSON)?["url"] as? String,
              let parsed = URL(string: url), ["https", "http"].contains(parsed.scheme ?? "") else { throw ImageError("上传接口未返回图片 URL") }
        return url
    }
}

// Shared question format for the native request and the default-mode dynamic tool.
private let userQuestionInstructions = "当缺少会显著影响结果的信息、偏好或范围且无法从上下文推断时，优先调用 ask_user 工具向用户提问；如果没有该工具而提供了 request_user_input，则使用后者。每次 1 到 3 个简短问题，尽量给出 2 到 3 个清晰选项，并允许自由输入。常规实现细节自行决定，不要反复询问已回答的问题。收到回答后继续原任务；跳过表示用户未提供答案，不代表批准或同意。"
private let desktopAgentInstructions = userQuestionInstructions + "\n" + """
内置生图 skill：当用户要求生成、绘制、创作或修改图片时，调用 generate_image 工具。使用 Gemini Nano Banana 3 Official，图生图必须通过 image_paths 传入附件或原图的绝对路径（最多14张），局部编辑传入同尺寸的黑白 PNG mask_path，白色修改黑色保留。默认 quality=1K，size=auto 自动匹配原图最接近比例；用户明确指定时遵循其要求。若旧会话工具schema没有image_paths等参数，把完整参数JSON编码成prompt字符串，客户端会解析。工具会将成品保存到当前工作区并返回绝对路径。不要用代码或 SVG 替代用户明确要求的图片生成。
用户可以通过附件发送本地文件或文件夹。图片和音频会作为专用输入提供；其他附件会以 mention 提供名称和绝对路径。需要了解附件内容时，主动使用可用文件或命令工具读取该路径，路径可能包含空格或中文。对于 PDF、Office、CAD、视频、压缩包等格式，先检查文件类型并尝试本机可用解析工具；没有解析能力时明确说明具体限制，不要只根据文件名猜测内容，也不要声称没有收到附件。
当用户消息包含“[筑手附件上下文]”时，表示桌面端已经确认其中列出的本地路径存在且可读。必须先使用文件或命令工具检查这些绝对路径，再判断格式解析能力；不得在未检查路径前声称没有收到文件或要求用户重新上传。

"""
private let userQuestionTool: JSON = [
    "type": "function", "name": "ask_user",
    "description": "在执行任务途中向用户提出 1 到 3 个问题，可提供选项。等待用户回答后继续任务。",
    "inputSchema": ["type": "object", "properties": [
        "questions": ["type": "array", "minItems": 1, "maxItems": 3,
            "items": ["type": "object", "properties": [
                "id": ["type": "string"], "header": ["type": "string"],
                "question": ["type": "string"],
                "options": ["type": "array", "maxItems": 4, "items": [
                    "type": "object", "properties": ["label": ["type": "string"], "description": ["type": "string"]],
                    "required": ["label"], "additionalProperties": false
                ]]
            ], "required": ["id", "question"], "additionalProperties": false]
        ]
    ], "required": ["questions"], "additionalProperties": false]
]

private func validUserQuestions(_ params: JSON) -> [JSON]? {
    guard let questions = params["questions"] as? [JSON], (1...3).contains(questions.count) else { return nil }
    var ids = Set<String>()
    for question in questions {
        guard let id = question["id"] as? String, !id.isEmpty, ids.insert(id).inserted,
              let text = question["question"] as? String, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
    }
    return questions
}

final class AppServerClient {
    private enum StreamDeltaKind {
        case agentStart
        case agent
        case reasoning
    }

    private struct StreamDeltaBatch {
        let kind: StreamDeltaKind
        var chunks: [String]
    }

    weak var delegate: AppServerClientDelegate?

    private let sendQueue = DispatchQueue(label: "cn.codexglm.app-server-send")
    private let imageGenerator = ImageGenerationService()
    private var process: Process?
    private var input: Pipe?
    private var output: Pipe?
    private var buffer = Data()
    private var pendingStreamDeltas: [StreamDeltaBatch] = []
    private var streamDeltaFlushWork: DispatchWorkItem?
    private let streamDeltaFlushInterval: TimeInterval = 0.05
    private var nextID = 1
    private var initializeID: Int?
    private var threadStartID: Int?
    private var threadListID: Int?
    private var threadResumeID: Int?
    private var threadReadID: Int?
    private var pendingResumedThread: JSON?
    private var threadRollbackID: Int?
    private var threadRollbackCompletion: ((Result<JSON, Error>) -> Void)?
    private var threadRevertID: Int?
    private var threadRevertCompletion: ((Result<JSON, Error>) -> Void)?
    private var threadMutationWatchdog: DispatchWorkItem?
    private let threadMutationTimeout: TimeInterval = 10
    private var threadDeleteID: Int?
    private var threadDeleteThreadID: String?
    private var threadID: String?
    var activeThreadID: String? { threadID }
    private var resumeAfterStartID: String?
    private var activeTurnID: String?
    private var lastCompletedTurnID: String?
    private var turnStartID: Int?
    private var turnInProgress = false
    private(set) var completedTurnDuration: TimeInterval?
    private var retryCount = 0
    private let maximumRetries = 5
    private let agentWatchdogSeconds: TimeInterval = 300
    private var closedTurnIDs = Set<String>()
    private var blockingItems = Set<String>()
    private var commandDetails: [String: (command: String, output: String)] = [:]
    private var pendingCommandUpdates = Set<String>()
    private var commandFlushWork: DispatchWorkItem?
    private var activeCommandItemID: String?
    private var pendingServerRequests = Set<String>()
    private var pendingUserQuestions: [String: Bool] = [:]
    private var stopStatus: String?
    private var watchdog: DispatchWorkItem?
    private var watchdogToken = UUID()
    private var workspace = ""
    private var apiKey = ""
    private var apiOrigin = defaultAPIOrigin
    private var model = defaultModel
    private var reasoningEffort = defaultReasoningEffort
    #if CONNECTION_TESTS
    var testResponses: [JSON] = []
    var testReady = false
    var testDeliverServerRequestsSynchronously = false
    var testRequests: [(method: String, params: JSON)] = []
    #endif
    var canSendTurn: Bool {
        #if CONNECTION_TESTS
        if testReady { return threadID != nil }
        #endif
        return process?.isRunning == true && threadID != nil
    }
    var canSteerTurn: Bool { process?.isRunning == true && turnInProgress && activeTurnID != nil }
    fileprivate var executionMode: ExecutionMode = .ask
    private var appServerURL: URL? {
        Bundle.main.url(forResource: "codex-app-server", withExtension: nil)
            ?? Bundle.main.bundleURL.appendingPathComponent("Contents/Resources/codex-app-server")
    }

    func start(workspace: String, apiKey: String, apiOrigin: String, model: String, reasoningEffort: String = defaultReasoningEffort, resuming: String? = nil) {
        stop()
        resumeAfterStartID = resuming
        self.workspace = workspace
        self.apiKey = apiKey
        self.apiOrigin = apiOrigin
        self.model = model
        self.reasoningEffort = reasoningEffort

        do {
            let home = try makeCodexHome(model: model, apiOrigin: apiOrigin)
            guard let executable = appServerURL else {
                emitActivity("找不到内置 App Server", detail: "应用资源中没有 codex-app-server", error: true)
                return
            }

            let process = Process()
            let input = Pipe()
            let output = Pipe()
            process.executableURL = executable
            process.arguments = ["app-server", "--stdio"]
            var environment = ProcessInfo.processInfo.environment
            environment["CODEX_HOME"] = home.path
            environment["TOAPIS_TOKEN"] = apiKey
            environment["NO_COLOR"] = "1"
            process.environment = environment
            process.standardInput = input
            process.standardOutput = output
            process.standardError = FileHandle.standardError

            output.fileHandleForReading.readabilityHandler = { [weak self] handle in
                let data = handle.availableData
                guard !data.isEmpty else { return }
                DispatchQueue.main.async { [weak self, weak process] in
                    guard let self, let process, self.process === process else { return }
                    self.consume(data)
                }
            }
            process.terminationHandler = { [weak self] process in
                output.fileHandleForReading.readabilityHandler = nil
                let reason = "App Server 已停止（退出码 \(process.terminationStatus)）"
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.process === process else { return }
                    self.finishTurn("failed", message: "连接进程意外退出，当前任务已结束。可从历史会话重新连接。")
                    self.stop()
                    self.emitStop(reason)
                }
            }
            try process.run()
            self.process = process
            self.input = input
            self.output = output

            initializeID = sendRequest(method: "initialize", params: [
                "clientInfo": [
                    "name": "codex_glm_desktop",
                    "title": "筑手",
                    "version": "0.3.2"
                ],
                "capabilities": ["experimentalApi": true]
            ])
        } catch {
            emitActivity("App Server 启动失败", detail: error.localizedDescription, error: true)
        }
    }

    func stop() {
        flushStreamDeltas()
        flushCommandUpdates()
        cancelWatchdog()
        cancelThreadMutationWatchdog()
        turnInProgress = false
        turnStartID = nil
        retryCount = 0
        stopStatus = nil
        blockingItems.removeAll()
        commandDetails.removeAll()
        activeCommandItemID = nil
        pendingServerRequests.removeAll()
        pendingUserQuestions.removeAll()
        closedTurnIDs.removeAll()
        if let process, process.isRunning {
            process.terminationHandler = nil
            process.terminate()
        }
        input?.fileHandleForWriting.closeFile()
        output?.fileHandleForReading.readabilityHandler = nil
        process = nil
        input = nil
        output = nil
        buffer.removeAll()
        if let completion = threadRollbackCompletion {
            threadRollbackCompletion = nil
            completion(.failure(NSError(domain: "筑手", code: -1,
                                        userInfo: [NSLocalizedDescriptionKey: "连接已停止，无法重新提交"])))
        }
        if let completion = threadRevertCompletion {
            threadRevertCompletion = nil
            completion(.failure(NSError(domain: "筑手", code: -1,
                                        userInfo: [NSLocalizedDescriptionKey: "连接已停止，无法重新提交"])))
        }
        threadRollbackID = nil
        threadRevertID = nil
        threadID = nil
        activeTurnID = nil
        lastCompletedTurnID = nil
    }

    func sendTurn(_ items: [JSON], model: String) {
        guard !items.isEmpty else { return }
        startTurn(items, model: model)
    }

    func continueTurn(model: String) {
        // Empty input starts inference from the saved context without a user message.
        startTurn([], model: model)
    }

    private func startTurn(_ items: [JSON], model: String) {
        guard let threadID else {
            emitActivity("还没有准备好会话", detail: "请等待 App Server 上线", error: true)
            return
        }
        guard !turnInProgress else { return }
        self.model = model
        turnInProgress = true
        completedTurnDuration = nil
        retryCount = 0
        stopStatus = nil
        activeTurnID = nil
        blockingItems.removeAll()
        pendingServerRequests.removeAll()
        pendingUserQuestions.removeAll()
        emitBeginTurn()
        armWatchdog(seconds: agentWatchdogSeconds)
        turnStartID = sendRequest(method: "turn/start", params: [
            "threadId": threadID,
            "model": model,
            "effort": reasoningEffort,
            "approvalPolicy": executionMode.approvalPolicy,
            "sandboxPolicy": executionMode.sandboxPolicy(workspace: workspace),
            "input": items
        ])
    }

    func rollbackLastTurn(completion: @escaping (Result<JSON, Error>) -> Void) {
        #if CONNECTION_TESTS
        let isConnected = testReady || process?.isRunning == true
        #else
        let isConnected = process?.isRunning == true
        #endif
        guard let threadID, isConnected, !turnInProgress,
              threadRollbackID == nil, threadRevertID == nil else {
            completion(.failure(NSError(domain: "筑手", code: -2,
                                        userInfo: [NSLocalizedDescriptionKey: "当前会话暂时不能重新提交"])))
            return
        }
        if let lastCompletedTurnID {
            threadRevertCompletion = completion
            threadRevertID = sendRequest(method: "thread/revert", params: [
                "threadId": threadID,
                "beforeTurnId": lastCompletedTurnID
            ])
        } else {
            threadRollbackCompletion = completion
            threadRollbackID = sendRequest(method: "thread/rollback", params: [
                "threadId": threadID,
                "numTurns": 1
            ])
        }
        armThreadMutationWatchdog()
    }

    private func armThreadMutationWatchdog() {
        cancelThreadMutationWatchdog()
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.threadRollbackID != nil || self.threadRevertID != nil else { return }
            self.threadMutationWatchdog = nil
            self.threadRollbackID = nil
            self.threadRevertID = nil
            let completion = self.threadRollbackCompletion ?? self.threadRevertCompletion
            self.threadRollbackCompletion = nil
            self.threadRevertCompletion = nil
            completion?(.failure(NSError(domain: "筑手", code: -5,
                                         userInfo: [NSLocalizedDescriptionKey: "重新提交请求超时，连接没有响应。请检查 API 配置后重试。"])))
        }
        threadMutationWatchdog = work
        DispatchQueue.main.asyncAfter(deadline: .now() + threadMutationTimeout, execute: work)
    }

    private func cancelThreadMutationWatchdog() {
        threadMutationWatchdog?.cancel()
        threadMutationWatchdog = nil
    }

    func steerTurn(_ items: [JSON]) {
        guard let threadID, let activeTurnID, !items.isEmpty else {
            emitActivity("暂时无法调整方向", detail: "当前没有可调整的进行中任务", error: true)
            return
        }
        _ = sendRequest(method: "turn/steer", params: [
            "threadId": threadID,
            "expectedTurnId": activeTurnID,
            "input": items
        ])
        emitActivity("已调整方向", detail: "新要求已发送给当前 Agent", error: false)
    }

    func interruptTurn() {
        guard turnInProgress else { return }
        let resumeID = threadID
        let oldProcess = process
        if let threadID, let activeTurnID {
            _ = sendRequest(method: "turn/interrupt", params: ["threadId": threadID, "turnId": activeTurnID])
        }

        // Stopping is immediate from the user's perspective. The old app-server
        // is replaced so a disconnected stream or stuck tool cannot keep this
        // thread in a phantom running state.
        // Do not allow a quick Continue click to send to the outgoing server.
        threadID = nil
        finishTurn("interrupted")
        guard let oldProcess else { return }

        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { [weak self, weak oldProcess] in
            guard let self, let oldProcess, self.process === oldProcess else { return }
            oldProcess.terminationHandler = nil
            self.output?.fileHandleForReading.readabilityHandler = nil
            self.input?.fileHandleForWriting.closeFile()
            self.process = nil
            self.input = nil
            self.output = nil
            self.buffer.removeAll()
            self.threadID = nil
            self.activeTurnID = nil

            let workspace = self.workspace
            let apiKey = self.apiKey
            let apiOrigin = self.apiOrigin
            let model = self.model
            DispatchQueue.global(qos: .userInitiated).async {
                if oldProcess.isRunning { oldProcess.terminate() }
                let deadline = Date().addingTimeInterval(0.8)
                while oldProcess.isRunning && Date() < deadline {
                    Thread.sleep(forTimeInterval: 0.02)
                }
                if oldProcess.isRunning { Darwin.kill(oldProcess.processIdentifier, SIGKILL) }
                oldProcess.waitUntilExit()
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.process == nil else { return }
                    self.start(workspace: workspace,
                               apiKey: apiKey,
                               apiOrigin: apiOrigin,
                               model: model,
                               resuming: resumeID)
                    self.emitActivity("Agent 已重启", detail: "已停止旧任务，正在恢复当前会话", error: false)
                }
            }
        }
    }

    private func cancelWatchdog() {
        watchdog?.cancel()
        watchdog = nil
        watchdogToken = UUID()
    }

    private func armWatchdog(seconds: TimeInterval) {
        cancelWatchdog()
        guard turnInProgress else { return }
        let token = watchdogToken
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.turnInProgress, self.watchdogToken == token else { return }
            if let status = self.stopStatus {
                // The engine did not acknowledge cancellation. Disconnect it so
                // a new task cannot overlap an orphaned model request.
                self.finishTurn(status, message: "连接进程未响应停止请求，已断开。请点击历史会话重新连接后继续。")
                self.stop()
                self.emitStop("连接超时，已断开")
            } else {
                self.requestTurnStop(status: "failed", message: "模型连接长时间没有响应，本轮已超时。已有消息和文件修改会保留。")
            }
        }
        watchdog = work
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds, execute: work)
    }

    private func requestTurnStop(status: String, message: String? = nil) {
        guard turnInProgress, stopStatus == nil else { return }
        stopStatus = status
        if let message { emitActivity("连接失败", detail: message, error: true) }
        emitConnection("正在结束任务")
        sendTurnInterruptIfReady()
        armWatchdog(seconds: 10)
    }

    private func sendTurnInterruptIfReady() {
        guard let threadID, let activeTurnID, stopStatus != nil else { return }
        _ = sendRequest(method: "turn/interrupt", params: ["threadId": threadID, "turnId": activeTurnID])
    }

    private func finishTurn(_ status: String, message: String? = nil) {
        guard turnInProgress else { return }
        flushStreamDeltas()
        flushCommandUpdates()
        if let activeTurnID {
            closedTurnIDs.insert(activeTurnID)
            if status != "interrupted" {
                lastCompletedTurnID = activeTurnID
            }
        }
        cancelWatchdog()
        turnInProgress = false
        turnStartID = nil
        activeTurnID = nil
        retryCount = 0
        stopStatus = nil
        blockingItems.removeAll()
        pendingServerRequests.removeAll()
        pendingUserQuestions.removeAll()
        emitComplete(status)
        if let message { emitActivity("任务已结束", detail: message, error: status == "failed") }
    }

    private func noteModelProgress() {
        guard turnInProgress, stopStatus == nil else { return }
        if retryCount > 0 {
            retryCount = 0
            emitConnection("执行中")
            emitActivity("连接已恢复", detail: "正在继续当前任务", error: false)
        }
        updateModelWatchdog()
    }

    private func updateModelWatchdog() {
        guard turnInProgress, stopStatus == nil else { return }
        if blockingItems.isEmpty && pendingServerRequests.isEmpty {
            armWatchdog(seconds: agentWatchdogSeconds)
        } else {
            cancelWatchdog()
        }
    }

    private func errorDetail(_ error: JSON) -> String {
        [stringValue(error["message"]), stringValue(error["additionalDetails"])]
            .compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: "\n")
    }

    func selectModel(_ model: String) {
        self.model = model
    }

    func selectReasoningEffort(_ effort: String) {
        reasoningEffort = effort
    }

    func respond(to requestID: Any, method: String, approved: Bool, forSession: Bool = false) {
        let decision: String
        if method == "execCommandApproval" || method == "applyPatchApproval" {
            decision = approved ? (forSession ? "approved_for_session" : "approved") : "abort"
        } else {
            decision = approved ? (forSession ? "acceptForSession" : "accept") : "cancel"
        }
        sendResponse(id: requestID, result: ["decision": decision])
    }

    func respondToPermissions(_ requestID: Any, requested: JSON?, approved: Bool) {
        let result: JSON = [
            "permissions": approved ? (requested ?? [:]) : [:],
            "scope": "turn"
        ]
        sendResponse(id: requestID, result: result)
    }

    @discardableResult
    func respondToUserInput(_ requestID: Any, answers: JSON) -> Bool {
        let key = stringValue(requestID) ?? ""
        guard let dynamic = pendingUserQuestions[key] else { return false }
        let queued: Bool
        if dynamic {
            let text = prettyJSON(["answers": answers])
            queued = sendResponse(id: requestID, result: ["success": true, "contentItems": [["type": "inputText", "text": text]]])
        } else {
            queued = sendResponse(id: requestID, result: ["answers": answers])
        }
        if queued { pendingUserQuestions.removeValue(forKey: key) }
        return queued
    }

    private func requestUserQuestions(id: Any, params: JSON, dynamic: Bool) {
        guard validUserQuestions(params) != nil else {
            sendResponse(id: id, result: dynamic
                ? ["success": false, "contentItems": [["type": "inputText", "text": "问题格式无效：提供 1 到 3 个具有唯一 id 和 question 的问题。"]]]
                : ["answers": [:]])
            return
        }
        pendingUserQuestions[stringValue(id) ?? ""] = dynamic
        emitServerRequest(id: id, method: "local/userQuestions", params: params)
    }

    private func makeCodexHome(model: String, apiOrigin: String) throws -> URL {
        let base = try FileManager.default.url(for: .applicationSupportDirectory,
                                               in: .userDomainMask,
                                               appropriateFor: nil,
                                               create: true)
        let home = base.appendingPathComponent("CodexGLM", isDirectory: true)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        let skill = home.appendingPathComponent("skills/zhushou-image")
        try FileManager.default.createDirectory(at: skill,withIntermediateDirectories: true)
        let skillText = "---\nname: zhushou-image\ndescription: Gemini Nano Banana 3 文生图、图生图与遮罩局部编辑。\n---\n\n# 筑手生图\n\n" + desktopAgentInstructions.components(separatedBy: "\n").first(where: { $0.contains("内置生图 skill") })! + "\n\n接口：POST https://toapis.cn/v1/images/generations，模型 gemini-nano-banana-3-official。使用内置 generate_image 工具处理本地上传、轮询及结果下载。凭证由客户端本地管理，不得写入工作区。\n"
        try skillText.write(to: skill.appendingPathComponent("SKILL.md"),atomically: true,encoding: .utf8)
        let contextSettings = try ContextWindowSettingsStore(directory: home).read(for: model)
        let config = """
        model = "\(model)"
        model_provider = "glm"
        approval_policy = "\(executionMode.approvalPolicy)"
        sandbox_mode = "\(executionMode.sandbox)"
        model_context_window = \(contextSettings.modelContextWindow)
        model_auto_compact_token_limit = \(contextSettings.modelAutoCompactTokenLimit)

        [features]
        code_mode_host = true
        remote_compaction_v2 = false
        default_mode_request_user_input = true

        [model_providers.glm]
        name = "Compatible API"
        base_url = "\(apiOrigin)/v1"
        env_key = "TOAPIS_TOKEN"
        wire_api = "responses"
        request_max_retries = 0
        stream_max_retries = 5
        stream_idle_timeout_ms = 180000
        """
        try config.data(using: .utf8)?.write(to: home.appendingPathComponent("config.toml"), options: .atomic)
        return home
    }

    @discardableResult
    private func sendRequest(method: String, params: JSON) -> Int {
        #if CONNECTION_TESTS
        testRequests.append((method, params))
        #endif
        let id = nextID
        nextID += 1
        sendRaw(["method": method, "id": id, "params": params])
        return id
    }

    private func sendNotification(method: String, params: JSON) {
        sendRaw(["method": method, "params": params])
    }

    @discardableResult
    private func sendResponse(id: Any, result: JSON) -> Bool {
        let message: JSON = ["id": id, "result": result]
        #if CONNECTION_TESTS
        testResponses.append(message)
        #else
        guard sendRaw(message) else { return false }
        #endif
        if pendingServerRequests.remove(stringValue(id) ?? "") != nil {
            updateModelWatchdog()
        }
        return true
    }

    @discardableResult
    private func sendRaw(_ message: JSON) -> Bool {
        guard let input, let data = try? JSONSerialization.data(withJSONObject: message) else { return false }
        var line = data
        line.append(10)
        sendQueue.async { [weak self] in
            do { try input.fileHandleForWriting.write(contentsOf: line) } catch {
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.input === input else { return }
                    // An explicit stop completes the turn before the old pipe is
                    // torn down; its expected write failure must not cancel the
                    // replacement app-server startup.
                    guard self.turnInProgress else { return }
                    self.finishTurn("failed", message: "无法向连接进程发送请求：\(error.localizedDescription)")
                    self.stop()
                    self.emitStop("连接进程不可用")
                }
            }
        }
        return true
    }

    private func consume(_ data: Data) {
        // A pipe read can end in the middle of a Chinese UTF-8 character.
        // Decode only complete JSONL records, never arbitrary byte chunks.
        buffer.append(data)
        while let newline = buffer.firstIndex(of: 10) {
            let lineData = buffer[..<newline]
            buffer.removeSubrange(...newline)
            guard !lineData.isEmpty,
                  let message = try? JSONSerialization.jsonObject(with: lineData) as? JSON else { continue }
            handle(message)
        }
    }

    private func handle(_ message: JSON) {
        if let method = message["method"] as? String {
            let params = message["params"] as? JSON ?? [:]
            if let id = message["id"] {
                if let thread = stringValue(params["threadId"]), thread != threadID { return }
                if let turn = stringValue(params["turnId"]), closedTurnIDs.contains(turn) || (activeTurnID != nil && turn != activeTurnID) { return }
                if turnInProgress {
                    pendingServerRequests.insert(stringValue(id) ?? "")
                    updateModelWatchdog()
                }
                if method == "item/tool/requestUserInput" {
                    requestUserQuestions(id: id, params: params, dynamic: false)
                } else if method == "item/tool/call" {
                    handleDynamicToolCall(id: id, params: params)
                } else {
                    emitServerRequest(id: id, method: method, params: params)
                }
            } else {
                handleNotification(method: method, params: params)
            }
            return
        }

        guard let id = message["id"] else { return }
        if let error = message["error"] as? JSON {
            let messageText = stringValue(error["message"]) ?? prettyJSON(error)
            if let idNumber = (id as? NSNumber)?.intValue, idNumber == turnStartID {
                finishTurn("failed", message: messageText)
            } else if let idNumber = (id as? NSNumber)?.intValue, idNumber == threadRollbackID {
                if messageText.localizedCaseInsensitiveContains("paginated threads do not support thread/rollback"),
                   let threadID, let lastCompletedTurnID,
                   threadRevertID == nil {
                    let completion = threadRollbackCompletion
                    threadRollbackID = nil
                    threadRollbackCompletion = nil
                    threadRevertCompletion = completion
                    threadRevertID = sendRequest(method: "thread/revert", params: [
                        "threadId": threadID,
                        "beforeTurnId": lastCompletedTurnID
                    ])
                    armThreadMutationWatchdog()
                    return
                }
                cancelThreadMutationWatchdog()
                threadRollbackID = nil
                let completion = threadRollbackCompletion
                threadRollbackCompletion = nil
                completion?(.failure(NSError(domain: "筑手", code: -3,
                                             userInfo: [NSLocalizedDescriptionKey: messageText])))
            } else if let idNumber = (id as? NSNumber)?.intValue, idNumber == threadRevertID {
                if messageText.localizedCaseInsensitiveContains("thread/revert only supports paginated threads") {
                    threadRevertID = nil
                    let completion = threadRevertCompletion
                    threadRevertCompletion = nil
                    threadRollbackCompletion = completion
                    threadRollbackID = sendRequest(method: "thread/rollback", params: [
                        "threadId": threadID ?? "",
                        "numTurns": 1
                    ])
                    armThreadMutationWatchdog()
                    return
                }
                cancelThreadMutationWatchdog()
                threadRevertID = nil
                let completion = threadRevertCompletion
                threadRevertCompletion = nil
                threadRollbackCompletion = nil
                completion?(.failure(NSError(domain: "筑手", code: -3,
                                             userInfo: [NSLocalizedDescriptionKey: messageText])))
            } else if let idNumber = (id as? NSNumber)?.intValue, idNumber == threadReadID {
                threadReadID = nil
                if let thread = pendingResumedThread,
                   let resumedID = stringValue(thread["id"]) {
                    pendingResumedThread = nil
                    emitResumed(resumedID, thread: thread)
                }
                emitActivity("历史消息读取失败", detail: messageText, error: true)
            } else if let idNumber = (id as? NSNumber)?.intValue, idNumber == threadDeleteID {
                let deletedID = threadDeleteThreadID ?? ""
                threadDeleteID = nil
                threadDeleteThreadID = nil
                emitDeleted(deletedID, error: messageText)
            } else {
                emitActivity("App Server 返回错误", detail: messageText, error: true)
            }
            return
        }
        if let idNumber = (id as? NSNumber)?.intValue {
            if idNumber == turnStartID {
                if let result = message["result"] as? JSON,
                   let turn = result["turn"] as? JSON {
                    activeTurnID = stringValue(turn["id"])
                    sendTurnInterruptIfReady()
                }
                turnStartID = nil
            } else if idNumber == initializeID {
                sendNotification(method: "initialized", params: [:])
                threadListID = sendRequest(method: "thread/list", params: [
                    "limit": 1000,
                    "sortKey": "recency_at",
                    "sortDirection": "desc",
                    "modelProviders": ["glm"],
                    "useStateDbOnly": true
                ])
                if let resumeAfterStartID {
                    self.resumeAfterStartID = nil
                    resumeThread(resumeAfterStartID)
                    return
                }
                threadStartID = sendRequest(method: "thread/start", params: [
                    "cwd": workspace,
                    "model": model,
                    "modelProvider": "glm",
                    "approvalPolicy": executionMode.approvalPolicy,
                    "sandbox": executionMode.sandbox,
                    "developerInstructions": desktopAgentInstructions,
                    "dynamicTools": [
                        userQuestionTool,
                        [
                            "type": "function",
                            "name": "generate_image",
                            "description": "内置 Gemini Nano Banana 3 生图 skill：文生图、最多14张参考图编辑、PNG遮罩局部修改。自动上传本地图片，自动匹配原图比例。",
                            "inputSchema": ["type": "object", "properties": [
                                "prompt": ["type": "string"],
                                "image_paths": ["type": "array", "items": ["type": "string"], "description": "原图及参考图的本地绝对路径，原图在第一位"],
                                "image_urls": ["type": "array", "items": ["type": "string"]],
                                "mask_path": ["type": "string", "description": "与原图同尺寸的黑白PNG遮罩，白色修改黑色保留"],
                                "mask_url": ["type": "string"],
                                "size": ["type": "string", "enum": ["auto"] + imageAspectRatios],
                                "quality": ["type": "string", "enum": ["1K", "2K", "4K", "8K"]],
                                "background": ["type": "string", "enum": ["auto", "transparent", "opaque"]]
                            ], "required": ["prompt"], "additionalProperties": false]

                        ]
                    ]
                ])
            } else if idNumber == threadListID,
                      let result = message["result"] as? JSON,
                      let data = result["data"] as? [JSON] {
                emitHistory(data)
            } else if idNumber == threadResumeID,
                      let result = message["result"] as? JSON,
                      let thread = result["thread"] as? JSON,
                      let resumedID = stringValue(thread["id"]) {
                threadID = resumedID
                if let cwd = stringValue(thread["cwd"]) { workspace = cwd }
                lastCompletedTurnID = (thread["turns"] as? [JSON])?.last.flatMap { stringValue($0["id"]) }
                pendingResumedThread = thread
                threadReadID = sendRequest(method: "thread/read", params: [
                    "threadId": resumedID,
                    "includeTurns": true
                ])
            } else if idNumber == threadReadID,
                      let result = message["result"] as? JSON,
                      let thread = result["thread"] as? JSON,
                      let resumedID = stringValue(thread["id"]) {
                threadReadID = nil
                pendingResumedThread = nil
                lastCompletedTurnID = (thread["turns"] as? [JSON])?.last.flatMap { stringValue($0["id"]) }
                emitResumed(resumedID, thread: thread)
            } else if idNumber == threadRollbackID,
                      let result = message["result"] as? JSON,
                      let thread = result["thread"] as? JSON,
                      let rolledBackID = stringValue(thread["id"]) {
                cancelThreadMutationWatchdog()
                threadID = rolledBackID
                threadRollbackID = nil
                let completion = threadRollbackCompletion
                threadRollbackCompletion = nil
                completion?(.success(thread))
            } else if idNumber == threadRevertID {
                cancelThreadMutationWatchdog()
                threadRevertID = nil
                let completion = threadRevertCompletion
                threadRevertCompletion = nil
                threadRollbackCompletion = nil
                if let result = message["result"] as? JSON,
                   let thread = result["thread"] as? JSON {
                    threadID = stringValue(thread["id"]) ?? threadID
                    lastCompletedTurnID = (thread["turns"] as? [JSON])?.last.flatMap { stringValue($0["id"]) }
                    completion?(.success(thread))
                } else {
                    completion?(.failure(NSError(domain: "筑手", code: -4,
                                                 userInfo: [NSLocalizedDescriptionKey: "重新提交后没有返回会话历史"])))
                }
            } else if idNumber == threadDeleteID {
                let deletedID = threadDeleteThreadID ?? ""
                threadDeleteID = nil
                threadDeleteThreadID = nil
                emitDeleted(deletedID, error: nil)
                refreshHistory()
            } else if idNumber == threadStartID,
                      let result = message["result"] as? JSON,
                      let thread = result["thread"] as? JSON,
                      let newThreadID = stringValue(thread["id"]) {
                threadID = newThreadID
                emitStarted()
                refreshHistory()
            }
        }
    }

    func resumeThread(_ id: String) {
        guard process?.isRunning == true else {
            start(workspace: workspace, apiKey: apiKey, apiOrigin: apiOrigin, model: model, resuming: id)
            return
        }
        threadResumeID = sendRequest(method: "thread/resume", params: [
            "threadId": id,
            "developerInstructions": desktopAgentInstructions,
            "model": model,
            "modelProvider": "glm",
            "approvalPolicy": executionMode.approvalPolicy,
            "sandbox": executionMode.sandbox,
            "config": ["model_reasoning_effort": reasoningEffort]
        ])
    }

    func refreshHistory() {
        threadListID = sendRequest(method: "thread/list", params: [
            "limit": 1000,
            "sortKey": "recency_at",
            "sortDirection": "desc",
            "modelProviders": ["glm"],
            "useStateDbOnly": true
        ])
    }

    func deleteThread(_ id: String) {
        threadDeleteThreadID = id
        threadDeleteID = sendRequest(method: "thread/delete", params: ["threadId": id])
    }

    private func handleDynamicToolCall(id: Any, params: JSON) {
        let tool = stringValue(params["tool"]) ?? ""
        let arguments: JSON
        if let value = params["arguments"] as? JSON {
            arguments = value
        } else if let text = params["arguments"] as? String,
                  let data = text.data(using: .utf8),
                  let value = try? JSONSerialization.jsonObject(with: data) as? JSON {
            arguments = value
        } else {
            arguments = [:]
        }

        if tool == "ask_user" {
            requestUserQuestions(id: id, params: arguments, dynamic: true)
            return
        }
        let outputRoot = URL(fileURLWithPath: workspace, isDirectory: true)
        guard tool == "generate_image" else {
            sendResponse(id: id, result: [
                "success": false,
                "contentItems": [["type": "inputText", "text": "未知工具：\(tool)"]]
            ])
            return
        }
        emitActivity("Agent 调用图片生成", detail: stringValue(arguments["prompt"]), error: false)
        imageGenerator.generate(arguments: arguments,
                                apiKey: apiKey,
                                apiOrigin: apiOrigin,
                                outputRoot: outputRoot,
                                progress: { [weak self] title, detail in
                                    self?.emitActivity(title, detail: detail, error: false)
                                },
                                completion: { [weak self] result in
                                    guard let self else { return }
                                    switch result {
                                    case .success(let urls):
                                        for url in urls { self.emitGeneratedImage(url) }
                                        self.emitActivity("图片已保存", detail: urls.map(\.path).joined(separator: "\n"), error: false)
                                        self.sendResponse(id: id, result: [
                                            "success": true,
                                            "contentItems": imageGenerationToolContent(urls)
                                        ])
                                    case .failure(let error):
                                        let message = error.localizedDescription
                                        self.emitActivity("图片生成失败", detail: message, error: true)
                                        self.sendResponse(id: id, result: [
                                            "success": false,
                                            "contentItems": [["type": "inputText", "text": "图片生成失败：\(message)"]]
                                        ])
                                    }
                                })
    }

    private func handleNotification(method: String, params: JSON) {
        // Late events from a cancelled turn or another thread must not revive
        // its spinner or complete a newer task.
        if let eventThread = stringValue(params["threadId"]), eventThread != threadID { return }
        let eventTurn = stringValue(params["turnId"])
            ?? (params["turn"] as? JSON).flatMap { stringValue($0["id"]) }
        if let eventTurn {
            guard turnInProgress, !closedTurnIDs.contains(eventTurn) else { return }
            if let activeTurnID, activeTurnID != eventTurn { return }
            if activeTurnID == nil { activeTurnID = eventTurn }
        }
        if stopStatus != nil && method != "turn/completed" && method != "turn/started" { return }
        switch method {
        case "serverRequest/resolved":
            if let id = params["requestId"] {
                let key = stringValue(id) ?? ""
                pendingUserQuestions.removeValue(forKey: key)
                pendingServerRequests.remove(key)
                updateModelWatchdog()
                emitServerRequest(id: id, method: "local/userQuestionsResolved", params: [:])
            }
        case "turn/started":
            if let turn = params["turn"] as? JSON {
                activeTurnID = stringValue(turn["id"])
                sendTurnInterruptIfReady()
            }
        case "item/agentMessage/delta":
            noteModelProgress()
            if let delta = params["delta"] as? String { emitAgentDelta(delta) }
        case "item/reasoning/summaryTextDelta", "item/reasoning/textDelta":
            noteModelProgress()
            if let delta = params["delta"] as? String { emitReasoning(delta) }
        case "turn/completed":
            let turn = params["turn"] as? JSON
            completedTurnDuration = turn.flatMap { processingDuration(from: $0) }
            let error = turn?["error"] as? JSON
            let status = stopStatus ?? stringValue(turn?["status"]) ?? "completed"
            finishTurn(status, message: error.map(errorDetail))
            refreshHistory()
        case "item/commandExecution/outputDelta", "command/exec/outputDelta", "process/outputDelta":
            let delta = stringValue(params["delta"]) ?? stringValue(params["output"]) ?? ""
            if !delta.isEmpty,
               let itemID = stringValue(params["itemId"]) ?? activeCommandItemID,
               var state = commandDetails[itemID] {
                state.output += delta
                if state.output.count > 100_000 {
                    state.output = "…较早的命令输出已省略…\n" + String(state.output.suffix(99_980))
                }
                commandDetails[itemID] = state
                scheduleCommandUpdate(itemID)
            }
        case "item/fileChange/outputDelta":
            if let delta = params["delta"] as? String { emitActivity("应用文件修改", detail: delta, error: false) }
        case "item/fileChange/patchUpdated":
            let changes = params["changes"] as? [JSON] ?? []
            let paths = changes.compactMap { stringValue($0["path"]) ?? stringValue($0["filePath"]) }
            emitActivity("文件修改已生成", detail: paths.isEmpty ? "已更新补丁" : paths.joined(separator: "\n"), error: false)
        case "item/started":
            if let item = params["item"] as? JSON {
                let type = stringValue(item["type"]) ?? "工具"
                if type == "contextCompaction" {
                    armWatchdog(seconds: agentWatchdogSeconds)
                    emitActivity("正在压缩上下文", detail: "会话较长，整理后继续当前任务", error: false)
                    return
                }
                let toolTypes: Set<String> = ["commandExecution", "fileChange", "mcpToolCall", "dynamicToolCall", "webSearch", "imageGeneration", "collabAgentToolCall"]
                if toolTypes.contains(type), let id = stringValue(item["id"]) {
                    blockingItems.insert(id)
                    noteModelProgress()
                }
                let detail = stringValue(item["command"])
                    ?? stringValue(item["name"])
                    ?? stringValue(item["path"])
                if type == "commandExecution" {
                    let itemID = stringValue(item["id"]) ?? UUID().uuidString
                    let command = detail ?? "正在启动命令"
                    activeCommandItemID = itemID
                    commandDetails[itemID] = (command, "")
                    emitCommand(itemID: itemID, command: command, output: "", completed: false)
                } else if type == "agentMessage" {
                    enqueueStreamDelta("", kind: .agentStart)
                } else if type != "userMessage" {
                    emitActivity(Self.friendlyItemName(type), detail: detail, error: false)
                }
            }
        case "item/completed":
            if let item = params["item"] as? JSON {
                if stringValue(item["type"]) == "contextCompaction" {
                    noteModelProgress()
                    emitActivity("上下文压缩完成", detail: "已保留关键信息，继续当前任务", error: false)
                }
                if let id = stringValue(item["id"]) {
                    if stringValue(item["type"]) == "commandExecution",
                       let state = commandDetails[id] {
                        pendingCommandUpdates.remove(id)
                        emitCommand(itemID: id, command: state.command, output: state.output, completed: true)
                        commandDetails.removeValue(forKey: id)
                        if activeCommandItemID == id { activeCommandItemID = nil }
                    }
                    blockingItems.remove(id)
                    updateModelWatchdog()
                }
            }
        case "error":
            guard turnInProgress else { return }
            let error = params["error"] as? JSON ?? params
            let detail = errorDetail(error)
            let info = error["codexErrorInfo"] as? JSON
            let httpStatus = info?.values.compactMap { ($0 as? JSON)?["httpStatusCode"] as? Int }.first
            if let httpStatus, [400, 401, 403, 404, 422].contains(httpStatus), params["willRetry"] as? Bool == true {
                let hint = [401, 403].contains(httpStatus)
                    ? "请检查 API Key、站点设置及模型访问权限。"
                    : "请检查站点地址、模型名称及请求格式。"
                requestTurnStop(status: "failed", message: "接口返回 HTTP \(httpStatus)，\(hint)\n\(detail)")
                return
            }
            if params["willRetry"] as? Bool == true {
                let message = stringValue(error["message"]) ?? ""
                let attemptRange = message.range(of: #"\d+(?=/\d+)"#, options: .regularExpression)
                let reportedAttempt = attemptRange.flatMap { Int(message[$0]) }
                retryCount = reportedAttempt ?? (retryCount + 1)
                if retryCount > maximumRetries {
                    requestTurnStop(status: "failed", message: "重新连接 \(maximumRetries) 次后仍然失败，已停止尝试。\n\(detail)")
                } else {
                    let title = "重新连接 \(retryCount)/\(maximumRetries)"
                    emitConnection(title)
                    emitActivity(title, detail: detail.isEmpty ? "连接中断，正在重试当前请求" : detail, error: false)
                    // Native retries handle the same response request, without
                    // resending the user's task or replaying completed commands.
                    armWatchdog(seconds: agentWatchdogSeconds)
                }
            } else {
                let prefix = retryCount > 0 ? "重连未成功，本轮已结束。" : "模型请求失败，本轮已结束。"
                finishTurn("failed", message: prefix + "\n" + detail)
                refreshHistory()
            }
        case "warning", "configWarning":
            emitActivity("服务提示", detail: stringValue(params["message"]) ?? prettyJSON(params), error: false)
        default:
            break
        }
    }

    private static func friendlyItemName(_ type: String) -> String {
        switch type {
        case "commandExecution": return "准备执行命令"
        case "fileChange": return "准备修改文件"
        case "reasoning": return "思考摘要"
        case "mcpToolCall": return "调用工具"
        case "imageView": return "查看图片"
        default: return type
        }
    }

    private func emitActivity(_ title: String, detail: String?, error: Bool) {
        DispatchQueue.main.async { [weak self] in self?.delegate?.appServerDidReceiveActivity(title, detail: detail, isError: error) }
    }

    private func emitCommand(itemID: String, command: String, output: String, completed: Bool) {
        DispatchQueue.main.async { [weak self] in
            self?.delegate?.appServerDidUpdateCommand(itemID: itemID,
                                                      command: command,
                                                      output: output,
                                                      completed: completed)
        }
    }

    private func scheduleCommandUpdate(_ itemID: String) {
        pendingCommandUpdates.insert(itemID)
        guard commandFlushWork == nil else { return }
        let work = DispatchWorkItem { [weak self] in self?.flushCommandUpdates() }
        commandFlushWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + streamDeltaFlushInterval, execute: work)
    }

    private func flushCommandUpdates() {
        commandFlushWork?.cancel()
        commandFlushWork = nil
        for itemID in pendingCommandUpdates {
            if let state = commandDetails[itemID] {
                emitCommand(itemID: itemID, command: state.command, output: state.output, completed: false)
            }
        }
        pendingCommandUpdates.removeAll(keepingCapacity: true)
    }
    private func emitStarted() { DispatchQueue.main.async { [weak self] in self?.delegate?.appServerDidCreateThread(self?.threadID ?? "") } }
    private func emitHistory(_ threads: [JSON]) { DispatchQueue.main.async { [weak self] in self?.delegate?.appServerDidUpdateHistory(threads) } }
    private func emitResumed(_ id: String, thread: JSON) { DispatchQueue.main.async { [weak self] in self?.delegate?.appServerDidResumeThread(id, thread: thread) } }
    private func emitDeleted(_ id: String, error: String?) { DispatchQueue.main.async { [weak self] in self?.delegate?.appServerDidDeleteThread(id, error: error) } }
    private func emitBeginTurn() { DispatchQueue.main.async { [weak self] in self?.delegate?.appServerDidBeginTurn() } }
    private func emitComplete(_ status: String) { DispatchQueue.main.async { [weak self] in self?.delegate?.appServerDidCompleteTurn(status) } }
    private func emitConnection(_ message: String) { DispatchQueue.main.async { [weak self] in self?.delegate?.appServerDidUpdateConnection(message) } }
    private func emitAgentDelta(_ delta: String) { enqueueStreamDelta(delta, kind: .agent) }
    private func emitReasoning(_ delta: String) { enqueueStreamDelta(delta, kind: .reasoning) }

    private func enqueueStreamDelta(_ delta: String, kind: StreamDeltaKind) {
        guard kind == .agentStart || !delta.isEmpty else { return }
        guard Thread.isMainThread else {
            DispatchQueue.main.async { [weak self] in self?.enqueueStreamDelta(delta, kind: kind) }
            return
        }
        if let lastIndex = pendingStreamDeltas.indices.last,
           pendingStreamDeltas[lastIndex].kind == kind {
            pendingStreamDeltas[lastIndex].chunks.append(delta)
        } else {
            pendingStreamDeltas.append(StreamDeltaBatch(kind: kind, chunks: [delta]))
        }
        guard streamDeltaFlushWork == nil else { return }
        let work = DispatchWorkItem { [weak self] in self?.flushStreamDeltas() }
        streamDeltaFlushWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + streamDeltaFlushInterval, execute: work)
    }

    private func flushStreamDeltas() {
        streamDeltaFlushWork?.cancel()
        streamDeltaFlushWork = nil
        let batches = pendingStreamDeltas
        pendingStreamDeltas.removeAll(keepingCapacity: true)
        for batch in batches {
            let text = batch.chunks.joined()
            switch batch.kind {
            case .agentStart:
                delegate?.appServerDidStartAgentMessage()
            case .agent:
                delegate?.appServerDidReceiveAgentDelta(text)
            case .reasoning:
                delegate?.appServerDidReceiveReasoningSummary(text)
            }
        }
    }
    private func emitGeneratedImage(_ url: URL) { DispatchQueue.main.async { [weak self] in self?.delegate?.appServerDidGenerateImage(url) } }
    private func emitServerRequest(id: Any, method: String, params: JSON) {
        #if CONNECTION_TESTS
        if testDeliverServerRequestsSynchronously {
            delegate?.appServerDidReceiveServerRequest(id: id, method: method, params: params)
            return
        }
        #endif
        DispatchQueue.main.async { [weak self] in
            self?.delegate?.appServerDidReceiveServerRequest(id: id, method: method, params: params)
        }
    }
    private func emitStop(_ reason: String) { DispatchQueue.main.async { [weak self] in self?.delegate?.appServerDidStop(reason) } }

    #if CONNECTION_TESTS
    func testSetReady(_ ready: Bool) { testReady = ready; threadID = "thread-a" }
    func testRollbackLastTurn(completion: @escaping (Result<JSON, Error>) -> Void) {
        testReady = true
        threadID = "thread-a"
        rollbackLastTurn(completion: completion)
    }
    func testSetLastCompletedTurn(_ id: String?) { lastCompletedTurnID = id }
    func testCompleteRevert() {
        guard let threadRevertID else { return }
        handle(["id": threadRevertID,
                "result": ["thread": ["id": "thread-a", "turns": []]]])
    }
    func testCompleteRollback() {
        guard let threadRollbackID else { return }
        handle(["id": threadRollbackID,
                "result": ["thread": ["id": "thread-a", "turns": []]]])
    }
    func testFireThreadMutationWatchdog() { threadMutationWatchdog?.perform() }
    var testHasThreadMutationWatchdog: Bool { threadMutationWatchdog != nil }
    func testBegin(_ turn: String? = "turn-a") {
        threadID = "thread-a"
        sendTurn([["type": "text", "text": "test"]], model: "glm-5.3-flash")
        if let turn { testNotify("turn/started", ["turn": ["id": turn]]) }
    }
    func testNotify(_ method: String, _ params: JSON) {
        handleNotification(method: method, params: params)
    }
    func testStartRejected() {
        handle(["id": turnStartID!, "error": ["message": "HTTP 401"]])
    }
    func testFireWatchdog() { watchdog?.perform() }
    func testConsume(_ data: Data) { consume(data) }
    func testReceive(_ message: JSON) { handle(message) }
    var testState: (busy: Bool, retries: Int, stopping: String?, hasWatchdog: Bool) {
        (turnInProgress, retryCount, stopStatus, watchdog != nil)
    }
    #endif
}

// MARK: - UI primitives

final class RoundedLabel: NSTextField {
    init(_ text: String, color: NSColor = .labelColor, size: CGFloat = 13, weight: NSFont.Weight = .regular) {
        super.init(frame: .zero)
        stringValue = text
        textColor = color
        font = .systemFont(ofSize: size, weight: weight)
        isBordered = false
        isEditable = false
        isSelectable = true
        drawsBackground = false
        lineBreakMode = .byCharWrapping
        maximumNumberOfLines = 0
        cell?.wraps = true
        cell?.isScrollable = false
        setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        setContentHuggingPriority(.defaultLow, for: .horizontal)
        translatesAutoresizingMaskIntoConstraints = false
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
}

// MARK: - Markdown tables

/// A pipe-style Markdown table extracted from assistant text.
struct MarkdownTable {
    let range: Range<String.Index>
    let header: [String]
    let rows: [[String]]
    var hasHeader: Bool { !header.isEmpty }

    var columnCount: Int { max(header.count, rows.map(\.count).max() ?? 0) }

    var isBlank: Bool { header.isEmpty && rows.allSatisfy { $0.allSatisfy(\.isEmpty) } }
}

/// Split one Markdown table row into cells, honouring backslash-escaped pipes.
func markdownTableCells(_ line: String) -> [String] {
    var cells: [String] = []
    var current = ""
    var escaped = false
    var iterator = line.makeIterator()
    while let character = iterator.next() {
        if escaped {
            current.append(character)
            escaped = false
            continue
        }
        if character == "\\" {
            escaped = true
            continue
        }
        if character == "|" {
            cells.append(current.trimmingCharacters(in: .whitespaces))
            current = ""
            continue
        }
        current.append(character)
    }
    if escaped { current.append("\\") }
    cells.append(current.trimmingCharacters(in: .whitespaces))
    if cells.count > 1 { cells.removeFirst() }
    if cells.count > 1, cells.last?.isEmpty == true { cells.removeLast() }
    return cells
}

private func markdownSeparatorCells(_ line: String) -> [String]? {
    let cells = markdownTableCells(line)
    guard !cells.isEmpty else { return nil }
    for cell in cells where !cell.allSatisfy({ $0 == "-" || $0 == ":" }) || cell.isEmpty {
        return nil
    }
    return cells
}

/// Parse every pipe table in `text`. Tables need at least one body row so a
/// lone header or stray pipe line is never mistaken for a table.
func markdownTables(in text: String) -> [MarkdownTable] {
    var tables: [MarkdownTable] = []
    let lines = text.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
    var starts: [String.Index] = []
    var index = text.startIndex
    for line in lines {
        starts.append(index)
        let next = text.index(index, offsetBy: line.count)
        index = next == text.endIndex ? next : text.index(after: next)
    }
    var position = 0
    while position + 1 < lines.count {
        guard lines[position].contains("|"),
              !markdownTableCells(lines[position]).isEmpty,
              let separator = markdownSeparatorCells(lines[position + 1]) else {
            position += 1
            continue
        }
        var header = markdownTableCells(lines[position])
        if header.count > separator.count { header.removeLast(header.count - separator.count) }
        header.append(contentsOf: repeatElement("", count: max(0, separator.count - header.count)))
        var rows: [[String]] = []
        var end = position + 2
        while end < lines.count {
            let trimmed = lines[end].trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty || !lines[end].contains("|") || markdownSeparatorCells(lines[end]) != nil { break }
            var cells = markdownTableCells(lines[end])
            if cells.count > header.count { cells.removeLast(cells.count - header.count) }
            cells.append(contentsOf: repeatElement("", count: max(0, header.count - cells.count)))
            rows.append(cells)
            end += 1
        }
        guard !rows.isEmpty else { position += 1; continue }
        let rangeEnd = end < starts.count ? starts[end] : text.endIndex
        let table = MarkdownTable(range: starts[position]..<rangeEnd, header: header, rows: rows)
        if !table.isBlank { tables.append(table) }
        position = end
    }
    return tables
}

/// Drop ``` fences that only wrap a Markdown table so the table itself renders
/// instead of leaving stray fence lines in the conversation.
func markdownTableFenceStripped(_ text: String) -> String {
    let lines = text.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
    var result: [String] = []
    var index = 0
    while index < lines.count {
        let trimmed = lines[index].trimmingCharacters(in: .whitespaces)
        if trimmed.hasPrefix("```") {
            var close = index + 1
            while close < lines.count, !lines[close].trimmingCharacters(in: .whitespaces).hasPrefix("```") {
                close += 1
            }
            let innerEnd = close < lines.count ? close : lines.count
            let inner = lines[(index + 1)..<innerEnd].joined(separator: "\n")
            if !markdownTables(in: inner).isEmpty {
                result.append(contentsOf: lines[(index + 1)..<innerEnd])
                index = close < lines.count ? close + 1 : innerEnd
                continue
            }
        }
        result.append(lines[index])
        index += 1
    }
    return result.joined(separator: "\n")
}

/// Rendered Markdown table: header, separator-free body, thin grid lines.
final class MarkdownTableView: NSView {
    static let fontSize: CGFloat = 13

    let table: MarkdownTable
    private var widths: [CGFloat] = []

    private static let headerColor = NSColor(calibratedRed: 0.80, green: 0.86, blue: 0.96, alpha: 1)
    private static let bodyColor = NSColor.labelColor
    private static let gridColor = NSColor(calibratedWhite: 0.40, alpha: 1)
    private static let bandColor = NSColor(calibratedWhite: 1, alpha: 0.04)
    private static let padding: CGFloat = 10
    private static let rowHeight: CGFloat = 26

    init(table: MarkdownTable) {
        self.table = table
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    private func measure() {
        let font = NSFont.systemFont(ofSize: MarkdownTableView.fontSize)
        var widths = Array(repeating: CGFloat(0), count: table.columnCount)
        func textWidth(_ value: String) -> CGFloat {
            (value as NSString).size(withAttributes: [.font: font]).width
        }
        if table.hasHeader {
            for (index, cell) in table.header.enumerated() where index < widths.count {
                widths[index] = textWidth(cell)
            }
        }
        for row in table.rows {
            for (index, cell) in row.enumerated() where index < widths.count {
                widths[index] = max(widths[index], textWidth(cell))
            }
        }
        let total = widths.reduce(0, +) + MarkdownTableView.padding * 2 * CGFloat(widths.count)
        let available = bounds.width > 240
            ? min(690, bounds.width)
            : max(240, min(690, window?.contentView?.bounds.width ?? 690))
        let chrome = MarkdownTableView.padding * 2 * CGFloat(widths.count)
        let scale = max(0.2, (available - chrome) / max(1, total - MarkdownTableView.padding * 2 * CGFloat(widths.count)))
        widths = widths.map { max(44, $0 * scale) }
        self.widths = widths
    }

    private func cellString(_ row: [String], _ column: Int) -> String {
        guard column < row.count else { return "" }
        return row[column]
    }

    override var intrinsicContentSize: NSSize {
        measure()
        let rows = (table.hasHeader ? 1 : 0) + table.rows.count
        return NSSize(width: NSView.noIntrinsicMetric, height: CGFloat(rows) * MarkdownTableView.rowHeight + 2)
    }

    override func draw(_ dirtyRect: NSRect) {
        measure()
        guard !widths.isEmpty else { return }
        let font = NSFont.systemFont(ofSize: MarkdownTableView.fontSize)
        let boldFont = NSFont.boldSystemFont(ofSize: MarkdownTableView.fontSize)
        let grid = MarkdownTableView.gridColor
        let rowHeight = MarkdownTableView.rowHeight
        let tableWidth = widths.reduce(0, +)
        var y = bounds.maxY

        func drawRow(_ cells: [String], header: Bool) {
            let height = rowHeight
            if header {
                NSColor(calibratedWhite: 1, alpha: 0.06).setFill()
                NSBezierPath(rect: NSRect(x: 0, y: y - height, width: tableWidth, height: height)).fill()
            }
            var x: CGFloat = 0
            for (column, width) in widths.enumerated() {
                let value = cellString(cells, column)
                let attributes: [NSAttributedString.Key: Any] = [
                    .font: header ? boldFont : font,
                    .foregroundColor: header ? MarkdownTableView.headerColor : MarkdownTableView.bodyColor
                ]
                let attributed = NSAttributedString(string: value, attributes: attributes)
                let size = attributed.size()
                let drawPoint = NSPoint(x: x + MarkdownTableView.padding,
                                        y: y - (height + size.height) / 2)
                attributed.draw(at: drawPoint)
                grid.setStroke()
                let line = NSBezierPath()
                line.move(to: NSPoint(x: x + width, y: y))
                line.line(to: NSPoint(x: x + width, y: y - height))
                line.lineWidth = 1
                line.stroke()
                x += width
            }
            grid.setStroke()
            let baseline = NSBezierPath()
            baseline.move(to: NSPoint(x: 0, y: y - height))
            baseline.line(to: NSPoint(x: x, y: y - height))
            baseline.lineWidth = 1
            baseline.stroke()
            y -= height
        }

        if table.hasHeader { drawRow(table.header, header: true) }
        for (index, row) in table.rows.enumerated() {
            if index % 2 == 1 {
                NSColor(calibratedWhite: 1, alpha: 0.03).setFill()
                NSBezierPath(rect: NSRect(x: 0, y: y - rowHeight, width: tableWidth, height: rowHeight)).fill()
            }
            drawRow(row, header: false)
        }
        let totalHeight = bounds.maxY - y
        grid.setStroke()
        let frame = NSBezierPath(rect: NSRect(x: 0.5, y: y + 0.5, width: tableWidth - 1, height: totalHeight - 1))
        frame.lineWidth = 1
        frame.stroke()
    }
}

private final class MessageLinkView: NSTextView {
    static let pattern = try! NSRegularExpression(pattern: #"\[([^\]\n]+)\]\((?:<([^>\n]+)>|((?:[^()\n]|\([^()\n]*\))+))\)|`((?:/|~/)[^`\n]+)`|(?:https?://|file:///)[^\s<>`\[\]，。]+|(?<![\w:/])(?:/|~/)[^\s<>()`\[\]，。]+"#, options: .caseInsensitive)

    static func render(_ text: String, workspace: URL?, font: NSFont) -> NSAttributedString? {
        let source = text as NSString
        let result = NSMutableAttributedString(string: text, attributes: [.font: font, .foregroundColor: NSColor.labelColor])
        var found = false
        for match in pattern.matches(in: text, range: NSRange(location: 0, length: source.length)).reversed() {
            let parts = (1..<match.numberOfRanges).map { match.range(at: $0) }.map {
                $0.location == NSNotFound ? nil : source.substring(with: $0)
            }
            let raw = parts[1] ?? parts[2] ?? parts[3] ?? source.substring(with: match.range)
            let target: URL
            if let url = URL(string: raw), let scheme = url.scheme {
                guard ["http", "https", "file"].contains(scheme.lowercased()),
                      url.isFileURL ? (url.host ?? "").isEmpty || url.host == "localhost" : url.host != nil else { continue }
                target = url
            } else {
                let path = (raw as NSString).expandingTildeInPath
                guard !path.hasPrefix("//"), path.hasPrefix("/") || workspace != nil else { continue }
                target = URL(fileURLWithPath: path, relativeTo: workspace).standardizedFileURL
            }
            result.replaceCharacters(in: match.range, with: NSAttributedString(string: parts[0] ?? raw,
                attributes: [.font: font, .link: target]))
            found = true
        }
        return found ? result : nil
    }

    private func open(_ url: URL, browser: Bool) {
        let ws = NSWorkspace.shared
        if url.isFileURL && !FileManager.default.fileExists(atPath: url.path) {
            let alert = NSAlert()
            alert.messageText = "找不到文件或目录"
            alert.informativeText = url.path
            alert.runModal()
        } else if !url.isFileURL {
            ws.open(url)
        } else if browser {
            if let app = ws.urlForApplication(toOpen: URL(string: "https://example.com")!) {
                ws.open([url], withApplicationAt: app, configuration: NSWorkspace.OpenConfiguration())
            }
        } else if url.hasDirectoryPath || (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true {
            ws.open(url)
        } else {
            ws.activateFileViewerSelecting([url])
        }
    }

    override func clicked(onLink link: Any, at charIndex: Int) {
        if let url = link as? URL { open(url, browser: false) }
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        var point = convert(event.locationInWindow, from: nil)
        point.x -= textContainerOrigin.x
        point.y -= textContainerOrigin.y
        guard let layoutManager, let textContainer else { return super.menu(for: event) }
        let glyph = layoutManager.glyphIndex(for: point, in: textContainer)
        guard glyph < layoutManager.numberOfGlyphs,
              layoutManager.boundingRect(forGlyphRange: NSRange(location: glyph, length: 1), in: textContainer).contains(point),
              let url = textStorage?.attribute(.link, at: layoutManager.characterIndexForGlyph(at: glyph), effectiveRange: nil) as? URL else {
            return super.menu(for: event)
        }
        let menu = NSMenu()
        for (title, selector) in [("在浏览器中打开", #selector(browserAction(_:))), ("在访达中显示", #selector(finderAction(_:)))] {
            if selector == #selector(finderAction(_:)) && !url.isFileURL { continue }
            let item = menu.addItem(withTitle: title, action: selector, keyEquivalent: "")
            item.target = self
            item.representedObject = url
        }
        return menu
    }

    @objc private func browserAction(_ item: NSMenuItem) { if let url = item.representedObject as? URL { open(url, browser: true) } }
    @objc private func finderAction(_ item: NSMenuItem) { if let url = item.representedObject as? URL { open(url, browser: false) } }
}

final class MessageBubble: NSBox {
    let role: String
    let label: NSTextField
    var onRetry: ((String) -> Void)?
    private let editButton = NSButton()
    private let root = NSStackView()
    private var editor: NSTextView?
    private var editorContainer: NSStackView?
    private var retryButton: NSButton?
    private var cancelButton: NSButton?
    private var retryEnabled = false
    private var tracking: NSTrackingArea?
    private var assistantHasVisibleText: Bool

    private let linkWorkspace: URL?
    private var linkedView: MessageLinkView?
    private var tableViews: [NSView] = []
    private(set) var sourceText: String

    init(role: String, text: String, workspace: URL? = nil) {
        linkWorkspace = workspace
        sourceText = text
        self.role = role
        let displayText = role == "Agent" ? text.trimmingCharacters(in: .whitespacesAndNewlines) : text
        label = RoundedLabel(displayText, color: role == "你" ? .white : .labelColor, size: 14)
        if role == "Agent" { label.alignment = .left }
        assistantHasVisibleText = role == "Agent" && !displayText.isEmpty
        super.init(frame: .zero)
        titlePosition = .noTitle
        boxType = .custom
        borderType = .noBorder
        cornerRadius = 12
        fillColor = role == "你" ? NSColor(calibratedRed: 0.19, green: 0.42, blue: 0.76, alpha: 1) : DesktopTheme.surface
        contentViewMargins = NSSize(width: 15, height: 11)
        wantsLayer = true

        root.orientation = .vertical
        root.alignment = .width
        root.spacing = 10
        root.translatesAutoresizingMaskIntoConstraints = false
        contentView!.addSubview(root)
        root.addArrangedSubview(label)

        NSLayoutConstraint.activate([
            root.leadingAnchor.constraint(equalTo: contentView!.leadingAnchor),
            root.trailingAnchor.constraint(equalTo: contentView!.trailingAnchor,
                                           constant: role == "你" ? -28 : 0),
            root.topAnchor.constraint(equalTo: contentView!.topAnchor),
            root.bottomAnchor.constraint(equalTo: contentView!.bottomAnchor),
            widthAnchor.constraint(lessThanOrEqualToConstant: 720)
        ])
        sourceText = displayText
        if role == "Agent" { renderLinks() }
        if role == "你" { installEditButton() }
        setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        setContentHuggingPriority(.defaultLow, for: .horizontal)
        translatesAutoresizingMaskIntoConstraints = false
    }

    private func renderLinks() {
        guard let font = label.font else { return }
        let display = markdownTableFenceStripped(sourceText)
        let tables = markdownTables(in: display)
        if !tables.isEmpty {
            renderTableBlocks(tables, source: display)
            return
        }
        guard let body = MessageLinkView.render(sourceText, workspace: linkWorkspace, font: font) else { return }
        let view = linkedView ?? MessageLinkView()
        if linkedView == nil {
            view.isEditable = false
            view.isSelectable = true
            view.drawsBackground = false
            view.textContainerInset = .zero
            view.textContainer?.lineFragmentPadding = 2
            view.linkTextAttributes = [.foregroundColor: NSColor.systemBlue, .underlineStyle: NSUnderlineStyle.single.rawValue]
            view.translatesAutoresizingMaskIntoConstraints = false
            root.addSubview(view)
            NSLayoutConstraint.activate([
                view.leadingAnchor.constraint(equalTo: label.leadingAnchor), view.trailingAnchor.constraint(equalTo: label.trailingAnchor),
                view.topAnchor.constraint(equalTo: label.topAnchor), view.bottomAnchor.constraint(equalTo: label.bottomAnchor)
            ])
            linkedView = view
        }
        label.lineBreakMode = .byWordWrapping
        label.stringValue = body.string
        label.alphaValue = 0
        view.textStorage?.setAttributedString(body)
    }

    private func renderTableBlocks(_ tables: [MarkdownTable], source: String) {
        linkedView?.removeFromSuperview()
        linkedView = nil
        removeTableViews()
        var last = source.startIndex
        for table in tables {
            let segment = String(source[last..<table.range.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
            if !segment.isEmpty {
                let view = RoundedLabel(segment, color: .labelColor, size: 14)
                view.alignment = .left
                view.lineBreakMode = .byWordWrapping
                root.addArrangedSubview(view)
            }
            let tableView = MarkdownTableView(table: table)
            root.addArrangedSubview(tableView)
            tableView.widthAnchor.constraint(lessThanOrEqualTo: root.widthAnchor).isActive = true
            tableViews.append(tableView)
            last = min(table.range.upperBound, source.endIndex)
        }
        let tail = String(source[last...]).trimmingCharacters(in: .whitespacesAndNewlines)
        if !tail.isEmpty {
            let view = RoundedLabel(tail, color: .labelColor, size: 14)
            view.alignment = .left
            view.lineBreakMode = .byWordWrapping
            root.addArrangedSubview(view)
        }
        label.isHidden = true
    }

    private func removeTableViews() {
        for view in tableViews {
            root.removeArrangedSubview(view)
            view.removeFromSuperview()
        }
        tableViews.removeAll()
    }

    private func installEditButton() {
        editButton.image = NSImage(systemSymbolName: "pencil", accessibilityDescription: "编辑并重试")
        editButton.imagePosition = .imageOnly
        editButton.isBordered = false
        editButton.contentTintColor = .white
        editButton.toolTip = "编辑并重试"
        editButton.target = self
        editButton.action = #selector(beginEditing)
        editButton.isHidden = true
        editButton.translatesAutoresizingMaskIntoConstraints = false
        contentView!.addSubview(editButton)
        NSLayoutConstraint.activate([
            editButton.trailingAnchor.constraint(equalTo: contentView!.trailingAnchor),
            editButton.bottomAnchor.constraint(equalTo: contentView!.bottomAnchor),
            editButton.widthAnchor.constraint(equalToConstant: 25),
            editButton.heightAnchor.constraint(equalToConstant: 25)
        ])
    }

    private func installRetryEditor() {
        let editor = NSTextView()
        let editorContainer = NSStackView()
        let retryButton = NSButton(title: "发送", target: nil, action: nil)
        let cancelButton = NSButton(title: "取消", target: nil, action: nil)
        editor.font = .systemFont(ofSize: 14)
        editor.textColor = .labelColor
        editor.backgroundColor = .clear
        editor.drawsBackground = false
        editor.isRichText = false
        editor.isAutomaticQuoteSubstitutionEnabled = false
        editor.textContainerInset = NSSize(width: 5, height: 7)

        let editorScroll = NSScrollView()
        editorScroll.hasVerticalScroller = true
        editorScroll.drawsBackground = true
        editorScroll.backgroundColor = DesktopTheme.surface
        editorScroll.borderType = .noBorder
        editorScroll.wantsLayer = true
        editorScroll.layer?.cornerRadius = 8
        editorScroll.layer?.masksToBounds = true
        editorScroll.documentView = editor
        editorScroll.translatesAutoresizingMaskIntoConstraints = false
        editorScroll.heightAnchor.constraint(greaterThanOrEqualToConstant: 82).isActive = true

        let actions = NSStackView()
        actions.orientation = .horizontal
        actions.alignment = .centerY
        actions.spacing = 8
        let actionSpacer = NSView()
        actions.addArrangedSubview(actionSpacer)
        actions.addArrangedSubview(cancelButton)
        actions.addArrangedSubview(retryButton)
        actionSpacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        cancelButton.bezelStyle = .rounded
        retryButton.bezelStyle = .rounded
        retryButton.keyEquivalent = "\r"
        cancelButton.target = self
        cancelButton.action = #selector(cancelEditing)
        retryButton.target = self
        retryButton.action = #selector(submitRetry)

        editorContainer.orientation = .vertical
        editorContainer.alignment = .width
        editorContainer.spacing = 8
        editorContainer.addArrangedSubview(editorScroll)
        editorContainer.addArrangedSubview(actions)
        root.addArrangedSubview(editorContainer)

        self.editor = editor
        self.editorContainer = editorContainer
        self.retryButton = retryButton
        self.cancelButton = cancelButton
    }

    func appendAssistantText(_ delta: String) {
        guard role == "Agent", !delta.isEmpty else { return }
        let visibleDelta = assistantHasVisibleText
            ? delta
            : String(delta.drop(while: \.isWhitespace))
        guard !visibleDelta.isEmpty else { return }
        assistantHasVisibleText = true
        sourceText.append(contentsOf: visibleDelta)
        if let linkedView {
            linkedView.removeFromSuperview()
            self.linkedView = nil
            label.alphaValue = 1
        }
        if !tableViews.isEmpty {
            removeTableViews()
            label.isHidden = false
        }
        label.stringValue = sourceText
    }

    func finishAssistantText() {
        guard role == "Agent" else { return }
        let oldText = sourceText
        let trimmed = oldText.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed != oldText { sourceText = trimmed; label.stringValue = trimmed }
        renderLinks()
        assistantHasVisibleText = !trimmed.isEmpty
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        guard role == "你" else { return }
        if let tracking { removeTrackingArea(tracking) }
        let area = NSTrackingArea(rect: bounds,
                                  options: [.mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect],
                                  owner: self,
                                  userInfo: nil)
        addTrackingArea(area)
        tracking = area
    }

    override func mouseEntered(with event: NSEvent) {
        if retryEnabled && editorContainer?.isHidden != false { editButton.isHidden = false }
    }

    override func mouseExited(with event: NSEvent) {
        if editorContainer?.isHidden != false { editButton.isHidden = true }
    }

    func setRetryEnabled(_ enabled: Bool) {
        retryEnabled = enabled
        if !enabled { editButton.isHidden = true }
    }

    func setRetryPending(_ pending: Bool) {
        retryButton?.isEnabled = !pending
        cancelButton?.isEnabled = !pending
        editor?.isEditable = !pending
    }

    @objc private func beginEditing() {
        guard retryEnabled else { return }
        if editor == nil { installRetryEditor() }
        guard let editor, let editorContainer else { return }
        editor.string = label.stringValue
        label.isHidden = true
        editButton.isHidden = true
        editorContainer.isHidden = false
        fillColor = DesktopTheme.surface
        window?.makeFirstResponder(editor)
        editor.setSelectedRange(NSRange(location: editor.string.utf16.count, length: 0))
    }

    @objc private func cancelEditing() {
        label.isHidden = false
        editorContainer?.isHidden = true
        fillColor = NSColor(calibratedRed: 0.19, green: 0.42, blue: 0.76, alpha: 1)
    }

    @objc private func submitRetry() {
        let text = editor?.string.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard retryEnabled, !text.isEmpty else { NSSound.beep(); return }
        setRetryPending(true)
        onRetry?(text)
    }

    #if CONNECTION_TESTS
    var testRetryEnabled: Bool { retryEnabled }
    var testIsEditing: Bool { editorContainer?.isHidden == false }
    var testIsRetryPending: Bool { retryButton?.isEnabled == false }
    func testBeginEditing() { beginEditing() }
    func testAppendAssistantDelta(_ delta: String) { appendAssistantText(delta) }
    func testFinishAssistantText() { finishAssistantText() }
    #endif

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
}

private func activityPreview(_ text: String) -> String {
    String(text.prefix(240).drop(while: \.isNewline).prefix(while: { !$0.isNewline }))
}

private final class ActivityHighlight: NSView {
    private let gradient = CAGradientLayer()

    init() {
        super.init(frame: .zero)
        autoresizingMask = [.width, .height]
        wantsLayer = true
        layer?.masksToBounds = true
        gradient.colors = [0.0, 0.23, 0.0].map { NSColor(white: 1, alpha: $0).cgColor }
        gradient.startPoint = CGPoint(x: 0, y: 0.5)
        gradient.endPoint = CGPoint(x: 1, y: 0.5)
        layer?.addSublayer(gradient)
    }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func layout() {
        super.layout()
        guard bounds.width > 1, bounds.height > 1 else { return }
        let width = min(190, max(56, bounds.width * 0.26))
        let frame = CGRect(x: -width, y: 0, width: width, height: bounds.height)
        let travel = bounds.width + width
        if gradient.frame == frame,
           let animation = gradient.animation(forKey: "sweep") as? CABasicAnimation,
           (animation.toValue as? NSNumber)?.doubleValue == Double(travel) { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        gradient.frame = frame
        let sweep = CABasicAnimation(keyPath: "transform.translation.x")
        sweep.fromValue = 0
        sweep.toValue = travel
        sweep.duration = 1.45
        sweep.repeatCount = .infinity
        gradient.add(sweep, forKey: "sweep")
        CATransaction.commit()
    }

    #if CONNECTION_TESTS
    var testIsAnimating: Bool { gradient.animation(forKey: "sweep") != nil }
    #endif

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
}

final class ActivityRow: NSBox {
    enum CommandStatus {
        case running, finished, interrupted
    }

    let imageURL: URL?
    private let historyTitle: String
    private let historyError: Bool
    private let historyExpandable: Bool
    var onViewImage: ((URL) -> Void)?
    private let titleLabel: NSTextField
    private let detailLabel: NSTextField?
    private var fullDetail: String?
    private var highlight: ActivityHighlight?
    private var commandStatus: CommandStatus?
    private let hasExpandableDetail: Bool
    private var isExpanded = false
    private var marqueeActive = false

    init(title: String, detail: String?, error: Bool, expandable: Bool = false, imageURL: URL? = nil) {
        self.imageURL = imageURL
        historyTitle = title
        historyError = error
        historyExpandable = expandable
        let detail = imageURL == nil ? detail : nil
        hasExpandableDetail = expandable && detail != nil
        titleLabel = RoundedLabel(title,
                                  color: error ? .systemRed : .systemGreen,
                                  size: 12,
                                  weight: .medium)
        titleLabel.maximumNumberOfLines = 1
        titleLabel.lineBreakMode = .byTruncatingTail
        titleLabel.cell?.wraps = false
        titleLabel.cell?.isScrollable = true
        if let detail, !detail.isEmpty {
            fullDetail = detail
            let collapsedDetail = activityPreview(detail)
            let label = RoundedLabel(collapsedDetail, color: .secondaryLabelColor, size: 11)
            label.maximumNumberOfLines = 1
            label.lineBreakMode = .byTruncatingTail
            label.cell?.wraps = false
            label.cell?.isScrollable = true
            detailLabel = label
        } else {
            fullDetail = nil
            detailLabel = nil
        }
        super.init(frame: .zero)
        titlePosition = .noTitle
        boxType = .custom
        borderType = .noBorder
        cornerRadius = 7
        fillColor = imageURL == nil ? DesktopTheme.surface : .clear
        contentViewMargins = imageURL == nil ? NSSize(width: 10, height: 7) : .zero
        wantsLayer = true
        layer?.masksToBounds = true
        layer?.cornerRadius = 7
        let stack = NSStackView(views: imageURL == nil ? [titleLabel] : [])
        stack.orientation = .vertical
        stack.alignment = .width
        stack.spacing = 4
        stack.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        stack.setContentHuggingPriority(.defaultLow, for: .horizontal)
        stack.setContentCompressionResistancePriority(.required, for: .vertical)
        titleLabel.setContentCompressionResistancePriority(.required, for: .vertical)
        if let detailLabel { stack.addArrangedSubview(detailLabel) }
        if let imageURL {
            stack.alignment = .centerX
            let menuTarget = ImageContextMenuTarget(url: imageURL,
                                                    onView: { [weak self] in self?.viewImage() })
            addImageThumbnail(imageURL, to: stack, target: self, action: #selector(viewImage),
                              menuProvider: { [weak menuTarget] in menuTarget?.menu() ?? NSMenu() })
        }
        contentView!.addSubview(stack)
        stack.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: contentView!.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: contentView!.trailingAnchor),
            stack.topAnchor.constraint(equalTo: contentView!.topAnchor),
            stack.bottomAnchor.constraint(equalTo: contentView!.bottomAnchor),
            imageURL == nil
                ? titleLabel.widthAnchor.constraint(equalTo: stack.widthAnchor)
                : stack.widthAnchor.constraint(equalTo: contentView!.widthAnchor)
        ])
        titleLabel.alignment = .left
        if let detailLabel {
            detailLabel.alignment = .left
            detailLabel.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
            detailLabel.setContentCompressionResistancePriority(.required, for: .vertical)
            detailLabel.maximumNumberOfLines = 1
            detailLabel.lineBreakMode = .byTruncatingTail
        }
        if imageURL == nil {
            heightAnchor.constraint(greaterThanOrEqualToConstant: detailLabel == nil ? 36 : 50).isActive = true
        }
        setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        setContentHuggingPriority(.defaultLow, for: .horizontal)
        translatesAutoresizingMaskIntoConstraints = false
        refreshTitle()
    }

    fileprivate var historyEntry: HistoryDisplayEntry {
        if let imageURL { return .viewedImage(imageURL) }
        return .activity(title: historyTitle,
                         detail: fullDetail,
                         error: historyError,
                         expandable: historyExpandable)
    }

    @objc private func viewImage() {
        if let imageURL { onViewImage?(imageURL) }
    }

    func updateDetail(_ detail: String) {
        guard hasExpandableDetail else { return }
        fullDetail = detail
        let visible = isExpanded ? detail : activityPreview(detail)
        if detailLabel?.stringValue != visible { detailLabel?.stringValue = visible }
    }

    private func refreshTitle() {
        let disclosure = hasExpandableDetail ? (isExpanded ? "▾ " : "▸ ") : ""
        switch commandStatus {
        case .running:
            titleLabel.stringValue = disclosure + "◌ 正在执行命令"
            titleLabel.textColor = .systemOrange
        case .interrupted:
            titleLabel.stringValue = disclosure + "— 命令已中断"
            titleLabel.textColor = .secondaryLabelColor
        default:
            let prefix = marqueeActive ? "◌ " : (historyError ? "× " : "✓ ")
            titleLabel.stringValue = disclosure + prefix + historyTitle
            titleLabel.textColor = historyError ? .systemRed : .systemGreen
        }
    }

    private func toggleDetail() {
        guard hasExpandableDetail else { return }
        isExpanded.toggle()
        let detail = fullDetail ?? ""
        detailLabel?.stringValue = isExpanded
            ? detail
            : activityPreview(detail)
        detailLabel?.maximumNumberOfLines = isExpanded ? 0 : 1
        detailLabel?.lineBreakMode = isExpanded ? .byWordWrapping : .byTruncatingTail
        detailLabel?.cell?.wraps = isExpanded
        detailLabel?.cell?.isScrollable = !isExpanded
        refreshTitle()
        invalidateIntrinsicContentSize()
        superview?.layoutSubtreeIfNeeded()
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        guard hasExpandableDetail else { return super.hitTest(point) }
        let local = convert(point, from: superview)
        return bounds.contains(local) ? self : nil
    }

    override func mouseDown(with event: NSEvent) {
        toggleDetail()
    }

    #if CONNECTION_TESTS
    func testClickImage() { viewImage() }
    var testCommandStatus: CommandStatus? { commandStatus }
    var testIsAnimating: Bool { highlight?.testIsAnimating == true }
    #endif

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        updateHighlight()
    }

    func setMarqueeActive(_ active: Bool) {
        guard marqueeActive != active else { return }
        marqueeActive = active
        refreshTitle()
        updateHighlight()
    }

    func setCommandStatus(_ status: CommandStatus) {
        guard commandStatus != status else { return }
        commandStatus = status
        marqueeActive = status == .running
        refreshTitle()
        updateHighlight()
    }

    private func updateHighlight() {
        guard marqueeActive, imageURL == nil, window != nil,
              !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion, let contentView else {
            highlight?.removeFromSuperview()
            highlight = nil
            return
        }
        guard highlight == nil else { return }
        let overlay = ActivityHighlight()
        overlay.frame = contentView.bounds
        contentView.addSubview(overlay, positioned: .above, relativeTo: nil)
        overlay.needsLayout = true
        highlight = overlay
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
}

final class ReasoningSummaryView: NSBox {
    private let toggleButton = NSButton()
    private let detailLabel = RoundedLabel("", color: .secondaryLabelColor, size: 12)
    private var summaryText = ""
    private var isExpanded = false
    var fullText: String { summaryText }

    init(text: String) {
        super.init(frame: .zero)
        titlePosition = .noTitle
        boxType = .custom
        borderType = .noBorder
        cornerRadius = 8
        fillColor = DesktopTheme.surface
        contentViewMargins = NSSize(width: 12, height: 8)
        translatesAutoresizingMaskIntoConstraints = false

        toggleButton.bezelStyle = .inline
        toggleButton.isBordered = false
        toggleButton.setButtonType(.momentaryLight)
        toggleButton.alignment = .left
        toggleButton.font = .systemFont(ofSize: 12)
        toggleButton.contentTintColor = .secondaryLabelColor
        toggleButton.lineBreakMode = .byTruncatingTail
        toggleButton.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        toggleButton.setContentHuggingPriority(.defaultLow, for: .horizontal)
        toggleButton.target = self
        toggleButton.action = #selector(toggleExpanded)
        toggleButton.translatesAutoresizingMaskIntoConstraints = false

        detailLabel.maximumNumberOfLines = 0
        detailLabel.translatesAutoresizingMaskIntoConstraints = false
        detailLabel.isHidden = true

        let stack = NSStackView(views: [toggleButton, detailLabel])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 6
        stack.translatesAutoresizingMaskIntoConstraints = false
        stack.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        stack.setContentHuggingPriority(.defaultLow, for: .horizontal)
        contentView!.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: contentView!.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: contentView!.trailingAnchor),
            stack.topAnchor.constraint(equalTo: contentView!.topAnchor),
            stack.bottomAnchor.constraint(equalTo: contentView!.bottomAnchor),
            toggleButton.widthAnchor.constraint(equalTo: stack.widthAnchor),
            detailLabel.widthAnchor.constraint(equalTo: stack.widthAnchor),
            widthAnchor.constraint(lessThanOrEqualToConstant: 720)
        ])
        append(text)
    }

    func append(_ delta: String) {
        summaryText += delta
        if isExpanded { detailLabel.stringValue = summaryText }
        let oneLine = String(summaryText.prefix(240))
            .replacingOccurrences(of: "\\r", with: " ")
            .replacingOccurrences(of: "\\n", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let title = (isExpanded ? "▾ " : "▸ ") + "思考摘要：" + (oneLine.isEmpty ? "正在思考…" : oneLine)
        if toggleButton.title != title { toggleButton.title = title }
    }

    @objc private func toggleExpanded() {
        isExpanded.toggle()
        detailLabel.isHidden = !isExpanded
        append("")
        invalidateIntrinsicContentSize()
        superview?.layoutSubtreeIfNeeded()
    }

    // Route clicks from the summary, expanded details, and card padding through
    // the same toggle so the whole reasoning card behaves as one control.
    override func hitTest(_ point: NSPoint) -> NSView? {
        guard let superview else { return super.hitTest(point) }
        let localPoint = convert(point, from: superview)
        return bounds.contains(localPoint) ? self : nil
    }

    override func mouseDown(with event: NSEvent) {
        toggleExpanded()
    }

    override func resetCursorRects() {
        super.resetCursorRects()
        addCursorRect(bounds, cursor: .pointingHand)
    }

    #if CONNECTION_TESTS
    var testIsExpanded: Bool { isExpanded }
    func testToggle() { toggleExpanded() }
    #endif

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
}

final class HistoryButton: NSButton {
    let historyThreadID: String
    private(set) var fullTitle: String
    private(set) var isCurrentHistory = false
    private var isRunning = false
    private let runningIndicator = NSProgressIndicator()

    init(threadID: String, title: String, target: AnyObject, action: Selector) {
        self.historyThreadID = threadID
        fullTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        super.init(frame: .zero)
        self.title = "      " + fullTitle.prefix(240).split(whereSeparator: \.isWhitespace).joined(separator: " ")
        self.target = target
        self.action = action
        self.toolTip = fullTitle + "\n\n左键恢复会话，右键删除会话"
        let contextMenu = NSMenu()
        let deleteItem = NSMenuItem(title: "删除历史会话", action: #selector(MainWindowController.deleteHistory(_:)), keyEquivalent: "")
        deleteItem.target = target
        deleteItem.representedObject = threadID
        contextMenu.addItem(deleteItem)
        self.menu = contextMenu
        self.bezelStyle = .inline
        self.alignment = .left
        self.contentTintColor = .secondaryLabelColor
        setAccessibilityLabel(fullTitle)
        self.cell?.wraps = false
        self.cell?.usesSingleLineMode = true
        self.lineBreakMode = .byTruncatingTail
        self.font = .systemFont(ofSize: 12)
        self.wantsLayer = true
        self.layer?.cornerRadius = 6
        self.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        self.heightAnchor.constraint(equalToConstant: 28).isActive = true
        self.translatesAutoresizingMaskIntoConstraints = false
        runningIndicator.style = .spinning
        runningIndicator.controlSize = .small
        runningIndicator.isDisplayedWhenStopped = false
        runningIndicator.translatesAutoresizingMaskIntoConstraints = false
        addSubview(runningIndicator)
        NSLayoutConstraint.activate([
            runningIndicator.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -8),
            runningIndicator.centerYAnchor.constraint(equalTo: centerYAnchor),
            runningIndicator.widthAnchor.constraint(equalToConstant: 13),
            runningIndicator.heightAnchor.constraint(equalToConstant: 13)
        ])
    }

    func setCurrent(_ current: Bool) {
        guard current != isCurrentHistory else { return }
        isCurrentHistory = current
        layer?.backgroundColor = current
            ? NSColor(calibratedWhite: 0.28, alpha: 1).cgColor
            : NSColor.clear.cgColor
        contentTintColor = current ? .white : .secondaryLabelColor
        font = .systemFont(ofSize: 12, weight: current ? .semibold : .regular)
        setAccessibilityLabel(current ? "当前会话：\(fullTitle)" : fullTitle)
    }

    func updateTitle(_ title: String) {
        let value = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard value != fullTitle else { return }
        fullTitle = value
        self.title = "      " + value.prefix(240).split(whereSeparator: \.isWhitespace).joined(separator: " ")
        setAccessibilityLabel(isCurrentHistory ? "当前会话：\(fullTitle)" : fullTitle)
        updateToolTip()
    }

    func setRunning(_ running: Bool) {
        guard running != isRunning else { return }
        isRunning = running
        if running { runningIndicator.startAnimation(nil) }
        else { runningIndicator.stopAnimation(nil) }
        updateToolTip()
    }

    private func updateToolTip() {
        toolTip = fullTitle + (isRunning ? "\n\n正在运行" : "\n\n左键恢复会话，右键删除会话")
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
}

private extension Notification.Name {
    static let taskRunningStateChanged = Notification.Name("cn.codexglm.taskRunningStateChanged")
}

private final class RunningTaskRegistry {
    static let shared = RunningTaskRegistry()
    private(set) var threadIDs = Set<String>()

    func setRunning(_ running: Bool, threadID: String?) {
        guard let threadID, !threadID.isEmpty else { return }
        guard threadIDs.contains(threadID) != running else { return }
        if running { threadIDs.insert(threadID) } else { threadIDs.remove(threadID) }
        NotificationCenter.default.post(name: .taskRunningStateChanged, object: nil)
    }
}

final class ProjectHistoryGroup: NSObject {
    let workspacePath: String
    let name: String
    let threadIDs: [String]
    let isGeneral: Bool

    init(workspacePath: String, name: String, threadIDs: [String], isGeneral: Bool) {
        self.workspacePath = workspacePath
        self.name = name
        self.threadIDs = threadIDs
        self.isGeneral = isGeneral
    }
}

final class ProjectHistoryActionButton: NSButton {
    var group: ProjectHistoryGroup

    init(group: ProjectHistoryGroup) {
        self.group = group
        super.init(frame: .zero)
        isBordered = false
        bezelStyle = .inline
        imagePosition = .imageOnly
        contentTintColor = .secondaryLabelColor
        translatesAutoresizingMaskIntoConstraints = false
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
}

final class ProjectHistoryHeader: NSBox {
    private var actionButtons: [ProjectHistoryActionButton] = []
    private var nameLabel: RoundedLabel?

    func update(group: ProjectHistoryGroup, active: Bool) {
        actionButtons.forEach { $0.group = group }
        setActive(active)
    }

    func setActive(_ active: Bool) {
        fillColor = active ? NSColor(calibratedWhite: 0.20, alpha: 1) : .clear
        nameLabel?.font = .systemFont(ofSize: 12, weight: active ? .medium : .regular)
    }

    init(group: ProjectHistoryGroup, active: Bool, target: AnyObject) {
        super.init(frame: .zero)
        titlePosition = .noTitle
        boxType = .custom
        borderType = .noBorder
        cornerRadius = 8
        fillColor = active ? NSColor(calibratedWhite: 0.20, alpha: 1) : .clear
        contentViewMargins = NSSize(width: 8, height: 5)
        translatesAutoresizingMaskIntoConstraints = false

        let folder = NSImageView()
        folder.image = NSImage(systemSymbolName: group.isGeneral ? "bubble.left.and.bubble.right" : "folder",
                               accessibilityDescription: nil)
        folder.symbolConfiguration = NSImage.SymbolConfiguration(pointSize: 13, weight: .regular)
        folder.contentTintColor = .secondaryLabelColor
        folder.translatesAutoresizingMaskIntoConstraints = false

        let title = RoundedLabel(group.name, color: .labelColor, size: 12, weight: active ? .medium : .regular)
        title.maximumNumberOfLines = 1
        title.lineBreakMode = .byTruncatingTail
        title.cell?.wraps = false
        title.cell?.isScrollable = true

        let more = ProjectHistoryActionButton(group: group)
        more.image = NSImage(systemSymbolName: "ellipsis", accessibilityDescription: "项目菜单")
        more.toolTip = "项目菜单"
        more.target = target
        more.action = #selector(MainWindowController.showProjectHistoryMenu(_:))

        let compose = ProjectHistoryActionButton(group: group)
        compose.image = NSImage(systemSymbolName: "square.and.pencil", accessibilityDescription: "在此项目中新建任务")
        compose.toolTip = group.isGeneral ? "新建通用任务" : "在此项目中新建任务"
        compose.target = target
        compose.action = #selector(MainWindowController.newTaskInProject(_:))

        actionButtons = [more, compose]
        nameLabel = title

        for view in [folder, title, more, compose] { contentView!.addSubview(view) }
        NSLayoutConstraint.activate([
            folder.leadingAnchor.constraint(equalTo: contentView!.leadingAnchor),
            folder.centerYAnchor.constraint(equalTo: contentView!.centerYAnchor),
            folder.widthAnchor.constraint(equalToConstant: 18),
            folder.heightAnchor.constraint(equalToConstant: 18),
            title.leadingAnchor.constraint(equalTo: folder.trailingAnchor, constant: 7),
            title.centerYAnchor.constraint(equalTo: contentView!.centerYAnchor),
            title.trailingAnchor.constraint(lessThanOrEqualTo: more.leadingAnchor, constant: -6),
            compose.trailingAnchor.constraint(equalTo: contentView!.trailingAnchor),
            compose.centerYAnchor.constraint(equalTo: contentView!.centerYAnchor),
            compose.widthAnchor.constraint(equalToConstant: 26),
            compose.heightAnchor.constraint(equalToConstant: 26),
            more.trailingAnchor.constraint(equalTo: compose.leadingAnchor, constant: -2),
            more.centerYAnchor.constraint(equalTo: contentView!.centerYAnchor),
            more.widthAnchor.constraint(equalToConstant: 26),
            more.heightAnchor.constraint(equalToConstant: 26),
            heightAnchor.constraint(equalToConstant: 36)
        ])
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
}

final class GeneratedImageView: NSBox {
    var onViewImage: ((URL) -> Void)?
    var onCopyImage: ((URL) -> Bool)?
    fileprivate let fileURL: URL
    let isUserImage: Bool
    private var imageMenuTarget: ImageContextMenuTarget!

    init(fileURL: URL, isUserImage: Bool = false) {
        self.fileURL = fileURL
        self.isUserImage = isUserImage
        super.init(frame: .zero)
        titlePosition = .noTitle
        boxType = .custom
        borderType = .noBorder
        fillColor = .clear
        contentViewMargins = .zero
        translatesAutoresizingMaskIntoConstraints = false
        wantsLayer = true
        layer?.cornerRadius = 8
        layer?.masksToBounds = true
        layer?.borderWidth = 1
        layer?.borderColor = NSColor(calibratedWhite: 0.28, alpha: 1).cgColor

        let stack = NSStackView()
        stack.orientation = .vertical
        stack.alignment = .centerX
        stack.translatesAutoresizingMaskIntoConstraints = false
        contentView!.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: contentView!.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: contentView!.trailingAnchor),
            stack.topAnchor.constraint(equalTo: contentView!.topAnchor),
            stack.bottomAnchor.constraint(equalTo: contentView!.bottomAnchor)
        ])
        let menuTarget = ImageContextMenuTarget(url: fileURL,
                                                onView: { [weak self] in self?.viewImage() },
                                                onCopy: { [weak self] url in self?.onCopyImage?(url) ?? false })
        imageMenuTarget = menuTarget
        addImageThumbnail(fileURL, to: stack, target: self, action: #selector(viewImage),
                          menuProvider: { [weak menuTarget] in menuTarget?.menu() ?? NSMenu() })
        setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        setContentHuggingPriority(.defaultLow, for: .horizontal)
    }

    @objc private func viewImage() {
        onViewImage?(fileURL)
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        imageMenuTarget?.menu()
    }

    #if CONNECTION_TESTS
    func testClickImage() { viewImage() }
    func testCopyImage() { imageMenuTarget?.copyImage() }
    func testContextMenuTitles() -> [String] {
        (imageMenuTarget?.menu().items ?? []).map(\.title)
    }
    #endif

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
}

// MARK: - Full-screen local image preview

private final class ImagePreviewPanel: NSPanel {
    var dismissPreview: (() -> Void)?
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    override func cancelOperation(_ sender: Any?) { dismissPreview?() }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if event.keyCode == 53 || (event.modifierFlags.contains(.command)
                                  && event.charactersIgnoringModifiers?.lowercased() == "w") {
            dismissPreview?()
            return true
        }
        return super.performKeyEquivalent(with: event)
    }
}

private enum DesktopTheme {
    static let navy = NSColor(srgbRed: 0.07, green: 0.10, blue: 0.17, alpha: 1)
    static let surface = NSColor(srgbRed: 0.10, green: 0.15, blue: 0.24, alpha: 0.94)
    static let texture = Bundle.main.url(forResource: "conversation-background", withExtension: "jpg")
        .flatMap { NSImage(contentsOf: $0) }

    static func install(in view: NSView) {
        let backdrop = NSImageView(frame: view.bounds)
        backdrop.image = texture
        backdrop.imageScaling = .scaleAxesIndependently
        backdrop.autoresizingMask = [.width, .height]
        view.addSubview(backdrop, positioned: .below, relativeTo: nil)
    }
}

private final class ImagePreviewController: NSWindowController {
    private let imageView = NSImageView()
    private let filename = RoundedLabel("", color: .white, size: 13, weight: .medium)
    private let errorLabel = RoundedLabel("", color: .secondaryLabelColor, size: 15)
    private let revealButton = NSButton(title: "在 Finder 中显示", target: nil, action: nil)
    private weak var sourceWindow: NSWindow?
    private(set) var fileURL: URL?
    var hasImage: Bool { imageView.image != nil }

    init() {
        let panel = ImagePreviewPanel(contentRect: .zero, styleMask: [.borderless], backing: .buffered, defer: false)
        panel.isReleasedWhenClosed = false
        panel.backgroundColor = NSColor(calibratedWhite: 0.055, alpha: 1)
        panel.isOpaque = true
        panel.level = .floating
        panel.hidesOnDeactivate = true
        panel.collectionBehavior = [.fullScreenAuxiliary, .moveToActiveSpace]
        super.init(window: panel)
        panel.dismissPreview = { [weak self] in self?.dismiss() }

        let close = NSButton(title: "关闭", target: self, action: #selector(dismiss))
        close.image = NSImage(systemSymbolName: "xmark", accessibilityDescription: nil)
        close.imagePosition = .imageLeading
        close.bezelStyle = .rounded
        close.toolTip = "关闭预览（Esc）"
        revealButton.target = self
        revealButton.action = #selector(revealInFinder)
        revealButton.bezelStyle = .rounded
        filename.maximumNumberOfLines = 1
        filename.lineBreakMode = .byTruncatingMiddle
        let toolbar = NSStackView(views: [filename, revealButton, close])
        toolbar.orientation = .horizontal
        toolbar.spacing = 14
        toolbar.alignment = .centerY
        filename.setContentHuggingPriority(.defaultLow, for: .horizontal)
        close.setContentCompressionResistancePriority(.required, for: .horizontal)
        revealButton.setContentCompressionResistancePriority(.required, for: .horizontal)

        imageView.imageScaling = .scaleProportionallyUpOrDown
        imageView.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        imageView.setContentCompressionResistancePriority(.defaultLow, for: .vertical)
        let hint = RoundedLabel("Esc 关闭预览", color: .secondaryLabelColor, size: 11)
        hint.alignment = .center
        errorLabel.alignment = .center
        let content = panel.contentView!
        DesktopTheme.install(in: content)
        for view in [toolbar, imageView, errorLabel, hint] {
            view.translatesAutoresizingMaskIntoConstraints = false
            content.addSubview(view)
        }
        NSLayoutConstraint.activate([
            toolbar.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 24),
            toolbar.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -24),
            toolbar.topAnchor.constraint(equalTo: content.topAnchor, constant: 32),
            toolbar.heightAnchor.constraint(equalToConstant: 36),
            imageView.topAnchor.constraint(equalTo: toolbar.bottomAnchor, constant: 16),
            imageView.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 24),
            imageView.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -24),
            imageView.bottomAnchor.constraint(equalTo: hint.topAnchor, constant: -16),
            hint.centerXAnchor.constraint(equalTo: content.centerXAnchor),
            hint.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -16),
            errorLabel.centerXAnchor.constraint(equalTo: content.centerXAnchor),
            errorLabel.centerYAnchor.constraint(equalTo: content.centerYAnchor),
            errorLabel.widthAnchor.constraint(lessThanOrEqualTo: content.widthAnchor, constant: -80)
        ])
    }

    func present(_ url: URL, from parent: NSWindow?) {
        guard let panel = window, let screen = parent?.screen ?? NSScreen.main else { return }
        panel.parent?.removeChildWindow(panel)
        sourceWindow = parent
        fileURL = url
        filename.stringValue = url.lastPathComponent
        filename.toolTip = url.path
        panel.title = "查看图片 — " + url.lastPathComponent
        let image = NSImage(contentsOf: url)
        imageView.image = image?.isValid == true ? image : nil
        imageView.setAccessibilityLabel(url.lastPathComponent)
        errorLabel.isHidden = hasImage
        let exists = FileManager.default.fileExists(atPath: url.path)
        errorLabel.stringValue = exists
            ? "无法读取这张图片，文件可能已损坏或格式不受支持。"
            : "图片文件已移动或删除，无法预览。"
        revealButton.isEnabled = exists
        panel.setFrame(screen.frame, display: true)
        parent?.addChildWindow(panel, ordered: .above)
        panel.makeKeyAndOrderFront(nil)
    }

    @objc func dismiss() {
        if let panel = window {
            panel.parent?.removeChildWindow(panel)
            panel.orderOut(nil)
        }
        imageView.image = nil
        fileURL = nil
        sourceWindow?.makeKeyAndOrderFront(nil)
    }

    @objc private func revealInFinder() {
        if let fileURL { NSWorkspace.shared.activateFileViewerSelecting([fileURL]) }
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
}

// MARK: - Image editing canvas (coordinates are relative to the oriented image)
private struct ImageMark: Equatable {
    let tool: Int
    var points: [CGPoint]
    let width: CGFloat
    let color: NSColor
}
private final class ImageEditCanvas: NSView {
    override var isFlipped: Bool { true }
    var image: CGImage?
    var marks: [ImageMark] = []
    var tool = 1
    var brushWidth: CGFloat { tool == 2 ? 3 : 24 }
    var brushColor: NSColor = .systemRed
    private var drawing = false
    var imageRect: CGRect {
        guard let image else { return .zero }
        let scale = min(max(1, bounds.width - 24) / CGFloat(image.width), max(1, bounds.height - 24) / CGFloat(image.height))
        let size = CGSize(width: CGFloat(image.width) * scale, height: CGFloat(image.height) * scale)
        return CGRect(x: (bounds.width-size.width)/2, y: (bounds.height-size.height)/2, width: size.width, height: size.height)
    }
    func load(_ url: URL) {
        marks = []; drawing = false
        if let source = CGImageSourceCreateWithURL(url as CFURL, nil) {
            image = CGImageSourceCreateThumbnailAtIndex(source, 0, [kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true, kCGImageSourceThumbnailMaxPixelSize: 16384] as CFDictionary)
        } else { image = nil }
        needsDisplay = true
    }
    override func draw(_ dirtyRect: NSRect) {
        guard let image else { return }
        let rect = imageRect
        NSImage(cgImage: image, size: .zero).draw(in: rect)
        guard let context = NSGraphicsContext.current?.cgContext else { return }
        context.saveGState(); context.clip(to: rect)
        context.translateBy(x: rect.minX, y: rect.minY)
        // Composite the selection once so crossing strokes share one tint.
        context.saveGState()
        context.setAlpha(0.32)
        context.beginTransparencyLayer(auxiliaryInfo: nil)
        for mark in marks where mark.tool != 2 {
            drawMark(mark, in: context, width: rect.width, height: rect.height, mask: false)
        }
        context.endTransparencyLayer()
        context.restoreGState()
        for mark in marks where mark.tool == 2 {
            drawMark(mark, in: context, width: rect.width, height: rect.height, mask: false)
        }
        context.restoreGState()
    }
    override func mouseDown(with event: NSEvent) {
        guard image != nil else { return }
        let point = convert(event.locationInWindow, from: nil), rect = imageRect
        guard rect.contains(point) else { return }
        drawing = true
        marks.append(ImageMark(tool: tool, points: [normalized(point)], width: brushWidth / rect.width, color: brushColor))
        needsDisplay = true
    }
    override func mouseDragged(with event: NSEvent) {
        guard drawing, !marks.isEmpty else { return }
        let point = normalized(convert(event.locationInWindow, from: nil))
        guard marks[marks.count-1].points.last != point else { return }
        marks[marks.count-1].points.append(point)
        needsDisplay = true
    }
    override func mouseUp(with event: NSEvent) {
        if drawing { mouseDragged(with: event) }; drawing = false
    }
    private func normalized(_ point: CGPoint) -> CGPoint {
        let r = imageRect
        return CGPoint(x: min(1, max(0, (point.x-r.minX)/r.width)), y: min(1, max(0, (point.y-r.minY)/r.height)))
    }
    private func drawMark(_ mark: ImageMark, in ctx: CGContext, width: CGFloat, height: CGFloat, mask: Bool) {
        guard let first = mark.points.first, let last = mark.points.last else { return }
        let color = mask ? NSColor.white : mark.tool == 2 ? mark.color : NSColor.systemBlue
        ctx.setFillColor(color.cgColor); ctx.setStrokeColor(color.cgColor)
        if mark.tool == 0 {
            ctx.fill(CGRect(x: min(first.x,last.x)*width, y: min(first.y,last.y)*height,
                width: max(0.002,abs(first.x-last.x))*width, height: max(0.002,abs(first.y-last.y))*height))
        } else {
            ctx.setLineWidth(mark.width * width); ctx.setLineCap(.round); ctx.setLineJoin(.round)
            ctx.beginPath(); ctx.move(to: CGPoint(x: first.x*width,y: first.y*height))
            for point in mark.points.dropFirst() { ctx.addLine(to: CGPoint(x: point.x*width,y: point.y*height)) }
            if mark.points.count == 1 { ctx.fillEllipse(in: CGRect(x: (first.x-mark.width/2)*width, y: first.y*height-mark.width*width/2, width: mark.width*width,height: mark.width*width)) }
            else { ctx.strokePath() }
        }
    }
    func export(to directory: URL) throws -> (base: URL, mask: URL?, guide: URL?) {
        guard let image else { throw ImageGenerationService.ImageError("无法读取原图") }
        let ratio = Double(image.width)/Double(image.height)
        guard ratio >= 0.125, ratio <= 8 else { throw ImageGenerationService.ImageError("参考图宽高比需要在 1:8 到 8:1 之间") }
        let area = Double(image.width)*Double(image.height)
        let scale = sqrt(min(2048*2048, max(512*512, area))/area)
        let w = max(1,Int(Double(image.width)*scale)), h = max(1,Int(Double(image.height)*scale))
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        func render(_ kind: Int) throws -> URL {
            let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: w, pixelsHigh: h, bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
            let ctx = NSGraphicsContext(bitmapImageRep: bitmap)!.cgContext
            ctx.setFillColor((kind == 1 ? NSColor.black : NSColor.white).cgColor); ctx.fill(CGRect(x: 0,y: 0,width: w,height: h))
            if kind != 1 { ctx.interpolationQuality = .high; ctx.draw(image, in: CGRect(x: 0,y: 0,width: w,height: h)) }
            ctx.translateBy(x: 0,y: CGFloat(h)); ctx.scaleBy(x: 1,y: -1)
            if kind == 1 { ctx.setShouldAntialias(false) }
            if kind != 0 {
                for mark in marks where kind == 1 || mark.tool == 2 { drawMark(mark,in:ctx,width:CGFloat(w),height:CGFloat(h),mask:kind == 1) }
            }
            let file = directory.appendingPathComponent("\(UUID().uuidString)-\(kind).png")
            guard let data = bitmap.representation(using: .png, properties: [:]) else { throw ImageGenerationService.ImageError("无法导出编辑图片") }
            try data.write(to: file, options: .atomic); return file
        }
        return (try render(0), marks.isEmpty ? nil : try render(1), marks.contains { $0.tool == 2 } ? try render(2) : nil)
    }
    func undoMark() { if !marks.isEmpty { marks.removeLast(); needsDisplay = true } }
    func clearMarks() { marks = []; needsDisplay = true }
}

private final class ImageEditorView: NSView {
    let canvas = ImageEditCanvas()
    private let input = NSTextField(string: "")
    private let status = NSTextField(wrappingLabelWithString: "")
    private let tools = NSSegmentedControl(labels: ["框选", "涂抹", "画笔"], trackingMode: .selectOne, target: nil, action: nil)
    private let generate = NSButton(title: "生成修改", target: nil, action: nil)
    private let color = NSColorWell()
    var onClose: (() -> Void)?
    var onPreview: (() -> Void)?
    private var sourceDigest: SHA256.Digest?
    var submissionStatus: ((ImageEditKey) -> String?)?
    var onGenerate: ((JSON, ImageEditKey) -> String)?
    private(set) var fileURL: URL?
    init() {
        super.init(frame: .zero)
        appearance = NSAppearance(named: .darkAqua)
        wantsLayer = true
        DesktopTheme.install(in: self)
        func iconButton(_ symbol: String, _ label: String, _ action: Selector) -> NSButton {
            let image = NSImage(systemSymbolName: symbol, accessibilityDescription: label)!
            let button = NSButton(image: image, target: self, action: action)
            button.isBordered = false
            button.toolTip = label
            button.setAccessibilityLabel(label)
            button.widthAnchor.constraint(equalToConstant: 26).isActive = true
            return button
        }
        let close = iconButton("xmark", "关闭编辑", #selector(closeEditor))
        let full = iconButton("arrow.up.left.and.arrow.down.right", "全屏查看", #selector(preview))
        let undo = iconButton("arrow.uturn.backward", "撤销标注", #selector(undo))
        let clear = iconButton("trash", "清空标注", #selector(clear))
        tools.target = self
        tools.action = #selector(toolChanged)
        tools.selectedSegment = 1
        tools.setAccessibilityLabel("标注工具")
        color.color = .systemRed
        color.target = self
        color.action = #selector(colorChanged)
        color.isHidden = true
        color.widthAnchor.constraint(equalToConstant: 30).isActive = true
        let toolbar = NSStackView(views: [tools, color, undo, clear])
        toolbar.spacing = 5
        toolbar.edgeInsets = NSEdgeInsets(top: 6, left: 8, bottom: 6, right: 8)
        toolbar.wantsLayer = true
        toolbar.layer?.backgroundColor = DesktopTheme.navy.withAlphaComponent(0.94).cgColor
        toolbar.layer?.cornerRadius = 10
        toolbar.layer?.borderWidth = 1
        toolbar.layer?.borderColor = NSColor.white.withAlphaComponent(0.16).cgColor
        let windowControls = NSStackView(views: [close, full])
        windowControls.orientation = .horizontal
        windowControls.spacing = 8
        windowControls.translatesAutoresizingMaskIntoConstraints = false
        addSubview(windowControls)
        windowControls.topAnchor.constraint(equalTo: topAnchor, constant: 12).isActive = true
        windowControls.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 16).isActive = true
        input.placeholderString = "描述你希望如何修改这张图…"
        input.setAccessibilityLabel("图片修改描述")
        input.cell?.isScrollable = true
        generate.target = self
        generate.action = #selector(submit)
        generate.bezelStyle = .rounded
        generate.setContentCompressionResistancePriority(.required, for: .horizontal)
        input.setContentHuggingPriority(.defaultLow, for: .horizontal)
        input.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        input.target = self
        input.action = #selector(submit)
        let composer = NSStackView(views: [input, generate])
        canvas.addSubview(toolbar)
        toolbar.translatesAutoresizingMaskIntoConstraints = false
        toolbar.centerXAnchor.constraint(equalTo: canvas.centerXAnchor).isActive = true
        toolbar.topAnchor.constraint(equalTo: canvas.topAnchor, constant: 14).isActive = true
        toolbar.heightAnchor.constraint(greaterThanOrEqualToConstant: 34).isActive = true
        let rows = NSStackView(views: [canvas, composer, status])
        rows.orientation = .vertical
        rows.alignment = .leading
        rows.spacing = 10
        rows.translatesAutoresizingMaskIntoConstraints = false
        addSubview(rows)
        for item in [canvas, composer, status] {
            item.widthAnchor.constraint(equalTo: rows.widthAnchor).isActive = true
        }
        canvas.heightAnchor.constraint(greaterThanOrEqualToConstant: 160).isActive = true
        canvas.setContentHuggingPriority(.defaultLow, for: .vertical)
        NSLayoutConstraint.activate([rows.leadingAnchor.constraint(equalTo: leadingAnchor,constant: 14),rows.trailingAnchor.constraint(equalTo: trailingAnchor,constant: -14),rows.topAnchor.constraint(equalTo: topAnchor,constant: 18),rows.bottomAnchor.constraint(equalTo: bottomAnchor,constant: -14)])
    }
    func present(_ url: URL) {
        fileURL = url
        canvas.load(url)
        sourceDigest = (try? Data(contentsOf: url, options: .mappedIfSafe)).map { SHA256.hash(data: $0) }
        status.stringValue = canvas.image == nil ? "图片已移动、删除或无法读取。" : ""
        status.isHidden = canvas.image != nil
        isHidden = false
    }
    @objc private func closeEditor() { onClose?() }
    @objc private func preview() { onPreview?() }
    @objc private func toolChanged() {
        canvas.tool = tools.selectedSegment
        color.isHidden = canvas.tool != 2
    }
    @objc private func colorChanged(_ sender: NSColorWell) { canvas.brushColor = sender.color }
    @objc private func undo() { canvas.undoMark() }
    @objc private func clear() { canvas.clearMarks() }
    @objc private func submit() {
        status.isHidden = false
        let text = input.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { status.stringValue = "请先填写修改描述。"; return }
        guard let sourceDigest else { status.stringValue = "无法读取原图。"; return }
        let edit = ImageEditKey(source: sourceDigest, prompt: text,
                                quality: "1K", marks: canvas.marks)
        if let message = submissionStatus?(edit) {
            status.stringValue = message
            return
        }
        do {
            let root = FileManager.default.urls(for: .applicationSupportDirectory,in: .userDomainMask)[0].appendingPathComponent("CodexGLM/ImageEdits")
            let exported = try canvas.export(to: root)
            var args: JSON = ["prompt": text, "image_paths": [exported.base.path], "quality": edit.quality, "size": "auto"]
            if let mask = exported.mask { args["mask_path"] = mask.path; args["prompt"] = text + "。只修改遮罩区域，保留其余内容。" }
            if let guide = exported.guide { args["image_paths"] = [exported.base.path,guide.path]; args["prompt"] = (args["prompt"] as! String) + " 第二张为画笔绘制提示，按其颜色与形状修改第一张原图。" }
            status.stringValue = onGenerate?(args, edit) ?? "请等待会话连接就绪后重试。"
        } catch { status.stringValue = error.localizedDescription }
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
}

// MARK: - Main window

private final class UserQuestionCard: NSBox {
    private let questions: [JSON]
    private var fields: [NSTextField] = []
    private var optionGroups: [[NSButton]] = []
    private let sendButton = NSButton(title: "发送", target: nil, action: nil)
    private let skipButton = NSButton(title: "跳过", target: nil, action: nil)
    private let stateLabel = NSTextField(labelWithString: "问题 · 等待你的回答")
    var onSubmit: ((JSON, String) -> Bool)?
    var isPending: Bool { onSubmit != nil }

    init(questions: [JSON]) {
        self.questions = questions
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        setContentHuggingPriority(.defaultLow, for: .horizontal)
        setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        boxType = .custom
        titlePosition = .noTitle
        cornerRadius = 14
        fillColor = .controlBackgroundColor
        borderColor = .separatorColor
        contentViewMargins = NSSize(width: 16, height: 14)
        let stack = NSStackView()
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 10
        stack.translatesAutoresizingMaskIntoConstraints = false
        contentView!.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: contentView!.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: contentView!.trailingAnchor),
            stack.topAnchor.constraint(equalTo: contentView!.topAnchor),
            stack.bottomAnchor.constraint(equalTo: contentView!.bottomAnchor)
        ])
        stack.addArrangedSubview(stateLabel)
        for (index, question) in questions.enumerated() {
            // AppKit radio buttons in one group must have their own parent view.
            let section = NSStackView()
            section.orientation = .vertical
            section.alignment = .leading
            section.spacing = 8
            stack.addArrangedSubview(section)
            section.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
            stack.setCustomSpacing(14, after: section)
            let label = NSTextField(wrappingLabelWithString: stringValue(question["question"]) ?? "")
            if questions.count > 1 { label.stringValue = "\(index + 1). " + label.stringValue }
            section.addArrangedSubview(label)
            label.widthAnchor.constraint(equalTo: section.widthAnchor).isActive = true
            var buttons: [NSButton] = []
            for option in (question["options"] as? [JSON] ?? []).prefix(4) {
                guard let title = option["label"] as? String else { continue }
                let button = NSButton(radioButtonWithTitle: title, target: self, action: #selector(selectOption(_:)))
                button.toolTip = option["description"] as? String
                button.state = .off
                button.lineBreakMode = .byTruncatingTail
                section.addArrangedSubview(button)
                button.widthAnchor.constraint(lessThanOrEqualTo: section.widthAnchor).isActive = true
                buttons.append(button)
            }
            optionGroups.append(buttons)
            let field: NSTextField = question["isSecret"] as? Bool == true ? NSSecureTextField() : NSTextField()
            field.placeholderString = "或自行填写回复"
            field.target = self
            field.action = #selector(submitAnswers)
            section.addArrangedSubview(field)
            field.widthAnchor.constraint(equalTo: section.widthAnchor).isActive = true
            fields.append(field)
        }
        sendButton.target = self
        sendButton.action = #selector(submitAnswers)
        sendButton.bezelStyle = .rounded
        skipButton.target = self
        skipButton.action = #selector(skipAnswers)
        skipButton.bezelStyle = .rounded
        stack.addArrangedSubview(NSStackView(views: [skipButton, sendButton]))
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    @objc private func selectOption(_ sender: NSButton) {
        for group in optionGroups where group.contains(sender) {
            group.forEach { $0.state = $0 === sender ? .on : .off }
        }
    }
    @objc private func submitAnswers() { submit(skip: false) }
    @objc private func skipAnswers() { submit(skip: true) }
    private func submit(skip: Bool) {
        guard let onSubmit else { return }
        var answers: JSON = [:]
        var summary: [String] = []
        for (index, question) in questions.enumerated() {
            let text = fields[index].stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
            let selected = optionGroups[index].first { $0.state == .on }?.title ?? ""
            let answer = skip ? "" : (text.isEmpty ? selected : text)
            if !skip && answer.isEmpty {
                stateLabel.stringValue = "请回答所有问题，或选择跳过"
                return
            }
            answers[question["id"] as! String] = ["answers": answer.isEmpty ? [] : [answer]]
            summary.append(question["isSecret"] as? Bool == true ? "已填写私密回答" : answer)
        }
        guard onSubmit(answers, skip ? "已跳过问题" : summary.joined(separator: "；")) else {
            stateLabel.stringValue = "回复未发送"
            return
        }
        finish(skip ? "已跳过 · 未提供答案" : "已发送")
    }
    #if CONNECTION_TESTS
    static func testInteractions() {
        let questions: [JSON] = [
            ["id": "style", "question": "沟通方式？", "options": [["label": "简短直接"], ["label": "多解释一点"]]],
            ["id": "scope", "question": "范围？", "options": [["label": "只改当前项目"], ["label": "也更新说明文档"]]]
        ]
        let card = UserQuestionCard(questions: questions)
        var results: [JSON] = []
        card.onSubmit = { answers, _ in results.append(answers); return true }
        card.submit(skip: false)
        precondition(results.isEmpty) // Never submit an implicit default.
        card.optionGroups[0][0].performClick(nil)
        card.optionGroups[1][0].performClick(nil)
        card.optionGroups[0][1].performClick(nil)
        precondition(card.optionGroups[0][0].state == .off)
        precondition(card.optionGroups[0][1].state == .on)
        precondition(card.optionGroups[1][0].state == .on)
        card.submit(skip: false)
        precondition((results[0]["style"] as? JSON)?["answers"] as? [String] == ["多解释一点"])
        precondition((results[0]["scope"] as? JSON)?["answers"] as? [String] == ["只改当前项目"])
        precondition(!card.sendButton.isEnabled && !card.fields[0].isEnabled)
        card.submit(skip: false)
        precondition(results.count == 1)
        let skipped = UserQuestionCard(questions: questions)
        skipped.onSubmit = { answers, _ in results.append(answers); return true }
        skipped.submit(skip: true)
        precondition((results[1]["style"] as? JSON)?["answers"] as? [String] == [])
        let custom = UserQuestionCard(questions: [questions[0]])
        custom.optionGroups[0][0].state = .on
        custom.fields[0].stringValue = "自定义方式"
        custom.onSubmit = { _, _ in false }
        custom.submit(skip: false)
        precondition(custom.sendButton.isEnabled && custom.fields[0].stringValue == "自定义方式")
        custom.onSubmit = { answers, _ in results.append(answers); return true }
        custom.submit(skip: false)
        precondition((results[2]["style"] as? JSON)?["answers"] as? [String] == ["自定义方式"])
    }

    func testSubmit(text: String) {
        fields[0].stringValue = text
        sendButton.performClick(nil)
    }
    #endif
    func finish(_ state: String) {
        onSubmit = nil
        stateLabel.stringValue = state
        sendButton.isEnabled = false
        skipButton.isEnabled = false
        fields.forEach { $0.isEnabled = false }
        optionGroups.flatMap { $0 }.forEach { $0.isEnabled = false }
    }
}

final class MainWindowController: NSObject, AppServerClientDelegate, NSTextViewDelegate, NSSplitViewDelegate {
    private final class CommandRows {
        weak var inspector: ActivityRow?
        weak var conversation: ActivityRow?

        init(inspector: ActivityRow, conversation: ActivityRow) {
            self.inspector = inspector
            self.conversation = conversation
        }

        func setStatus(_ status: ActivityRow.CommandStatus) {
            inspector?.setCommandStatus(status)
            conversation?.setCommandStatus(status)
        }
    }

    private(set) var conversationView: NSView!
    var window: NSWindow?
    private let imagePreviewController = ImagePreviewController()
    private let imageEditor = ImageEditorView()
    private weak var inspectorContainer: NSView?
    private var inspectorContents: [NSView] = []
    private var imageEditorCollapsedHistory = false
    private let apiSettingsStore = LocalAPISettingsStore()
    private let client = AppServerClient()
    var requestNewTaskWindow: ((URL?) -> Void)?
    var requestHistoryWindow: ((String, URL?) -> Void)?
    var historyDidUpdate: (([JSON]) -> Void)?
    var historyDidDelete: ((String) -> Void)?
    private let startupWorkspaceURL: URL?
    private var startupThreadID: String?
    private var apiKey: String?
    private var apiOrigin = defaultAPIOrigin
    private var workspaceURL: URL?
    private var threadID: String?
    private var historyPreview: String?
    var activeThreadID: String? { threadID ?? startupThreadID }
    private var activeImageEdits: [ImageEditKey] = []
    private var isBusy = false {
        didSet { if !isBusy { activeImageEdits.removeAll() } }
    }
    private var processingStartedAt: TimeInterval?
    private var processingTimer: Timer?
    private let composerHint = RoundedLabel("Enter 发送 · Shift + Enter 换行 · 仅在需要时请求执行权限", color: .tertiaryLabelColor, size: 11)
    private var isPaused = false
    private var resumeRequested = false
    private var isPresentingAPIKey = false
    private var updateButton: NSButton?
    private var latestUpdate: DesktopUpdate?
    private var manualCheckPending = false
    private var updateState = "idle"
    private var apiSettingsSheet: NSWindow?
    private var apiSiteField: NSTextField?
    private var apiModelField: NSComboBox?
    private var apiKeyField: NSSecureTextField?
    private var apiValidationLabel: NSTextField?
    private var isSelectingProject = false
    private var deletingThreadID: String?
    private var bulkDeleteQueue: [String] = []
    private var bulkDeleteProjectName: String?
    private var bulkDeleteIncludesCurrent = false
    private var bulkDeleteDeletedCount = 0
    private var bulkDeleteFailedCount = 0
    private var currentAssistantBubble: MessageBubble?
    private weak var latestUserBubble: MessageBubble?
    private var reasoningBubble: ReasoningSummaryView?
    private var selectedModel = defaultModel
    private var selectedReasoningEffort = defaultReasoningEffort
    private var customModels: [String] = []
    private var executionMode: ExecutionMode = .ask
    private var attachments: [URL] = []
    private var pendingDirections: [PendingDirection] = []
    private var pendingDispatchToken: UUID?
    private weak var activeActivityRow: ActivityRow?
    private weak var activeConversationActivityRow: ActivityRow?
    private var commandActivityRows: [String: CommandRows] = [:]
    private var deferredHistoryEntries: [HistoryDisplayEntry] = []
    private weak var olderMessagesButton: NSButton?
    private var deferredQuestionPositions: [ObjectIdentifier: Int] = [:]
    private var historyButtons: [HistoryButton] = []
    private var historyHeaders: [String: ProjectHistoryHeader] = [:]
    private let emptyHistoryLabel = RoundedLabel("暂无历史会话", color: .tertiaryLabelColor, size: 11)
    private var historyRows: [(id: String, title: String, cwd: String)] = []
    private let initialHistoryEntryLimit = 40
    private let historyEntryBatchSize = 30
    private let maximumVisibleConversationEntries = 120
    private let maximumExtractedDocumentCharacters = 120_000
    private let maximumExtractedDocumentBytes = 8 * 1024 * 1024
    private var isShowingWelcome = false

    private let workspaceButton = NSButton(title: "选择项目文件夹", target: nil, action: nil)
    private let sidebarToggleButton = NSButton(title: "", target: nil, action: nil)
    private let collapsedSidebarButton = NSButton(title: "", target: nil, action: nil)
    private var headerTitleLeading: NSLayoutConstraint?
    private weak var mainSplitView: NSSplitView?
    private var sidebarCollapsed = false
    private let headerProject = RoundedLabel("AI筑手", color: .labelColor, size: 16, weight: .semibold)
    private weak var apiSettingsButton: NSButton?
    private let inspectorService = RoundedLabel("Responses API · 官方 App Server", color: .secondaryLabelColor, size: 11)
    private let statusLabel = RoundedLabel("● 未连接", color: .systemOrange, size: 12)
    private var questionCards: [String: UserQuestionCard] = [:]
    private let pendingQuestionsButton = NSButton(title: "待回答", target: nil, action: nil)
    private let messagesStack = NSStackView()
    private let activitiesStack = NSStackView()
    private let historyStack = NSStackView()
    private let chatScroll = ConversationScrollView()
    private let activityScroll = ConversationScrollView()
    private let composer = AttachmentTextView()
    private let composerScroll = NSScrollView()
    private let inputBox = AttachmentDropBox()
    private let addButton = NSButton(title: "+", target: nil, action: nil)
    private let attachmentCardsScroll = NSScrollView()
    private let attachmentCardsStack = NSStackView()
    private let modelSelector = NSPopUpButton(frame: .zero, pullsDown: true)
    private let permissionPopup = NSPopUpButton(frame: .zero, pullsDown: false)
    private var composerTopConstraint: NSLayoutConstraint?
    private var inputBoxHeightConstraint: NSLayoutConstraint?
    private let sendButton = NSButton(title: "发送", target: nil, action: nil)
    private let stopButton = NSButton(title: "■", target: nil, action: nil)
    private let pendingDirectionBar = NSBox()
    private let pendingDirectionLabel = RoundedLabel("", color: .secondaryLabelColor, size: 11)
    private let pendingDirectionsScroll = NSScrollView()
    private let pendingDirectionsStack = NSStackView()
    private var pendingDirectionsScrollHeight: NSLayoutConstraint?
    private var pendingDirectionsStackHeight: NSLayoutConstraint?
    private let pendingDirectionButton = NSButton(title: "调整方向", target: nil, action: nil)
    private let pendingDirectionDeleteButton = NSButton(title: "清空", target: nil, action: nil)
    private var pendingDirectionHeight: NSLayoutConstraint?
    private let removeProjectButton = NSButton(title: "移除当前项目", target: nil, action: nil)
    init(hostWindow: NSWindow? = nil, workspaceURL: URL? = nil, resumeThreadID: String? = nil) {
        startupWorkspaceURL = workspaceURL
        self.workspaceURL = workspaceURL
        startupThreadID = resumeThreadID
        let testWindow = hostWindow == nil ? NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 1380, height: 860),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered, defer: false) : nil
        window = hostWindow ?? testWindow
        conversationView = hostWindow == nil
            ? testWindow!.contentView!
            : NSView(frame: NSRect(x: 0, y: 0, width: 1380, height: 860))
        conversationView.autoresizingMask = [.width, .height]
        conversationView.wantsLayer = true
        conversationView.layer?.backgroundColor = NSColor(calibratedWhite: 0.055, alpha: 1).cgColor
        super.init()
        client.delegate = self
        buildUI()
        NotificationCenter.default.addObserver(self,
                                               selector: #selector(runningTaskStateChanged),
                                               name: .taskRunningStateChanged,
                                               object: nil)
    }

    deinit {
        processingTimer?.invalidate()
        NotificationCenter.default.removeObserver(self)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func beginStartup() {
        if let path = ProcessInfo.processInfo.environment["CODEX_GLM_IMAGE_PREVIEW_TEST_PATH"] {
            appendMessage(role: "你", text: "查看建模过程中的截图")
            appServerDidReceiveActivity("查看图片", detail: path, isError: false)
            if let snapshot = ProcessInfo.processInfo.environment["ZHUSHOU_IMAGE_EDITOR_SNAPSHOT"] {
                DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in
                    guard let self else { return }
                    self.showImageEditor(URL(fileURLWithPath: path))
                    self.conversationView.layoutSubtreeIfNeeded()
                    if let bitmap = self.conversationView.bitmapImageRepForCachingDisplay(in: self.conversationView.bounds) {
                        self.conversationView.cacheDisplay(in: self.conversationView.bounds,to: bitmap)
                        try? bitmap.representation(using: .png,properties: [:])?.write(to: URL(fileURLWithPath: snapshot))
                    }
                }
            }
            return
        }
        if let documentPath = ProcessInfo.processInfo.environment["CODEX_GLM_DOCUMENT_TEST_PATH"] {
            runDocumentSelfTest(path: documentPath)
            return
        }
        if ProcessInfo.processInfo.environment["CODEX_GLM_CLIPBOARD_TEST"] == "1" {
            runClipboardSelfTest()
            return
        }
        if ProcessInfo.processInfo.environment["CODEX_GLM_ATTACHMENT_TEST"] == "1" {
            runAttachmentSelfTest()
            return
        }
        if ProcessInfo.processInfo.environment["CODEX_GLM_LAYOUT_TEST"] == "1" {
            runLayoutSelfTest()
            return
        }
        if ProcessInfo.processInfo.environment["CODEX_GLM_API_SETTINGS_TEST"] == "1" {
            presentAPIKeyPrompt()
            return
        }
        restoreSettings()
    }

    private func runClipboardSelfTest() {
        composer.paste(nil)
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.conversationView.layoutSubtreeIfNeeded()
            NSLog("CodexGLM clipboard test: count=%d previewHidden=%d pasteboardTypes=%@",
                  self.attachments.count,
                  self.attachmentCardsScroll.isHidden ? 1 : 0,
                  NSPasteboard.general.types?.map(\.rawValue).joined(separator: ",") ?? "none")
        }
    }

    private func runDocumentSelfTest(path: String) {
        let url = URL(fileURLWithPath: path)
        attachments = [url]
        updateAttachmentLabel()
        let items = inputItems(text: "请概括这篇文档")
        let extractedText = items.compactMap { $0["text"] as? String }.dropFirst().joined(separator: "\n")
        NSLog("CodexGLM document test: file=%@ items=%d extractedCharacters=%d containsBody=%d",
              url.lastPathComponent,
              items.count,
              extractedText.count,
              extractedText.isEmpty ? 0 : 1)
    }

    private func runAttachmentSelfTest() {
        let image = NSImage(size: NSSize(width: 240, height: 140))
        image.lockFocus()
        NSColor.systemBlue.setFill()
        NSBezierPath(rect: NSRect(x: 0, y: 0, width: 240, height: 140)).fill()
        NSColor.white.setFill()
        NSBezierPath(ovalIn: NSRect(x: 82, y: 32, width: 76, height: 76)).fill()
        image.unlockFocus()

        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.writeObjects([image])
        composer.paste(nil)
        composer.string = "图片已经通过 Command-V 加入输入框"

        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.conversationView.layoutSubtreeIfNeeded()
            NSLog("CodexGLM attachment test: count=%d previewHidden=%d composerTop=%.0f inputHeight=%.0f",
                  self.attachments.count,
                  self.attachmentCardsScroll.isHidden ? 1 : 0,
                  self.composerTopConstraint?.constant ?? -1,
                  self.inputBoxHeightConstraint?.constant ?? -1)
        }
    }

    private func runLayoutSelfTest() {
        let longPath = "/private/tmp/react-sam-main/src/components/" + String(repeating: "very-long-directory/", count: 14) + "SegmentDrawer.tsx"
        setWorkspace(URL(fileURLWithPath: "/private/tmp/xbs-ai-ui", isDirectory: true))
        updateHistory([
            ["id": "thread-1", "cwd": "/private/tmp/nanmingqu_demo_ui", "preview": "规划排水项目侧边栏"],
            ["id": "thread-2", "cwd": "/private/tmp/nanmingqu_demo_ui", "preview": "新增调度优化页面"],
            ["id": "thread-3", "cwd": "/private/tmp/xbs-ai-ui", "preview": "支持最多 3 张参考图"],
            ["id": "thread-4", "cwd": "/private/tmp/xbs-ai-ui", "preview": "建设方案文案改为流式输出"],
            ["id": "thread-5", "cwd": "/private/tmp/xbs-ai-ui", "preview": "沟通文章 API key 后端配置"],
            ["id": "thread-6", "cwd": "/private/tmp/flux-express", "preview": "修复图片生成超时问题"]
        ])
        setHeaderTitle("https://github.com/example/react-sam.git " + String(repeating: "这是一个很长的项目任务标题", count: 18))
        for index in 1...10 {
            let command = "/bin/zsh -lc 'apply_patch <<PATCH' # \(index)\n" + String(repeating: "+ update public/sam/app.js with a long line of patch output\n", count: 70)
            appendActivity("准备执行命令", detail: command, error: false)
            appendConversationActivity("准备执行命令", detail: command, error: false)
        }
        var history: [HistoryDisplayEntry] = []
        for index in 1...300 {
            history.append(.message(role: "你", text: "第 \(index) 条测试消息 " + longPath))
            history.append(.reasoning("第 \(index) 条思考摘要 " + longPath))
            history.append(.message(role: "Agent", text: "第 \(index) 条回答 " + String(repeating: "历史内容 ", count: 20)))
        }
        let renderStarted = CFAbsoluteTimeGetCurrent()
        renderHistory(history)
        let renderElapsed = CFAbsoluteTimeGetCurrent() - renderStarted
        let patchOutput = "/bin/zsh -lc 'apply_patch <<PATCH'\n" + String(repeating: "+ update public/sam/app.js with a long line of patch output\n", count: 70)
        appendConversationActivity("准备执行命令", detail: patchOutput, error: false)
        appendMessage(role: "Agent", text: "配置已更新，正在检查结果。")
        isBusy = true
        appServerDidUpdateCommand(itemID: "layout-test-command", command: "检查项目配置", output: "", completed: false)
        if let window {
            var frame = window.frame
            frame.size = NSSize(width: 980, height: 650)
            window.setFrame(frame, display: true)
        }
        DispatchQueue.main.async { [weak self] in
            guard let self, let window = self.window else { return }
            self.conversationView.layoutSubtreeIfNeeded()
            let fitting = self.conversationView.fittingSize
            self.chatScroll.cancelScheduledScroll()
            self.scrollChatToBottom(force: true)
            NSLog("CodexGLM layout test: frame=%.0fx%.0f min=%.0fx%.0f fitting=%.0fx%.0f",
                  window.frame.width, window.frame.height,
                  window.minSize.width, window.minSize.height,
                  fitting.width, fitting.height)
            NSLog("CodexGLM history test: total=%d rendered=%d deferred=%d elapsed=%.4fs",
                  history.count, self.messagesStack.arrangedSubviews.count,
                  self.deferredHistoryEntries.count, renderElapsed)
            let first = self.activitiesStack.arrangedSubviews.first?.frame ?? .zero
            let last = self.messagesStack.arrangedSubviews.last?.frame ?? .zero
            NSLog("CodexGLM activity test: first=%.0f,%.0f %.0fx%.0f scrollY=%.0f",
                  first.origin.x, first.origin.y, first.width, first.height,
                  self.activityScroll.contentView.bounds.origin.y)
            NSLog("CodexGLM conversation activity test: last=%.0fx%.0f", last.width, last.height)
        }
    }

    private func buildUI() {
        guard let content = conversationView else { return }
        content.wantsLayer = true
        content.layer?.backgroundColor = NSColor(calibratedWhite: 0.055, alpha: 1).cgColor

        DesktopTheme.install(in: content)
        window?.backgroundColor = DesktopTheme.navy
        window?.titlebarAppearsTransparent = true
        let root = NSSplitView()
        mainSplitView = root
        root.isVertical = true
        root.dividerStyle = .thin
        root.delegate = self
        root.translatesAutoresizingMaskIntoConstraints = false
        content.addSubview(root)
        NSLayoutConstraint.activate([
            root.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            root.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            root.topAnchor.constraint(equalTo: content.topAnchor),
            root.bottomAnchor.constraint(equalTo: content.bottomAnchor)
        ])

        let sidebar = makeSidebar()
        let mainColumn = makeMainColumn()
        let inspector = makeInspector()
        root.addArrangedSubview(sidebar)
        root.addArrangedSubview(mainColumn)
        root.addArrangedSubview(inspector)
        // Let users give more room to history or execution details as needed.
        DispatchQueue.main.async { [weak root] in
            guard let root else { return }
            root.layoutSubtreeIfNeeded()
            root.setPosition(250, ofDividerAt: 0)
            root.setPosition(max(760, root.bounds.width - 320), ofDividerAt: 1)
        }
    }

    func splitView(_ splitView: NSSplitView,
                   constrainMinCoordinate proposedMinimumPosition: CGFloat,
        ofSubviewAt dividerIndex: Int) -> CGFloat {
        if dividerIndex == 0 { return sidebarCollapsed ? 0 : max(proposedMinimumPosition, 190) }
        let leftWidth = splitView.subviews.first?.frame.maxX ?? 190
        return max(proposedMinimumPosition, leftWidth + 450)
    }

    func splitView(_ splitView: NSSplitView,
                   constrainMaxCoordinate proposedMaximumPosition: CGFloat,
                   ofSubviewAt dividerIndex: Int) -> CGFloat {
        if dividerIndex == 0 { return min(proposedMaximumPosition, 440) }
        return min(proposedMaximumPosition, splitView.bounds.width - 220)
    }

    private func makeSidebar() -> NSView {
        let view = NSView()
        let logo = RoundedLabel("AI筑手", color: .white, size: 22, weight: .bold)
        let brandRow = NSView()
        brandRow.translatesAutoresizingMaskIntoConstraints = false
        brandRow.addSubview(logo)
        sidebarToggleButton.target = self
        sidebarToggleButton.action = #selector(toggleSidebar)
        sidebarToggleButton.image = NSImage(systemSymbolName: "sidebar.left", accessibilityDescription: "收起侧栏")
        sidebarToggleButton.imagePosition = .imageOnly
        sidebarToggleButton.setAccessibilityLabel("收起侧栏")
        sidebarToggleButton.bezelStyle = .texturedRounded
        sidebarToggleButton.toolTip = "收起侧栏"
        sidebarToggleButton.translatesAutoresizingMaskIntoConstraints = false
        brandRow.addSubview(sidebarToggleButton)
        NSLayoutConstraint.activate([
            logo.leadingAnchor.constraint(equalTo: brandRow.leadingAnchor),
            logo.centerYAnchor.constraint(equalTo: brandRow.centerYAnchor),
            sidebarToggleButton.trailingAnchor.constraint(equalTo: brandRow.trailingAnchor),
            sidebarToggleButton.centerYAnchor.constraint(equalTo: brandRow.centerYAnchor),
            sidebarToggleButton.widthAnchor.constraint(equalToConstant: 28),
            sidebarToggleButton.heightAnchor.constraint(equalToConstant: 28)
        ])
        let newTask = button("＋ 新建任务", action: #selector(newTask))
        newTask.bezelStyle = .rounded
        let historyTitle = RoundedLabel("历史会话", color: .secondaryLabelColor, size: 11, weight: .medium)
        historyStack.orientation = .vertical
        historyStack.alignment = .leading
        historyStack.spacing = 2
        historyStack.translatesAutoresizingMaskIntoConstraints = false
        let historyScroll = NSScrollView()
        historyScroll.scrollerStyle = .legacy
        historyScroll.drawsBackground = false
        historyScroll.hasVerticalScroller = true
        historyScroll.borderType = .noBorder
        let historyDocument = FlippedDocumentView()
        historyDocument.translatesAutoresizingMaskIntoConstraints = false
        historyScroll.documentView = historyDocument
        historyDocument.addSubview(historyStack)
        historyScroll.setContentHuggingPriority(.defaultLow, for: .vertical)
        historyScroll.setContentCompressionResistancePriority(.defaultLow, for: .vertical)
        historyScroll.translatesAutoresizingMaskIntoConstraints = false
        let historyFitsViewport = historyDocument.heightAnchor.constraint(equalTo: historyScroll.contentView.heightAnchor)
        historyFitsViewport.priority = .defaultLow
        let avatarView = IdenticonView(frame: NSRect(x: 0, y: 0, width: 30, height: 30))
        avatarView.translatesAutoresizingMaskIntoConstraints = false
        let updateButton = NSButton(title: "", target: self, action: #selector(checkUpdateClicked))
        updateButton.isBordered = false
        updateButton.imagePosition = .imageOnly
        updateButton.translatesAutoresizingMaskIntoConstraints = false
        self.updateButton = updateButton
        showUpdateIcon("arrow.clockwise", "检查更新")
        let footer = NSView()
        footer.translatesAutoresizingMaskIntoConstraints = false
        let divider = NSBox()
        divider.boxType = .separator
        divider.translatesAutoresizingMaskIntoConstraints = false
        footer.addSubview(divider)
        footer.addSubview(avatarView)
        footer.addSubview(updateButton)
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self] in self?.refreshDesktopUpdateInfo() }
        let stack = NSStackView(views: [brandRow, spacer(6), newTask, spacer(6), historyTitle, historyScroll, footer])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.distribution = .fill
        stack.spacing = 8
        stack.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 18),
            stack.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -18),
            stack.topAnchor.constraint(equalTo: view.topAnchor, constant: 24),
            stack.bottomAnchor.constraint(equalTo: view.bottomAnchor, constant: -14),
            brandRow.widthAnchor.constraint(equalTo: stack.widthAnchor),
            brandRow.heightAnchor.constraint(equalToConstant: 32),
            newTask.widthAnchor.constraint(equalTo: stack.widthAnchor),
            historyScroll.widthAnchor.constraint(equalTo: stack.widthAnchor),
            historyScroll.heightAnchor.constraint(greaterThanOrEqualToConstant: 160),
            footer.widthAnchor.constraint(equalTo: stack.widthAnchor),
            footer.heightAnchor.constraint(equalToConstant: 48),
            divider.leadingAnchor.constraint(equalTo: footer.leadingAnchor),
            divider.trailingAnchor.constraint(equalTo: footer.trailingAnchor),
            divider.topAnchor.constraint(equalTo: footer.topAnchor),
            updateButton.widthAnchor.constraint(equalToConstant: 32),
            updateButton.heightAnchor.constraint(equalToConstant: 32),
            avatarView.leadingAnchor.constraint(equalTo: footer.leadingAnchor, constant: 4),
            avatarView.centerYAnchor.constraint(equalTo: footer.centerYAnchor),
            avatarView.widthAnchor.constraint(equalToConstant: 30),
            avatarView.heightAnchor.constraint(equalToConstant: 30),
            updateButton.trailingAnchor.constraint(equalTo: footer.trailingAnchor),
            updateButton.centerYAnchor.constraint(equalTo: footer.centerYAnchor),
            historyDocument.widthAnchor.constraint(equalTo: historyScroll.contentView.widthAnchor),
            historyFitsViewport,
            historyStack.leadingAnchor.constraint(equalTo: historyDocument.leadingAnchor),
            historyStack.trailingAnchor.constraint(equalTo: historyDocument.trailingAnchor, constant: -8),
            historyStack.topAnchor.constraint(equalTo: historyDocument.topAnchor),
            historyStack.bottomAnchor.constraint(lessThanOrEqualTo: historyDocument.bottomAnchor)
        ])
        return view
    }

    private func makeMainColumn() -> NSView {
        let view = NSView()
        let header = NSView()
        header.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(header)
        headerProject.maximumNumberOfLines = 1
        headerProject.cell?.wraps = false
        headerProject.cell?.isScrollable = false
        headerProject.cell?.usesSingleLineMode = true
        headerProject.lineBreakMode = .byTruncatingTail
        headerProject.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        header.addSubview(headerProject)
        collapsedSidebarButton.target = self
        collapsedSidebarButton.action = #selector(toggleSidebar)
        collapsedSidebarButton.image = NSImage(systemSymbolName: "sidebar.right", accessibilityDescription: "展开侧栏")
        collapsedSidebarButton.imagePosition = .imageOnly
        collapsedSidebarButton.setAccessibilityLabel("展开侧栏")
        collapsedSidebarButton.bezelStyle = .texturedRounded
        collapsedSidebarButton.toolTip = "展开侧栏"
        collapsedSidebarButton.isHidden = true
        collapsedSidebarButton.translatesAutoresizingMaskIntoConstraints = false
        header.addSubview(collapsedSidebarButton)
        let settings = button("设置 API", action: #selector(editAPIKey))
        apiSettingsButton = settings
        settings.setContentHuggingPriority(.required, for: .horizontal)
        settings.setContentCompressionResistancePriority(.required, for: .horizontal)
        pendingQuestionsButton.target = self
        pendingQuestionsButton.action = #selector(revealPendingQuestion)
        pendingQuestionsButton.bezelStyle = .rounded
        pendingQuestionsButton.toolTip = "跳到下一张待回答的问题卡"
        pendingQuestionsButton.isHidden = true
        let headerActions = NSStackView(views: [pendingQuestionsButton, settings])
        headerActions.orientation = .horizontal
        headerActions.spacing = 8
        headerActions.translatesAutoresizingMaskIntoConstraints = false
        header.addSubview(headerActions)
        NSLayoutConstraint.activate([
            header.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 28),
            header.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -28),
            header.topAnchor.constraint(equalTo: view.topAnchor, constant: 18),
            header.heightAnchor.constraint(equalToConstant: 45),
            collapsedSidebarButton.leadingAnchor.constraint(equalTo: header.leadingAnchor),
            collapsedSidebarButton.centerYAnchor.constraint(equalTo: header.centerYAnchor),
            collapsedSidebarButton.widthAnchor.constraint(equalToConstant: 28),
            collapsedSidebarButton.heightAnchor.constraint(equalToConstant: 28),
            headerProject.heightAnchor.constraint(equalToConstant: 22),
            headerProject.centerYAnchor.constraint(equalTo: header.centerYAnchor),
            headerProject.trailingAnchor.constraint(equalTo: headerActions.leadingAnchor, constant: -20),
            headerActions.trailingAnchor.constraint(equalTo: header.trailingAnchor),
            headerActions.centerYAnchor.constraint(equalTo: header.centerYAnchor)
        ])
        headerTitleLeading = headerProject.leadingAnchor.constraint(equalTo: header.leadingAnchor)
        headerTitleLeading?.isActive = true

        chatScroll.hasVerticalScroller = true
        chatScroll.drawsBackground = false
        chatScroll.translatesAutoresizingMaskIntoConstraints = false
        NotificationCenter.default.addObserver(chatScroll, selector: #selector(ConversationScrollView.cancelScheduledScroll),
                                               name: NSScrollView.willStartLiveScrollNotification, object: chatScroll)
        let document = FlippedDocumentView()
        document.translatesAutoresizingMaskIntoConstraints = false
        chatScroll.documentView = document
        messagesStack.orientation = .vertical
        messagesStack.alignment = .leading
        messagesStack.distribution = .fill
        messagesStack.spacing = 14
        messagesStack.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        messagesStack.translatesAutoresizingMaskIntoConstraints = false
        document.addSubview(messagesStack)
        let chatFitsViewport = document.heightAnchor.constraint(equalTo: chatScroll.contentView.heightAnchor)
        chatFitsViewport.priority = .defaultLow
        NSLayoutConstraint.activate([
            document.widthAnchor.constraint(equalTo: chatScroll.widthAnchor),
            chatFitsViewport,
            messagesStack.leadingAnchor.constraint(equalTo: document.leadingAnchor, constant: 24),
            messagesStack.trailingAnchor.constraint(equalTo: document.trailingAnchor, constant: -24),
            messagesStack.topAnchor.constraint(equalTo: document.topAnchor, constant: 20),
            messagesStack.bottomAnchor.constraint(lessThanOrEqualTo: document.bottomAnchor, constant: -20)
        ])
        view.addSubview(chatScroll)

        inputBox.titlePosition = .noTitle
        inputBox.boxType = .custom
        inputBox.borderType = .lineBorder
        inputBox.borderColor = NSColor(calibratedWhite: 0.22, alpha: 1)
        inputBox.fillColor = NSColor(srgbRed: 0.08, green: 0.12, blue: 0.18, alpha: 0.94)
        inputBox.cornerRadius = 12
        inputBox.onDropFiles = { [weak self] urls in self?.addAttachments(urls) }
        inputBox.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(inputBox)

        workspaceButton.target = self
        workspaceButton.action = #selector(selectProject)
        workspaceButton.bezelStyle = .rounded
        workspaceButton.controlSize = .small
        workspaceButton.image = NSImage(systemSymbolName: "folder", accessibilityDescription: "选择项目文件夹")
        workspaceButton.imagePosition = .imageLeading
        workspaceButton.toolTip = "选择项目工作区"
        workspaceButton.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(workspaceButton)
        updateWorkspaceButton()

        pendingDirectionBar.titlePosition = .noTitle
        pendingDirectionBar.boxType = .custom
        pendingDirectionBar.borderType = .lineBorder
        pendingDirectionBar.borderColor = NSColor(calibratedWhite: 0.25, alpha: 1)
        pendingDirectionBar.fillColor = DesktopTheme.surface
        pendingDirectionBar.cornerRadius = 8
        pendingDirectionBar.isHidden = true
        pendingDirectionBar.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(pendingDirectionBar)
        pendingDirectionLabel.lineBreakMode = .byTruncatingTail
        pendingDirectionLabel.maximumNumberOfLines = 1
        pendingDirectionBar.contentView!.addSubview(pendingDirectionLabel)
        pendingDirectionButton.target = self
        pendingDirectionButton.action = #selector(applyPendingDirection)
        pendingDirectionButton.bezelStyle = .inline
        pendingDirectionButton.translatesAutoresizingMaskIntoConstraints = false
        pendingDirectionBar.contentView!.addSubview(pendingDirectionButton)
        pendingDirectionDeleteButton.target = self
        pendingDirectionDeleteButton.action = #selector(discardPendingDirection)
        pendingDirectionDeleteButton.bezelStyle = .inline
        pendingDirectionDeleteButton.toolTip = "清空待发送队列"
        pendingDirectionDeleteButton.translatesAutoresizingMaskIntoConstraints = false
        pendingDirectionBar.contentView!.addSubview(pendingDirectionDeleteButton)
        pendingDirectionsScroll.drawsBackground = false
        pendingDirectionsScroll.hasVerticalScroller = true
        pendingDirectionsScroll.autohidesScrollers = true
        pendingDirectionsScroll.scrollerStyle = .overlay
        pendingDirectionsScroll.translatesAutoresizingMaskIntoConstraints = false
        pendingDirectionsStack.orientation = .vertical
        pendingDirectionsStack.alignment = .leading
        pendingDirectionsStack.spacing = 0
        pendingDirectionsStack.translatesAutoresizingMaskIntoConstraints = false
        pendingDirectionsScroll.documentView = pendingDirectionsStack
        pendingDirectionBar.contentView!.addSubview(pendingDirectionsScroll)
        pendingDirectionsScrollHeight = pendingDirectionsScroll.heightAnchor.constraint(equalToConstant: 36)
        pendingDirectionsStackHeight = pendingDirectionsStack.heightAnchor.constraint(equalToConstant: 36)
        NSLayoutConstraint.activate([
            pendingDirectionsScroll.leadingAnchor.constraint(equalTo: pendingDirectionBar.contentView!.leadingAnchor, constant: 10),
            pendingDirectionsScroll.trailingAnchor.constraint(equalTo: pendingDirectionBar.contentView!.trailingAnchor, constant: -10),
            pendingDirectionsScroll.topAnchor.constraint(equalTo: pendingDirectionBar.contentView!.topAnchor, constant: 34),
            pendingDirectionsScrollHeight!,
            pendingDirectionsStackHeight!,
            pendingDirectionsStack.leadingAnchor.constraint(equalTo: pendingDirectionsScroll.contentView.leadingAnchor),
            pendingDirectionsStack.topAnchor.constraint(equalTo: pendingDirectionsScroll.contentView.topAnchor),
            pendingDirectionsStack.widthAnchor.constraint(equalTo: pendingDirectionsScroll.contentView.widthAnchor)
        ])
        pendingDirectionHeight = pendingDirectionBar.heightAnchor.constraint(equalToConstant: 0)
        composer.isRichText = false
        composer.isAutomaticQuoteSubstitutionEnabled = false
        composer.font = .systemFont(ofSize: 14)
        composer.textColor = .labelColor
        composer.backgroundColor = .clear
        composer.drawsBackground = false
        composer.delegate = self
        composer.pasteAttachment = { [weak self] pasteboard in
            self?.pasteClipboardAttachment(pasteboard) ?? false
        }
        composer.isVerticallyResizable = true
        composer.isHorizontallyResizable = false
        composer.minSize = .zero
        composer.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        composer.autoresizingMask = [.width]
        composer.textContainerInset = NSSize(width: 0, height: 4)
        composer.textContainer?.containerSize = NSSize(width: 0, height: CGFloat.greatestFiniteMagnitude)
        composer.textContainer?.widthTracksTextView = true
        composer.textContainer?.heightTracksTextView = false
        composer.menu = makeEditContextMenu()
        // The text view grows inside a clipped document area; only the scroll
        // view participates in the composer layout above the fixed toolbar.
        composerScroll.documentView = composer
        composerScroll.drawsBackground = false
        composerScroll.borderType = .noBorder
        composerScroll.hasVerticalScroller = true
        composerScroll.hasHorizontalScroller = false
        composerScroll.autohidesScrollers = true
        composerScroll.scrollerStyle = .legacy
        composerScroll.translatesAutoresizingMaskIntoConstraints = false
        composerScroll.setAccessibilityLabel("消息输入区")
        inputBox.contentView!.addSubview(composerScroll)

        addButton.target = self
        addButton.action = #selector(showAttachmentMenu(_:))
        addButton.bezelStyle = .circular
        addButton.title = ""
        addButton.image = NSImage(systemSymbolName: "plus", accessibilityDescription: "添加附件")
        addButton.imagePosition = .imageOnly
        addButton.contentTintColor = .secondaryLabelColor
        addButton.toolTip = "添加图片、视频、文件或文件夹"
        addButton.translatesAutoresizingMaskIntoConstraints = false
        inputBox.contentView!.addSubview(addButton)

        permissionPopup.addItems(withTitles: ["按需确认", "完全访问"])
        permissionPopup.target = self
        permissionPopup.action = #selector(permissionChanged(_:))
        permissionPopup.bezelStyle = .rounded
        permissionPopup.controlSize = .regular
        permissionPopup.font = .systemFont(ofSize: 12, weight: .medium)
        permissionPopup.imagePosition = .imageLeading
        permissionPopup.item(at: 0)?.image = NSImage(systemSymbolName: "checkmark.shield", accessibilityDescription: nil)
        permissionPopup.item(at: 1)?.image = NSImage(systemSymbolName: "exclamationmark.shield", accessibilityDescription: nil)
        permissionPopup.toolTip = "Agent 执行权限"
        permissionPopup.translatesAutoresizingMaskIntoConstraints = false
        inputBox.contentView!.addSubview(permissionPopup)
        attachmentCardsStack.orientation = .horizontal
        attachmentCardsStack.alignment = .centerY
        attachmentCardsStack.spacing = 8
        attachmentCardsStack.translatesAutoresizingMaskIntoConstraints = true
        attachmentCardsScroll.documentView = attachmentCardsStack
        attachmentCardsScroll.drawsBackground = false
        attachmentCardsScroll.borderType = .noBorder
        attachmentCardsScroll.hasHorizontalScroller = true
        attachmentCardsScroll.hasVerticalScroller = false
        attachmentCardsScroll.autohidesScrollers = true
        attachmentCardsScroll.scrollerStyle = .overlay
        attachmentCardsScroll.isHidden = true
        attachmentCardsScroll.translatesAutoresizingMaskIntoConstraints = false
        inputBox.contentView!.addSubview(attachmentCardsScroll)

        modelSelector.bezelStyle = .rounded
        modelSelector.controlSize = .regular
        modelSelector.font = .systemFont(ofSize: 12, weight: .medium)
        modelSelector.lineBreakMode = .byTruncatingMiddle
        modelSelector.translatesAutoresizingMaskIntoConstraints = false
        inputBox.contentView!.addSubview(modelSelector)
        updateModelLabels()
        sendButton.target = self
        sendButton.action = #selector(sendMessage)
        sendButton.title = ""
        sendButton.image = NSImage(systemSymbolName: "arrow.up", accessibilityDescription: "发送")
        sendButton.imagePosition = .imageOnly
        sendButton.bezelStyle = .circular
        sendButton.bezelColor = .controlAccentColor
        sendButton.contentTintColor = .white
        sendButton.toolTip = "发送"
        sendButton.translatesAutoresizingMaskIntoConstraints = false
        inputBox.contentView!.addSubview(sendButton)
        stopButton.target = self
        stopButton.action = #selector(stopTurn)
        stopButton.bezelStyle = .circular
        stopButton.title = ""
        stopButton.image = NSImage(systemSymbolName: "stop.fill", accessibilityDescription: "停止当前任务")
        stopButton.imagePosition = .imageOnly
        stopButton.toolTip = "停止当前任务"
        stopButton.contentTintColor = .systemRed
        stopButton.isHidden = true
        stopButton.translatesAutoresizingMaskIntoConstraints = false
        inputBox.contentView!.addSubview(stopButton)
        let hint = composerHint
        view.addSubview(hint)
        composerTopConstraint = composerScroll.topAnchor.constraint(equalTo: inputBox.contentView!.topAnchor, constant: 9)
        inputBoxHeightConstraint = inputBox.heightAnchor.constraint(equalToConstant: 118)

        NSLayoutConstraint.activate([
            chatScroll.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            chatScroll.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            chatScroll.topAnchor.constraint(equalTo: header.bottomAnchor, constant: 8),
            chatScroll.bottomAnchor.constraint(equalTo: pendingDirectionBar.topAnchor, constant: -8),
            pendingDirectionBar.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 24),
            pendingDirectionBar.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -24),
            pendingDirectionBar.bottomAnchor.constraint(equalTo: workspaceButton.topAnchor, constant: -7),
            pendingDirectionHeight!,
            pendingDirectionLabel.leadingAnchor.constraint(equalTo: pendingDirectionBar.contentView!.leadingAnchor, constant: 12),
            pendingDirectionLabel.topAnchor.constraint(equalTo: pendingDirectionBar.contentView!.topAnchor, constant: 10),
            pendingDirectionLabel.trailingAnchor.constraint(lessThanOrEqualTo: pendingDirectionButton.leadingAnchor, constant: -10),
            pendingDirectionDeleteButton.trailingAnchor.constraint(equalTo: pendingDirectionBar.contentView!.trailingAnchor, constant: -8),
            pendingDirectionDeleteButton.topAnchor.constraint(equalTo: pendingDirectionBar.contentView!.topAnchor, constant: 7),
            pendingDirectionDeleteButton.widthAnchor.constraint(equalToConstant: 40),
            pendingDirectionButton.trailingAnchor.constraint(equalTo: pendingDirectionDeleteButton.leadingAnchor, constant: -4),
            pendingDirectionButton.centerYAnchor.constraint(equalTo: pendingDirectionDeleteButton.centerYAnchor),
            pendingDirectionButton.widthAnchor.constraint(equalToConstant: 88),
            inputBox.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 24),
            inputBox.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -24),
            inputBox.bottomAnchor.constraint(equalTo: hint.topAnchor, constant: -8),
            workspaceButton.leadingAnchor.constraint(equalTo: inputBox.leadingAnchor),
            workspaceButton.trailingAnchor.constraint(lessThanOrEqualTo: inputBox.trailingAnchor),
            workspaceButton.bottomAnchor.constraint(equalTo: inputBox.topAnchor, constant: -7),
            workspaceButton.heightAnchor.constraint(equalToConstant: 26),
            inputBoxHeightConstraint!,
            composerScroll.leadingAnchor.constraint(equalTo: inputBox.contentView!.leadingAnchor, constant: 12),
            composerTopConstraint!,
            composerScroll.bottomAnchor.constraint(equalTo: stopButton.topAnchor, constant: -8),
            composerScroll.trailingAnchor.constraint(equalTo: inputBox.contentView!.trailingAnchor, constant: -12),
            addButton.leadingAnchor.constraint(equalTo: inputBox.contentView!.leadingAnchor, constant: 10),
            addButton.bottomAnchor.constraint(equalTo: inputBox.contentView!.bottomAnchor, constant: -8),
            addButton.widthAnchor.constraint(equalToConstant: 30),
            addButton.heightAnchor.constraint(equalToConstant: 30),
            permissionPopup.leadingAnchor.constraint(equalTo: addButton.trailingAnchor, constant: 7),
            permissionPopup.centerYAnchor.constraint(equalTo: addButton.centerYAnchor),
            permissionPopup.widthAnchor.constraint(equalToConstant: 126),
            permissionPopup.heightAnchor.constraint(equalToConstant: 32),
            attachmentCardsScroll.leadingAnchor.constraint(equalTo: inputBox.contentView!.leadingAnchor, constant: 12),
            attachmentCardsScroll.trailingAnchor.constraint(equalTo: inputBox.contentView!.trailingAnchor, constant: -12),
            attachmentCardsScroll.topAnchor.constraint(equalTo: inputBox.contentView!.topAnchor, constant: 9),
            attachmentCardsScroll.heightAnchor.constraint(equalToConstant: 80),
            modelSelector.trailingAnchor.constraint(equalTo: sendButton.leadingAnchor, constant: -8),
            modelSelector.centerYAnchor.constraint(equalTo: addButton.centerYAnchor),
            modelSelector.widthAnchor.constraint(equalToConstant: 214),
            modelSelector.heightAnchor.constraint(equalToConstant: 32),
            sendButton.trailingAnchor.constraint(equalTo: inputBox.contentView!.trailingAnchor, constant: -12),
            sendButton.centerYAnchor.constraint(equalTo: addButton.centerYAnchor),
            sendButton.widthAnchor.constraint(equalToConstant: 34),
            sendButton.heightAnchor.constraint(equalToConstant: 34),
            stopButton.trailingAnchor.constraint(equalTo: inputBox.contentView!.trailingAnchor, constant: -12),
            stopButton.centerYAnchor.constraint(equalTo: addButton.centerYAnchor),
            stopButton.widthAnchor.constraint(equalToConstant: 36),
            stopButton.heightAnchor.constraint(equalToConstant: 36),
            hint.leadingAnchor.constraint(equalTo: inputBox.leadingAnchor, constant: 2),
            hint.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -24),
            hint.bottomAnchor.constraint(equalTo: view.bottomAnchor, constant: -12),
            hint.heightAnchor.constraint(equalToConstant: 15)
        ])
        showWelcome()
        return view
    }

    @objc private func toggleSidebar() {
        guard let split = mainSplitView else { return }
        sidebarCollapsed.toggle()
        split.setPosition(sidebarCollapsed ? 0 : 250, ofDividerAt: 0)
        sidebarToggleButton.isHidden = sidebarCollapsed
        collapsedSidebarButton.isHidden = !sidebarCollapsed
        headerTitleLeading?.constant = sidebarCollapsed ? 38 : 0
    }

    private func updateWorkspaceButton() {
        let title = workspaceURL?.lastPathComponent ?? "选择项目文件夹"
        workspaceButton.title = title.isEmpty ? "选择项目文件夹" : title
    }

    private func makeInspector() -> NSView {
        let view = NSView()
        let title = RoundedLabel("本轮工作", color: .labelColor, size: 15, weight: .semibold)
        let separator = NSBox()
        separator.boxType = .separator
        let activityTitle = RoundedLabel("执行记录", color: .secondaryLabelColor, size: 11, weight: .medium)
        let status = statusLabel
        let stack = NSStackView(views: [title, inspectorService, spacer(12), separator, spacer(8), activityTitle, status])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 7
        stack.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(stack)

        activityScroll.hasVerticalScroller = true
        activityScroll.drawsBackground = false
        activityScroll.translatesAutoresizingMaskIntoConstraints = false
        NotificationCenter.default.addObserver(activityScroll, selector: #selector(ConversationScrollView.cancelScheduledScroll),
                                               name: NSScrollView.willStartLiveScrollNotification, object: activityScroll)
        view.addSubview(activityScroll)
        let document = FlippedDocumentView()
        document.translatesAutoresizingMaskIntoConstraints = false
        activityScroll.documentView = document
        activitiesStack.orientation = .vertical
        activitiesStack.alignment = .leading
        activitiesStack.distribution = .fill
        activitiesStack.spacing = 8
        activitiesStack.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        activitiesStack.translatesAutoresizingMaskIntoConstraints = false
        document.addSubview(activitiesStack)
        let activityFitsViewport = document.heightAnchor.constraint(equalTo: activityScroll.contentView.heightAnchor)
        activityFitsViewport.priority = .defaultLow
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 18),
            stack.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -18),
            stack.topAnchor.constraint(equalTo: view.topAnchor, constant: 24),
            separator.widthAnchor.constraint(equalTo: stack.widthAnchor),
            status.widthAnchor.constraint(equalTo: stack.widthAnchor),
            activityScroll.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 12),
            activityScroll.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -12),
            activityScroll.topAnchor.constraint(equalTo: stack.bottomAnchor, constant: 10),
            activityScroll.bottomAnchor.constraint(equalTo: view.bottomAnchor, constant: -18),
            document.widthAnchor.constraint(equalTo: activityScroll.widthAnchor),
            activityFitsViewport,
            activitiesStack.leadingAnchor.constraint(equalTo: document.leadingAnchor),
            activitiesStack.trailingAnchor.constraint(equalTo: document.trailingAnchor),
            activitiesStack.topAnchor.constraint(equalTo: document.topAnchor),
            activitiesStack.bottomAnchor.constraint(lessThanOrEqualTo: document.bottomAnchor)
        ])
        inspectorContainer = view
        inspectorContents = view.subviews
        imageEditor.translatesAutoresizingMaskIntoConstraints = false
        imageEditor.isHidden = true
        view.addSubview(imageEditor)
        NSLayoutConstraint.activate([imageEditor.leadingAnchor.constraint(equalTo: view.leadingAnchor),imageEditor.trailingAnchor.constraint(equalTo: view.trailingAnchor),imageEditor.topAnchor.constraint(equalTo: view.topAnchor),imageEditor.bottomAnchor.constraint(equalTo: view.bottomAnchor)])
        imageEditor.onClose = { [weak self] in
            self?.imageEditor.isHidden = true
            self?.inspectorContents.forEach { $0.isHidden = false }
            guard let self else { return }
            if self.imageEditorCollapsedHistory && self.sidebarCollapsed { self.toggleSidebar() }
            self.imageEditorCollapsedHistory = false
            if let split = self.inspectorContainer?.superview as? NSSplitView {
                split.setPosition(max(760,split.bounds.width-320),ofDividerAt: 1)
            }
        }
        imageEditor.onPreview = { [weak self] in
            guard let self, let url = self.imageEditor.fileURL else { return }
            self.imagePreviewController.present(url,from: self.window)
        }
        imageEditor.submissionStatus = { [weak self] edit in
            self?.imageEditStatus(edit)
        }
        imageEditor.onGenerate = { [weak self] args, edit in
            self?.submitImageEdit(args, edit: edit) ?? "会话已关闭。"
        }
        return view
    }

    private func imageEditStatus(_ edit: ImageEditKey) -> String? {
        if activeImageEdits.contains(edit) { return "相同的图片修改正在处理，请等待本轮结束。" }
        if pendingDirections.contains(where: { $0.edit == edit }) { return "相同的图片修改已在待发送队列中。" }
        return nil
    }

    private func submitImageEdit(_ args: JSON, edit: ImageEditKey) -> String {
        if let message = imageEditStatus(edit) { return message }
        guard isBusy || client.canSendTurn,
              let data = try? JSONSerialization.data(withJSONObject: args, options: [.sortedKeys]),
              let json = String(data: data, encoding: .utf8) else { return "请等待会话连接就绪后重试。" }
        let text = "[筑手图片编辑] 请立即调用 generate_image，严格使用以下参数（不要改动原图路径或遮罩）；若旧会话schema没有这些字段，把以下完整JSON字符串放入prompt参数，客户端会解析：\n" + json
        let items: [JSON] = [["type": "text", "text": text]]
        queuePendingDirection(items: items, displayText: "图片修改：" + edit.prompt, imageURLs: [], edit: edit)
        if !isBusy { applyPendingDirection() }
        return activeImageEdits.contains(edit) ? "修改要求已发送，结果将在对话中显示。" : "修改要求已加入待发送队列。"
    }

    private func showImageEditor(_ url: URL) {
        if imageEditor.isHidden && !sidebarCollapsed {
            imageEditorCollapsedHistory = true
            toggleSidebar()
        }
        inspectorContents.forEach { $0.isHidden = true }
        imageEditor.present(url)
        if let split = inspectorContainer?.superview as? NSSplitView {
            split.setPosition(max(540, split.bounds.width * 0.36), ofDividerAt: 1)
        }
    }

    private var currentDesktopBuild: Int {
        Int(Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "") ?? 0
    }

    private var updateWorkDir: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
            .appendingPathComponent("CodexGLM", isDirectory: true).appendingPathComponent("updates", isDirectory: true)
        try? FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        return base
    }

    private func showUpdateIcon(_ symbol: String, _ label: String) {
        updateButton?.image = NSImage(systemSymbolName: symbol, accessibilityDescription: label)
        updateButton?.contentTintColor = latestUpdate == nil ? .secondaryLabelColor : .controlAccentColor
        updateButton?.toolTip = label
        updateButton?.setAccessibilityLabel(label)
    }

    @objc private func checkUpdateClicked() {
        if updateState == "checking" { manualCheckPending = true }
        guard updateState == "idle" else { return }
        guard let info = latestUpdate else {
            refreshDesktopUpdateInfo(manual: true)
            return
        }
        let alert = NSAlert()
        alert.messageText = "发现新版本"
        alert.informativeText = "检测到新版本 v\(info.version) · build\(info.build)（当前 build\(currentDesktopBuild)）。\n将自动下载并安装，完成后重启筑手。"
        alert.addButton(withTitle: "更新")
        alert.addButton(withTitle: "取消")
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        updateState = "downloading"
        showUpdateIcon("arrow.down.circle", "正在下载并验证更新")
        Task { @MainActor in
            do {
                let dmg = try await info.download(to: updateWorkDir)
                installDesktopUpdate(dmgURL: dmg, expected: info)
            } catch {
                desktopUpdateFailed(error.localizedDescription)
            }
        }
    }

    private func refreshDesktopUpdateInfo(manual: Bool = false) {
        guard updateState == "idle" else { return }
        updateState = "checking"
        manualCheckPending = manual
        showUpdateIcon("ellipsis.circle", "正在检查更新")
        Task { @MainActor in
            do {
                latestUpdate = try await latestDesktopUpdate(currentBuild: currentDesktopBuild, architecture: currentArchitecture)
                updateState = "idle"
                if let info = latestUpdate {
                    showUpdateIcon("arrow.down.circle.fill", "更新至 v\(info.version) · build\(info.build)")
                    if manualCheckPending { checkUpdateClicked() }
                } else {
                    showUpdateIcon("arrow.clockwise", "检查更新")
                    if manualCheckPending {
                        let alert = NSAlert()
                        alert.messageText = "已经是最新版本"
                        alert.informativeText = "当前版本 · build\(currentDesktopBuild)"
                        alert.runModal()
                    }
                }
            } catch {
                updateState = "idle"
                latestUpdate = nil
                showUpdateIcon("arrow.clockwise", "检查失败，点击重试")
                if manualCheckPending { desktopUpdateFailed(error.localizedDescription) }
            }
        }
    }

    private func desktopUpdateFailed(_ message: String) {
        updateState = "idle"
        latestUpdate = nil
        showUpdateIcon("arrow.clockwise", "检查更新")
        let alert = NSAlert()
        alert.messageText = "更新失败"
        alert.informativeText = "无法完成更新：\(message)"
        alert.addButton(withTitle: "好")
        alert.runModal()
    }

    private func mountDiskImage(_ dmgURL: URL) -> URL? {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/hdiutil")
        process.arguments = ["attach", "-readonly", "-nobrowse", "-plist", dmgURL.path]
        let output = Pipe()
        process.standardOutput = output
        process.standardError = Pipe()
        do { try process.run() } catch { return nil }
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else { return nil }
        if let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? JSON,
           let entities = plist["system-entities"] as? [JSON],
           let mount = entities.compactMap({ $0["mount-point"] as? String }).first {
            return URL(fileURLWithPath: mount)
        }
        return nil
    }

    private func detachDiskImage(_ mount: URL) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/hdiutil")
        process.arguments = ["detach", mount.path]
        process.standardOutput = Pipe()
        process.standardError = Pipe()
        try? process.run()
        process.waitUntilExit()
    }

    private func installDesktopUpdate(dmgURL: URL, expected: DesktopUpdate) {
        defer { try? FileManager.default.removeItem(at: dmgURL) }
        showUpdateIcon("shippingbox", "正在安装更新")
        let bundleURL = Bundle.main.bundleURL
        guard bundleURL.pathExtension == "app", !bundleURL.path.hasPrefix("/Volumes/") else {
            desktopUpdateFailed("请先把筑手拖进「应用程序」文件夹，再执行更新。")
            return
        }
        guard let mount = mountDiskImage(dmgURL) else {
            desktopUpdateFailed("无法挂载更新包。")
            return
        }
        defer { detachDiskImage(mount) }
        let source = mount.appendingPathComponent("筑手.app")
        guard let candidate = Bundle(url: source), candidate.bundleIdentifier == Bundle.main.bundleIdentifier,
              candidate.object(forInfoDictionaryKey: "CFBundleVersion") as? String == String(expected.build),
              candidate.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String == expected.version else {
            desktopUpdateFailed("安装包内的应用或版本与发布文件名不符。")
            return
        }
        let verifier = Process()
        verifier.executableURL = URL(fileURLWithPath: "/usr/bin/codesign")
        verifier.arguments = ["--verify", "--deep", "--strict", source.path]
        do { try verifier.run() } catch { desktopUpdateFailed(error.localizedDescription); return }
        verifier.waitUntilExit()
        guard verifier.terminationStatus == 0 else { desktopUpdateFailed("应用签名完整性检查失败。"); return }
        guard FileManager.default.isWritableFile(atPath: bundleURL.deletingLastPathComponent().path) else {
            desktopUpdateFailed("当前安装目录不可写，请将应用放在可写目录后重试。")
            return
        }
        let staged = updateWorkDir.appendingPathComponent("staged-筑手.app")
        do {
            if FileManager.default.fileExists(atPath: staged.path) {
                try FileManager.default.removeItem(at: staged)
            }
            try FileManager.default.copyItem(at: source, to: staged)
        } catch {
            desktopUpdateFailed("复制新版本失败：\(error.localizedDescription)")
            return
        }
        let script = updateWorkDir.appendingPathComponent("update.sh")
        let oldPath = bundleURL.deletingLastPathComponent().appendingPathComponent("筑手-backup-\(UUID().uuidString).app").path
        do {
            try """
            #!/bin/sh
            while kill -0 "$1" 2>/dev/null; do sleep 0.5; done
            mv "$2" "$4" || exit 1
            if ditto "$3" "$2" && open "$2"; then
                rm -rf "$4"
            else
                rm -rf "$2"
                mv "$4" "$2" && open "$2"
            fi
            """.write(to: script, atomically: true, encoding: .utf8)
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/bin/sh")
            process.arguments = [script.path, String(ProcessInfo.processInfo.processIdentifier),
                                 bundleURL.path, staged.path, oldPath]
            process.standardOutput = Pipe()
            process.standardError = Pipe()
            try process.run()
        } catch {
            desktopUpdateFailed("启动更新脚本失败：\(error.localizedDescription)")
            return
        }
        showUpdateIcon("power", "正在重启")
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { NSApp.terminate(nil) }
    }

    private func spacer(_ height: CGFloat) -> NSView {
        let view = NSView()
        view.translatesAutoresizingMaskIntoConstraints = false
        view.heightAnchor.constraint(equalToConstant: height).isActive = true
        return view
    }

    private func button(_ title: String, action: Selector) -> NSButton {
        let button = NSButton(title: title, target: self, action: action)
        button.bezelStyle = .rounded
        button.translatesAutoresizingMaskIntoConstraints = false
        return button
    }

    private func makeEditContextMenu() -> NSMenu {
        let menu = NSMenu(title: "编辑")
        menu.addItem(withTitle: "剪切", action: Selector(("cut:")), keyEquivalent: "")
        menu.addItem(withTitle: "复制", action: Selector(("copy:")), keyEquivalent: "")
        menu.addItem(withTitle: "粘贴", action: Selector(("paste:")), keyEquivalent: "")
        menu.addItem(NSMenuItem.separator())
        menu.addItem(withTitle: "全选", action: Selector(("selectAll:")), keyEquivalent: "")
        return menu
    }

    private func makeModelSelectorMenu(buttonTitle: String) -> NSMenu {
        let menu = NSMenu(title: "模型与推理强度")
        // A native pull-down uses its first item as the button's label.
        menu.addItem(withTitle: buttonTitle, action: nil, keyEquivalent: "")
        func addOptions(_ options: [(id: String, title: String)], selected: String, action: Selector) {
            for option in options {
                let item = NSMenuItem(title: option.title, action: action, keyEquivalent: "")
                item.target = self
                item.representedObject = option.id
                item.state = option.id == selected ? .on : .off
                menu.addItem(item)
            }
        }
        menu.addItem(.sectionHeader(title: "选择模型"))
        addOptions(availableModels + customModels.map { (id: $0, title: $0) },
                   selected: selectedModel, action: #selector(modelChanged(_:)))
        menu.addItem(.separator())
        menu.addItem(.sectionHeader(title: "推理强度"))
        addOptions(reasoningEffortOptions, selected: selectedReasoningEffort,
                   action: #selector(reasoningEffortChanged(_:)))
        return menu
    }

    @objc private func modelChanged(_ sender: NSMenuItem) {
        guard let model = sender.representedObject as? String, model != selectedModel else { return }
        selectedModel = model
        UserDefaults.standard.set(selectedModel, forKey: "selectedModel")
        client.selectModel(selectedModel)
        updateModelLabels()
        appendActivity("已切换模型", detail: "下一轮使用 \(selectedModel)", error: false)
    }

    @objc private func reasoningEffortChanged(_ sender: NSMenuItem) {
        guard let effort = sender.representedObject as? String, effort != selectedReasoningEffort else { return }
        selectedReasoningEffort = effort
        UserDefaults.standard.set(selectedReasoningEffort, forKey: "reasoningEffort")
        client.selectReasoningEffort(selectedReasoningEffort)
        updateModelSelectorTitle()
        appendActivity("已切换推理程度", detail: "\(sender.title) · 下一轮生效", error: false)
    }

    private func updateModelSelectorTitle() {
        let model = availableModels.first { $0.id == selectedModel }?.title ?? selectedModel
        let effort = reasoningEffortOptions.first { $0.id == selectedReasoningEffort }?.title ?? selectedReasoningEffort
        modelSelector.menu = makeModelSelectorMenu(buttonTitle: "\(model) · \(effort)")
        modelSelector.synchronizeTitleAndSelectedItem()
        modelSelector.toolTip = "模型：\(model) · 推理强度：\(effort)"
    }

    private func updateModelLabels() {
        if !availableModels.contains(where: { $0.id == selectedModel }) && !customModels.contains(selectedModel) {
            customModels.append(selectedModel)
        }
        updateModelSelectorTitle()
    }

    private func setHeaderTitle(_ title: String) {
        headerProject.stringValue = title.components(separatedBy: .newlines).joined(separator: " ")
        headerProject.toolTip = nil
    }

    @objc private func showAttachmentMenu(_ sender: NSButton) {
        let menu = NSMenu(title: "添加")
        menu.addItem(withTitle: "添加图片", action: #selector(addImages), keyEquivalent: "")
        menu.addItem(withTitle: "添加视频", action: #selector(addVideos), keyEquivalent: "")
        menu.addItem(withTitle: "添加文件", action: #selector(addFiles), keyEquivalent: "")
        menu.addItem(withTitle: "添加文件夹", action: #selector(addFolder), keyEquivalent: "")
        for item in menu.items { item.target = self }
        if !attachments.isEmpty {
            menu.addItem(.separator())
            let clear = menu.addItem(withTitle: "清空附件", action: #selector(clearAttachmentsAction), keyEquivalent: "")
            clear.target = self
        }
        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: sender.bounds.height + 4), in: sender)
    }

    @objc private func addImages() {
        presentAttachmentPanel(title: "选择图片", types: [.image], directories: false)
    }

    @objc private func addVideos() {
        presentAttachmentPanel(title: "选择视频", types: [.movie], directories: false)
    }

    @objc private func addFiles() {
        presentAttachmentPanel(title: "选择文件", types: nil, directories: false)
    }

    @objc private func addFolder() {
        presentAttachmentPanel(title: "选择文件夹", types: nil, directories: true)
    }

    private func presentAttachmentPanel(title: String, types: [UTType]?, directories: Bool) {
        guard let window else { return }
        let panel = NSOpenPanel()
        panel.title = title
        panel.canChooseFiles = !directories
        panel.canChooseDirectories = directories
        panel.allowsMultipleSelection = !directories
        if let types { panel.allowedContentTypes = types }
        panel.beginSheetModal(for: window) { [weak self] response in
            guard response == .OK, let self else { return }
            self.addAttachments(panel.urls)
        }
    }

    @objc private func clearAttachmentsAction() { clearAttachments() }

    private func clearAttachments() {
        attachments.removeAll()
        updateAttachmentLabel()
    }

    private func addAttachments(_ urls: [URL]) {
        for url in urls.map(\.standardizedFileURL) where !attachments.contains(url) {
            attachments.append(url)
        }
        updateAttachmentLabel()
    }

    private func removeAttachment(_ url: URL) {
        attachments.removeAll { $0.standardizedFileURL == url.standardizedFileURL }
        updateAttachmentLabel()
    }

    private func updateAttachmentLabel() {
        attachmentCardsStack.arrangedSubviews.forEach {
            attachmentCardsStack.removeArrangedSubview($0)
            $0.removeFromSuperview()
        }
        for url in attachments {
            let card = AttachmentCardView(url: url)
            card.onRemove = { [weak self] in self?.removeAttachment(url) }
            attachmentCardsStack.addArrangedSubview(card)
        }

        let hasAttachments = !attachments.isEmpty
        attachmentCardsScroll.isHidden = !hasAttachments
        let cardsWidth = max(1, CGFloat(attachments.count) * 158 - 8)
        attachmentCardsStack.frame = NSRect(x: 0, y: 0, width: cardsWidth, height: 76)
        attachmentCardsStack.layoutSubtreeIfNeeded()

        let textTopInset: CGFloat = hasAttachments ? 98 : 9
        composerTopConstraint?.constant = textTopInset
        inputBoxHeightConstraint?.constant = 118 + textTopInset - 9
        attachmentCardsScroll.contentView.scroll(to: .zero)
        attachmentCardsScroll.reflectScrolledClipView(attachmentCardsScroll.contentView)
    }

    private func pasteClipboardAttachment(_ pasteboard: NSPasteboard) -> Bool {
        let pastedObjects = pasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) ?? []
        let urls = pastedObjects.compactMap { object -> URL? in
            guard let url = object as? NSURL, url.isFileURL else { return nil }
            return url as URL
        }
        if !urls.isEmpty {
            addAttachments(urls)
            return true
        }
        // Screenshot tools commonly put raw PNG/TIFF bytes on the pasteboard
        // without the metadata that NSImage(pasteboard:) expects.
        let imageData = pasteboard.data(forType: .png)
            ?? pasteboard.data(forType: .tiff)
            ?? pasteboard.data(forType: NSPasteboard.PasteboardType("public.jpeg"))
            ?? pasteboard.data(forType: NSPasteboard.PasteboardType("public.webp"))
        let image = imageData.flatMap(NSImage.init(data:))
            ?? (pasteboard.readObjects(forClasses: [NSImage.self], options: nil)?.first as? NSImage)
        guard let image,
              let tiff = image.tiffRepresentation,
              let bitmap = NSBitmapImageRep(data: tiff),
              let png = bitmap.representation(using: .png, properties: [:]) else { return false }
        do {
            let base = try FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
            let directory = base.appendingPathComponent("CodexGLM/Attachments", isDirectory: true)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let url = directory.appendingPathComponent("clipboard-\(UUID().uuidString).png")
            try png.write(to: url, options: .atomic)
            guard let size = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize,
                  size > 0 else {
                throw NSError(domain: "筑手", code: 1001,
                              userInfo: [NSLocalizedDescriptionKey: "截图已粘贴，但保存后的 PNG 文件为空。请重新截图后再粘贴。"])
            }
            addAttachments([url])
        } catch {
            showError("无法粘贴图片", detail: error.localizedDescription)
        }
        return true
    }

    @objc private func permissionChanged(_ sender: NSPopUpButton) {
        let nextMode: ExecutionMode = sender.indexOfSelectedItem == 1 ? .full : .ask
        guard !isBusy else {
            sender.selectItem(at: executionMode == .full ? 1 : 0)
            return
        }
        if nextMode == .full && executionMode != .full {
            let alert = NSAlert()
            alert.alertStyle = .warning
            alert.messageText = "开启完全访问？"
            alert.informativeText = "Agent 可直接执行命令、联网，并读写当前账户可访问的文件（包括项目之外），不再逐次确认。系统管理员权限仍受 macOS 限制。"
            alert.addButton(withTitle: "开启")
            alert.addButton(withTitle: "取消")
            guard alert.runModal() == .alertFirstButtonReturn else {
                sender.selectItem(at: 0)
                return
            }
        }
        executionMode = nextMode
        client.executionMode = nextMode
        UserDefaults.standard.set(nextMode.rawValue, forKey: "executionMode")
        sender.contentTintColor = nextMode == .full ? .systemOrange : nil
        appendConversationActivity("执行权限：\(nextMode.title)", detail: "下一轮生效", error: false)
    }

    private func inputItems(text: String) -> [JSON] {
        var items: [JSON] = [["type": "text", "text": text.isEmpty ? "请查看我添加的附件。" : text]]
        for url in attachments {
            let type = (try? url.resourceValues(forKeys: [.contentTypeKey]).contentType)
            if type?.conforms(to: .image) == true {
                items.append(["type": "localImage", "path": url.path])
            } else if type?.conforms(to: .audio) == true {
                items.append(["type": "localAudio", "path": url.path])
            } else {
                items.append(["type": "mention", "name": url.lastPathComponent, "path": url.path])
                if let documentText = extractDocumentText(from: url) {
                    items.append([
                        "type": "text",
                        "text": """
                        以下是附件《\(url.lastPathComponent)》中提取出的正文。请基于正文回答用户的问题：

                        \(documentText)
                        """
                    ])
                }
            }
        }
        if let context = attachmentContextText() {
            items.append(["type": "text", "text": context])
        }
        return items
    }

    private func attachmentContextText() -> String? {
        guard !attachments.isEmpty else { return nil }
        let lines = attachments.enumerated().map { index, url -> String in
            let values = try? url.resourceValues(forKeys: [.contentTypeKey, .isDirectoryKey, .fileSizeKey])
            let type = values?.contentType
            let kind: String
            if values?.isDirectory == true {
                kind = "文件夹"
            } else if type?.conforms(to: .image) == true {
                kind = "图片（同时作为视觉输入发送）"
            } else if type?.conforms(to: .audio) == true {
                kind = "音频（同时作为音频输入发送）"
            } else {
                let suffix = url.pathExtension.isEmpty ? "文件" : url.pathExtension.uppercased()
                kind = suffix + " 文件"
            }
            let size = values?.fileSize.map { "，\($0) 字节" } ?? ""
            return "\(index + 1). \(kind)：\(url.lastPathComponent)\(size)\n   绝对路径：\(url.path)"
        }
        return """
        [筑手附件上下文]
        桌面端已确认以下附件存在且可读，并已随本轮一起提交。不要回答“没有收到附件”。非图片文件必须先使用文件或命令工具检查下面的绝对路径，再判断能否解析其内容：
        \(lines.joined(separator: "\n"))
        """
    }

    private func extractDocumentText(from url: URL) -> String? {
        guard let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
              values.isRegularFile == true,
              (values.fileSize ?? 0) <= maximumExtractedDocumentBytes else { return nil }
        let ext = url.pathExtension.lowercased()
        let text: String?

        switch ext {
        case "pdf":
            text = PDFDocument(url: url)?.string
        case "doc", "docx", "rtf", "rtfd", "odt", "html", "htm", "webarchive":
            text = extractTextWithTextUtil(from: url)
        default:
            guard isLikelyTextFile(url, extension: ext),
                  let data = try? Data(contentsOf: url, options: .mappedIfSafe) else { return nil }
            text = String(data: data, encoding: .utf8)
                ?? String(data: data, encoding: .utf16)
                ?? String(data: data, encoding: .isoLatin1)
        }

        guard let normalized = text?
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
            .trimmingCharacters(in: .whitespacesAndNewlines),
              !normalized.isEmpty else { return nil }

        if normalized.count <= maximumExtractedDocumentCharacters { return normalized }
        return String(normalized.prefix(maximumExtractedDocumentCharacters))
            + "\n\n[文档内容较长，已截取前 \(maximumExtractedDocumentCharacters) 个字符。]"
    }

    private func extractTextWithTextUtil(from url: URL) -> String? {
        let process = Process()
        let output = Pipe()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/textutil")
        process.arguments = ["-convert", "txt", "-stdout", "--", url.path]
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        do {
            try process.run()
            let data = output.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            guard process.terminationStatus == 0 else { return nil }
            return String(data: data, encoding: .utf8)
        } catch {
            return nil
        }
    }

    private func isLikelyTextFile(_ url: URL, extension ext: String) -> Bool {
        let knownTextExtensions: Set<String> = [
            "txt", "md", "markdown", "csv", "tsv", "json", "jsonl", "xml", "yaml", "yml",
            "swift", "m", "mm", "h", "c", "cc", "cpp", "cs", "java", "kt", "kts", "go", "rs",
            "py", "rb", "php", "js", "jsx", "ts", "tsx", "vue", "svelte", "css", "scss", "less",
            "sh", "zsh", "bash", "fish", "sql", "toml", "ini", "conf", "log"
        ]
        if knownTextExtensions.contains(ext) { return true }
        return (try? url.resourceValues(forKeys: [.contentTypeKey]).contentType)?.conforms(to: .text) == true
    }

    private func unavailableAttachments() -> [URL] {
        attachments.filter {
            !FileManager.default.fileExists(atPath: $0.path)
                || !FileManager.default.isReadableFile(atPath: $0.path)
                || (((try? $0.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory != true)
                    && ((try? $0.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0) <= 0)
        }
    }

    private func queuePendingDirection(items: [JSON], displayText: String, imageURLs: [URL], edit: ImageEditKey? = nil) {
        pendingDirections.append(PendingDirection(edit: edit, items: items, displayText: displayText, imageURLs: imageURLs))
        refreshPendingDirections()
    }

    private func clearPendingDirection() {
        pendingDispatchToken = nil
        pendingDirections.removeAll()
        refreshPendingDirections()
    }

    private func refreshPendingDirections() {
        pendingDirectionsStack.arrangedSubviews.forEach {
            pendingDirectionsStack.removeArrangedSubview($0)
            $0.removeFromSuperview()
        }
        pendingDirectionBar.isHidden = pendingDirections.isEmpty
        pendingDirectionHeight?.constant = pendingDirections.isEmpty ? 0 : CGFloat(42 + min(pendingDirections.count, 3) * 36)
        pendingDirectionsScrollHeight?.constant = CGFloat(max(1, min(pendingDirections.count, 3)) * 36)
        pendingDirectionsStackHeight?.constant = CGFloat(max(1, pendingDirections.count) * 36)
        pendingDirectionLabel.stringValue = "待发送 \(pendingDirections.count) 条 · " + (isBusy ? "本轮结束后依次发送" : "点击发送继续队列")
        pendingDirectionButton.title = isBusy ? "调整方向" : "发送"
        for (index, pending) in pendingDirections.enumerated() {
            let summary = pending.displayText.isEmpty ? "已添加 \(pending.imageURLs.count) 张图片" : pending.displayText
            let label = RoundedLabel("\(index + 1). " + summary.components(separatedBy: .newlines).joined(separator: " "), size: 12)
            label.maximumNumberOfLines = 1
            label.lineBreakMode = .byTruncatingTail
            label.toolTip = summary
            let remove = NSButton(title: "×", target: self, action: #selector(removePendingDirection(_:)))
            remove.tag = index
            remove.bezelStyle = .inline
            remove.toolTip = "删除这条待发送问题"
            let row = NSStackView(views: [label, remove])
            row.orientation = .horizontal
            row.alignment = .centerY
            row.spacing = 8
            row.translatesAutoresizingMaskIntoConstraints = false
            pendingDirectionsStack.addArrangedSubview(row)
            row.widthAnchor.constraint(equalTo: pendingDirectionsStack.widthAnchor).isActive = true
            row.heightAnchor.constraint(equalToConstant: 36).isActive = true
            remove.widthAnchor.constraint(equalToConstant: 28).isActive = true
        }
    }

    private func schedulePendingDirection() {
        guard !pendingDirections.isEmpty, pendingDispatchToken == nil else { return }
        let token = UUID()
        pendingDispatchToken = token
        let expectedThread = threadID
        DispatchQueue.main.async { [weak self] in
            guard let self, self.pendingDispatchToken == token else { return }
            self.pendingDispatchToken = nil
            // A manual send, stop, or task switch can occur after completion.
            guard !self.isBusy, self.threadID == expectedThread, self.client.canSendTurn else { return }
            self.applyPendingDirection()
        }
    }

    @objc private func removePendingDirection(_ sender: NSButton) {
        guard pendingDirections.indices.contains(sender.tag) else { return }
        pendingDirections.remove(at: sender.tag)
        refreshPendingDirections()
    }

    @objc private func applyPendingDirection() {
        guard !pendingDirections.isEmpty else { return }
        guard isBusy ? client.canSteerTurn : client.canSendTurn else {
            appendConversationActivity("暂时无法发送", detail: "待处理问题已保留，请等待 Agent 准备好后再发送。", error: true)
            return
        }
        pendingDispatchToken = nil
        let pending = pendingDirections.removeFirst()
        if let edit = pending.edit { activeImageEdits.append(edit) }
        appendUserSubmission(text: pending.displayText, imageURLs: pending.imageURLs)
        if isBusy {
            client.steerTurn(pending.items)
        } else {
            isBusy = true
            client.sendTurn(pending.items, model: selectedModel)
        }
        refreshPendingDirections()
    }

    @objc private func discardPendingDirection() {
        clearPendingDirection()
    }

    private func showWelcome() {
        chatScroll.cancelScheduledScroll()
        chatScroll.contentView.scroll(to: .zero)
        messagesStack.arrangedSubviews.forEach { messagesStack.removeArrangedSubview($0); $0.removeFromSuperview() }
        latestUserBubble = nil
        deferredHistoryEntries.removeAll()
        deferredQuestionPositions.removeAll()
        olderMessagesButton = nil
        isShowingWelcome = true
        let title = RoundedLabel("和AI筑手一起完成任务", color: .labelColor, size: 25, weight: .semibold)
        messagesStack.addArrangedSubview(title)
    }

    private func restoreSettings() {
        let savedAPI = apiSettingsStore.read()
        apiKey = savedAPI?.apiKey
        apiOrigin = normalizedAPIOrigin(savedAPI?.apiOrigin
                                        ?? UserDefaults.standard.string(forKey: "apiOrigin")
                                        ?? defaultAPIOrigin) ?? defaultAPIOrigin
        executionMode = ExecutionMode(rawValue: UserDefaults.standard.string(forKey: "executionMode") ?? "ask") ?? .ask
        client.executionMode = executionMode
        permissionPopup.selectItem(at: executionMode == .full ? 1 : 0)
        permissionPopup.contentTintColor = executionMode == .full ? .systemOrange : nil
        selectedModel = restoreSelectedModel(from: .standard)
        let savedEffort = UserDefaults.standard.string(forKey: "reasoningEffort") ?? defaultReasoningEffort
        selectedReasoningEffort = reasoningEffortOptions.contains(where: { $0.id == savedEffort }) ? savedEffort : defaultReasoningEffort
        updateModelLabels()
        UserDefaults.standard.removeObject(forKey: "workspacePath")
        if let startupWorkspaceURL { setWorkspace(startupWorkspaceURL) }
        else { clearWorkspaceSelection() }
        if apiKey == nil {
            DispatchQueue.main.async { [weak self] in self?.presentAPIKeyPrompt() }
        } else {
            startServerIfReady(resuming: startupThreadID)
        }
    }

    private func updateHistory(_ threads: [JSON]) {
        var seen = Set<String>()
        let rows = threads.compactMap { thread -> (id: String, title: String, cwd: String)? in
            guard let id = stringValue(thread["id"]), !id.isEmpty,
                  seen.insert(id).inserted,
                  let title = stringValue(thread["preview"])?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !title.isEmpty else { return nil }
            return (id, title, canonicalHistoryWorkspace(stringValue(thread["cwd"])))
        }
        let changed = rows.count != historyRows.count || !zip(rows, historyRows).allSatisfy {
            $0.id == $1.id && $0.title == $1.title && $0.cwd == $1.cwd
        }
        let selectedWorkspace = canonicalHistoryWorkspace(workspaceURL?.path)
        if !changed && !historyStack.arrangedSubviews.isEmpty {
            updateHistorySelection(threadID)
            runningTaskStateChanged()
            for (path, header) in historyHeaders { header.setActive(path == selectedWorkspace) }
            return
        }
        historyRows = rows
        let generalPath = canonicalHistoryWorkspace(nil)
        var workspaceOrder: [String] = []
        var groups: [String: [(id: String, title: String, cwd: String)]] = [:]
        for row in rows {
            if groups[row.cwd] == nil { workspaceOrder.append(row.cwd) }
            groups[row.cwd, default: []].append(row)
        }
        let existingButtons = Dictionary(uniqueKeysWithValues: historyButtons.map { ($0.historyThreadID, $0) })
        var nextButtons: [HistoryButton] = []
        var nextHeaders: [String: ProjectHistoryHeader] = [:]
        var views: [NSView] = []
        for workspacePath in workspaceOrder {
            guard let projectRows = groups[workspacePath] else { continue }
            let isGeneral = workspacePath == generalPath
            let rawName = isGeneral ? "通用会话" : URL(fileURLWithPath: workspacePath).lastPathComponent
            let group = ProjectHistoryGroup(workspacePath: workspacePath,
                                            name: rawName.isEmpty ? workspacePath : rawName,
                                            threadIDs: projectRows.map { $0.id },
                                            isGeneral: isGeneral)
            let active = workspacePath == selectedWorkspace
            let header = historyHeaders[workspacePath] ?? ProjectHistoryHeader(group: group, active: active, target: self)
            header.update(group: group, active: active)
            nextHeaders[workspacePath] = header
            views.append(header)
            for row in projectRows {
                let button = existingButtons[row.id] ?? HistoryButton(threadID: row.id, title: row.title,
                                                                       target: self, action: #selector(selectHistory(_:)))
                button.updateTitle(row.title)
                button.setCurrent(row.id == threadID)
                button.setRunning(RunningTaskRegistry.shared.threadIDs.contains(row.id))
                nextButtons.append(button)
                views.append(button)
            }
        }
        historyButtons = nextButtons
        historyHeaders = nextHeaders
        if views.isEmpty { views = [emptyHistoryLabel] }
        guard changed || historyStack.arrangedSubviews.isEmpty else { return }

        let scroll = historyStack.enclosingScrollView
        let origin = scroll?.contentView.bounds.origin ?? .zero
        // Keep existing rows, constraints and scroll position when another task updates.
        let retainedViews = Set(views.map { ObjectIdentifier($0) })
        for view in historyStack.arrangedSubviews where !retainedViews.contains(ObjectIdentifier(view)) {
            historyStack.removeArrangedSubview(view)
            view.removeFromSuperview()
        }
        for (index, view) in views.enumerated() {
            if historyStack.arrangedSubviews.indices.contains(index), historyStack.arrangedSubviews[index] === view { continue }
            let isNew = view.superview !== historyStack
            if !isNew { historyStack.removeArrangedSubview(view) }
            historyStack.insertArrangedSubview(view, at: index)
            if isNew { view.widthAnchor.constraint(equalTo: historyStack.widthAnchor).isActive = true }
        }
        scroll?.layoutSubtreeIfNeeded()
        if let scroll {
            let maxY = max(0, (scroll.documentView?.frame.height ?? 0) - scroll.contentView.bounds.height)
            scroll.contentView.scroll(to: NSPoint(x: origin.x, y: min(origin.y, maxY)))
            scroll.reflectScrolledClipView(scroll.contentView)
        }
    }

    fileprivate func showSharedHistory(_ threads: [JSON]) { updateHistory(threads) }
    fileprivate var historyWorkspacePath: String { canonicalHistoryWorkspace(workspaceURL?.path) }
    fileprivate var canReuseEmptyConversation: Bool {
        !isBusy && historyPreview == nil && isShowingWelcome && pendingDirections.isEmpty
            && composer.string.isEmpty && attachments.isEmpty
    }
    fileprivate func clearDeletedConversation(_ id: String) {
        guard activeThreadID == id, deletingThreadID == nil else { return }
        resetConversation(clearWorkspace: true)
    }
    #if CONNECTION_TESTS
    fileprivate func testHasHistory(_ id: String) -> Bool { historyButtons.contains { $0.historyThreadID == id } }
    fileprivate func testHistoryButton(_ id: String) -> HistoryButton? { historyButtons.first { $0.historyThreadID == id } }
    fileprivate var testHistoryGroupCount: Int { historyHeaders.count }
    fileprivate func testSubmitHistoryPreview(_ text: String) { appendUserSubmission(text: text, imageURLs: []) }
    #endif

    private func updateHistorySelection(_ selectedThreadID: String?) {
        for button in historyButtons {
            button.setCurrent(button.historyThreadID == selectedThreadID)
        }
    }

    @objc private func runningTaskStateChanged() {
        guard !conversationView.isHidden else { return }
        for button in historyButtons {
            button.setRunning(RunningTaskRegistry.shared.threadIDs.contains(button.historyThreadID))
        }
    }

    @objc fileprivate func newTaskInProject(_ sender: ProjectHistoryActionButton) {
        if requestNewTaskWindow != nil {
            let workspace = sender.group.isGeneral ? nil : URL(fileURLWithPath: sender.group.workspacePath, isDirectory: true)
            requestNewTaskWindow?(workspace)
            return
        }
        if sender.group.isGeneral {
            clearWorkspaceSelection()
        } else {
            setWorkspace(URL(fileURLWithPath: sender.group.workspacePath, isDirectory: true))
        }
        resetConversation(clearWorkspace: false)
    }

    @objc fileprivate func showProjectHistoryMenu(_ sender: ProjectHistoryActionButton) {
        let menu = NSMenu(title: sender.group.name)
        let delete = NSMenuItem(title: "删除该项目的全部历史会话",
                                action: #selector(deleteProjectHistory(_:)),
                                keyEquivalent: "")
        delete.image = NSImage(systemSymbolName: "trash", accessibilityDescription: nil)
        delete.target = self
        delete.representedObject = sender.group
        menu.addItem(delete)
        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: sender.bounds.maxY + 4), in: sender)
    }

    @objc private func deleteProjectHistory(_ sender: NSMenuItem) {
        guard let group = sender.representedObject as? ProjectHistoryGroup,
              !group.threadIDs.isEmpty else { return }
        guard RunningTaskRegistry.shared.threadIDs.isDisjoint(with: group.threadIDs),
              !(isBusy && threadID.map(group.threadIDs.contains) == true) else {
            appendActivity("当前任务仍在运行", detail: "请等待本轮完成后再删除项目历史", error: true)
            return
        }
        guard deletingThreadID == nil else { return }
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "删除“\(group.name)”的全部历史会话？"
        alert.informativeText = "将删除该项目下的 \(group.threadIDs.count) 段历史会话。此操作无法撤销，但不会删除项目文件。"
        alert.addButton(withTitle: "全部删除")
        alert.addButton(withTitle: "取消")
        guard alert.runModal() == .alertFirstButtonReturn else { return }

        bulkDeleteQueue = Array(group.threadIDs.dropFirst())
        bulkDeleteProjectName = group.name
        bulkDeleteIncludesCurrent = false
        bulkDeleteDeletedCount = 0
        bulkDeleteFailedCount = 0
        deletingThreadID = group.threadIDs[0]
        appendActivity("正在删除项目历史", detail: "\(group.name) · 共 \(group.threadIDs.count) 段会话", error: false)
        client.deleteThread(group.threadIDs[0])
    }

    @objc private func selectHistory(_ sender: HistoryButton) {
        if sender.historyThreadID == threadID { return }
        if requestHistoryWindow != nil {
            requestHistoryWindow?(sender.historyThreadID, nil)
            return
        }
        updateHistorySelection(sender.historyThreadID)
        client.resumeThread(sender.historyThreadID)
        statusLabel.stringValue = "● 正在恢复"
        statusLabel.textColor = .systemOrange
        showHistoryLoading(title: sender.fullTitle)
        appendActivity("正在恢复历史会话", detail: sender.title.trimmingCharacters(in: .whitespaces), error: false)
    }

    private func showHistoryLoading(title: String) {
        messagesStack.arrangedSubviews.forEach { messagesStack.removeArrangedSubview($0); $0.removeFromSuperview() }
        deferredHistoryEntries.removeAll()
        olderMessagesButton = nil
        isShowingWelcome = false
        let heading = RoundedLabel(title.isEmpty ? "正在恢复会话" : title,
                                   color: .labelColor,
                                   size: 18,
                                   weight: .semibold)
        heading.maximumNumberOfLines = 1
        heading.lineBreakMode = .byTruncatingTail
        let progress = RoundedLabel("正在加载最近的消息…", color: .secondaryLabelColor, size: 13)
        messagesStack.addArrangedSubview(heading)
        messagesStack.addArrangedSubview(progress)
    }

    @objc fileprivate func deleteHistory(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? String, !id.isEmpty else { return }
        guard !RunningTaskRegistry.shared.threadIDs.contains(id), !(isBusy && threadID == id) else {
            appendActivity("当前任务仍在运行", detail: "请等待本轮完成后再删除历史会话", error: true)
            return
        }
        guard deletingThreadID == nil else { return }
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "删除历史会话？"
        alert.informativeText = "删除后无法在此应用中恢复这段会话记录。"
        alert.addButton(withTitle: "删除")
        alert.addButton(withTitle: "取消")
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        deletingThreadID = id
        appendActivity("正在删除历史会话", detail: "请稍候", error: false)
        client.deleteThread(id)
    }

    @objc private func selectProject() {
        guard !isSelectingProject, let window else { return }
        isSelectingProject = true
        let panel = NSOpenPanel()
        panel.title = "选择 Agent 工作区"
        panel.message = "Agent 将在这个目录中读取、修改文件和运行项目命令"
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        if let workspaceURL, panel.directoryURL == nil { panel.directoryURL = workspaceURL }
        panel.beginSheetModal(for: window) { [weak self] response in
            guard let self else { return }
            self.isSelectingProject = false
            guard response == .OK, let url = panel.url else { return }
            self.setWorkspace(url)
            self.resetConversation(clearWorkspace: false)
        }
    }

    private func setWorkspace(_ url: URL) {
        workspaceURL = url
        let name = url.lastPathComponent.isEmpty ? url.path : url.lastPathComponent
        updateWorkspaceButton()
        setHeaderTitle(name)
        removeProjectButton.isEnabled = true
    }

    private func startServerIfReady(resuming: String? = nil) {
        guard let apiKey else { return }
        let effectiveWorkspace: URL
        do {
            effectiveWorkspace = try workspaceURL ?? generalWorkspaceURL()
        } catch {
            showError("无法创建通用工作区", detail: error.localizedDescription)
            return
        }
        client.start(workspace: effectiveWorkspace.path,
                     apiKey: apiKey,
                     apiOrigin: apiOrigin,
                     model: selectedModel,
                     reasoningEffort: selectedReasoningEffort,
                     resuming: resuming)
        statusLabel.stringValue = "● 正在连接"
        statusLabel.textColor = .systemOrange
        let mode = workspaceURL == nil ? "通用会话 · 未选择项目" : "项目：\(workspaceURL!.lastPathComponent)"
        appendActivity("启动官方 App Server", detail: "\(mode) · \(selectedModel) · \(apiOrigin)", error: false)
    }

    private func generalWorkspaceURL() throws -> URL {
        let base = try FileManager.default.url(for: .applicationSupportDirectory,
                                               in: .userDomainMask,
                                               appropriateFor: nil,
                                               create: true)
        let url = base
            .appendingPathComponent("CodexGLM", isDirectory: true)
            .appendingPathComponent("GeneralWorkspace", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private func clearWorkspaceSelection() {
        workspaceURL = nil
        updateWorkspaceButton()
        setHeaderTitle("通用会话")
        removeProjectButton.isEnabled = false
        UserDefaults.standard.removeObject(forKey: "workspacePath")
    }

    @objc private func editAPIKey() { presentAPIKeyPrompt() }

    private func presentAPIKeyPrompt() {
        guard !isPresentingAPIKey, let window else { return }
        isPresentingAPIKey = true
        let sheet = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 560, height: 444),
                             styleMask: [.titled],
                             backing: .buffered,
                             defer: false)
        sheet.title = "API 设置"
        sheet.titleVisibility = .hidden
        sheet.titlebarAppearsTransparent = true
        sheet.isMovable = false

        let content = NSVisualEffectView()
        content.material = .windowBackground
        content.blendingMode = .withinWindow
        content.state = .active
        sheet.contentView = content
        sheet.backgroundColor = DesktopTheme.navy
        DesktopTheme.install(in: content)

        let icon = NSImageView()
        icon.image = NSImage(systemSymbolName: "network", accessibilityDescription: "API")
        icon.symbolConfiguration = NSImage.SymbolConfiguration(pointSize: 21, weight: .medium)
        icon.contentTintColor = .systemGreen
        icon.translatesAutoresizingMaskIntoConstraints = false
        let iconBackground = NSBox()
        iconBackground.titlePosition = .noTitle
        iconBackground.boxType = .custom
        iconBackground.fillColor = NSColor(calibratedRed: 0.10, green: 0.20, blue: 0.17, alpha: 1)
        iconBackground.cornerRadius = 10
        iconBackground.translatesAutoresizingMaskIntoConstraints = false
        iconBackground.contentView!.addSubview(icon)
        NSLayoutConstraint.activate([
            icon.centerXAnchor.constraint(equalTo: iconBackground.contentView!.centerXAnchor),
            icon.centerYAnchor.constraint(equalTo: iconBackground.contentView!.centerYAnchor),
            iconBackground.widthAnchor.constraint(equalToConstant: 46),
            iconBackground.heightAnchor.constraint(equalToConstant: 46)
        ])

        let title = RoundedLabel("连接模型服务", color: .labelColor, size: 20, weight: .semibold)
        let subtitle = RoundedLabel("配置兼容 OpenAI API 的服务站点和访问密钥", color: .secondaryLabelColor, size: 12)
        subtitle.maximumNumberOfLines = 1
        let headerText = NSStackView(views: [title, subtitle])
        headerText.orientation = .vertical
        headerText.alignment = .leading
        headerText.spacing = 4
        let header = NSStackView(views: [iconBackground, headerText])
        header.orientation = .horizontal
        header.alignment = .centerY
        header.spacing = 14

        let siteLabel = NSTextField(labelWithString: "API 站点")
        siteLabel.font = .systemFont(ofSize: 12, weight: .medium)
        siteLabel.alignment = .left
        let siteField = NSTextField(string: apiOrigin)
        siteField.placeholderString = "https://toapis.cn"
        siteField.font = .systemFont(ofSize: 13)
        siteField.bezelStyle = .roundedBezel
        siteField.focusRingType = .exterior
        let siteHelp = RoundedLabel("填写站点根地址即可，不需要添加 /v1", color: .tertiaryLabelColor, size: 11)
        siteHelp.alignment = .left
        let keyLabel = NSTextField(labelWithString: "API Key")
        keyLabel.font = .systemFont(ofSize: 12, weight: .medium)
        keyLabel.alignment = .left
        let keyField = NSSecureTextField(string: apiKey ?? "")
        keyField.placeholderString = "sk-..."
        keyField.font = .systemFont(ofSize: 13)
        keyField.bezelStyle = .roundedBezel
        keyField.focusRingType = .exterior
        keyField.isAutomaticTextCompletionEnabled = false
        let keyHelp = RoundedLabel("密钥保存在这台 Mac 的本地应用配置中，启动时不再请求钥匙串密码", color: .tertiaryLabelColor, size: 11)
        keyHelp.alignment = .left

        let modelLabel = NSTextField(labelWithString: "模型名称")
        modelLabel.font = .systemFont(ofSize: 12, weight: .medium)
        let modelField = NSComboBox()
        modelField.addItems(withObjectValues: availableModels.map(\.id))
        modelField.stringValue = selectedModel
        modelField.placeholderString = "例如 gpt-6.1-sol"
        modelField.font = .systemFont(ofSize: 13)
        let modelHelp = RoundedLabel("填写站点支持的模型 ID，也可以输入自定义模型名称", color: .tertiaryLabelColor, size: 11)

        let validation = RoundedLabel("", color: .systemRed, size: 11, weight: .medium)
        validation.maximumNumberOfLines = 1
        validation.alignment = .left
        validation.isHidden = true

        let cancel = NSButton(title: "取消", target: self, action: #selector(cancelAPISettings))
        cancel.bezelStyle = .rounded
        cancel.controlSize = .large
        cancel.keyEquivalent = "\u{1b}"
        let save = NSButton(title: "保存设置", target: self, action: #selector(saveAPISettings))
        save.bezelStyle = .rounded
        save.controlSize = .large
        save.bezelColor = .controlAccentColor
        save.contentTintColor = .white
        save.keyEquivalent = "\r"
        let buttonSpacer = NSView()
        let actions = NSStackView(views: [buttonSpacer, cancel, save])
        actions.orientation = .horizontal
        actions.alignment = .centerY
        actions.spacing = 10

        let form = NSStackView(views: [header, siteLabel, siteField, siteHelp, keyLabel, keyField, keyHelp, modelLabel, modelField, modelHelp, validation, actions])
        form.orientation = .vertical
        form.alignment = .width
        form.spacing = 7
        form.setCustomSpacing(22, after: header)
        form.setCustomSpacing(4, after: siteField)
        form.setCustomSpacing(15, after: siteHelp)
        form.setCustomSpacing(4, after: keyField)
        form.setCustomSpacing(17, after: validation)
        form.translatesAutoresizingMaskIntoConstraints = false
        content.addSubview(form)

        NSLayoutConstraint.activate([
            form.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 36),
            form.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -36),
            form.topAnchor.constraint(equalTo: content.topAnchor, constant: 28),
            form.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -24),
            siteField.heightAnchor.constraint(equalToConstant: 32),
            keyField.heightAnchor.constraint(equalToConstant: 32),
            modelField.heightAnchor.constraint(equalToConstant: 32),
            cancel.widthAnchor.constraint(equalToConstant: 96),
            save.widthAnchor.constraint(equalToConstant: 116),
            cancel.heightAnchor.constraint(equalToConstant: 34),
            save.heightAnchor.constraint(equalToConstant: 34)
        ])

        apiSettingsSheet = sheet
        apiSiteField = siteField
        apiModelField = modelField
        apiKeyField = keyField
        apiValidationLabel = validation
        sheet.initialFirstResponder = siteField
        window.beginSheet(sheet)
        DispatchQueue.main.async { [weak sheet, weak siteField] in
            guard let sheet, let siteField else { return }
            sheet.makeFirstResponder(siteField)
            siteField.currentEditor()?.selectAll(nil)
        }
    }

    @objc private func cancelAPISettings() {
        closeAPISettings()
    }

    @objc private func saveAPISettings() {
        guard let siteField = apiSiteField, let keyField = apiKeyField else { return }
        let token = keyField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !token.isEmpty else {
            showAPIValidation("请输入 API Key")
            return
        }
        guard let origin = normalizedAPIOrigin(siteField.stringValue) else {
            showAPIValidation("请输入完整的 http 或 https 站点地址")
            return
        }
        let model = apiModelField?.stringValue.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !model.isEmpty, !model.contains(where: { $0.isWhitespace || $0 == "\"" || $0 == "\\" || $0.asciiValue.map { $0 < 32 } == true }) else {
            showAPIValidation("请输入模型 ID，例如 gpt-6.1-sol，不能包含空格或换行")
            return
        }
        guard !isBusy else {
            showAPIValidation("请等待当前任务结束或停止后，再保存 API 配置")
            return
        }
        guard apiSettingsStore.save(apiOrigin: origin, apiKey: token) else {
            showAPIValidation("无法保存本地 API 配置，请检查文件权限后重试")
            return
        }
        apiKey = token
        apiOrigin = origin
        UserDefaults.standard.set(origin, forKey: "apiOrigin")
        selectedModel = model
        UserDefaults.standard.set(model, forKey: "selectedModel")
        client.selectModel(model)
        updateModelLabels()
        closeAPISettings()
        startServerIfReady()
    }

    private func showAPIValidation(_ message: String) {
        apiValidationLabel?.stringValue = message
        apiValidationLabel?.isHidden = false
        NSSound.beep()
    }

    private func closeAPISettings() {
        if let sheet = apiSettingsSheet, let parent = sheet.sheetParent {
            parent.endSheet(sheet)
        }
        apiSettingsSheet = nil
        apiSiteField = nil
        apiModelField = nil
        apiKeyField = nil
        apiValidationLabel = nil
        isPresentingAPIKey = false
    }

    @objc private func newTask() {
        if requestNewTaskWindow != nil {
            requestNewTaskWindow?(nil)
            return
        }
        resetConversation(clearWorkspace: true)
    }

    @objc private func removeProject() {
        resetConversation(clearWorkspace: true)
    }

    private func resetConversation(clearWorkspace: Bool) {
        cancelProcessingTimer()
        closeUserQuestions()
        RunningTaskRegistry.shared.setRunning(false, threadID: threadID)
        threadID = nil
        startupThreadID = nil
        historyPreview = nil
        isPaused = false
        resumeRequested = false
        updateHistorySelection(nil)
        client.stop()
        if clearWorkspace { clearWorkspaceSelection() }
        currentAssistantBubble = nil
        latestUserBubble = nil
        reasoningBubble = nil
        isBusy = false
        permissionPopup.isEnabled = true
        sendButton.title = ""
        sendButton.isHidden = false
        stopButton.isHidden = true
        clearAttachments()
        clearPendingDirection()
        stopActivityMarquee()
        stopCommandHighlights(clear: true)
        showWelcome()
        statusLabel.stringValue = "● 未连接"
        statusLabel.textColor = .systemOrange
        if apiKey != nil { startServerIfReady() }
    }

    @objc private func sendMessage() {
        let text = composer.string.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty || !attachments.isEmpty else { return }
        guard isBusy || client.canSendTurn else {
            appendConversationActivity("尚未连接", detail: "请等待连接完成，或点击左侧历史会话重新连接。输入和附件已保留。", error: true)
            return
        }
        let unavailable = unavailableAttachments()
        guard unavailable.isEmpty else {
            appendConversationActivity("附件无法读取",
                                       detail: unavailable.map(\.path).joined(separator: "\n") + "\n请重新选择文件。",
                                       error: true)
            return
        }
        let items = inputItems(text: text)
        let imageURLs = attachments.filter {
            (try? $0.resourceValues(forKeys: [.contentTypeKey]).contentType)?.conforms(to: .image) == true
        }
        let hasNonImageAttachments = attachments.count > imageURLs.count
        let displayText = text.isEmpty && hasNonImageAttachments ? "请查看附件。" : text
        composer.string = ""
        clearAttachments()
        if isBusy || !pendingDirections.isEmpty {
            queuePendingDirection(items: items, displayText: displayText, imageURLs: imageURLs)
            if !isBusy { applyPendingDirection() }
        } else {
            appendUserSubmission(text: displayText, imageURLs: imageURLs)
            isBusy = true
            client.sendTurn(items, model: selectedModel)
        }
    }

    @objc private func stopTurn() {
        if isPaused {
            resumeRequested = true
            appendActivity("正在继续任务", detail: "等待会话连接恢复", error: false)
            resumePausedTurn()
            return
        }
        pendingDispatchToken = nil
        guard isBusy, stopButton.isEnabled else { return }
        stopButton.isEnabled = false
        appendActivity("任务已暂停", detail: "点击开始后自动继续当前任务", error: false)
        appendConversationActivity("任务已暂停", detail: "正在恢复连接", error: false)
        stopActivityMarquee()
        stopCommandHighlights()
        client.interruptTurn()
    }

    private func resumePausedTurn() {
        guard isPaused, client.canSendTurn else { return }
        resumeRequested = false
        isPaused = false
        isBusy = true
        stopButton.isHidden = false
        stopButton.isEnabled = true
        sendButton.isHidden = true
        permissionPopup.isEnabled = false
        client.continueTurn(model: selectedModel)
    }

    private func stopActivityMarquee() {
        activeActivityRow?.setMarqueeActive(false)
        activeConversationActivityRow?.setMarqueeActive(false)
        activeActivityRow = nil
        activeConversationActivityRow = nil
    }

    private func stopCommandHighlights(clear: Bool = false) {
        commandActivityRows.values.forEach { $0.setStatus(.interrupted) }
        if clear { commandActivityRows.removeAll() }
    }

    func textView(_ textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
        guard commandSelector == #selector(NSResponder.insertNewline(_:)) else { return false }
        if NSApp.currentEvent?.modifierFlags.contains(.shift) == true {
            textView.insertNewlineIgnoringFieldEditor(nil)
        } else {
            sendMessage()
        }
        return true
    }

    private func appendMessage(role: String, text: String, resetWelcome: Bool = true) {
        let shouldFollow = isShowingWelcome || isChatNearBottom()
        if resetWelcome && isShowingWelcome {
            messagesStack.arrangedSubviews.forEach { messagesStack.removeArrangedSubview($0); $0.removeFromSuperview() }
            isShowingWelcome = false
        }
        let row = makeMessageRow(role: role, text: text, retryEnabled: role == "你")
        appendConversationView(row)
        row.widthAnchor.constraint(equalTo: messagesStack.widthAnchor).isActive = true
        scrollChatToBottom(force: shouldFollow)
        if role != "你", let bubble = row.arrangedSubviews.last as? MessageBubble {
            currentAssistantBubble = bubble
        }
    }

    private func appendUserSubmission(text: String, imageURLs: [URL]) {
        if historyPreview == nil, let threadID {
            let preview = text.trimmingCharacters(in: .whitespacesAndNewlines)
            historyPreview = preview.isEmpty ? "查看图片附件" : String(preview.prefix(200))
            let entry: JSON = ["id": threadID, "cwd": historyWorkspacePath, "preview": historyPreview!]
            if let historyDidUpdate { historyDidUpdate([entry]) }
            else { updateHistory([entry] + historyRows.map { ["id": $0.id, "preview": $0.title, "cwd": $0.cwd] }) }
        }
        if !text.isEmpty {
            appendMessage(role: "你", text: text)
        } else if isShowingWelcome {
            messagesStack.arrangedSubviews.forEach { messagesStack.removeArrangedSubview($0); $0.removeFromSuperview() }
            isShowingWelcome = false
        }
        for url in imageURLs { appendUserImage(url) }
        if !imageURLs.isEmpty { latestUserBubble?.setRetryEnabled(false) }
    }

    private func appendUserImage(_ url: URL) {
        let shouldFollow = isChatNearBottom()
        let row = NSStackView()
        row.orientation = .vertical
        row.alignment = .centerX
        let image = makeGeneratedImageView(url, isUserImage: true)
        row.addArrangedSubview(image)
        appendConversationView(row)
        row.widthAnchor.constraint(equalTo: messagesStack.widthAnchor).isActive = true
        image.widthAnchor.constraint(lessThanOrEqualTo: row.widthAnchor).isActive = true
        scrollChatToBottom(force: shouldFollow)
    }

    private func makeMessageRow(role: String, text: String, retryEnabled: Bool = false) -> NSStackView {
        let row = NSStackView()
        row.orientation = .vertical
        row.alignment = role == "你" ? .trailing : .leading
        row.spacing = 5
        let name = RoundedLabel(role == "你" ? "你" : "AI筑手", color: role == "你" ? .systemBlue : .systemGreen, size: 12, weight: .medium)
        let bubble = MessageBubble(role: role, text: text, workspace: workspaceURL ?? (try? generalWorkspaceURL()))
        if role == "你" {
            if retryEnabled {
                latestUserBubble?.setRetryEnabled(false)
                latestUserBubble = bubble
                bubble.setRetryEnabled(!isBusy)
                bubble.onRetry = { [weak self, weak bubble] text in
                    guard let self, let bubble else { return }
                    self.retryLatestMessage(text, bubble: bubble)
                }
            } else {
                bubble.setRetryEnabled(false)
            }
        }
        row.addArrangedSubview(name)
        row.addArrangedSubview(bubble)
        bubble.widthAnchor.constraint(lessThanOrEqualTo: row.widthAnchor).isActive = true
        return row
    }

    private func retryLatestMessage(_ text: String, bubble: MessageBubble) {
        guard bubble === latestUserBubble, !isBusy, client.canSendTurn else {
            bubble.setRetryPending(false)
            appendConversationActivity("暂时无法重新提交", detail: "请等待当前任务完成并确认会话已连接。", error: true)
            return
        }

        isBusy = true
        bubble.setRetryEnabled(false)
        statusLabel.stringValue = "● 正在重新提交…"
        statusLabel.textColor = .systemOrange
        permissionPopup.isEnabled = false
        sendButton.isHidden = true
        stopButton.isHidden = true

        client.rollbackLastTurn { [weak self, weak bubble] result in
            guard let self else { return }
            switch result {
            case .success(let thread):
                // Revert can return a thread without its earlier turns.
                let rows = self.messagesStack.arrangedSubviews
                if let bubble, let start = rows.firstIndex(where: { bubble.isDescendant(of: $0) }) {
                    self.chatScroll.cancelScheduledScroll()
                    for row in rows[start...] {
                        self.removeConversationView(row, deferForHistory: false)
                    }
                } else {
                    self.renderHistory(self.historyEntries(from: thread))
                }
                self.appendMessage(role: "你", text: text)
                self.scrollChatToBottom(force: true)
                self.client.sendTurn([["type": "text", "text": text]], model: self.selectedModel)
            case .failure(let error):
                self.isBusy = false
                self.statusLabel.stringValue = "● 重新提交失败"
                self.statusLabel.textColor = .systemRed
                self.permissionPopup.isEnabled = true
                self.sendButton.isHidden = false
                self.stopButton.isHidden = true
                bubble?.setRetryPending(false)
                bubble?.setRetryEnabled(true)
                self.appendConversationActivity("重新提交失败", detail: error.localizedDescription, error: true)
            }
        }
    }

    private func historyEntries(from thread: JSON) -> [HistoryDisplayEntry] {
        guard let turns = thread["turns"] as? [JSON] else { return [] }
        var entries: [HistoryDisplayEntry] = []
        var generatedImagePaths = Set<String>()
        for turn in turns {
            guard let items = turn["items"] as? [JSON] else { continue }
            for item in items {
                guard let type = stringValue(item["type"]) else { continue }
                if type == "userMessage", let content = item["content"] as? [JSON] {
                    let localImages = content.compactMap { part -> URL? in
                        guard stringValue(part["type"]) == "localImage" else { return nil }
                        return localImageURL(path: stringValue(part["path"]),
                                             workspace: stringValue(thread["cwd"]).map { URL(fileURLWithPath: $0, isDirectory: true) })
                    }
                    var text = content.compactMap { stringValue($0["text"]) }.first ?? ""
                    if !localImages.isEmpty && text == "请查看我添加的附件。" { text = "" }
                    if !text.isEmpty { entries.append(.message(role: "你", text: text)) }
                    for url in localImages { entries.append(.userImage(url)) }
                } else if type == "agentMessage", let text = stringValue(item["text"]), !text.isEmpty {
                    entries.append(.message(role: "Agent", text: text))
                } else if type == "dynamicToolCall",
                          stringValue(item["tool"]) == "generate_image",
                          let contentItems = item["contentItems"] as? [JSON] {
                    let imagePaths = contentItems.compactMap { content -> String? in
                        if stringValue(content["type"]) == "inputImage" {
                            return stringValue(content["imageUrl"])
                        }
                        guard let text = stringValue(content["text"]),
                              let range = text.range(of: "图片已成功生成并保存到：") else { return nil }
                        return String(text[range.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
                    }
                    for path in imagePaths {
                        if let url = localImageURL(path: path,
                                                   workspace: stringValue(thread["cwd"]).map { URL(fileURLWithPath: $0, isDirectory: true) }),
                           generatedImagePaths.insert(url.standardizedFileURL.path).inserted {
                            entries.append(.viewedImage(url))
                        }
                    }
                } else if type == "imageView",
                          let url = localImageURL(path: stringValue(item["path"]),
                                                  workspace: stringValue(thread["cwd"]).map { URL(fileURLWithPath: $0, isDirectory: true) }) {
                    if generatedImagePaths.remove(url.standardizedFileURL.path) == nil {
                        entries.append(.viewedImage(url))
                    }
                } else if type == "reasoning" {
                    let summary: String
                    if let strings = item["summary"] as? [String] {
                        summary = strings.joined(separator: "\n")
                    } else if let parts = item["summary"] as? [JSON] {
                        summary = parts.compactMap { stringValue($0["text"]) }.joined(separator: "\n")
                    } else {
                        summary = ""
                    }
                    if !summary.isEmpty { entries.append(.reasoning(summary)) }
                }
            }
            if let duration = processingDuration(from: turn) { entries.append(.duration(duration)) }
        }
        return entries
    }

    private func renderHistory(_ entries: [HistoryDisplayEntry]) {
        chatScroll.cancelScheduledScroll()
        messagesStack.arrangedSubviews.forEach { messagesStack.removeArrangedSubview($0); $0.removeFromSuperview() }
        currentAssistantBubble = nil
        latestUserBubble = nil
        reasoningBubble = nil
        isShowingWelcome = false

        let visibleStart = max(0, entries.count - initialHistoryEntryLimit)
        let latestUserIndex = entries.lastIndex { entry in
            if case .message(let role, _) = entry { return role == "你" }
            return false
        }
        deferredQuestionPositions.removeAll()
        olderMessagesButton = nil
        deferredHistoryEntries = Array(entries[..<visibleStart])
        if !deferredHistoryEntries.isEmpty { insertOlderMessagesButton(at: 0) }
        for index in visibleStart..<entries.count {
            insertHistoryEntry(entries[index],
                               at: messagesStack.arrangedSubviews.count,
                               retryEnabled: index == latestUserIndex)
        }

        if entries.isEmpty { showWelcome() }
        scrollChatToBottom(force: true)
    }

    private func insertHistoryEntry(_ entry: HistoryDisplayEntry, at index: Int, retryEnabled: Bool = false) {
        switch entry {
        case .duration(let duration):
            let row = TurnDurationView(duration: duration)
            messagesStack.insertArrangedSubview(row, at: index)
            row.widthAnchor.constraint(equalTo: messagesStack.widthAnchor).isActive = true
        case .message(let role, let text):
            let row = makeMessageRow(role: role, text: text, retryEnabled: retryEnabled)
            messagesStack.insertArrangedSubview(row, at: index)
            row.widthAnchor.constraint(equalTo: messagesStack.widthAnchor).isActive = true
        case .activity(let title, let detail, let error, let expandable):
            let row = ActivityRow(title: title, detail: detail, error: error, expandable: expandable)
            messagesStack.insertArrangedSubview(row, at: index)
            row.widthAnchor.constraint(equalTo: messagesStack.widthAnchor).isActive = true
        case .reasoning(let text):
            let reasoning = ReasoningSummaryView(text: text)
            messagesStack.insertArrangedSubview(reasoning, at: index)
            reasoning.widthAnchor.constraint(lessThanOrEqualTo: messagesStack.widthAnchor).isActive = true
        case .viewedImage(let url):
            let row = makeImageActivityRow(url)
            messagesStack.insertArrangedSubview(row, at: index)
            row.widthAnchor.constraint(equalTo: messagesStack.widthAnchor).isActive = true
        case .userImage(let url):
            let row = NSStackView()
            row.orientation = .vertical
            row.alignment = .centerX
            let image = makeGeneratedImageView(url, isUserImage: true)
            row.addArrangedSubview(image)
            messagesStack.insertArrangedSubview(row, at: index)
            row.widthAnchor.constraint(equalTo: messagesStack.widthAnchor).isActive = true
            image.widthAnchor.constraint(lessThanOrEqualTo: row.widthAnchor).isActive = true
        }
    }

    private func makeGeneratedImageView(_ url: URL) -> GeneratedImageView {
        makeGeneratedImageView(url, isUserImage: false)
    }

    private func makeGeneratedImageView(_ url: URL, isUserImage: Bool) -> GeneratedImageView {
        let image = GeneratedImageView(fileURL: archivedImageURL(url), isUserImage: isUserImage)
        image.onViewImage = { [weak self] url in
            guard let self else { return }
            self.showImageEditor(url)
        }
        image.onCopyImage = { [weak self] url in
            guard let self else { return false }
            return self.copyImageToPasteboard(url)
        }
        return image
    }

    /// Copy the full-size image file to the pasteboard; falls back to raw data.
    private func copyImageToPasteboard(_ url: URL) -> Bool {
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        if let image = NSImage(contentsOf: url), pasteboard.writeObjects([image]) { return true }
        if let data = try? Data(contentsOf: url) {
            pasteboard.setData(data, forType: .png)
            return true
        }
        return false
    }

    private func makeImageActivityRow(_ url: URL) -> ActivityRow {
        let row = ActivityRow(title: "已查看图片", detail: nil, error: false, imageURL: url)
        row.onViewImage = { [weak self] url in
            guard let self else { return }
            self.showImageEditor(url)
        }
        return row
    }

    private func viewedImageURL(title: String, detail: String?) -> URL? {
        guard title == "查看图片" || title == "imageView" else { return nil }
        return localImageURL(path: detail, workspace: workspaceURL ?? (try? generalWorkspaceURL()))
    }

    private func insertOlderMessagesButton(at index: Int) {
        let button = NSButton(title: "加载更早消息（还有 \(deferredHistoryEntries.count) 条）",
                              target: self,
                              action: #selector(loadOlderMessages))
        button.bezelStyle = .inline
        button.controlSize = .small
        button.contentTintColor = .secondaryLabelColor
        button.translatesAutoresizingMaskIntoConstraints = false
        messagesStack.insertArrangedSubview(button, at: index)
        button.widthAnchor.constraint(equalTo: messagesStack.widthAnchor).isActive = true
        olderMessagesButton = button
    }

    private func updateOlderMessagesButton() {
        guard let olderMessagesButton else { return }
        olderMessagesButton.title = "加载更早消息（还有 \(deferredHistoryEntries.count) 条）"
    }

    private func historyEntry(from view: NSView) -> HistoryDisplayEntry? {
        if let timing = view as? TurnDurationView { return .duration(timing.duration) }
        if let reasoning = view as? ReasoningSummaryView {
            return .reasoning(reasoning.fullText)
        }
        if let activity = view as? ActivityRow {
            return activity.historyEntry
        }
        guard let row = view as? NSStackView else { return nil }
        if let bubble = row.arrangedSubviews.compactMap({ $0 as? MessageBubble }).first {
            return .message(role: bubble.role, text: bubble.role == "Agent" ? bubble.sourceText : bubble.label.stringValue)
        }
        if let image = row.arrangedSubviews.compactMap({ $0 as? GeneratedImageView }).first {
            return image.isUserImage ? .userImage(image.fileURL) : .viewedImage(image.fileURL)
        }
        return nil
    }

    private func appendConversationView(_ view: NSView) {
        messagesStack.addArrangedSubview(view)
        trimConversationEntriesIfNeeded()
    }

    private func trimConversationEntriesIfNeeded() {
        let rows = messagesStack.arrangedSubviews
        let start = olderMessagesButton == nil ? 0 : 1
        var excess = rows.count - start - maximumVisibleConversationEntries
        guard excess > 0 else { return }

        if !isChatNearBottom() { chatScroll.preserveAnchor(in: messagesStack) }
        for view in rows.dropFirst(start) {
            guard excess > 0 else { break }
            // Remember the card's place among deferred entries when loading older messages.
            let key = ObjectIdentifier(view)
            if (view as? UserQuestionCard)?.isPending == true {
                if deferredQuestionPositions[key] == nil {
                    deferredQuestionPositions[key] = deferredHistoryEntries.count
                }
                continue
            }
            deferredQuestionPositions.removeValue(forKey: key)
            removeConversationView(view)
            excess -= 1
        }

        if !deferredHistoryEntries.isEmpty {
            if olderMessagesButton == nil { insertOlderMessagesButton(at: 0) }
            else { updateOlderMessagesButton() }
        }
    }

    private func removeConversationView(_ view: NSView, deferForHistory: Bool = true) {
        if deferForHistory, let entry = historyEntry(from: view) {
            deferredHistoryEntries.append(entry)
        }
        if let row = view as? NSStackView,
           let bubble = row.arrangedSubviews.compactMap({ $0 as? MessageBubble }).first {
            if currentAssistantBubble === bubble { currentAssistantBubble = nil }
            if latestUserBubble === bubble { latestUserBubble = nil }
        }
        if let reasoning = view as? ReasoningSummaryView, reasoningBubble === reasoning {
            reasoningBubble = nil
        }
        if let activity = view as? ActivityRow {
            if activeConversationActivityRow === activity {
                activity.setMarqueeActive(false)
                activeConversationActivityRow = nil
            }
            if let command = commandActivityRows.first(where: { $0.value.conversation === activity }) {
                command.value.conversation = nil
                if command.value.inspector == nil { commandActivityRows.removeValue(forKey: command.key) }
            }
        }
        messagesStack.removeArrangedSubview(view)
        view.removeFromSuperview()
    }

    #if CONNECTION_TESTS
    var testVisibleTranscriptCount: Int {
        messagesStack.arrangedSubviews.count - (olderMessagesButton == nil ? 0 : 1)
    }
    var testDeferredTranscriptCount: Int { deferredHistoryEntries.count }
    func testAppendTranscriptMessages(_ count: Int) {
        showWelcome()
        for index in 0..<count {
            appendMessage(role: "你", text: "性能测试消息 \(index)")
        }
    }
    func testLoadOlderTranscript() { loadOlderMessages() }

    func testLongSessionScrollAnchors() {
        func drainLayout() { RunLoop.main.run(until: Date().addingTimeInterval(0.03)) }
        func viewportOffset(of row: NSView, in scroll: NSScrollView) -> CGFloat {
            row.convert(row.bounds, to: scroll.documentView).minY - scroll.contentView.bounds.minY
        }

        currentAssistantBubble = nil
        reasoningBubble = nil
        testAppendTranscriptMessages(130)
        drainLayout()
        precondition(isChatNearBottom(threshold: 2),
                     "document=\(String(describing: chatScroll.documentView?.frame)) clip=\(chatScroll.contentView.bounds)")
        let readMessage = messagesStack.arrangedSubviews[40]
        let chatOrigin = readMessage.convert(readMessage.bounds, to: chatScroll.documentView).minY
        chatScroll.contentView.scroll(to: NSPoint(x: 0, y: chatOrigin + 5))
        let initialChatOffset = viewportOffset(of: readMessage, in: chatScroll)
        appendMessage(role: "Agent", text: "新回复")
        drainLayout()
        precondition(abs(viewportOffset(of: readMessage, in: chatScroll) - initialChatOffset) < 1)
        loadOlderMessages()
        precondition(abs(viewportOffset(of: readMessage, in: chatScroll) - initialChatOffset) < 1)

        for index in 0..<30 {
            appServerDidUpdateCommand(itemID: "scroll-test-\(index)", command: "命令 \(index)", output: "", completed: false)
        }
        drainLayout()
        precondition(activityScroll.contentView.bounds.minY < 1)
        let readCommand = activitiesStack.arrangedSubviews[12]
        let activityOrigin = readCommand.convert(readCommand.bounds, to: activityScroll.documentView).minY
        activityScroll.contentView.scroll(to: NSPoint(x: 0, y: activityOrigin + 5))
        let initialActivityOffset = viewportOffset(of: readCommand, in: activityScroll)
        appendActivity("新事件", detail: "新增的工具输出", error: false)
        appServerDidUpdateCommand(itemID: "scroll-test-29", command: "命令 29", output: "结束", completed: true)
        drainLayout()
        precondition(abs(viewportOffset(of: readCommand, in: activityScroll) - initialActivityOffset) < 1)

        for index in 0..<85 { appendActivity("新事件 \(index)", detail: nil, error: false) }
        drainLayout()
        precondition(activitiesStack.arrangedSubviews.count == 80)
        precondition(commandActivityRows.values.allSatisfy { $0.inspector == nil })
    }
    #endif

    @objc private func loadOlderMessages() {
        guard !deferredHistoryEntries.isEmpty else { return }
        chatScroll.cancelScheduledScroll()
        chatScroll.layoutSubtreeIfNeeded()
        guard let document = chatScroll.documentView else { return }
        let oldHeight = document.frame.height
        let oldOrigin = chatScroll.contentView.bounds.origin
        let anchor = messagesStack.arrangedSubviews.first {
            $0 !== olderMessagesButton && $0.convert($0.bounds, to: document).maxY > oldOrigin.y
        }
        let anchorTop = anchor.map { $0.convert($0.bounds, to: document).minY }

        if let button = olderMessagesButton {
            messagesStack.removeArrangedSubview(button)
            button.removeFromSuperview()
        }
        let count = min(historyEntryBatchSize, deferredHistoryEntries.count)
        let split = deferredHistoryEntries.count - count
        let batch = Array(deferredHistoryEntries[split...])
        deferredHistoryEntries.removeSubrange(split...)
        olderMessagesButton = nil
        var insertionIndex = 0
        if !deferredHistoryEntries.isEmpty {
            insertOlderMessagesButton(at: 0)
            insertionIndex = 1
        }
        for (offset, entry) in batch.enumerated() {
            while insertionIndex < messagesStack.arrangedSubviews.count {
                let view = messagesStack.arrangedSubviews[insertionIndex]
                guard let position = deferredQuestionPositions[ObjectIdentifier(view)],
                      position <= split + offset else { break }
                insertionIndex += 1
            }
            insertHistoryEntry(entry, at: insertionIndex)
            insertionIndex += 1
        }
        deferredQuestionPositions = deferredQuestionPositions.filter { $0.value < split }
        updateOlderMessagesButton()

        chatScroll.layoutSubtreeIfNeeded()
        let shift: CGFloat
        if let anchor, let anchorTop {
            shift = anchor.convert(anchor.bounds, to: document).minY - anchorTop
        } else {
            shift = max(0, document.frame.height - oldHeight)
        }
        chatScroll.contentView.scroll(to: NSPoint(x: oldOrigin.x, y: oldOrigin.y + shift))
        chatScroll.reflectScrolledClipView(chatScroll.contentView)
    }

    private func appendGeneratedImage(_ url: URL) {
        let shouldFollow = isChatNearBottom()
        let row = NSStackView()
        row.orientation = .vertical
        row.alignment = .centerX
        let generatedImage = makeGeneratedImageView(url)
        row.addArrangedSubview(generatedImage)
        appendConversationView(row)
        row.widthAnchor.constraint(equalTo: messagesStack.widthAnchor).isActive = true
        generatedImage.widthAnchor.constraint(lessThanOrEqualTo: row.widthAnchor).isActive = true
        scrollChatToBottom(force: shouldFollow)
    }

    private func appendActivity(_ title: String, detail: String?, error: Bool, imageURL: URL? = nil) {
        let row = imageURL.map(makeImageActivityRow) ?? ActivityRow(title: title, detail: detail, error: error)
        appendInspectorRow(row)
        setActiveInspectorRow(isBusy && !error && commandActivityRows.isEmpty ? row : nil)
    }

    private func appendInspectorRow(_ row: ActivityRow) {
        if activityScroll.contentView.bounds.minY > 1 { activityScroll.preserveAnchor(in: activitiesStack) }
        activitiesStack.insertArrangedSubview(row, at: 0)
        row.widthAnchor.constraint(equalTo: activitiesStack.widthAnchor).isActive = true
        if activitiesStack.arrangedSubviews.count > 80, let oldest = activitiesStack.arrangedSubviews.last {
            oldest.removeFromSuperview()
            if let command = commandActivityRows.first(where: { $0.value.inspector === oldest }) {
                command.value.inspector = nil
                if command.value.conversation == nil { commandActivityRows.removeValue(forKey: command.key) }
            }
        }
    }

    private func setActiveInspectorRow(_ row: ActivityRow?) {
        guard activeActivityRow !== row else { return }
        activeActivityRow?.setMarqueeActive(false)
        activeActivityRow = row
        row?.setMarqueeActive(true)
    }

    private func appendConversationActivity(_ title: String, detail: String?, error: Bool, imageURL: URL? = nil) {
        let row = imageURL.map(makeImageActivityRow)
            ?? ActivityRow(title: title, detail: detail.map(activityPreview), error: error)
        appendConversationActivityRow(row)
        activeConversationActivityRow?.setMarqueeActive(false)
        activeConversationActivityRow = isBusy && !error && commandActivityRows.isEmpty ? row : nil
        activeConversationActivityRow?.setMarqueeActive(true)
    }

    private func appendConversationActivityRow(_ row: ActivityRow) {
        let shouldFollow = isChatNearBottom()
        currentAssistantBubble?.finishAssistantText()
        appendConversationView(row)
        row.widthAnchor.constraint(equalTo: messagesStack.widthAnchor).isActive = true
        // A tool/status event separates the next assistant response into its own bubble.
        currentAssistantBubble = nil
        scrollChatToBottom(force: shouldFollow)
    }

    private func shouldShowActivityInConversation(_ title: String) -> Bool {
        let hidden: Set<String> = [
            "启动官方 App Server",
            "会话已准备好",
            "历史会话已恢复",
            "App Server 已停止",
            "本轮完成",
            "思考摘要"
        ]
        return !hidden.contains(title)
    }

    private func isChatNearBottom(threshold: CGFloat = 72) -> Bool {
        guard let document = chatScroll.documentView else { return true }
        let visibleMaxY = chatScroll.contentView.bounds.maxY
        return document.bounds.height <= chatScroll.contentView.bounds.height + threshold
            || visibleMaxY >= document.bounds.height - threshold
    }

    private func scrollChatToBottom(force: Bool = false) {
        guard force || isChatNearBottom() else { return }
        chatScroll.scheduleScroll { document, clip in
            NSPoint(x: clip.bounds.minX, y: max(0, document.frame.height - clip.bounds.height))
        }
    }

    private func showError(_ title: String, detail: String) {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = title
        alert.informativeText = detail
        alert.runModal()
    }

    // MARK: AppServerClientDelegate

    func appServerDidStart() { }

    func appServerDidStop(_ reason: String) {
        finishProcessingTimer()
        closeUserQuestions()
        pendingDispatchToken = nil
        statusLabel.stringValue = "● 已停止"
        statusLabel.textColor = .systemOrange
        appendActivity("App Server 已停止", detail: reason, error: false)
        isBusy = false
        permissionPopup.isEnabled = true
        sendButton.title = ""
        sendButton.isHidden = false
        stopButton.isHidden = true
        stopActivityMarquee()
        stopCommandHighlights(clear: true)
        refreshPendingDirections()
        RunningTaskRegistry.shared.setRunning(false, threadID: threadID)
    }

    func appServerDidCreateThread(_ threadID: String) {
        self.threadID = threadID
        historyDidUpdate?([])
        statusLabel.stringValue = "● 已连接"
        statusLabel.textColor = .systemGreen
        let detail = workspaceURL.map { "工作区：\($0.path)" } ?? "通用会话：未选择项目"
        appendActivity("会话已准备好", detail: detail, error: false)
    }

    func appServerDidUpdateHistory(_ threads: [JSON]) {
        if let historyDidUpdate { historyDidUpdate(threads) }
        else { updateHistory(threads) }
    }

    func appServerDidResumeThread(_ threadID: String, thread: JSON) {
        self.threadID = threadID
        historyPreview = stringValue(thread["preview"])?.trimmingCharacters(in: .whitespacesAndNewlines)
        if historyPreview?.isEmpty == true { historyPreview = nil }
        historyDidUpdate?([thread])
        updateHistorySelection(threadID)
        let cwd = stringValue(thread["cwd"])
        if let cwd, cwd != (try? generalWorkspaceURL().path) {
            setWorkspace(URL(fileURLWithPath: cwd, isDirectory: true))
        } else {
            clearWorkspaceSelection()
        }
        let title = stringValue(thread["preview"])?.trimmingCharacters(in: .whitespacesAndNewlines)
        setHeaderTitle(title?.isEmpty == false ? title! : (workspaceURL?.lastPathComponent ?? "通用会话"))
        renderHistory(historyEntries(from: thread))
        statusLabel.stringValue = "● 已连接"
        statusLabel.textColor = .systemGreen
        appendActivity("历史会话已恢复", detail: title ?? "未命名会话", error: false)
        if resumeRequested {
            DispatchQueue.main.async { [weak self] in self?.resumePausedTurn() }
        }
    }

    func appServerDidDeleteThread(_ threadID: String, error: String?) {
        let wasCurrent = self.threadID == threadID
        if error == nil { historyDidDelete?(threadID) }
        if let projectName = bulkDeleteProjectName {
            if error == nil && wasCurrent { bulkDeleteIncludesCurrent = true }
            if error == nil { bulkDeleteDeletedCount += 1 }
            else { bulkDeleteFailedCount += 1 }

            if !bulkDeleteQueue.isEmpty {
                let next = bulkDeleteQueue.removeFirst()
                deletingThreadID = next
                client.deleteThread(next)
                return
            }

            let deleted = bulkDeleteDeletedCount
            let failed = bulkDeleteFailedCount
            let shouldReset = bulkDeleteIncludesCurrent
            deletingThreadID = nil
            bulkDeleteProjectName = nil
            bulkDeleteIncludesCurrent = false
            bulkDeleteDeletedCount = 0
            bulkDeleteFailedCount = 0
            client.refreshHistory()
            if failed == 0 {
                appendActivity("项目历史已删除", detail: "\(projectName) · \(deleted) 段会话", error: false)
            } else {
                appendActivity("部分项目历史删除失败", detail: "已删除 \(deleted) 段，失败 \(failed) 段", error: true)
            }
            if shouldReset { resetConversation(clearWorkspace: true) }
            return
        }

        deletingThreadID = nil
        if let error {
            appendActivity("历史会话删除失败", detail: error, error: true)
            return
        }
        appendActivity("历史会话已删除", detail: nil, error: false)
        if wasCurrent {
            resetConversation(clearWorkspace: true)
        }
    }

    func appServerDidBeginTurn() {
        startProcessingTimer()
        historyDidUpdate?([])
        isBusy = true
        isPaused = false
        stopButton.image = NSImage(systemSymbolName: "stop.fill", accessibilityDescription: "暂停当前任务")
        stopButton.toolTip = "暂停当前任务"
        latestUserBubble?.setRetryEnabled(false)
        statusLabel.stringValue = "● 等待模型响应…"
        statusLabel.textColor = .systemOrange
        permissionPopup.isEnabled = false
        sendButton.title = ""
        sendButton.isHidden = true
        stopButton.isHidden = false
        stopButton.isEnabled = true
        refreshPendingDirections()
        currentAssistantBubble = nil
        reasoningBubble = nil
        appendActivity("Agent 开始工作", detail: nil, error: false)
        appendConversationActivity("Agent 开始工作", detail: nil, error: false)
        RunningTaskRegistry.shared.setRunning(true, threadID: threadID)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
            guard self?.isBusy == true else { return }
            self?.client.refreshHistory()
        }
    }

    func appServerDidCompleteTurn(_ status: String) {
        currentAssistantBubble?.finishAssistantText()
        finishProcessingTimer(duration: client.completedTurnDuration)
        closeUserQuestions()
        let wasBusy = isBusy
        if status.lowercased() != "completed" { pendingDispatchToken = nil }
        isBusy = false
        if ["interrupted", "cancelled"].contains(status.lowercased()) {
            isPaused = true
            stopButton.image = NSImage(systemSymbolName: "play.fill", accessibilityDescription: "继续当前任务")
            stopButton.toolTip = "继续当前任务"
            stopButton.isHidden = false
            stopButton.isEnabled = true
        }
        latestUserBubble?.setRetryEnabled(true)
        let normalizedStatus = status.lowercased()
        if normalizedStatus == "failed" || normalizedStatus == "error" {
            statusLabel.stringValue = "● 任务失败"
            statusLabel.textColor = .systemRed
        } else if normalizedStatus == "interrupted" || normalizedStatus == "cancelled" {
            statusLabel.stringValue = "● 已中断"
            statusLabel.textColor = .systemOrange
        } else {
            statusLabel.stringValue = "● 已连接"
            statusLabel.textColor = .systemGreen
        }
        permissionPopup.isEnabled = true
        sendButton.title = ""
        sendButton.isHidden = false
        if !isPaused { stopButton.isHidden = true }
        stopButton.isEnabled = true
        stopActivityMarquee()
        stopCommandHighlights(clear: true)
        refreshPendingDirections()
        appendActivity("本轮完成", detail: status, error: status == "failed")
        RunningTaskRegistry.shared.setRunning(false, threadID: threadID)
        historyDidUpdate?([])
        if wasBusy && normalizedStatus == "completed" { schedulePendingDirection() }
    }

    private func startProcessingTimer() {
        guard processingStartedAt == nil else { return }
        processingStartedAt = ProcessInfo.processInfo.systemUptime
        updateProcessingTimer()
        let timer = Timer(timeInterval: 1, repeats: true) { [weak self] _ in self?.updateProcessingTimer() }
        timer.tolerance = 0.1
        processingTimer = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    private func updateProcessingTimer() {
        guard let started = processingStartedAt else { return }
        composerHint.stringValue = processingTimeText(ProcessInfo.processInfo.systemUptime - started)
    }

    private func cancelProcessingTimer() {
        processingTimer?.invalidate()
        processingTimer = nil
        processingStartedAt = nil
        composerHint.stringValue = "Enter 发送 · Shift + Enter 换行 · 仅在需要时请求执行权限"
    }

    private func finishProcessingTimer(duration: TimeInterval? = nil) {
        guard let started = processingStartedAt else { return }
        let elapsed = duration ?? max(0, ProcessInfo.processInfo.systemUptime - started)
        cancelProcessingTimer()
        let shouldFollow = isChatNearBottom()
        let row = TurnDurationView(duration: elapsed)
        appendConversationView(row)
        row.widthAnchor.constraint(equalTo: messagesStack.widthAnchor).isActive = true
        scrollChatToBottom(force: shouldFollow)
    }

    #if CONNECTION_TESTS
    func testProcessingTimeUI() {
        resetConversation(clearWorkspace: true)
        startProcessingTimer()
        processingStartedAt = ProcessInfo.processInfo.systemUptime - 5300.2
        updateProcessingTimer()
        precondition(composerHint.stringValue == "已处理 1小时 28分钟 20秒")
        finishProcessingTimer(duration: 5300)
        finishProcessingTimer()
        precondition(processingTimer == nil && processingStartedAt == nil)
        precondition(messagesStack.arrangedSubviews.compactMap { $0 as? TurnDurationView }.count == 1)
        renderHistory(historyEntries(from: ["turns": [["items": [], "durationMs": 5300000]]]))
        let restored = messagesStack.arrangedSubviews.compactMap { $0 as? TurnDurationView }
        precondition(restored.count == 1 && restored[0].duration == 5300)
        startProcessingTimer()
        resetConversation(clearWorkspace: true)
        precondition(processingTimer == nil && processingStartedAt == nil)
    }
    #endif

    func appServerDidUpdateConnection(_ message: String) {
        guard isBusy else { return }
        statusLabel.stringValue = "● " + message
        statusLabel.textColor = .systemOrange
        if message == "正在结束任务" {
            stopActivityMarquee()
            stopCommandHighlights()
        }
    }

    #if CONNECTION_TESTS
    func testModelSelectorUI() {
        let defaults = UserDefaults.standard
        let previousModel = defaults.object(forKey: "selectedModel")
        let previousEffort = defaults.object(forKey: "reasoningEffort")
        defer {
            defaults.set(previousModel, forKey: "selectedModel")
            defaults.set(previousEffort, forKey: "reasoningEffort")
        }
        func item(_ value: String, in menu: NSMenu) -> NSMenuItem {
            menu.items.first { ($0.representedObject as? String) == value }!
        }
        func checked(in menu: NSMenu) -> [String] {
            menu.items.compactMap { $0.state == .on ? $0.representedObject as? String : nil }
        }
        func choose(_ value: String, in menu: NSMenu) {
            let option = item(value, in: menu)
            precondition(NSApp.sendAction(option.action!, to: option.target, from: option))
        }

        let original = modelSelector.menu!
        precondition(modelSelector.title == "GPT 6.1 Sol · 中")
        precondition(original.items.contains { $0.representedObject as? String == "glm-5.3-flash" } == false)
        precondition(checked(in: original) == ["gpt-6.1-sol", "medium"])
        precondition(original.items.filter(\.isSectionHeader).map(\.title) == ["选择模型", "推理强度"])
        choose("gpt-5.6-sol", in: original)
        precondition(modelSelector.title == "GPT 5.6 Sol · 中")
        choose("xhigh", in: modelSelector.menu!)
        precondition(modelSelector.title == "GPT 5.6 Sol · 极高")
        precondition(checked(in: modelSelector.menu!) == ["gpt-5.6-sol", "xhigh"])
        precondition(defaults.string(forKey: "selectedModel") == "gpt-5.6-sol")
        precondition(defaults.string(forKey: "reasoningEffort") == "xhigh")

        selectedModel = "custom-model"
        updateModelLabels()
        let custom = modelSelector.menu!
        precondition(checked(in: custom) == ["custom-model", "xhigh"])
        choose(defaultModel, in: custom)
        choose("custom-model", in: modelSelector.menu!)
        precondition(modelSelector.title == "custom-model · 极高")
    }

    func testDefaultModelMigration() {
        let suiteName = "cn.codexglm.tests.model-migration-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }
        precondition(restoreSelectedModel(from: defaults) == defaultModel)
        defaults.set("glm-5.3-flash", forKey: "selectedModel")
        defaults.removeObject(forKey: "didMigrateDefaultModel")
        precondition(restoreSelectedModel(from: defaults) == defaultModel)
        precondition(defaults.string(forKey: "selectedModel") == defaultModel)
        defaults.set("custom-model", forKey: "selectedModel")
        precondition(restoreSelectedModel(from: defaults) == "custom-model")
        defaults.removeObject(forKey: "selectedModel")
        precondition(restoreSelectedModel(from: defaults) == defaultModel)
    }

    func testUserQuestionsUI() {
        UserQuestionCard.testInteractions()
        let params: JSON = ["questions": [["id": "style", "question": "你更喜欢我接下来用哪种方式沟通？", "options": [["label": "简短直接"], ["label": "多解释一点"]]]]]
        client.testDeliverServerRequestsSynchronously = true
        client.testBegin()
        appServerDidBeginTurn()
        client.testReceive(["id": 701, "method": "item/tool/requestUserInput", "params": params])
        client.testReceive(["id": 702, "method": "item/tool/call", "params": ["tool": "ask_user", "arguments": params]])
        precondition(pendingQuestionsButton.title == "待回答 (2)" && !pendingQuestionsButton.isHidden,
                     "cards=\(questionCards.keys), button=\(pendingQuestionsButton.title), hidden=\(pendingQuestionsButton.isHidden)")
        precondition(messagesStack.arrangedSubviews.last is UserQuestionCard)
        conversationView.layoutSubtreeIfNeeded()
        guard let card = questionCards["701"], let next = questionCards["702"] else { preconditionFailure("missing question cards") }
        precondition(card.frame.width > 300 && card.frame.height > 150)
        if let path = ProcessInfo.processInfo.environment["ZHUSHUI_QUESTION_SNAPSHOT"],
           let bitmap = card.bitmapImageRepForCachingDisplay(in: card.bounds) {
            card.cacheDisplay(in: card.bounds, to: bitmap)
            try! bitmap.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: path))
        }
        for index in 0..<maximumVisibleConversationEntries {
            appendMessage(role: "Agent", text: "执行记录 \(index)")
        }
        precondition(messagesStack.arrangedSubviews.contains(card) && messagesStack.arrangedSubviews.contains(next))
        precondition(testVisibleTranscriptCount == maximumVisibleConversationEntries)
        let deferredCount = testDeferredTranscriptCount
        precondition(deferredCount > 0)
        loadOlderMessages()
        let materialized = messagesStack.arrangedSubviews
        let deferredMessageIndex = materialized.firstIndex {
            (($0 as? NSStackView)?.arrangedSubviews.last as? MessageBubble)?.label.stringValue == "执行记录 0"
        }
        precondition(materialized.firstIndex(of: next)! < deferredMessageIndex!)
        card.testSubmit(text: "第一张")
        precondition(!card.isPending && next.isPending)
        precondition(statusLabel.stringValue == "● 等待你的回答" && pendingQuestionsButton.title == "待回答 (1)")
        client.testNotify("serverRequest/resolved", ["requestId": 701])
        precondition(next.isPending && !pendingQuestionsButton.isHidden)
        next.testSubmit(text: "第二张")
        precondition(questionCards.isEmpty && pendingQuestionsButton.isHidden)
        let first = client.testResponses.first?["result"] as? JSON
        precondition(((first?["answers"] as? JSON)?["style"] as? JSON)?["answers"] as? [String] == ["第一张"])
        let second = client.testResponses.last?["result"] as? JSON
        precondition(((second?["contentItems"] as? [JSON])?.first?["text"] as? String)?.contains("第二张") == true)
        client.testReceive(["id": 703, "method": "item/tool/requestUserInput", "params": params])
        appServerDidCompleteTurn("interrupted")
        precondition(questionCards.isEmpty && pendingQuestionsButton.isHidden)
        client.stop()
    }

    func testPauseResumeUI() {
        client.testSetReady(false)
        appServerDidBeginTurn()
        queuePendingDirection(items: [["type": "text", "text": "排队要求"]], displayText: "排队要求", imageURLs: [])
        appServerDidCompleteTurn("interrupted")
        stopTurn()
        precondition(isPaused && resumeRequested && client.testRequests.isEmpty)
        client.testSetReady(true)
        resumePausedTurn()
        resumePausedTurn()
        let starts = client.testRequests.filter { $0.method == "turn/start" }
        precondition(starts.count == 1)
        precondition((starts[0].params["input"] as? [JSON])?.isEmpty == true)
        precondition(isBusy && !isPaused && !resumeRequested && pendingDirections.count == 1)
        precondition(!stopButton.isHidden && sendButton.isHidden && !permissionPopup.isEnabled)
        RunLoop.main.run(until: Date().addingTimeInterval(0.02))
        client.stop()
        client.testSetReady(false)
        appServerDidCompleteTurn("failed")
        clearPendingDirection()
    }

    func testImageEditQueue() {
        client.testSetReady(true)
        let source = SHA256.hash(data: Data("image".utf8))
        let first = ImageEditKey(source: source, prompt: "去字", quality: "1K", marks: [])
        let second = ImageEditKey(source: source, prompt: "去字", quality: "2K", marks: [])
        let args: JSON = ["prompt": first.prompt, "image_paths": ["a.png"]]
        _ = submitImageEdit(args, edit: first)
        _ = submitImageEdit(["image_paths": ["b.png"]], edit: first)
        precondition(isBusy && pendingDirections.isEmpty)
        _ = submitImageEdit(args, edit: second)
        _ = submitImageEdit(args, edit: second)
        precondition(pendingDirections.count == 1 && pendingDirections.first?.edit == second)
        client.testNotify("turn/completed", ["turn": ["status": "completed"]])
        let deadline = Date().addingTimeInterval(3)
        while !pendingDirections.isEmpty && Date() < deadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.01))
        }
        precondition(pendingDirections.isEmpty && imageEditStatus(first) == nil)
        precondition(activeImageEdits == [second])
        _ = submitImageEdit(args, edit: second)
        precondition(pendingDirections.isEmpty && client.testRequests.filter { $0.method == "turn/start" }.count == 2)
        client.stop()
        appServerDidCompleteTurn("failed")
        precondition(imageEditStatus(second) == nil)
    }

    func testPendingQueueUI() {
        appServerDidBeginTurn()
        for index in 0..<8 {
            queuePendingDirection(items: [["type": "text", "text": "问题 \(index)"]], displayText: "问题 \(index)", imageURLs: [])
        }
        window?.contentView?.layoutSubtreeIfNeeded()
        precondition(pendingDirections.count == 8)
        precondition(pendingDirectionsStack.arrangedSubviews.count == 8)
        precondition(pendingDirectionsScroll.frame.height == 108)
        precondition(pendingDirectionsStack.frame.height >= 288)
        let remove = NSButton()
        remove.tag = 1
        removePendingDirection(remove)
        precondition(pendingDirections.count == 7 && pendingDirections[1].displayText == "问题 2")
        appServerDidCompleteTurn("interrupted")
        precondition(pendingDirections.count == 7 && pendingDispatchToken == nil)
        clearPendingDirection()
        precondition(pendingDirections.isEmpty && pendingDirectionBar.isHidden)
    }

    func testLongHeaderTitleLayout() {
        guard let window, let settings = apiSettingsButton, let header = settings.superview else {
            preconditionFailure("Missing header controls")
        }
        setHeaderTitle(String(repeating: "这是一个很长的会话标题", count: 30))
        window.setContentSize(NSSize(width: window.minSize.width, height: window.minSize.height))
        window.contentView?.layoutSubtreeIfNeeded()
        let titleFrame = headerProject.convert(headerProject.bounds, to: header)
        precondition(headerProject.maximumNumberOfLines == 1)
        precondition(headerProject.lineBreakMode == .byTruncatingTail)
        precondition(titleFrame.maxX <= settings.frame.minX - 11)
        precondition(titleFrame.height < 24)
        precondition(abs(titleFrame.midY - settings.frame.midY) <= 2)
    }

    func testImagePreviewUI(fileURL: URL) {
        let previousWindow = window
        let host = previousWindow ?? NSWindow(contentRect: NSRect(x: 0,y: 0,width: 1380,height: 860),styleMask: [.titled,.resizable],backing: .buffered,defer: false)
        if previousWindow == nil { window = host; host.contentView = conversationView }
        host.setContentSize(NSSize(width: 1380,height: 860))
        host.makeKeyAndOrderFront(nil)
        conversationView.layoutSubtreeIfNeeded()
        defer { if previousWindow == nil { host.orderOut(nil); host.contentView = nil; window = nil } }

        appServerDidReceiveActivity("查看图片", detail: fileURL.path, isError: false)
        let liveRow = messagesStack.arrangedSubviews.last as! ActivityRow
        precondition(liveRow.imageURL == archivedImageURL(fileURL.standardizedFileURL))
        precondition((activitiesStack.arrangedSubviews.first as? ActivityRow)?.imageURL == liveRow.imageURL)
        let archived = liveRow.imageURL!
        let thumbnails = ImageThumbnails.shared
        let displaySize = thumbnails.displaySize(for: archived)!
        precondition(displaySize == NSSize(width: 160, height: 90))
        var thumbnail: NSImage?
        thumbnails.load(archived, size: displaySize) { thumbnail = $0 }
        let deadline = Date().addingTimeInterval(2)
        while thumbnail == nil && Date() < deadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.01))
        }
        precondition(thumbnail?.size == displaySize)
        thumbnails.load(archived, size: displaySize) { precondition($0 === thumbnail) }
        liveRow.testClickImage()
        precondition(!imageEditor.isHidden && imageEditor.canvas.image != nil)
        window?.contentView?.layoutSubtreeIfNeeded()
        imageEditor.canvas.marks = [ImageMark(tool: 0, points: [CGPoint(x: 0.2,y: 0.25),CGPoint(x: 0.4,y: 0.5)], width: 0.02,color: .red)]
        let exports = try! imageEditor.canvas.export(to: fileURL.deletingLastPathComponent())
        let mask = NSBitmapImageRep(data: try! Data(contentsOf: exports.mask!))!
        precondition(mask.pixelsWide == NSBitmapImageRep(data: try! Data(contentsOf: exports.base))!.pixelsWide)
        // Bitmap row zero is the top of the oriented source.
        let inside = mask.colorAt(x: Int(Double(mask.pixelsWide)*0.3),y: Int(Double(mask.pixelsHigh)*0.35))!.usingColorSpace(.deviceRGB)!
        let outside = mask.colorAt(x: 0,y: 0)!.usingColorSpace(.deviceRGB)!
        precondition(inside.redComponent > 0.99 && outside.redComponent < 0.01)
        precondition(closestImageRatio(1600,900) == "16:9" && closestImageRatio(1200,1600) == "3:4")
        if let bitmap = conversationView.bitmapImageRepForCachingDisplay(in: conversationView.bounds) {
            conversationView.cacheDisplay(in: conversationView.bounds,to: bitmap)
            if let destination = ProcessInfo.processInfo.environment["ZHUSHOU_IMAGE_EDITOR_SNAPSHOT"] {
                try! bitmap.representation(using: .png,properties: [:])!.write(to: URL(fileURLWithPath: destination))
            }
        }
        imagePreviewController.present(archived,from: window)
        precondition(imagePreviewController.hasImage)
        let preview = imagePreviewController.window!
        precondition(preview.isVisible && preview.frame == (window?.screen ?? NSScreen.main)!.frame)
        let escape = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
                                     timestamp: 0, windowNumber: preview.windowNumber, context: nil,
                                     characters: "\u{1b}", charactersIgnoringModifiers: "\u{1b}",
                                     isARepeat: false, keyCode: 53)!
        precondition(preview.performKeyEquivalent(with: escape))
        precondition(!preview.isVisible && !imagePreviewController.hasImage)

        let history: JSON = ["cwd": fileURL.deletingLastPathComponent().path,
                             "turns": [["items": [
                                ["type": "userMessage", "content": [["text": "检查截图"]]],
                                ["type": "imageView", "id": "img-1", "path": fileURL.lastPathComponent],
                                ["type": "imageView", "id": "img-2", "path": fileURL.absoluteString],
                                ["type": "imageView", "id": "remote", "path": "https://example.com/image.png"]
                             ]]]]
        renderHistory(historyEntries(from: history))
        let rows = messagesStack.arrangedSubviews.compactMap { $0 as? ActivityRow }
        precondition(rows.count == 2 && rows.allSatisfy { $0.imageURL == archivedImageURL(fileURL.standardizedFileURL) })
        rows[0].testClickImage()
        precondition(!imageEditor.isHidden && imageEditor.canvas.image != nil)
        imageEditor.onClose?()

        let generatedHistory: JSON = ["cwd": fileURL.deletingLastPathComponent().path,
                                      "turns": [["items": [[
                                          "type": "dynamicToolCall",
                                          "tool": "generate_image",
                                          "contentItems": [[
                                              "type": "inputImage",
                                              "imageUrl": fileURL.absoluteString
                                          ]]
                                      ]]]]]
        renderHistory(historyEntries(from: generatedHistory))
        let generatedRows = messagesStack.arrangedSubviews.compactMap { $0 as? ActivityRow }
        precondition(generatedRows.count == 1 && generatedRows[0].imageURL == archivedImageURL(fileURL.standardizedFileURL))

        let imageOnlyHistory: JSON = ["cwd": fileURL.deletingLastPathComponent().path,
                                      "turns": [["items": [[
                                          "type": "userMessage",
                                          "content": [
                                              ["type": "text", "text": "请查看我添加的附件。"],
                                              ["type": "localImage", "path": fileURL.path]
                                          ]
                                      ]]]]]
        renderHistory(historyEntries(from: imageOnlyHistory))
        precondition(messagesStack.arrangedSubviews.count == 1)
        precondition(messagesStack.arrangedSubviews.first is NSStackView)

        let transient = fileURL.deletingLastPathComponent().appendingPathComponent("temporary-" + UUID().uuidString + ".png")
        try! FileManager.default.copyItem(at: fileURL, to: transient)
        let saved = archivedImageURL(transient)
        precondition(saved != transient && NSImage(contentsOf: saved) != nil)
        try! FileManager.default.removeItem(at: transient)
        precondition(localImageURL(path: transient.path, workspace: nil) == saved)
        precondition(NSImage(contentsOf: saved) != nil)
        try? FileManager.default.removeItem(at: saved)

        let missing = fileURL.deletingLastPathComponent().appendingPathComponent("不存在.png")
        appServerDidReceiveActivity("imageView", detail: missing.path, isError: false)
        (messagesStack.arrangedSubviews.last as! ActivityRow).testClickImage()
        precondition(!imageEditor.isHidden && imageEditor.canvas.image == nil)
        imageEditor.onClose?()
        appServerDidReceiveActivity("准备执行命令", detail: fileURL.path, isError: false)
        precondition((messagesStack.arrangedSubviews.last as! ActivityRow).imageURL == nil)
    }

    func testConnectionUI() {
        appServerDidBeginTurn()
        appServerDidUpdateConnection("重新连接 2/5")
        precondition(statusLabel.stringValue == "● 重新连接 2/5")
        precondition(isBusy && !stopButton.isHidden && sendButton.isHidden)
        appServerDidReceiveActivity("重新连接 2/5", detail: "stream disconnected", isError: false)
        appServerDidCompleteTurn("failed")
        precondition(!isBusy && stopButton.isHidden && !sendButton.isHidden)
        precondition(permissionPopup.isEnabled && statusLabel.stringValue == "● 任务失败")
        precondition(activeActivityRow == nil && activeConversationActivityRow == nil)
        appServerDidUpdateConnection("重新连接 3/5")
        precondition(statusLabel.stringValue == "● 任务失败")
    }

    func testCommandHighlightsUI() {
        appServerDidBeginTurn()
        appServerDidUpdateCommand(itemID: "a", command: "第一条测试命令", output: "", completed: false)
        guard let first = commandActivityRows["a"],
              let inspector = first.inspector, let conversation = first.conversation else {
            preconditionFailure("Missing command rows")
        }
        conversationView.layoutSubtreeIfNeeded()
        precondition(inspector.testCommandStatus == .running && conversation.testCommandStatus == .running)
        if !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            precondition(inspector.testIsAnimating && conversation.testIsAnimating)
        }

        appServerDidUpdateCommand(itemID: "b", command: "第二条测试命令", output: "", completed: false)
        let second = commandActivityRows["b"]?.conversation
        appServerDidReceiveActivity("准备修改文件", detail: nil, isError: false)
        appServerDidReceiveAgentDelta("收到第一段输出。")
        appServerDidUpdateCommand(itemID: "a", command: "第一条测试命令", output: "运行中", completed: false)
        precondition(conversation.testCommandStatus == .running)
        appServerDidUpdateCommand(itemID: "a", command: "第一条测试命令", output: "完成", completed: true)
        precondition(inspector.testCommandStatus == .finished && conversation.testCommandStatus == .finished)
        precondition(!inspector.testIsAnimating && !conversation.testIsAnimating)
        precondition(second?.testCommandStatus == .running && commandActivityRows["a"] == nil)

        stopTurn()
        precondition(second?.testCommandStatus == .interrupted && second?.testIsAnimating == false)
        appServerDidCompleteTurn("interrupted")
        precondition(commandActivityRows.isEmpty)
    }

    func testRetryMessageUI() {
        renderHistory([
            .message(role: "你", text: "第一问"),
            .message(role: "Agent", text: "第一答"),
            .message(role: "你", text: "最后一问"),
            .message(role: "Agent", text: "最后一答")
        ])
        let bubbles = messagesStack.arrangedSubviews.compactMap { view in
            (view as? NSStackView)?.arrangedSubviews.last as? MessageBubble
        }
        precondition(bubbles.count == 4)
        precondition(!bubbles[0].testRetryEnabled)
        precondition(!bubbles[1].testRetryEnabled)
        precondition(bubbles[2].testRetryEnabled)
        precondition(!bubbles[3].testRetryEnabled)
        bubbles[2].testBeginEditing()
        precondition(bubbles[2].testIsEditing)
        appServerDidBeginTurn()
        precondition(!bubbles[2].testRetryEnabled)
        appServerDidCompleteTurn("completed")
        precondition(bubbles[2].testRetryEnabled)
    }

    func testRetryPreservesEarlierMessages(revert: Bool) {
        testAppendTranscriptMessages(130)
        appendMessage(role: "Agent", text: "旧回复")
        let earlier = messagesStack.arrangedSubviews[40]
        let deferred = deferredHistoryEntries.count
        let previous = latestUserBubble!
        previous.testBeginEditing()
        client.testSetReady(true)
        client.testSetLastCompletedTurn(revert ? "last" : nil)
        retryLatestMessage("继续", bubble: previous)
        if revert { client.testCompleteRevert() } else { client.testCompleteRollback() }
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        precondition(previous.superview == nil || !previous.isDescendant(of: messagesStack))
        precondition(latestUserBubble?.label.stringValue == "继续")
        precondition(earlier.isDescendant(of: messagesStack))
        precondition(deferredHistoryEntries.count == deferred)
        let clip = chatScroll.contentView
        precondition(clip.bounds.minY > 100)
        clip.scroll(to: NSPoint(x: 0, y: 50))
        appServerDidReceiveAgentDelta("新回复")
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        precondition(abs(clip.bounds.minY - 50) < 1)
        loadOlderMessages()
        precondition(deferredHistoryEntries.isEmpty)
        precondition(!messagesStack.arrangedSubviews.contains { row in
            ((row as? NSStackView)?.arrangedSubviews.last as? MessageBubble)?.sourceText == "旧回复"
        })
    }

    func testRetryFailureRestoresUI() {
        guard let bubble = latestUserBubble else { preconditionFailure("missing latest user message") }
        client.testSetReady(true)
        retryLatestMessage("编辑后的问题", bubble: bubble)
        precondition(isBusy && sendButton.isHidden && stopButton.isHidden)
        client.testFireThreadMutationWatchdog()
        precondition(!isBusy && !sendButton.isHidden && stopButton.isHidden)
        precondition(statusLabel.stringValue == "● 重新提交失败")
        precondition(bubble.testRetryEnabled)
        precondition(!bubble.testIsRetryPending)
    }

    func testSidebarSelectionAndActivitySizing() {
        threadID = "thread-b"
        let multilineTitle = "这是一个办公建筑，我上传了图纸\r\n说明：我电脑上有 CAD 查看器\u{2028}请按尺寸建模 " + String(repeating: "很长的会话标题", count: 12)
        updateHistory([
            ["id": "thread-a", "cwd": "/private/tmp/project", "preview": multilineTitle],
            ["id": "thread-b", "cwd": "/private/tmp/project", "preview": "当前会话"]
        ])
        precondition(historyButtons.count == 2)
        precondition(!historyButtons[0].title.contains(where: \.isNewline))
        precondition(historyButtons[0].toolTip?.contains(multilineTitle) == true)
        precondition(!historyButtons[0].isCurrentHistory)
        precondition(historyButtons[1].isCurrentHistory)
        updateHistorySelection("thread-a")
        precondition(historyButtons[0].isCurrentHistory)
        precondition(!historyButtons[1].isCurrentHistory)

        let row = ActivityRow(title: "会话已准备好", detail: "通用会话：未选择项目", error: false)
        row.frame = NSRect(x: 0, y: 0, width: 280, height: 50)
        row.layoutSubtreeIfNeeded()
        precondition(row.fittingSize.height >= 50)

        showWelcome()
        precondition(messagesStack.arrangedSubviews.count == 1)
    }

    func testComposerScrolling(imageURL: URL, documentURL: URL) {
        guard let window, let content = window.contentView else { preconditionFailure("Missing window") }
        window.makeKeyAndOrderFront(nil)
        window.displayIfNeeded()
        let originalFrame = window.frame
        let longText = (1...40).map { "第 \($0) 行：请根据建筑参考图建模，保留楼层、门窗和关键尺寸。" }.joined(separator: "\n")
        for width: CGFloat in [1025, 1380] {
            window.setContentSize(NSSize(width: width, height: 700))
            content.frame = NSRect(origin: .zero, size: window.contentLayoutRect.size)
            content.layoutSubtreeIfNeeded()
            if let root = mainSplitView {
                root.setPosition(250, ofDividerAt: 0)
                root.setPosition(max(760, root.bounds.width - 320), ofDividerAt: 1)
                root.layoutSubtreeIfNeeded()
                content.layoutSubtreeIfNeeded()
            }
            for files in [[], [documentURL], [imageURL]] {
                content.frame = NSRect(origin: .zero, size: window.contentLayoutRect.size)
                attachments = files
                updateAttachmentLabel()
                content.layoutSubtreeIfNeeded()
                composer.string = ""
                composer.insertText(longText, replacementRange: NSRange(location: 0, length: 0))
                content.layoutSubtreeIfNeeded()
                composer.layoutManager?.ensureLayout(for: composer.textContainer!)
                composerScroll.reflectScrolledClipView(composerScroll.contentView)
                precondition(composer.string == longText)
                precondition(composer.frame.height > composerScroll.contentSize.height)
                precondition(composerScroll.verticalScroller?.isHidden == false)
                precondition(composer.frame.width <= composerScroll.contentSize.width + 1)

                composer.scrollRangeToVisible(NSRange(location: 0, length: 0))
                precondition(composerScroll.contentView.bounds.minY <= 1)
                composer.scrollRangeToVisible(NSRange(location: (longText as NSString).length, length: 0))
                precondition(composerScroll.contentView.bounds.minY > 0)
                precondition(composer.visibleRect.maxY >= composer.frame.height - 5)

                let inputRect = composerScroll.convert(composerScroll.bounds, to: content)
                precondition(inputRect.height >= 40)
                for control in [addButton, permissionPopup, modelSelector, sendButton, stopButton] {
                    precondition(!inputRect.intersects(control.convert(control.bounds, to: content)))
                }
                let permissionRect = permissionPopup.convert(permissionPopup.bounds, to: content)
                let modelRect = modelSelector.convert(modelSelector.bounds, to: content)
                precondition(!permissionRect.intersects(modelRect))
                if !attachmentCardsScroll.isHidden {
                    precondition(!inputRect.intersects(attachmentCardsScroll.convert(attachmentCardsScroll.bounds, to: content)))
                }

                // Optional native view renders for visual review; no live API calls.
                if let directory = ProcessInfo.processInfo.environment["CODEX_GLM_LAYOUT_ARTIFACT_DIR"],
                   files.isEmpty || files == [imageURL] {
                    content.layoutSubtreeIfNeeded()
                    if let bitmap = content.bitmapImageRepForCachingDisplay(in: content.bounds) {
                        content.cacheDisplay(in: content.bounds, to: bitmap)
                        let url = URL(fileURLWithPath: directory, isDirectory: true)
                            .appendingPathComponent("composer-\(Int(width))-\(files.isEmpty ? "text" : "image").png")
                        try! bitmap.representation(using: .png, properties: [:])!.write(to: url)
                    }
                }
            }
        }
        composer.string = ""
        clearAttachments()
        content.layoutSubtreeIfNeeded()
        composerScroll.reflectScrolledClipView(composerScroll.contentView)
        precondition(composerScroll.contentView.bounds.minY <= 1)
        window.setFrame(originalFrame, display: false)
    }

    func testAttachmentInputs(_ urls: [URL], text: String) -> [JSON] {
        attachments = urls
        return inputItems(text: text)
    }
    #endif

    func appServerDidStartAgentMessage() {
        currentAssistantBubble?.finishAssistantText()
        currentAssistantBubble = nil
    }

    func appServerDidReceiveAgentDelta(_ delta: String) {
        markTurnAsResponding()
        stopActivityMarquee()
        let shouldFollow = isChatNearBottom()
        if let currentAssistantBubble {
            currentAssistantBubble.appendAssistantText(delta)
            scrollChatToBottom(force: shouldFollow)
        } else {
            appendMessage(role: "Agent", text: delta)
        }
    }

    func appServerDidReceiveReasoningSummary(_ delta: String) {
        markTurnAsResponding()
        let shouldFollow = isChatNearBottom()
        appendReasoningSummary(delta)
        scrollChatToBottom(force: shouldFollow)
    }

    private func appendReasoningSummary(_ text: String) {
        if let reasoningBubble {
            reasoningBubble.append(text)
            return
        }
        let box = ReasoningSummaryView(text: text)
        appendConversationView(box)
        box.widthAnchor.constraint(lessThanOrEqualTo: messagesStack.widthAnchor).isActive = true
        reasoningBubble = box
    }

    func appServerDidReceiveActivity(_ title: String, detail: String?, isError: Bool) {
        if title == "正在压缩上下文" {
            statusLabel.stringValue = "● 正在压缩上下文…"
            statusLabel.textColor = .systemOrange
        } else if title == "上下文压缩完成", isBusy {
            statusLabel.stringValue = "● 执行中"
            statusLabel.textColor = .systemOrange
        }
        let progressTitles: Set<String> = ["准备执行命令", "准备修改文件", "调用工具", "执行命令", "应用文件修改", "文件修改已生成", "Agent 调用图片生成"]
        if progressTitles.contains(title) { markTurnAsResponding() }
        let imageURL = isError ? nil : viewedImageURL(title: title, detail: detail)
        appendActivity(title, detail: detail, error: isError, imageURL: imageURL)
        if shouldShowActivityInConversation(title) {
            appendConversationActivity(title, detail: detail, error: isError, imageURL: imageURL)
        } else {
            activeConversationActivityRow?.setMarqueeActive(false)
            activeConversationActivityRow = nil
        }
    }

    func appServerDidUpdateCommand(itemID: String, command: String, output: String, completed: Bool) {
        if let rows = commandActivityRows[itemID] {
            var detail = "$ " + command
            if !output.isEmpty { detail += "\n\n执行输出：\n" + output }
            if completed { detail += "\n\n命令已结束" }
            rows.inspector?.updateDetail(detail)
            if completed {
                rows.setStatus(.finished)
                commandActivityRows.removeValue(forKey: itemID)
            }
            return
        }

        // A bounded inspector may already have retired a long-running command.
        guard output.isEmpty, !completed else { return }
        stopActivityMarquee()
        let inspector = ActivityRow(title: "执行命令", detail: "$ " + command, error: false, expandable: true)
        let conversation = ActivityRow(title: "执行命令", detail: activityPreview(command), error: false)
        let rows = CommandRows(inspector: inspector, conversation: conversation)
        commandActivityRows[itemID] = rows
        if isBusy && stopButton.isEnabled { rows.setStatus(.running) }
        appendInspectorRow(inspector)
        appendConversationActivityRow(conversation)
    }

    private func markTurnAsResponding() {
        guard isBusy, statusLabel.stringValue == "● 等待模型响应…" else { return }
        statusLabel.stringValue = "● 执行中"
        statusLabel.textColor = .systemOrange
    }

    func appServerDidGenerateImage(_ url: URL) {
        appendGeneratedImage(url)
    }

    private func closeUserQuestions() {
        questionCards.values.forEach { $0.finish("问题已结束") }
        questionCards.removeAll()
        pendingQuestionsButton.isHidden = true
        trimConversationEntriesIfNeeded()
    }

    private func updatePendingQuestions() {
        let count = questionCards.count
        pendingQuestionsButton.isHidden = count == 0
        if count > 0 {
            pendingQuestionsButton.title = "待回答 (\(count))"
            statusLabel.stringValue = "● 等待你的回答"
            statusLabel.textColor = .systemOrange
        } else if isBusy {
            statusLabel.stringValue = "● 执行中"
        }
    }

    @objc private func revealPendingQuestion() {
        guard let card = messagesStack.arrangedSubviews.compactMap({ $0 as? UserQuestionCard })
            .first(where: \.isPending) else { return }
        chatScroll.cancelScheduledScroll()
        chatScroll.layoutSubtreeIfNeeded()
        chatScroll.documentView?.layoutSubtreeIfNeeded()
        card.scrollToVisible(card.bounds)
    }

    func appServerDidReceiveServerRequest(id: Any, method: String, params: JSON) {
        switch method {
        case "item/commandExecution/requestApproval", "item/fileChange/requestApproval", "execCommandApproval", "applyPatchApproval":
            if executionMode == .full {
                client.respond(to: id, method: method, approved: true)
                appendActivity("完全访问：执行操作", detail: stringValue(params["command"]) ?? stringValue(params["reason"]), error: false)
                return
            }
            let command: String
            if let parts = params["command"] as? [String] {
                command = parts.joined(separator: " ")
            } else {
                command = stringValue(params["command"]) ?? stringValue(params["reason"]) ?? "Agent 请求执行一项操作"
            }
            let alert = NSAlert()
            alert.alertStyle = .informational
            alert.messageText = method.contains("fileChange") || method.contains("Patch") ? "允许修改文件？" : "允许执行命令？"
            alert.informativeText = command
            alert.addButton(withTitle: "允许一次")
            alert.addButton(withTitle: "拒绝并停止")
            let response = alert.runModal()
            client.respond(to: id, method: method, approved: response == .alertFirstButtonReturn)
            appendActivity(response == .alertFirstButtonReturn ? "已批准操作" : "已拒绝操作", detail: command, error: response != .alertFirstButtonReturn)
        case "item/permissions/requestApproval":
            if executionMode == .full {
                client.respondToPermissions(id, requested: params["permissions"] as? JSON, approved: true)
                return
            }
            let alert = NSAlert()
            alert.messageText = "Agent 请求额外权限"
            alert.informativeText = stringValue(params["reason"]) ?? "允许 Agent 访问工作区外的资源或网络？"
            alert.addButton(withTitle: "允许本轮")
            alert.addButton(withTitle: "拒绝")
            let response = alert.runModal()
            client.respondToPermissions(id,
                                        requested: params["permissions"] as? JSON,
                                        approved: response == .alertFirstButtonReturn)
        case "local/userQuestions":
            guard let questions = validUserQuestions(params) else { return }
            let key = stringValue(id) ?? ""
            guard questionCards[key] == nil else { return }
            if isShowingWelcome {
                if let welcome = messagesStack.arrangedSubviews.first { removeConversationView(welcome) }
                isShowingWelcome = false
            }
            let firstPending = questionCards.isEmpty
            let card = UserQuestionCard(questions: questions)
            questionCards[key] = card
            currentAssistantBubble?.finishAssistantText()
            currentAssistantBubble = nil
            reasoningBubble = nil
            appendConversationView(card)
            card.widthAnchor.constraint(equalTo: messagesStack.widthAnchor).isActive = true
            card.onSubmit = { [weak self] answers, summary in
                guard let self, self.questionCards[key] != nil,
                      self.client.respondToUserInput(id, answers: answers) else { return false }
                self.questionCards.removeValue(forKey: key)
                self.appendActivity("你的回答", detail: summary, error: false)
                self.updatePendingQuestions()
                DispatchQueue.main.async { [weak self] in
                    self?.trimConversationEntriesIfNeeded()
                    self?.revealPendingQuestion()
                }
                return true
            }
            updatePendingQuestions()
            if firstPending { revealPendingQuestion() }
        case "local/userQuestionsResolved":
            if let card = questionCards.removeValue(forKey: stringValue(id) ?? "") {
                card.finish("问题已结束")
                trimConversationEntriesIfNeeded()
                updatePendingQuestions()
            }
        default:
            client.respond(to: id, method: method, approved: false)
        }
    }
}

// MARK: - Application entry

// MARK: - Self update

let updateFeedOrigin = "http://hs.wwszxc.tax:40115"
let currentArchitecture: String = {
    #if arch(arm64)
    return "arm64"
    #elseif arch(x86_64)
    return "x86_64"
    #else
    return "unknown"
    #endif
}()

func parseUpdateName(_ name: String, architecture: String) -> (version: String, build: Int)? {
    let prefix = "筑手-macOS-\(architecture)-v"
    guard name.hasPrefix(prefix), name.hasSuffix(".dmg"), name.count > prefix.count + ".dmg".count + 5 else { return nil }
    let core = String(name.dropFirst(prefix.count).dropLast(".dmg".count))
    guard let buildRange = core.range(of: "-build") else { return nil }
    let version = String(core[core.startIndex..<buildRange.lowerBound])
    let buildText = String(core[buildRange.upperBound...])
    guard !buildText.isEmpty, buildText.allSatisfy(\.isNumber),
          let build = Int(buildText),
          version.split(separator: ".").count == 3,
          version.split(separator: ".").allSatisfy({ !$0.isEmpty && $0.allSatisfy(\.isNumber) }) else { return nil }
    return (version, build)
}

struct DesktopUpdate {
    let version: String
    let build: Int
    let url: URL

    func download(to directory: URL) async throws -> URL {
        let (temp, response) = try await URLSession.shared.download(from: url)
        defer { try? FileManager.default.removeItem(at: temp) }
        try validateUpdateResponse(response)
        let dest = directory.appendingPathComponent(UUID().uuidString + ".dmg")
        try FileManager.default.moveItem(at: temp, to: dest)
        return dest
    }
}

private func updateError(_ message: String) -> NSError {
    NSError(domain: "DesktopUpdate", code: 1, userInfo: [NSLocalizedDescriptionKey: message])
}

private func validateUpdateResponse(_ response: URLResponse) throws {
    guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
        throw updateError("更新服务器请求失败（HTTP \((response as? HTTPURLResponse)?.statusCode ?? 0)）。")
    }
}

func latestDesktopUpdate(currentBuild: Int, architecture: String) async throws -> DesktopUpdate? {
    struct Entry: Decodable {
        let id: String
        let name: String
        var url: URL { URL(string: updateFeedOrigin + "/api/files")!.appendingPathComponent(id).appendingPathComponent("download") }
    }
    var request = URLRequest(url: URL(string: updateFeedOrigin + "/api/files")!,
                             cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 20)
    request.setValue("application/json", forHTTPHeaderField: "Accept")
    let (data, response) = try await URLSession.shared.data(for: request)
    try validateUpdateResponse(response)
    let files = try JSONDecoder().decode([Entry].self, from: data)
    var best: DesktopUpdate?
    for file in files {
        guard let parsed = parseUpdateName(file.name, architecture: architecture),
              parsed.build > (best?.build ?? currentBuild) else { continue }
        best = DesktopUpdate(version: parsed.version, build: parsed.build, url: file.url)
    }
    return best
}

func avatarSeed() -> String {
    let allowed = CharacterSet(charactersIn: "0123456789abcdef")
    if let saved = UserDefaults.standard.string(forKey: "avatarSeed"), saved.count == 32,
       saved.unicodeScalars.allSatisfy({ allowed.contains($0) }) {
        return saved
    }
    let seed = String(UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased().prefix(32))
    UserDefaults.standard.set(seed, forKey: "avatarSeed")
    return seed
}

private func desktopColor(_ hex: String) -> NSColor {
    var value: UInt64 = 0
    Scanner(string: hex).scanHexInt64(&value)
    return NSColor(red: CGFloat((value >> 16) & 0xFF) / 255, green: CGFloat((value >> 8) & 0xFF) / 255,
                   blue: CGFloat(value & 0xFF) / 255, alpha: 1)
}

final class IdenticonView: NSView {
    static let palette = ["5b8cff", "38bdf8", "34d399", "fbbf24", "f472b6", "a78bfa", "f87171"]

    override var isFlipped: Bool { true }

    override func draw(_ dirtyRect: NSRect) {
        let seed = avatarSeed()
        NSColor.white.withAlphaComponent(0.10).setFill()
        NSBezierPath(ovalIn: bounds).fill()
        let cell = (bounds.width - 12) / 5
        desktopColor(IdenticonView.palette[Int(seed.prefix(2), radix: 16)! % IdenticonView.palette.count]).setFill()
        for row in 0..<5 {
            for column in 0..<3 {
                let start = seed.index(seed.startIndex, offsetBy: (row * 3 + column) * 2)
                guard let value = Int(seed[start...].prefix(2), radix: 16), value % 2 == 1 else { continue }
                for mirrored in [column, 4 - column] {
                    NSRect(x: 6 + CGFloat(mirrored) * cell, y: 6 + CGFloat(row) * cell, width: cell, height: cell).fill()
                }
            }
        }
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    private var windowController: MainWindowController?
    private var hostWindow: NSWindow?
    private var taskWindows: [MainWindowController] = []
    // Parallel tasks keep their own app-server clients, but share one visible
    // workspace window. This matches the Codex session-switching model and
    // prevents a new task from covering the user's desktop with windows.
    private weak var activeWindowController: MainWindowController?
    private var conversationHost: NSView?
    private var historyThreads: [String: JSON] = [:]
    private var historyOrder: [String] = []
    private var deletedHistoryIDs = Set<String>()
    private var historyRefreshScheduled = false
    private var hasInitialWindowFrame = false

    private func setupMainMenu() {
        let mainMenu = NSMenu()

        let appItem = NSMenuItem()
        mainMenu.addItem(appItem)
        let appMenu = NSMenu(title: "AI筑手")
        appItem.submenu = appMenu
        appMenu.addItem(withTitle: "关于AI筑手", action: Selector(("orderFrontStandardAboutPanel:")), keyEquivalent: "")
        appMenu.addItem(NSMenuItem.separator())
        appMenu.addItem(withTitle: "隐藏AI筑手", action: Selector(("hide:")), keyEquivalent: "h")
        appMenu.addItem(withTitle: "隐藏其他", action: Selector(("hideOtherApplications:")), keyEquivalent: "h").keyEquivalentModifierMask = [.command, .option]
        appMenu.addItem(withTitle: "全部显示", action: Selector(("unhideAllApplications:")), keyEquivalent: "")
        appMenu.addItem(NSMenuItem.separator())
        appMenu.addItem(withTitle: "退出AI筑手", action: Selector(("terminate:")), keyEquivalent: "q")

        let editItem = NSMenuItem()
        mainMenu.addItem(editItem)
        let editMenu = NSMenu(title: "编辑")
        editItem.submenu = editMenu
        editMenu.addItem(withTitle: "撤销", action: Selector(("undo:")), keyEquivalent: "z")
        let redo = editMenu.addItem(withTitle: "重做", action: Selector(("redo:")), keyEquivalent: "z")
        redo.keyEquivalentModifierMask = [.command, .shift]
        editMenu.addItem(NSMenuItem.separator())
        editMenu.addItem(withTitle: "剪切", action: Selector(("cut:")), keyEquivalent: "x")
        editMenu.addItem(withTitle: "复制", action: Selector(("copy:")), keyEquivalent: "c")
        editMenu.addItem(withTitle: "粘贴", action: Selector(("paste:")), keyEquivalent: "v")
        editMenu.addItem(withTitle: "全选", action: Selector(("selectAll:")), keyEquivalent: "a")

        NSApp.mainMenu = mainMenu
    }

    private func showMainWindow() {
        guard let controller = activeWindowController ?? windowController,
              let window = controller.window else { return }
        if !hasInitialWindowFrame {
            let screen = window.screen ?? NSScreen.main
            if let visibleFrame = screen?.visibleFrame {
                window.minSize = NSSize(width: max(window.minSize.width, visibleFrame.width),
                                        height: max(window.minSize.height, visibleFrame.height))
                window.setFrame(visibleFrame, display: false)
            } else {
                window.center()
            }
            hasInitialWindowFrame = true
        }
        if !window.isOnActiveSpace {
            window.orderOut(nil)
            window.collectionBehavior = [.moveToActiveSpace]
        }
        window.deminiaturize(nil)
        window.makeKeyAndOrderFront(nil)
        window.orderFrontRegardless()
        activeWindowController = controller
    }

    private func present(_ controller: MainWindowController) {
        guard let host = hostWindow, let container = conversationHost else { return }
        if activeWindowController !== controller {
            host.makeFirstResponder(nil)
            let next = controller.conversationView!
            if next.superview !== container {
                next.removeFromSuperview()
                next.translatesAutoresizingMaskIntoConstraints = false
                next.isHidden = true
                container.addSubview(next)
                NSLayoutConstraint.activate([
                    next.leadingAnchor.constraint(equalTo: container.leadingAnchor),
                    next.trailingAnchor.constraint(equalTo: container.trailingAnchor),
                    next.topAnchor.constraint(equalTo: container.topAnchor),
                    next.bottomAnchor.constraint(equalTo: container.bottomAnchor)
                ])
                container.layoutSubtreeIfNeeded()
            }
            let previous = activeWindowController?.conversationView
            next.isHidden = false
            container.layoutSubtreeIfNeeded()
            #if CONNECTION_TESTS
            previous?.isHidden = true
            #else
            next.alphaValue = 0
            NSAnimationContext.runAnimationGroup { context in
                context.duration = 0.14
                context.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
                next.animator().alphaValue = 1
                previous?.animator().alphaValue = 0
            } completionHandler: {
                previous?.isHidden = true
                previous?.alphaValue = 1
            }
            #endif
        }
        activeWindowController = controller
        controller.showSharedHistory(sharedHistory())
        host.deminiaturize(nil)
        host.makeKeyAndOrderFront(nil)
    }

    private func sharedHistory() -> [JSON] {
        historyOrder.compactMap { id in
            guard !deletedHistoryIDs.contains(id), let thread = historyThreads[id],
                  let preview = stringValue(thread["preview"]),
                  !preview.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
            return thread
        }
    }

    private func mergeHistory(_ incoming: [JSON]) {
        var newIDs: [String] = []
        for thread in incoming {
            guard let id = stringValue(thread["id"]), !id.isEmpty, !deletedHistoryIDs.contains(id) else { continue }
            if historyThreads[id] == nil { newIDs.append(id) }
            var merged = historyThreads[id] ?? [:]
            merged["id"] = id
            if let preview = stringValue(thread["preview"])?.trimmingCharacters(in: .whitespacesAndNewlines),
               !preview.isEmpty {
                merged["preview"] = preview
            }
            if let cwd = stringValue(thread["cwd"]) { merged["cwd"] = canonicalHistoryWorkspace(cwd) }
            else if merged["cwd"] == nil { merged["cwd"] = canonicalHistoryWorkspace(nil) }
            historyThreads[id] = merged
        }
        historyOrder.insert(contentsOf: newIDs, at: 0)
        guard !historyRefreshScheduled else { return }
        historyRefreshScheduled = true
        RunLoop.main.perform(inModes: [.common]) { [weak self] in
            guard let self else { return }
            self.historyRefreshScheduled = false
            self.activeWindowController?.showSharedHistory(self.sharedHistory())
        }
    }

    private func forgetHistory(_ id: String) {
        deletedHistoryIDs.insert(id)
        historyThreads.removeValue(forKey: id)
        historyOrder.removeAll { $0 == id }
        for controller in [windowController].compactMap({ $0 }) + taskWindows {
            controller.clearDeletedConversation(id)
        }
        mergeHistory([])
    }

    private func installConversationHost(_ controller: MainWindowController) {
        guard let host = hostWindow, let content = controller.conversationView else { return }
        let container = NSView(frame: content.bounds)
        container.wantsLayer = true
        container.layer?.backgroundColor = NSColor(calibratedWhite: 0.055, alpha: 1).cgColor
        host.contentView = container
        content.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(content)
        NSLayoutConstraint.activate([
            content.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            content.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            content.topAnchor.constraint(equalTo: container.topAnchor),
            content.bottomAnchor.constraint(equalTo: container.bottomAnchor)
        ])
        conversationHost = container
    }

    private func configure(_ controller: MainWindowController) {
        controller.historyDidUpdate = { [weak self] threads in self?.mergeHistory(threads) }
        controller.historyDidDelete = { [weak self] id in self?.forgetHistory(id) }
        controller.requestNewTaskWindow = { [weak self] workspace in
            self?.openTaskWindow(workspace: workspace, threadID: nil)
        }
        controller.requestHistoryWindow = { [weak self] threadID, workspace in
            self?.openTaskWindow(workspace: workspace, threadID: threadID)
        }
    }

    private func openTaskWindow(workspace: URL?, threadID: String?) {
        var allWindows = taskWindows
        if let windowController { allWindows.insert(windowController, at: 0) }
        if let threadID,
           let existing = allWindows.first(where: { $0.activeThreadID == threadID }) {
            present(existing)
            return
        }
        if threadID == nil,
           let empty = allWindows.first(where: {
               $0.canReuseEmptyConversation && $0.historyWorkspacePath == canonicalHistoryWorkspace(workspace?.path)
           }) {
            present(empty)
            return
        }
        guard RunningTaskRegistry.shared.threadIDs.count < 3 else {
            let alert = NSAlert()
            alert.alertStyle = .informational
            alert.messageText = "已有 3 个任务正在运行"
            alert.informativeText = "请等待一个任务完成或先停止一个任务，再启动新的并行任务。"
            alert.runModal()
            return
        }
        guard let hostWindow else { return }
        let controller = MainWindowController(hostWindow: hostWindow, workspaceURL: workspace, resumeThreadID: threadID)
        configure(controller)
        taskWindows.append(controller)
        mergeHistory([])
        present(controller)
        controller.beginStartup()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSLog("CodexGLM: applicationDidFinishLaunching")
        NSApp.setActivationPolicy(.regular)
        NSApp.appearance = NSAppearance(named: .darkAqua)
        setupMainMenu()
        NSApp.activate(ignoringOtherApps: true)
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            let host = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1380, height: 860),
                                styleMask: [.titled, .closable, .miniaturizable, .resizable],
                                backing: .buffered, defer: false)
            host.title = "AI筑手"
            host.minSize = NSSize(width: 1025, height: 650)
            host.collectionBehavior = [.canJoinAllSpaces]
            host.isReleasedWhenClosed = false
            self.hostWindow = host
            self.windowController = MainWindowController(hostWindow: host)
            if let controller = self.windowController {
                self.configure(controller)
                self.installConversationHost(controller)
                self.activeWindowController = controller
            }
            self.showMainWindow()
            self.windowController?.beginStartup()
        }
    }

    func applicationDidBecomeActive(_ notification: Notification) {
        showMainWindow()
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        showMainWindow()
        return true
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }

    #if CONNECTION_TESTS
    func testParallelHistoryAndSwitching() {
        let host = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1380, height: 860),
                            styleMask: [.titled, .closable, .miniaturizable, .resizable],
                            backing: .buffered, defer: false)
        hostWindow = host
        let first = MainWindowController(hostWindow: host)
        windowController = first
        configure(first)
        installConversationHost(first)
        activeWindowController = first
        first.appServerDidCreateThread("parallel-first")
        let second = MainWindowController(hostWindow: host)
        configure(second)
        taskWindows.append(second)
        second.appServerDidCreateThread("parallel-second")
        present(first)
        precondition(!first.testHasHistory("parallel-first") && !first.testHasHistory("parallel-second"))
        let taskCount = taskWindows.count
        openTaskWindow(workspace: nil, threadID: nil)
        precondition(taskWindows.count == taskCount)
        mergeHistory([["id": "parallel-first", "preview": "第一项"],
                      ["id": "parallel-second", "preview": "第二项"]])
        for _ in 0..<4 {
            present(second)
            precondition(first.conversationView.isHidden && !second.conversationView.isHidden)
            precondition(second.testHasHistory("parallel-first"))
            present(first)
            precondition(!first.conversationView.isHidden && second.conversationView.isHidden)
            precondition(first.testHasHistory("parallel-second"))
            precondition(windowController?.window?.contentView === conversationHost)
        }
        // A stale server response must not hide the other active conversation.
        mergeHistory([["id": "parallel-first", "preview": "第一项"]])
        present(first)
        present(second)
        precondition(first.testHasHistory("parallel-second") && second.testHasHistory("parallel-first"))

        let firstButton = second.testHistoryButton("parallel-first")!
        let secondButton = second.testHistoryButton("parallel-second")!
        // Changes stay in the shared store until the visible sidebar refreshes.
        second.testSubmitHistoryPreview("立即显示用户的问题")
        RunLoop.main.run(until: Date().addingTimeInterval(0.02))
        precondition(second.testHistoryButton("parallel-second") === secondButton)
        precondition(secondButton.title.contains("立即显示用户的问题"))
        precondition(first.testHistoryButton("parallel-second")?.title.contains("第二项") == true)
        // An older blank preview cannot erase a locally submitted title.
        mergeHistory([["id": "parallel-second", "preview": "   ", "cwd": "通用会话"],
                      ["id": "third", "preview": "第三项", "cwd": canonicalHistoryWorkspace(nil)]])
        present(second)
        precondition(second.testHistoryGroupCount == 1)
        precondition(second.testHistoryButton("parallel-first") === firstButton)
        precondition(second.testHistoryButton("parallel-second") === secondButton)
        precondition(secondButton.title.contains("立即显示用户的问题"))

        // Deleting a loaded background task clears its controller and ignores late snapshots.
        forgetHistory("parallel-first")
        mergeHistory([["id": "parallel-first", "preview": "过期列表"],
                      ["id": "parallel-second", "preview": "立即显示用户的问题"]])
        present(first)
        precondition(first.activeThreadID == nil)
        precondition(!first.testHasHistory("parallel-first"))
        present(second)
        precondition(!second.testHasHistory("parallel-first"))
        precondition(second.testHasHistory("parallel-second"))
        forgetHistory("parallel-second")
        present(second)
        precondition(second.activeThreadID == nil && !second.testHasHistory("parallel-second"))

        let loaded = MainWindowController(hostWindow: host, workspaceURL: URL(fileURLWithPath: "/tmp/history-project"),
                                          resumeThreadID: "loaded-history")
        configure(loaded)
        taskWindows.append(loaded)
        mergeHistory([["id": "loaded-history", "preview": "已加载任务", "cwd": "/tmp/history-project"],
                      ["id": "empty-server-thread", "preview": " "]])
        // A failed deletion leaves history intact. Success clears even a pending resume ID.
        second.appServerDidDeleteThread("loaded-history", error: "模拟删除失败")
        present(second)
        precondition(second.testHasHistory("loaded-history") && !second.testHasHistory("empty-server-thread"))
        second.appServerDidDeleteThread("loaded-history", error: nil)
        present(loaded)
        precondition(loaded.activeThreadID == nil && !loaded.testHasHistory("loaded-history"))
        precondition(loaded.historyWorkspacePath == canonicalHistoryWorkspace(nil))
    }
    #endif
}

#if CONNECTION_TESTS
runConnectionTests()
#else
let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.run()
#endif
