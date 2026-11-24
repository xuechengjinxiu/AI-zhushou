import AppKit
import Darwin
import Foundation
import PDFKit
import CryptoKit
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

private func canonicalHistoryWorkspace(_ path: String?) -> String {
    let general = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("CodexGLM/GeneralWorkspace").standardizedFileURL.path
    guard let path, !path.isEmpty, path != "通用会话" else { return general }
    return URL(fileURLWithPath: path).standardizedFileURL.path
}

private let availableModels: [(id: String, title: String)] = [
    ("glm-5.3-flash", "GLM 5.3 Flash"),
    ("gpt-5.6-sol", "GPT 5.6 Sol"),
    ("gpt-6-astra", "GPT 6 Astra"),
    ("gpt-6.1-sol", "GPT 6.1 Sol")
]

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

private struct PendingDirection {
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

private func imageThumbnailSize(_ image: NSImage?) -> NSSize {
    let original = image?.size ?? NSSize(width: 320, height: 200)
    guard original.width > 0, original.height > 0 else {
        return NSSize(width: 320, height: 200)
    }
    let maxSize = NSSize(width: 360, height: 280)
    let scale = min(1, maxSize.width / original.width, maxSize.height / original.height)
    return NSSize(width: max(1, original.width * scale),
                  height: max(1, original.height * scale))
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
        fillColor = NSColor(calibratedWhite: 0.075, alpha: 1)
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
    func appServerDidReceiveAgentDelta(_ delta: String)
    func appServerDidReceiveReasoningSummary(_ delta: String)
    func appServerDidReceiveActivity(_ title: String, detail: String?, isError: Bool)
    func appServerDidUpdateCommand(itemID: String, command: String, output: String, completed: Bool)
    func appServerDidGenerateImage(_ url: URL)
    func appServerDidReceiveServerRequest(id: Any, method: String, params: JSON)
}

// MARK: - ToAPIs image generation

final class ImageGenerationService {
    private let session: URLSession

    init(session: URLSession = .shared) {
        self.session = session
    }

    func generate(arguments: JSON,
                  apiKey: String,
                  apiOrigin: String,
                  outputRoot: URL,
                  progress: @escaping (String, String?) -> Void,
                  completion: @escaping (Result<URL, Error>) -> Void) {
        guard let prompt = stringValue(arguments["prompt"])?.trimmingCharacters(in: .whitespacesAndNewlines),
              !prompt.isEmpty else {
            completion(.failure(ImageError("缺少必填参数 prompt")))
            return
        }

        let allowedModels = [
            "gpt-image-2.5-flare",
            "gpt-image-2.5-sunburst",
            "gpt-image-2.5-flare-official",
            "gpt-image-2.5-sunburst-official"
        ]
        let requestedModel = stringValue(arguments["model"]) ?? allowedModels[0]
        let model = allowedModels.contains(requestedModel) ? requestedModel : allowedModels[0]
        let allowedSizes = ["1:1", "3:2", "2:3", "4:3", "3:4", "5:4", "4:5", "16:9", "9:16", "21:9"]
        let requestedSize = stringValue(arguments["size"]) ?? "1:1"
        let size = allowedSizes.contains(requestedSize) ? requestedSize : "1:1"
        let requestedResolution = (stringValue(arguments["resolution"]) ?? "1K").uppercased()
        let resolution = ["1K", "2K", "4K"].contains(requestedResolution) ? requestedResolution : "1K"

        var body: JSON = [
            "model": model,
            "prompt": prompt,
            "quality": "high",
            "size": size,
            "resolution": resolution,
            "n": 1
        ]
        if stringValue(arguments["background"]) == "transparent" {
            body["background"] = "transparent"
        }

        submit(body: body,
               model: model,
               fallbackModel: model.hasSuffix("-official") ? nil : "\(model)-official",
               apiKey: apiKey,
               apiOrigin: apiOrigin,
               outputRoot: outputRoot,
               progress: progress,
               completion: completion)
    }

    private func submit(body: JSON,
                        model: String,
                        fallbackModel: String?,
                        apiKey: String,
                        apiOrigin: String,
                        outputRoot: URL,
                        progress: @escaping (String, String?) -> Void,
                        completion: @escaping (Result<URL, Error>) -> Void) {
        guard let endpoint = URL(string: apiOrigin)?.appendingPathComponent("v1/images/generations") else {
            completion(.failure(ImageError("图片接口地址无效")))
            return
        }
        var request = URLRequest(url: endpoint)
        request.httpMethod = "POST"
        request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.timeoutInterval = 30
        request.httpBody = try? JSONSerialization.data(withJSONObject: body)
        let size = stringValue(body["size"]) ?? "1:1"
        let resolution = stringValue(body["resolution"]) ?? "1K"
        progress("正在提交图片任务", "\(model) · \(size) · \(resolution)")

        requestJSON(request) { [weak self] result in
            guard let self else { return }
            switch result {
            case .failure(let error):
                if let fallbackModel {
                    var fallbackBody = body
                    fallbackBody["model"] = fallbackModel
                    progress("普通版暂不可用，切换官方版", "\(model) → \(fallbackModel)")
                    self.submit(body: fallbackBody,
                                model: fallbackModel,
                                fallbackModel: nil,
                                apiKey: apiKey,
                                apiOrigin: apiOrigin,
                                outputRoot: outputRoot,
                                progress: progress,
                                completion: completion)
                } else {
                    completion(.failure(error))
                }
            case .success(let response):
                guard let taskID = stringValue(response["id"]), !taskID.isEmpty else {
                    completion(.failure(ImageError("图片接口没有返回任务 ID")))
                    return
                }
                progress("图片任务已创建", "任务 ID：\(taskID)")
                self.poll(taskID: taskID,
                          apiKey: apiKey,
                          endpoint: endpoint,
                          outputRoot: outputRoot,
                          deadline: Date().addingTimeInterval(120),
                          progress: progress,
                          completion: completion)
            }
        }
    }

    private func poll(taskID: String,
                      apiKey: String,
                      endpoint: URL,
                      outputRoot: URL,
                      deadline: Date,
                      progress: @escaping (String, String?) -> Void,
                      completion: @escaping (Result<URL, Error>) -> Void) {
        guard Date() < deadline else {
            completion(.failure(ImageError("图片生成等待超时，请稍后重试")))
            return
        }
        let url = endpoint.appendingPathComponent(taskID)
        var request = URLRequest(url: url)
        request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        request.timeoutInterval = 30

        DispatchQueue.global().asyncAfter(deadline: .now() + 5) { [weak self] in
            guard let self else { return }
            self.requestJSON(request) { result in
                switch result {
                case .failure(let error):
                    completion(.failure(error))
                case .success(let response):
                    let status = stringValue(response["status"]) ?? "unknown"
                    if status == "completed" {
                        guard let result = response["result"] as? JSON,
                              let data = result["data"] as? [JSON],
                              let first = data.first,
                              let remote = stringValue(first["url"]),
                              let remoteURL = URL(string: remote) else {
                            completion(.failure(ImageError("图片任务已完成，但没有返回图片 URL")))
                            return
                        }
                        progress("图片生成完成", "正在保存到本地")
                        self.download(remoteURL, outputRoot: outputRoot, completion: completion)
                    } else if status == "failed" {
                        let error = response["error"] as? JSON
                        let message = stringValue(error?["message"]) ?? stringValue(error?["code"]) ?? "图片生成失败"
                        completion(.failure(ImageError(message)))
                    } else {
                        let percent = stringValue(response["progress"]) ?? "等待中"
                        progress("图片正在生成", "进度：\(percent)%")
                        self.poll(taskID: taskID,
                                  apiKey: apiKey,
                                  endpoint: endpoint,
                                  outputRoot: outputRoot,
                                  deadline: deadline,
                                  progress: progress,
                                  completion: completion)
                    }
                }
            }
        }
    }

    private func download(_ remoteURL: URL,
                          outputRoot: URL,
                          completion: @escaping (Result<URL, Error>) -> Void) {
        session.downloadTask(with: remoteURL) { temporaryURL, response, error in
            if let error {
                completion(.failure(error))
                return
            }
            guard let temporaryURL else {
                completion(.failure(ImageError("图片下载没有返回文件")))
                return
            }
            do {
                let directory = outputRoot
                    .appendingPathComponent(".codex-glm", isDirectory: true)
                    .appendingPathComponent("generated-images", isDirectory: true)
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                let ext = Self.fileExtension(response: response, remoteURL: remoteURL)
                let formatter = DateFormatter()
                formatter.dateFormat = "yyyyMMdd-HHmmss"
                let suffix = UUID().uuidString.prefix(8).lowercased()
                let destination = directory.appendingPathComponent("image-\(formatter.string(from: Date()))-\(suffix).\(ext)")
                try FileManager.default.moveItem(at: temporaryURL, to: destination)
                completion(.success(destination))
            } catch {
                completion(.failure(error))
            }
        }.resume()
    }

    private func requestJSON(_ request: URLRequest, completion: @escaping (Result<JSON, Error>) -> Void) {
        session.dataTask(with: request) { data, response, error in
            if let error {
                completion(.failure(error))
                return
            }
            let statusCode = (response as? HTTPURLResponse)?.statusCode ?? 0
            guard let data,
                  let json = try? JSONSerialization.jsonObject(with: data) as? JSON else {
                completion(.failure(ImageError("图片接口返回了无法解析的响应（HTTP \(statusCode)）")))
                return
            }
            guard (200..<300).contains(statusCode) else {
                let error = json["error"] as? JSON
                let message = stringValue(error?["message"])
                    ?? stringValue(json["message"])
                    ?? "图片接口请求失败（HTTP \(statusCode)）"
                completion(.failure(ImageError(message)))
                return
            }
            completion(.success(json))
        }.resume()
    }

    private static func fileExtension(response: URLResponse?, remoteURL: URL) -> String {
        switch response?.mimeType?.lowercased() {
        case "image/jpeg": return "jpg"
        case "image/webp": return "webp"
        case "image/gif": return "gif"
        default:
            let ext = remoteURL.pathExtension.lowercased()
            return ["png", "jpg", "jpeg", "webp", "gif"].contains(ext) ? ext : "png"
        }
    }

    private struct ImageError: LocalizedError {
        let message: String
        init(_ message: String) { self.message = message }
        var errorDescription: String? { message }
    }
}

// Shared question format for the native request and the default-mode dynamic tool.
private let userQuestionInstructions = "当缺少会显著影响结果的信息、偏好或范围且无法从上下文推断时，优先调用 ask_user 工具向用户提问；如果没有该工具而提供了 request_user_input，则使用后者。每次 1 到 3 个简短问题，尽量给出 2 到 3 个清晰选项，并允许自由输入。常规实现细节自行决定，不要反复询问已回答的问题。收到回答后继续原任务；跳过表示用户未提供答案，不代表批准或同意。"
private let desktopAgentInstructions = userQuestionInstructions + "\n" + """
当用户要求生成、绘制或创作图片时，调用 generate_image 工具。工具会将成品保存到当前工作区并返回绝对路径。不要用代码或 SVG 替代用户明确要求的图片生成。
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
    private var activeCommandItemID: String?
    private var pendingServerRequests = Set<String>()
    private var pendingUserQuestions: [String: Bool] = [:]
    private var stopStatus: String?
    private var watchdog: DispatchWorkItem?
    private var watchdogToken = UUID()
    private var workspace = ""
    private var apiKey = ""
    private var apiOrigin = defaultAPIOrigin
    private var model = "glm-5.3-flash"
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
        let config = """
        model = "\(model)"
        model_provider = "glm"
        approval_policy = "\(executionMode.approvalPolicy)"
        sandbox_mode = "\(executionMode.sandbox)"
        model_context_window = 128000
        model_auto_compact_token_limit = 112000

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
                            "description": "使用 ToAPIs GPT-Image-2.5 生成一张图片，等待异步任务完成并保存到当前工作区。用户要求画图、生成图片、海报、插画或视觉素材时使用；普通版暂不可用时会自动切换官方版。",
                            "inputSchema": [
                                "type": "object",
                                "properties": [
                                    "prompt": ["type": "string", "description": "清晰、完整的图片描述"],
                                    "model": ["type": "string", "enum": ["gpt-image-2.5-flare", "gpt-image-2.5-sunburst", "gpt-image-2.5-flare-official", "gpt-image-2.5-sunburst-official"], "description": "默认 flare；普通版不可用时自动切换对应官方版"],
                                    "size": ["type": "string", "enum": ["1:1", "3:2", "2:3", "4:3", "3:4", "5:4", "4:5", "16:9", "9:16", "21:9"], "description": "画面比例，默认 1:1"],
                                    "resolution": ["type": "string", "enum": ["1K", "2K", "4K"], "description": "分辨率档位，默认 1K"],
                                    "background": ["type": "string", "enum": ["normal", "transparent"], "description": "需要透明背景时传 transparent，默认 normal"]
                                ],
                                "required": ["prompt"],
                                "additionalProperties": false
                            ]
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
                                    case .success(let url):
                                        self.emitActivity("图片已保存", detail: url.path, error: false)
                                        self.emitGeneratedImage(url)
                                        self.sendResponse(id: id, result: [
                                            "success": true,
                                            "contentItems": [
                                                [
                                                    "type": "inputText",
                                                    "text": "图片已成功生成并保存到：\(url.path)"
                                                ],
                                                [
                                                    "type": "inputImage",
                                                    "imageUrl": url.absoluteString
                                                ]
                                            ]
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
                emitCommand(itemID: itemID, command: state.command, output: state.output, completed: false)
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
                } else {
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
        guard !delta.isEmpty else { return }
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

final class MessageBubble: NSBox {
    let role: String
    let label: NSTextField
    var onRetry: ((String) -> Void)?
    private let editButton = NSButton()
    private let editor = NSTextView()
    private let editorContainer = NSStackView()
    private let retryButton = NSButton(title: "发送", target: nil, action: nil)
    private let cancelButton = NSButton(title: "取消", target: nil, action: nil)
    private var retryEnabled = false
    private var tracking: NSTrackingArea?
    private var assistantHasVisibleText: Bool

    init(role: String, text: String) {
        self.role = role
        let displayText = role == "Agent" ? text.trimmingCharacters(in: .whitespacesAndNewlines) : text
        label = RoundedLabel(displayText, color: role == "你" ? .white : .labelColor, size: 14)
        assistantHasVisibleText = role == "Agent" && !displayText.isEmpty
        super.init(frame: .zero)
        titlePosition = .noTitle
        boxType = .custom
        borderType = .noBorder
        cornerRadius = 12
        fillColor = role == "你" ? NSColor(calibratedRed: 0.19, green: 0.42, blue: 0.76, alpha: 1) : NSColor(calibratedWhite: 0.15, alpha: 1)
        contentViewMargins = NSSize(width: 15, height: 11)
        wantsLayer = true

        let root = NSStackView()
        root.orientation = .vertical
        root.alignment = .width
        root.spacing = 10
        root.translatesAutoresizingMaskIntoConstraints = false
        contentView!.addSubview(root)
        root.addArrangedSubview(label)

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
        editorScroll.backgroundColor = NSColor(calibratedWhite: 0.10, alpha: 1)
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
        editorContainer.isHidden = true
        root.addArrangedSubview(editorContainer)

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
            root.leadingAnchor.constraint(equalTo: contentView!.leadingAnchor),
            root.trailingAnchor.constraint(equalTo: contentView!.trailingAnchor,
                                           constant: role == "你" ? -28 : 0),
            root.topAnchor.constraint(equalTo: contentView!.topAnchor),
            root.bottomAnchor.constraint(equalTo: contentView!.bottomAnchor),
            editButton.trailingAnchor.constraint(equalTo: contentView!.trailingAnchor),
            editButton.bottomAnchor.constraint(equalTo: contentView!.bottomAnchor),
            editButton.widthAnchor.constraint(equalToConstant: 25),
            editButton.heightAnchor.constraint(equalToConstant: 25),
            widthAnchor.constraint(lessThanOrEqualToConstant: 720)
        ])
        setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        setContentHuggingPriority(.defaultLow, for: .horizontal)
        translatesAutoresizingMaskIntoConstraints = false
    }

    func appendAssistantText(_ delta: String) {
        guard role == "Agent", !delta.isEmpty else { return }
        let visibleDelta = assistantHasVisibleText
            ? delta
            : String(delta.drop(while: \.isWhitespace))
        guard !visibleDelta.isEmpty else { return }
        assistantHasVisibleText = true
        label.stringValue.append(contentsOf: visibleDelta)
    }

    func finishAssistantText() {
        guard role == "Agent" else { return }
        label.stringValue = label.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        assistantHasVisibleText = !label.stringValue.isEmpty
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        let area = NSTrackingArea(rect: bounds,
                                  options: [.mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect],
                                  owner: self,
                                  userInfo: nil)
        addTrackingArea(area)
        tracking = area
    }

    override func mouseEntered(with event: NSEvent) {
        if retryEnabled && editorContainer.isHidden { editButton.isHidden = false }
    }

    override func mouseExited(with event: NSEvent) {
        if editorContainer.isHidden { editButton.isHidden = true }
    }

    func setRetryEnabled(_ enabled: Bool) {
        retryEnabled = enabled
        if !enabled { editButton.isHidden = true }
    }

    func setRetryPending(_ pending: Bool) {
        retryButton.isEnabled = !pending
        cancelButton.isEnabled = !pending
        editor.isEditable = !pending
    }

    @objc private func beginEditing() {
        guard retryEnabled else { return }
        editor.string = label.stringValue
        label.isHidden = true
        editButton.isHidden = true
        editorContainer.isHidden = false
        fillColor = NSColor(calibratedWhite: 0.13, alpha: 1)
        window?.makeFirstResponder(editor)
        editor.setSelectedRange(NSRange(location: editor.string.utf16.count, length: 0))
    }

    @objc private func cancelEditing() {
        label.isHidden = false
        editorContainer.isHidden = true
        fillColor = NSColor(calibratedRed: 0.19, green: 0.42, blue: 0.76, alpha: 1)
    }

    @objc private func submitRetry() {
        let text = editor.string.trimmingCharacters(in: .whitespacesAndNewlines)
        guard retryEnabled, !text.isEmpty else { NSSound.beep(); return }
        setRetryPending(true)
        onRetry?(text)
    }

    #if CONNECTION_TESTS
    var testRetryEnabled: Bool { retryEnabled }
    var testIsEditing: Bool { !editorContainer.isHidden }
    var testIsRetryPending: Bool { !retryButton.isEnabled }
    func testBeginEditing() { beginEditing() }
    func testAppendAssistantDelta(_ delta: String) { appendAssistantText(delta) }
    func testFinishAssistantText() { finishAssistantText() }
    #endif

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
}

final class ActivityRow: NSBox {
    let imageURL: URL?
    private let historyTitle: String
    private let historyError: Bool
    private let historyExpandable: Bool
    var onViewImage: ((URL) -> Void)?
    private let titleLabel: NSTextField
    private let detailLabel: NSTextField?
    private let plainTitle: String
    private var fullDetail: String?
    private let marqueeLayer = CAGradientLayer()
    private let hasExpandableDetail: Bool
    private var isExpanded = false
    private var marqueeActive = false
    private var marqueeAnimation: CABasicAnimation?

    init(title: String, detail: String?, error: Bool, expandable: Bool = false, imageURL: URL? = nil) {
        self.imageURL = imageURL
        historyTitle = title
        historyError = error
        historyExpandable = expandable
        let detail = imageURL == nil ? detail : nil
        hasExpandableDetail = expandable && detail != nil
        plainTitle = (error ? "× " : "✓ ") + title
        titleLabel = RoundedLabel(plainTitle,
                                  color: error ? .systemRed : .systemGreen,
                                  size: 12,
                                  weight: .medium)
        titleLabel.maximumNumberOfLines = 1
        titleLabel.lineBreakMode = .byTruncatingTail
        titleLabel.cell?.wraps = false
        titleLabel.cell?.isScrollable = true
        if let detail, !detail.isEmpty {
            fullDetail = detail
            let collapsedDetail = detail.split(whereSeparator: \.isNewline).first.map(String.init) ?? detail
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
        fillColor = imageURL == nil ? NSColor(calibratedWhite: 0.12, alpha: 1) : .clear
        contentViewMargins = imageURL == nil ? NSSize(width: 10, height: 7) : .zero
        wantsLayer = true
        layer?.masksToBounds = true
        layer?.cornerRadius = 7
        marqueeLayer.colors = [
            NSColor.clear.cgColor,
            NSColor(calibratedWhite: 1, alpha: 0.16).cgColor,
            NSColor.clear.cgColor
        ]
        marqueeLayer.locations = [0, 0.5, 1]
        marqueeLayer.startPoint = CGPoint(x: 0, y: 0.5)
        marqueeLayer.endPoint = CGPoint(x: 1, y: 0.5)
        marqueeLayer.isHidden = true
        let stack = NSStackView(views: imageURL == nil ? [titleLabel] : [])
        stack.orientation = .vertical
        stack.alignment = .width
        stack.spacing = 4
        stack.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        stack.setContentHuggingPriority(.defaultLow, for: .horizontal)
        stack.setContentCompressionResistancePriority(.required, for: .vertical)
        titleLabel.setContentCompressionResistancePriority(.required, for: .vertical)
        if let detailLabel { stack.addArrangedSubview(detailLabel) }
        if let imageURL, let loadedImage = NSImage(contentsOf: imageURL) {
            let imageView = NSImageView()
            imageView.image = loadedImage
            imageView.imageScaling = .scaleProportionallyUpOrDown
            imageView.imageFrameStyle = .none
            imageView.toolTip = imageURL.path
            imageView.setAccessibilityLabel("图片：" + imageURL.lastPathComponent)
            imageView.translatesAutoresizingMaskIntoConstraints = false
            let size = imageThumbnailSize(imageView.image)
            let preferredWidth = imageView.widthAnchor.constraint(equalToConstant: size.width)
            preferredWidth.priority = .defaultHigh
            let ratio = size.height / size.width
            imageView.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            imageView.setContentCompressionResistancePriority(.defaultLow, for: .vertical)
            stack.alignment = .centerX
            stack.addArrangedSubview(imageView)
            imageView.widthAnchor.constraint(lessThanOrEqualToConstant: 360).isActive = true
            imageView.widthAnchor.constraint(lessThanOrEqualTo: stack.widthAnchor).isActive = true
            imageView.heightAnchor.constraint(lessThanOrEqualToConstant: 280).isActive = true
            imageView.heightAnchor.constraint(equalTo: imageView.widthAnchor, multiplier: ratio).isActive = true
            preferredWidth.isActive = true
            imageView.addGestureRecognizer(NSClickGestureRecognizer(target: self, action: #selector(viewImage)))
        }
        if let imageURL, NSImage(contentsOf: imageURL) == nil {
            let missing = NSTextField(wrappingLabelWithString: "图片文件已失效，无法恢复原图：" + imageURL.lastPathComponent)
            missing.textColor = .secondaryLabelColor
            stack.addArrangedSubview(missing)
        }
        contentView!.addSubview(stack)
        contentView!.wantsLayer = true
        contentView!.layer?.masksToBounds = true
        contentView!.layer?.addSublayer(marqueeLayer)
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
        detailLabel?.stringValue = isExpanded
            ? detail
            : (detail.split(whereSeparator: \.isNewline).first.map(String.init) ?? detail)
        detailLabel?.maximumNumberOfLines = isExpanded ? 0 : 1
        detailLabel?.lineBreakMode = isExpanded ? .byWordWrapping : .byTruncatingTail
        detailLabel?.cell?.wraps = isExpanded
        detailLabel?.cell?.isScrollable = !isExpanded
        invalidateIntrinsicContentSize()
        superview?.layoutSubtreeIfNeeded()
    }

    private func refreshTitle() {
        let disclosure = hasExpandableDetail ? (isExpanded ? "▾ " : "▸ ") : ""
        titleLabel.stringValue = (marqueeActive ? "◌ " : "") + disclosure + plainTitle
    }

    private func toggleDetail() {
        guard hasExpandableDetail else { return }
        isExpanded.toggle()
        let detail = fullDetail ?? ""
        detailLabel?.stringValue = isExpanded
            ? detail
            : (detail.split(whereSeparator: \.isNewline).first.map(String.init) ?? detail)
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
    #endif

    override func layout() {
        super.layout()
        let contentBounds = contentView?.bounds ?? bounds
        let highlightWidth = max(72, contentBounds.width * 0.22)
        marqueeLayer.frame = CGRect(x: 0,
                                    y: 0,
                                    width: highlightWidth,
                                    height: contentBounds.height)
        if marqueeAnimation == nil { marqueeLayer.isHidden = true }
        if marqueeActive && marqueeAnimation == nil { startMarqueeIfReady() }
    }

    func setMarqueeActive(_ active: Bool) {
        if active {
            marqueeActive = true
            refreshTitle()
            startMarqueeIfReady()
        } else {
            marqueeActive = false
            marqueeLayer.removeAllAnimations()
            marqueeLayer.isHidden = true
            marqueeAnimation = nil
            refreshTitle()
        }
    }

    private func startMarqueeIfReady() {
        guard marqueeActive, marqueeAnimation == nil else { return }
        let contentWidth = contentView?.bounds.width ?? bounds.width
        guard contentWidth > 1 else { return }
        let highlightWidth = max(72, contentWidth * 0.22)
        let animation = CABasicAnimation(keyPath: "transform.translation.x")
        animation.fromValue = -highlightWidth
        animation.toValue = contentWidth
        animation.duration = 1.35
        animation.repeatCount = .greatestFiniteMagnitude
        animation.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
        marqueeAnimation = animation
        marqueeLayer.isHidden = false
        marqueeLayer.add(animation, forKey: "codex.marquee")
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
        fillColor = NSColor(calibratedWhite: 0.11, alpha: 1)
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
        detailLabel.stringValue = summaryText
        let oneLine = summaryText
            .replacingOccurrences(of: "\\r", with: " ")
            .replacingOccurrences(of: "\\n", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        toggleButton.title = (isExpanded ? "▾ " : "▸ ") + "思考摘要：" + (oneLine.isEmpty ? "正在思考…" : oneLine)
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
    private var fullTitle: String
    private(set) var isCurrentHistory = false
    private let runningIndicator = NSProgressIndicator()

    init(threadID: String, title: String, target: AnyObject, action: Selector) {
        self.historyThreadID = threadID
        fullTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        super.init(frame: .zero)
        self.title = "      " + fullTitle.split(whereSeparator: \.isWhitespace).joined(separator: " ")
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
        self.contentTintColor = .labelColor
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
        self.title = "      " + value.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        setCurrent(isCurrentHistory)
    }

    func setRunning(_ running: Bool) {
        if running { runningIndicator.startAnimation(nil) }
        else { runningIndicator.stopAnimation(nil) }
        toolTip = fullTitle + (running ? "\n\n正在运行" : "\n\n左键恢复会话，右键删除会话")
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
    fileprivate let fileURL: URL
    let isUserImage: Bool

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

        let imageView = NSImageView()
        imageView.image = NSImage(contentsOf: fileURL)
        imageView.imageScaling = .scaleProportionallyUpOrDown
        imageView.imageFrameStyle = .none
        imageView.toolTip = fileURL.path
        imageView.setAccessibilityLabel("图片：" + fileURL.lastPathComponent)
        imageView.translatesAutoresizingMaskIntoConstraints = false
        imageView.addGestureRecognizer(NSClickGestureRecognizer(target: self, action: #selector(viewImage)))

        let stack = NSStackView(views: imageView.image == nil ? [] : [imageView])
        if imageView.image == nil {
            let missing = NSTextField(wrappingLabelWithString: "图片文件已失效，无法恢复原图：" + fileURL.lastPathComponent)
            missing.textColor = .secondaryLabelColor
            stack.addArrangedSubview(missing)
            missing.widthAnchor.constraint(lessThanOrEqualToConstant: 360).isActive = true
        }
        stack.orientation = .vertical
        stack.alignment = .centerX
        stack.spacing = 9
        stack.translatesAutoresizingMaskIntoConstraints = false
        contentView!.addSubview(stack)

        let size = imageThumbnailSize(imageView.image)
        let preferredImageWidth = imageView.widthAnchor.constraint(equalToConstant: size.width)
        preferredImageWidth.priority = .defaultHigh
        let ratio = size.height / size.width
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: contentView!.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: contentView!.trailingAnchor),
            stack.topAnchor.constraint(equalTo: contentView!.topAnchor),
            stack.bottomAnchor.constraint(equalTo: contentView!.bottomAnchor),
            preferredImageWidth,
            imageView.widthAnchor.constraint(greaterThanOrEqualToConstant: 1),
            imageView.widthAnchor.constraint(lessThanOrEqualToConstant: 360),
            imageView.widthAnchor.constraint(lessThanOrEqualTo: stack.widthAnchor),
            imageView.heightAnchor.constraint(greaterThanOrEqualToConstant: 1),
            imageView.heightAnchor.constraint(lessThanOrEqualToConstant: 280),
            imageView.heightAnchor.constraint(equalTo: imageView.widthAnchor, multiplier: ratio)
        ])
        imageView.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        imageView.setContentCompressionResistancePriority(.defaultLow, for: .vertical)
        setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        setContentHuggingPriority(.defaultLow, for: .horizontal)
    }

    @objc private func viewImage() {
        onViewImage?(fileURL)
    }

    #if CONNECTION_TESTS
    func testClickImage() { viewImage() }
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
        for question in questions {
            let label = NSTextField(wrappingLabelWithString: stringValue(question["question"]) ?? "")
            stack.addArrangedSubview(label)
            label.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
            var buttons: [NSButton] = []
            for option in (question["options"] as? [JSON] ?? []).prefix(4) {
                guard let title = option["label"] as? String else { continue }
                let button = NSButton(radioButtonWithTitle: title, target: self, action: #selector(selectOption(_:)))
                button.toolTip = option["description"] as? String
                button.setButtonType(.switch)
                button.lineBreakMode = .byTruncatingTail
                stack.addArrangedSubview(button)
                button.widthAnchor.constraint(lessThanOrEqualTo: stack.widthAnchor).isActive = true
                buttons.append(button)
            }
            optionGroups.append(buttons)
            let field: NSTextField = question["isSecret"] as? Bool == true ? NSSecureTextField() : NSTextField()
            field.placeholderString = "或自行填写回复"
            field.target = self
            field.action = #selector(submitAnswers)
            stack.addArrangedSubview(field)
            field.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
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
            ["id": "scope", "question": "范围？"]
        ]
        let card = UserQuestionCard(questions: questions)
        var results: [JSON] = []
        card.onSubmit = { answers, _ in results.append(answers); return true }
        card.submit(skip: false)
        precondition(results.isEmpty) // Never submit an implicit default.
        card.optionGroups[0][0].state = .on
        card.selectOption(card.optionGroups[0][0])
        card.fields[1].stringValue = "只改当前项目"
        card.submit(skip: false)
        precondition((results[0]["style"] as? JSON)?["answers"] as? [String] == ["简短直接"])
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
    private(set) var conversationView: NSView!
    var window: NSWindow?
    private let imagePreviewController = ImagePreviewController()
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
    private var isBusy = false
    private var processingStartedAt: TimeInterval?
    private var processingTimer: Timer?
    private let composerHint = RoundedLabel("Enter 发送 · Shift + Enter 换行 · 仅在需要时请求执行权限", color: .tertiaryLabelColor, size: 11)
    private var isPaused = false
    private var resumeRequested = false
    private var isPresentingAPIKey = false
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
    private var selectedModel = "glm-5.3-flash"
    private var selectedReasoningEffort = defaultReasoningEffort
    private var executionMode: ExecutionMode = .ask
    private var attachments: [URL] = []
    private var pendingDirections: [PendingDirection] = []
    private var pendingDispatchToken: UUID?
    private weak var activeActivityRow: ActivityRow?
    private weak var activeConversationActivityRow: ActivityRow?
    private var commandActivityRows: [String: ActivityRow] = [:]
    private var deferredHistoryEntries: [HistoryDisplayEntry] = []
    private weak var olderMessagesButton: NSButton?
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

    private let projectLabel = RoundedLabel("尚未选择项目", color: .secondaryLabelColor, size: 12)
    private let headerProject = RoundedLabel("筑手", color: .labelColor, size: 16, weight: .semibold)
    private let headerModel = RoundedLabel("模型：glm-5.3-flash", color: .secondaryLabelColor, size: 12)
    private weak var apiSettingsButton: NSButton?
    private let inspectorModel = RoundedLabel("GLM 5.3 Flash\nResponses API · 官方 App Server", color: .secondaryLabelColor, size: 11)
    private let statusLabel = RoundedLabel("● 未连接", color: .systemOrange, size: 12)
    private var questionCards: [String: UserQuestionCard] = [:]
    private let pendingQuestionsButton = NSButton(title: "待回答", target: nil, action: nil)
    private let messagesStack = NSStackView()
    private let activitiesStack = NSStackView()
    private let historyStack = NSStackView()
    private let chatScroll = NSScrollView()
    private let activityScroll = NSScrollView()
    private let composer = AttachmentTextView()
    private let composerScroll = NSScrollView()
    private let inputBox = AttachmentDropBox()
    private let addButton = NSButton(title: "+", target: nil, action: nil)
    private let attachmentCardsScroll = NSScrollView()
    private let attachmentCardsStack = NSStackView()
    private let modelPopup = NSPopUpButton(frame: .zero, pullsDown: false)
    private let reasoningPopup = NSPopUpButton(frame: .zero, pullsDown: false)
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
        if let window {
            var frame = window.frame
            frame.size = NSSize(width: 980, height: 650)
            window.setFrame(frame, display: true)
        }
        DispatchQueue.main.async { [weak self] in
            guard let self, let window = self.window else { return }
            self.conversationView.layoutSubtreeIfNeeded()
            let fitting = self.conversationView.fittingSize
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

        let root = NSSplitView()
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
        if dividerIndex == 0 { return max(proposedMinimumPosition, 190) }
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
        let view = panel()
        let logo = RoundedLabel("筑手", color: .white, size: 22, weight: .bold)
        let current = RoundedLabel("当前项目", color: .secondaryLabelColor, size: 11, weight: .medium)
        let choose = button("选择项目文件夹…", action: #selector(selectProject))
        choose.controlSize = .large
        removeProjectButton.target = self
        removeProjectButton.action = #selector(removeProject)
        removeProjectButton.bezelStyle = .rounded
        removeProjectButton.isEnabled = false
        removeProjectButton.translatesAutoresizingMaskIntoConstraints = false
        let newTask = button("＋ 新建任务", action: #selector(newTask))
        newTask.bezelStyle = .rounded
        let online = RoundedLabel("● App Server", color: .systemGreen, size: 12, weight: .medium)
        let historyTitle = RoundedLabel("历史会话", color: .secondaryLabelColor, size: 11, weight: .medium)
        historyStack.orientation = .vertical
        historyStack.alignment = .leading
        historyStack.spacing = 2
        historyStack.translatesAutoresizingMaskIntoConstraints = false
        let historyScroll = NSScrollView()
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
        let stack = NSStackView(views: [logo, spacer(14), current, projectLabel, choose, removeProjectButton, spacer(12), newTask, spacer(12), online, historyTitle, historyScroll])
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
            choose.widthAnchor.constraint(equalTo: stack.widthAnchor),
            removeProjectButton.widthAnchor.constraint(equalTo: stack.widthAnchor),
            newTask.widthAnchor.constraint(equalTo: stack.widthAnchor),
            projectLabel.widthAnchor.constraint(equalTo: stack.widthAnchor),
            historyScroll.widthAnchor.constraint(equalTo: stack.widthAnchor),
            historyScroll.heightAnchor.constraint(greaterThanOrEqualToConstant: 160),
            historyDocument.widthAnchor.constraint(equalTo: historyScroll.contentView.widthAnchor),
            historyFitsViewport,
            historyStack.leadingAnchor.constraint(equalTo: historyDocument.leadingAnchor),
            historyStack.trailingAnchor.constraint(equalTo: historyDocument.trailingAnchor),
            historyStack.topAnchor.constraint(equalTo: historyDocument.topAnchor),
            historyStack.bottomAnchor.constraint(lessThanOrEqualTo: historyDocument.bottomAnchor)
        ])
        return view
    }

    private func makeMainColumn() -> NSView {
        let view = panel()
        let header = NSView()
        header.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(header)
        let titleStack = NSStackView(views: [headerProject, headerModel])
        titleStack.orientation = .vertical
        titleStack.alignment = .width
        titleStack.spacing = 3
        titleStack.translatesAutoresizingMaskIntoConstraints = false
        titleStack.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        titleStack.setContentHuggingPriority(.defaultLow, for: .horizontal)
        headerProject.maximumNumberOfLines = 1
        headerProject.cell?.wraps = false
        headerProject.cell?.isScrollable = false
        headerProject.cell?.usesSingleLineMode = true
        headerProject.lineBreakMode = .byTruncatingTail
        headerProject.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        headerModel.maximumNumberOfLines = 1
        headerModel.cell?.wraps = false
        headerModel.cell?.isScrollable = false
        headerModel.cell?.usesSingleLineMode = true
        headerModel.lineBreakMode = .byTruncatingTail
        headerModel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        header.addSubview(titleStack)
        headerProject.widthAnchor.constraint(equalTo: titleStack.widthAnchor).isActive = true
        headerModel.widthAnchor.constraint(equalTo: titleStack.widthAnchor).isActive = true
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
            titleStack.leadingAnchor.constraint(equalTo: header.leadingAnchor),
            titleStack.centerYAnchor.constraint(equalTo: header.centerYAnchor),
            titleStack.trailingAnchor.constraint(equalTo: headerActions.leadingAnchor, constant: -20),
            headerActions.trailingAnchor.constraint(equalTo: header.trailingAnchor),
            headerActions.centerYAnchor.constraint(equalTo: header.centerYAnchor)
        ])

        chatScroll.hasVerticalScroller = true
        chatScroll.drawsBackground = false
        chatScroll.translatesAutoresizingMaskIntoConstraints = false
        let document = NSView()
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
        inputBox.fillColor = NSColor(calibratedWhite: 0.10, alpha: 1)
        inputBox.cornerRadius = 12
        inputBox.onDropFiles = { [weak self] urls in self?.addAttachments(urls) }
        inputBox.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(inputBox)

        pendingDirectionBar.titlePosition = .noTitle
        pendingDirectionBar.boxType = .custom
        pendingDirectionBar.borderType = .lineBorder
        pendingDirectionBar.borderColor = NSColor(calibratedWhite: 0.25, alpha: 1)
        pendingDirectionBar.fillColor = NSColor(calibratedWhite: 0.12, alpha: 1)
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

        modelPopup.addItems(withTitles: availableModels.map(\.title))
        for (index, model) in availableModels.enumerated() { modelPopup.item(at: index)?.representedObject = model.id }
        modelPopup.target = self
        modelPopup.action = #selector(modelChanged(_:))
        modelPopup.bezelStyle = .rounded
        modelPopup.controlSize = .regular
        modelPopup.font = .systemFont(ofSize: 12, weight: .medium)
        modelPopup.imagePosition = .imageLeading
        for item in modelPopup.itemArray {
            item.image = NSImage(systemSymbolName: "cpu", accessibilityDescription: nil)
        }
        modelPopup.toolTip = "选择下一轮使用的模型"
        modelPopup.translatesAutoresizingMaskIntoConstraints = false
        inputBox.contentView!.addSubview(modelPopup)
        reasoningPopup.addItems(withTitles: reasoningEffortOptions.map(\.title))
        reasoningPopup.target = self
        reasoningPopup.action = #selector(reasoningEffortChanged(_:))
        reasoningPopup.bezelStyle = .rounded
        reasoningPopup.controlSize = .regular
        reasoningPopup.font = .systemFont(ofSize: 12, weight: .medium)
        reasoningPopup.imagePosition = .imageLeading
        reasoningPopup.itemArray.forEach { $0.image = NSImage(systemSymbolName: "brain", accessibilityDescription: nil) }
        reasoningPopup.toolTip = "选择下一轮的推理程度"
        reasoningPopup.translatesAutoresizingMaskIntoConstraints = false
        inputBox.contentView!.addSubview(reasoningPopup)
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
            pendingDirectionBar.bottomAnchor.constraint(equalTo: inputBox.topAnchor, constant: -8),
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
            reasoningPopup.trailingAnchor.constraint(equalTo: sendButton.leadingAnchor, constant: -8),
            reasoningPopup.centerYAnchor.constraint(equalTo: addButton.centerYAnchor),
            reasoningPopup.widthAnchor.constraint(equalToConstant: 68),
            reasoningPopup.heightAnchor.constraint(equalToConstant: 32),
            modelPopup.trailingAnchor.constraint(equalTo: reasoningPopup.leadingAnchor, constant: -7),
            modelPopup.centerYAnchor.constraint(equalTo: addButton.centerYAnchor),
            modelPopup.widthAnchor.constraint(equalToConstant: 174),
            modelPopup.heightAnchor.constraint(equalToConstant: 32),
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

    private func makeInspector() -> NSView {
        let view = panel()
        let title = RoundedLabel("本轮工作", color: .labelColor, size: 15, weight: .semibold)
        let separator = NSBox()
        separator.boxType = .separator
        let activityTitle = RoundedLabel("执行记录", color: .secondaryLabelColor, size: 11, weight: .medium)
        let status = statusLabel
        let stack = NSStackView(views: [title, inspectorModel, spacer(12), separator, spacer(8), activityTitle, status])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 7
        stack.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(stack)

        activityScroll.hasVerticalScroller = true
        activityScroll.drawsBackground = false
        activityScroll.translatesAutoresizingMaskIntoConstraints = false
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
        return view
    }

    private func panel() -> NSView {
        let view = NSView()
        view.wantsLayer = true
        view.layer?.backgroundColor = NSColor(calibratedWhite: 0.075, alpha: 1).cgColor
        return view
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

    @objc private func modelChanged(_ sender: NSPopUpButton) {
        guard sender.indexOfSelectedItem >= 0 else { return }
        selectedModel = sender.selectedItem?.representedObject as? String ?? availableModels[sender.indexOfSelectedItem].id
        UserDefaults.standard.set(selectedModel, forKey: "selectedModel")
        client.selectModel(selectedModel)
        updateModelLabels()
        appendActivity("已切换模型", detail: "下一轮使用 \(selectedModel)", error: false)
    }

    @objc private func reasoningEffortChanged(_ sender: NSPopUpButton) {
        guard sender.indexOfSelectedItem >= 0 else { return }
        selectedReasoningEffort = reasoningEffortOptions[sender.indexOfSelectedItem].id
        UserDefaults.standard.set(selectedReasoningEffort, forKey: "reasoningEffort")
        client.selectReasoningEffort(selectedReasoningEffort)
        appendActivity("已切换推理程度", detail: "\(reasoningEffortOptions[sender.indexOfSelectedItem].title) · 下一轮生效", error: false)
    }

    private func updateModelLabels() {
        headerModel.stringValue = "模型：\(selectedModel)"
        inspectorModel.stringValue = "\(selectedModel)\nResponses API · 官方 App Server"
    }

    private func setHeaderTitle(_ title: String) {
        headerProject.stringValue = title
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

    private func queuePendingDirection(items: [JSON], displayText: String, imageURLs: [URL]) {
        pendingDirections.append(PendingDirection(items: items, displayText: displayText, imageURLs: imageURLs))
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
        messagesStack.arrangedSubviews.forEach { messagesStack.removeArrangedSubview($0); $0.removeFromSuperview() }
        latestUserBubble = nil
        deferredHistoryEntries.removeAll()
        olderMessagesButton = nil
        isShowingWelcome = true
        let title = RoundedLabel("和筑手一起完成任务", color: .labelColor, size: 25, weight: .semibold)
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
        let savedModel = UserDefaults.standard.string(forKey: "selectedModel") ?? "glm-5.3-flash"
        selectedModel = !savedModel.isEmpty && !savedModel.contains(where: { $0.isWhitespace }) ? savedModel : "glm-5.3-flash"
        if let index = availableModels.firstIndex(where: { $0.id == selectedModel }) {
            modelPopup.selectItem(at: index)
        } else {
            modelPopup.addItem(withTitle: selectedModel)
            modelPopup.lastItem?.representedObject = selectedModel
            modelPopup.select(modelPopup.lastItem)
        }
        let savedEffort = UserDefaults.standard.string(forKey: "reasoningEffort") ?? defaultReasoningEffort
        selectedReasoningEffort = reasoningEffortOptions.contains(where: { $0.id == savedEffort }) ? savedEffort : defaultReasoningEffort
        if let index = reasoningEffortOptions.firstIndex(where: { $0.id == selectedReasoningEffort }) {
            reasoningPopup.selectItem(at: index)
        }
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
        showHistoryLoading(title: sender.title.trimmingCharacters(in: .whitespaces))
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
        projectLabel.stringValue = name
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
        projectLabel.stringValue = "未选择项目"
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
        if let item = modelPopup.itemArray.first(where: { $0.representedObject as? String == model }) {
            modelPopup.select(item)
        } else {
            modelPopup.addItem(withTitle: model)
            modelPopup.lastItem?.representedObject = model
            modelPopup.select(modelPopup.lastItem)
        }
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
        let shouldFollow = isChatNearBottom()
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
        stabilizeMainWindowFrame()
    }

    private func makeMessageRow(role: String, text: String, retryEnabled: Bool = false) -> NSStackView {
        let row = NSStackView()
        row.orientation = .vertical
        row.alignment = role == "你" ? .trailing : .leading
        row.spacing = 5
        let name = RoundedLabel(role == "你" ? "你" : "Agent", color: role == "你" ? .systemBlue : .systemGreen, size: 12, weight: .medium)
        let bubble = MessageBubble(role: role, text: text)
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
                self.renderHistory(self.historyEntries(from: thread))
                self.appendMessage(role: "你", text: text)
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
        deferredHistoryEntries = Array(entries[..<visibleStart])
        if !deferredHistoryEntries.isEmpty { insertOlderMessagesButton(at: 0) }
        for index in visibleStart..<entries.count {
            insertHistoryEntry(entries[index],
                               at: messagesStack.arrangedSubviews.count,
                               retryEnabled: index == latestUserIndex)
        }

        if entries.isEmpty { showWelcome() }
        DispatchQueue.main.async { [weak self] in self?.scrollChatToBottom(force: true) }
        stabilizeMainWindowFrame()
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
            guard NSImage(contentsOf: url) != nil else {
                let row = ActivityRow(title: "图片文件已失效", detail: url.path, error: false)
                messagesStack.insertArrangedSubview(row, at: index)
                row.widthAnchor.constraint(equalTo: messagesStack.widthAnchor).isActive = true
                return
            }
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
            self.imagePreviewController.present(url, from: self.window)
        }
        return image
    }

    private func makeImageActivityRow(_ url: URL) -> ActivityRow {
        let row = ActivityRow(title: "已查看图片", detail: nil, error: false, imageURL: archivedImageURL(url))
        row.onViewImage = { [weak self] url in
            guard let self else { return }
            self.imagePreviewController.present(url, from: self.window)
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
            return .message(role: bubble.role, text: bubble.label.stringValue)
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
        let hasOlderButton = olderMessagesButton != nil
        var remaining = messagesStack.arrangedSubviews.count - (hasOlderButton ? 1 : 0)
        guard remaining > maximumVisibleConversationEntries else { return }

        while remaining > maximumVisibleConversationEntries {
            let firstIndex = olderMessagesButton == nil ? 0 : 1
            guard firstIndex < messagesStack.arrangedSubviews.count else { break }
            let view = messagesStack.arrangedSubviews[firstIndex]
            // Keep live questions reachable even when other tools keep adding output.
            if (view as? UserQuestionCard)?.isPending == true { break }
            removeConversationView(view)
            remaining -= 1
        }

        if !deferredHistoryEntries.isEmpty {
            if olderMessagesButton == nil { insertOlderMessagesButton(at: 0) }
            else { updateOlderMessagesButton() }
        }
    }

    private func removeConversationView(_ view: NSView) {
        if let entry = historyEntry(from: view) {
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
        if let activity = view as? ActivityRow, activeConversationActivityRow === activity {
            activity.setMarqueeActive(false)
            activeConversationActivityRow = nil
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
    #endif

    @objc private func loadOlderMessages() {
        guard !deferredHistoryEntries.isEmpty else { return }
        chatScroll.layoutSubtreeIfNeeded()
        let oldHeight = chatScroll.documentView?.fittingSize.height ?? 0
        let oldOrigin = chatScroll.contentView.bounds.origin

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
        for entry in batch {
            insertHistoryEntry(entry, at: insertionIndex)
            insertionIndex += 1
        }
        updateOlderMessagesButton()

        chatScroll.documentView?.layoutSubtreeIfNeeded()
        let newHeight = chatScroll.documentView?.fittingSize.height ?? oldHeight
        chatScroll.contentView.scroll(to: NSPoint(x: oldOrigin.x, y: oldOrigin.y + max(0, newHeight - oldHeight)))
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
        stabilizeMainWindowFrame()
    }

    private func stabilizeMainWindowFrame() {
        guard let window,
              window.isVisible,
              !window.isMiniaturized else { return }

        let applyFrame = { [weak self, weak window] in
            guard let self, let window,
                  let screen = window.screen ?? NSScreen.main,
                  !window.isMiniaturized else { return }
            let visibleFrame = screen.visibleFrame
            self.window?.contentView?.layoutSubtreeIfNeeded()
            window.minSize = NSSize(width: max(window.minSize.width, visibleFrame.width),
                                    height: max(window.minSize.height, visibleFrame.height))
            if window.frame != visibleFrame {
                window.setFrame(visibleFrame, display: true, animate: false)
            }
        }

        applyFrame()
        for delay in [0.05, 0.15, 0.35] {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: applyFrame)
        }
    }

    private func appendActivity(_ title: String, detail: String?, error: Bool) {
        let row = (!error ? viewedImageURL(title: title, detail: detail) : nil).map(makeImageActivityRow)
            ?? ActivityRow(title: title, detail: detail, error: error)
        // The inspector is a reverse-chronological feed: new work stays visible
        // at the top without forcing the scroll view to move after every event.
        activitiesStack.insertArrangedSubview(row, at: 0)
        row.widthAnchor.constraint(equalTo: activitiesStack.widthAnchor).isActive = true
        activeActivityRow?.setMarqueeActive(false)
        activeActivityRow = nil
        if isBusy && !error {
            activeActivityRow = row
            DispatchQueue.main.async { [weak self, weak row] in
                guard let self, let row,
                      self.isBusy,
                      self.activeActivityRow === row else { return }
                row.setMarqueeActive(true)
            }
        }
        while activitiesStack.arrangedSubviews.count > 80 {
            let oldest = activitiesStack.arrangedSubviews[activitiesStack.arrangedSubviews.count - 1]
            activitiesStack.removeArrangedSubview(oldest)
            oldest.removeFromSuperview()
        }
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.activityScroll.documentView?.layoutSubtreeIfNeeded()
            self.activityScroll.contentView.scroll(to: .zero)
            self.activityScroll.reflectScrolledClipView(self.activityScroll.contentView)
        }
    }

    private func appendConversationActivity(_ title: String, detail: String?, error: Bool) {
        currentAssistantBubble?.finishAssistantText()
        let summary = detail?.split(whereSeparator: \.isNewline).first.map(String.init)
        let imageURL = !error ? viewedImageURL(title: title, detail: detail) : nil
        let row = imageURL.map(makeImageActivityRow)
            ?? ActivityRow(title: title, detail: summary, error: error, expandable: false)
        appendConversationView(row)
        row.widthAnchor.constraint(equalTo: messagesStack.widthAnchor).isActive = true
        activeConversationActivityRow?.setMarqueeActive(false)
        activeConversationActivityRow = nil
        if isBusy && !error {
            activeConversationActivityRow = row
            DispatchQueue.main.async { [weak self, weak row] in
                guard let self, let row,
                      self.isBusy,
                      self.activeConversationActivityRow === row else { return }
                row.setMarqueeActive(true)
            }
        }
        // A tool/status event separates the next assistant response into its own bubble.
        currentAssistantBubble = nil
        scrollChatToBottom()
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
        chatScroll.layoutSubtreeIfNeeded()
        chatScroll.documentView?.layoutSubtreeIfNeeded()
        let documentHeight = chatScroll.documentView?.fittingSize.height
            ?? chatScroll.documentView?.frame.height
            ?? 0
        let viewportHeight = chatScroll.contentView.bounds.height
        chatScroll.contentView.scroll(to: NSPoint(x: 0, y: max(0, documentHeight - viewportHeight)))
        chatScroll.reflectScrolledClipView(chatScroll.contentView)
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
        stabilizeMainWindowFrame()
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
        if message == "正在结束任务" { stopActivityMarquee() }
    }

    #if CONNECTION_TESTS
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
    }

    func testImagePreviewUI(fileURL: URL) {
        appServerDidReceiveActivity("查看图片", detail: fileURL.path, isError: false)
        let liveRow = messagesStack.arrangedSubviews.last as! ActivityRow
        precondition(liveRow.imageURL == archivedImageURL(fileURL.standardizedFileURL))
        precondition((activitiesStack.arrangedSubviews.first as? ActivityRow)?.imageURL == liveRow.imageURL)
        liveRow.testClickImage()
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
        precondition(imagePreviewController.hasImage)
        imagePreviewController.dismiss()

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
        precondition(preview.isVisible && !imagePreviewController.hasImage)
        imagePreviewController.dismiss()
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
            if let root = content.subviews.first as? NSSplitView {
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
                for control in [addButton, permissionPopup, modelPopup, sendButton, stopButton] {
                    precondition(!inputRect.intersects(control.convert(control.bounds, to: content)))
                }
                let permissionRect = permissionPopup.convert(permissionPopup.bounds, to: content)
                let modelRect = modelPopup.convert(modelPopup.bounds, to: content)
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

    func appServerDidReceiveAgentDelta(_ delta: String) {
        markTurnAsResponding()
        stopActivityMarquee()
        let shouldFollow = isChatNearBottom()
        if let currentAssistantBubble {
            currentAssistantBubble.appendAssistantText(delta)
        } else {
            appendMessage(role: "Agent", text: delta)
        }
        scrollChatToBottom(force: shouldFollow)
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
        appendActivity(title, detail: detail, error: isError)
        if shouldShowActivityInConversation(title) {
            appendConversationActivity(title, detail: detail, error: isError)
        } else {
            activeConversationActivityRow?.setMarqueeActive(false)
            activeConversationActivityRow = nil
        }
    }

    func appServerDidUpdateCommand(itemID: String, command: String, output: String, completed: Bool) {
        var detail = "$ " + command
        if !output.isEmpty { detail += "\n\n执行输出：\n" + output }
        if completed { detail += "\n\n命令已结束" }
        let row: ActivityRow
        if let existing = commandActivityRows[itemID] {
            row = existing
            row.updateDetail(detail)
        } else {
            row = ActivityRow(title: "执行命令", detail: detail, error: false, expandable: true)
            commandActivityRows[itemID] = row
            activitiesStack.insertArrangedSubview(row, at: 0)
            row.widthAnchor.constraint(equalTo: activitiesStack.widthAnchor).isActive = true
            while activitiesStack.arrangedSubviews.count > 80 {
                let oldest = activitiesStack.arrangedSubviews.last!
                activitiesStack.removeArrangedSubview(oldest)
                oldest.removeFromSuperview()
                if let staleID = commandActivityRows.first(where: { $0.value === oldest })?.key {
                    commandActivityRows.removeValue(forKey: staleID)
                }
            }
            appendConversationActivity("执行命令", detail: command, error: false)
        }
        activeActivityRow?.setMarqueeActive(false)
        activeActivityRow = nil
        if isBusy && !completed {
            activeActivityRow = row
            DispatchQueue.main.async { [weak self, weak row] in
                guard let self, let row, self.isBusy, self.activeActivityRow === row else { return }
                row.setMarqueeActive(true)
            }
        } else {
            row.setMarqueeActive(false)
        }
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.activityScroll.documentView?.layoutSubtreeIfNeeded()
            self.activityScroll.contentView.scroll(to: .zero)
            self.activityScroll.reflectScrolledClipView(self.activityScroll.contentView)
        }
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
        let appMenu = NSMenu(title: "筑手")
        appItem.submenu = appMenu
        appMenu.addItem(withTitle: "关于筑手", action: Selector(("orderFrontStandardAboutPanel:")), keyEquivalent: "")
        appMenu.addItem(NSMenuItem.separator())
        appMenu.addItem(withTitle: "隐藏筑手", action: Selector(("hide:")), keyEquivalent: "h")
        appMenu.addItem(withTitle: "隐藏其他", action: Selector(("hideOtherApplications:")), keyEquivalent: "h").keyEquivalentModifierMask = [.command, .option]
        appMenu.addItem(withTitle: "全部显示", action: Selector(("unhideAllApplications:")), keyEquivalent: "")
        appMenu.addItem(NSMenuItem.separator())
        appMenu.addItem(withTitle: "退出筑手", action: Selector(("terminate:")), keyEquivalent: "q")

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
            activeWindowController?.conversationView.isHidden = true
            next.isHidden = false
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
            host.title = "筑手"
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
