import AppKit
import Foundation

private final class Recorder: AppServerClientDelegate {
    var completions: [String] = []
    var connections: [String] = []
    var events: [String] = []
    var text = ""
    var streamEvents: [String] = []
    var commandEvents: [(String, Bool)] = []
    var requests: [(String, JSON)] = []
    func appServerDidStart() {}
    func appServerDidStop(_ reason: String) {}
    func appServerDidCreateThread(_ threadID: String) {}
    func appServerDidUpdateHistory(_ threads: [JSON]) {}
    func appServerDidResumeThread(_ threadID: String, thread: JSON) {}
    func appServerDidDeleteThread(_ threadID: String, error: String?) {}
    func appServerDidBeginTurn() {}
    func appServerDidCompleteTurn(_ status: String) { completions.append(status) }
    func appServerDidUpdateConnection(_ message: String) { connections.append(message) }
    func appServerDidStartAgentMessage() { streamEvents.append("agent-start") }
    func appServerDidReceiveAgentDelta(_ delta: String) {
        text += delta
        streamEvents.append("agent:\(delta)")
    }
    func appServerDidReceiveReasoningSummary(_ delta: String) { streamEvents.append("reasoning:\(delta)") }
    func appServerDidReceiveActivity(_ title: String, detail: String?, isError: Bool) { events.append(title) }
    func appServerDidUpdateCommand(itemID: String, command: String, output: String, completed: Bool) {
        commandEvents.append((output, completed))
    }
    func appServerDidGenerateImage(_ url: URL) {}
    func appServerDidReceiveServerRequest(id: Any, method: String, params: JSON) { requests.append((method, params)) }
}

private func drain() { RunLoop.main.run(until: Date().addingTimeInterval(0.02)) }
private func failure(_ retry: Bool, turn: String = "turn-a", thread: String = "thread-a") -> JSON {
    ["threadId": thread, "turnId": turn, "willRetry": retry,
     "error": ["message": "Reconnecting...", "additionalDetails": "stream disconnected before completion",
               "codexErrorInfo": ["responseStreamDisconnected": ["httpStatusCode": NSNull()]]]]
}

func runConnectionTests() {
    if ProcessInfo.processInfo.environment["ZHUSHOU_IMAGE_LIVE_TEST"] != nil { runImageGenerationLiveTests(); return }
    var passed = 0
    func check(_ name: String, _ body: (AppServerClient, Recorder) -> Void) {
        let client = AppServerClient()
        let recorder = Recorder()
        client.delegate = recorder
        body(client, recorder)
        client.stop()
        drain()
        passed += 1
        print("PASS \(name)")
    }
    let settingsDirectory = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
        .appendingPathComponent("筑水配置测试-\(UUID().uuidString)", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: settingsDirectory) }
    let settingsStore = LocalAPISettingsStore(directory: settingsDirectory)
    let contextStore = ContextWindowSettingsStore(directory: settingsDirectory)
    let defaultContext = try! contextStore.read(for: "glm-5.3-flash")
    precondition(defaultContext == .defaults)
    let contextPath = settingsDirectory.appendingPathComponent("context-settings.json")
    try! Data(#"{"model_context_window":65536,"model_auto_compact_token_limit":60000}"#.utf8)
        .write(to: contextPath, options: .atomic)
    let customContext = try! contextStore.read(for: "gpt-6.1-sol")
    precondition(customContext.modelContextWindow == 65536 && customContext.modelAutoCompactTokenLimit == 60000)
    try! Data(#"{"model_context_window":65536,"model_auto_compact_token_limit":65536}"#.utf8)
        .write(to: contextPath, options: .atomic)
    do {
        _ = try contextStore.read(for: "gpt-6.1-sol")
        preconditionFailure("invalid compact threshold must be rejected")
    } catch { }
    try! Data(#"{"model_context_window":65536,"model_auto_compact_token_limit":60000,"model_context_limits":{"gpt-6.1-sol":32768}}"#.utf8)
        .write(to: contextPath, options: .atomic)
    do {
        _ = try contextStore.read(for: "gpt-6.1-sol")
        preconditionFailure("model-specific context limit must be enforced")
    } catch { }
    print("PASS dynamic per-user context configuration, validation and model-specific limits")
    precondition(settingsStore.save(apiOrigin: "https://toapis.cn", apiKey: "local-test-key"))
    precondition(settingsStore.read()?.apiOrigin == "https://toapis.cn")
    precondition(settingsStore.read()?.apiKey == "local-test-key")
    let mode = try! FileManager.default.attributesOfItem(atPath: settingsDirectory.appendingPathComponent("api-settings.plist").path)[.posixPermissions] as! NSNumber
    precondition(mode.intValue & 0o777 == 0o600)
    print("PASS local API settings persist without Keychain access")
    check("five visible retries, bounded cancellation, one completion") { c, r in
        c.testBegin()
        for _ in 1...5 { c.testNotify("error", failure(true)) }
        drain()
        precondition(r.connections == (1...5).map { "重新连接 \($0)/5" })
        precondition(c.testState.busy && r.completions.isEmpty)
        c.testNotify("error", failure(true))
        precondition(c.testState.stopping == "failed")
        c.testNotify("turn/completed", ["threadId": "thread-a", "turn": ["id": "turn-a", "status": "interrupted"]])
        c.testNotify("error", failure(true))
        drain()
        precondition(r.completions == ["failed"] && !c.testState.busy)
        precondition(!r.connections.contains("重新连接 6/5"))
    }
    check("terminal error unlocks UI even without turn/completed") { c, r in
        c.testBegin()
        c.testNotify("error", failure(true))
        c.testNotify("error", failure(false))
        c.testNotify("turn/completed", ["turn": ["id": "turn-a", "status": "failed"]])
        drain()
        precondition(r.completions == ["failed"] && !c.testState.hasWatchdog)
    }
    check("model recovery resets consecutive retry count") { c, r in
        c.testBegin()
        c.testNotify("error", failure(true))
        c.testNotify("item/agentMessage/delta", ["turnId": "turn-a", "delta": "继续"])
        c.testNotify("error", failure(true))
        drain()
        precondition(r.connections == ["重新连接 1/5", "执行中", "重新连接 1/5"])
        precondition(c.testState.retries == 1 && r.events.contains("连接已恢复"))
    }
    check("streaming deltas are batched in order and flushed before completion") { c, r in
        c.testBegin()
        c.testNotify("item/agentMessage/delta", ["threadId": "thread-a", "turnId": "turn-a", "delta": "先"])
        c.testNotify("item/agentMessage/delta", ["threadId": "thread-a", "turnId": "turn-a", "delta": "回答"])
        c.testNotify("item/started", ["threadId": "thread-a", "turnId": "turn-a", "item": ["id": "next", "type": "agentMessage"]])
        c.testNotify("item/reasoning/summaryTextDelta", ["threadId": "thread-a", "turnId": "turn-a", "delta": "摘要"])
        c.testNotify("item/agentMessage/delta", ["threadId": "thread-a", "turnId": "turn-a", "delta": "完成"])
        precondition(r.streamEvents.isEmpty)
        c.testNotify("turn/completed", ["threadId": "thread-a", "turn": ["id": "turn-a", "status": "completed"]])
        drain()
        precondition(r.text == "先回答完成")
        precondition(r.streamEvents == ["agent:先回答", "agent-start", "reasoning:摘要", "agent:完成"])
        precondition(!r.events.contains("agentMessage"))
        precondition(r.completions == ["completed"])
    }
    check("turn/start RPC failure cannot leave busy state") { c, r in
        c.testBegin(nil)
        c.testStartRejected()
        drain()
        precondition(r.completions == ["failed"] && !c.testState.busy)
    }
    check("first-turn retry receives thread/rollback completion") { c, _ in
        var succeeded = false
        c.testRollbackLastTurn { result in
            if case .success = result { succeeded = true }
        }
        precondition(c.testHasThreadMutationWatchdog)
        c.testCompleteRollback()
        precondition(succeeded && !c.testHasThreadMutationWatchdog)
    }
    check("unresponsive retry rollback releases its pending UI operation") { c, _ in
        var failed = false
        c.testRollbackLastTurn { result in
            if case .failure = result { failed = true }
        }
        c.testFireThreadMutationWatchdog()
        precondition(failed && !c.testHasThreadMutationWatchdog)
        c.testCompleteRollback()
        precondition(failed)
    }
    check("retry revert completion also releases its pending UI operation") { c, _ in
        var succeeded = false
        c.testSetLastCompletedTurn("turn-a")
        c.testRollbackLastTurn { result in
            if case .success = result { succeeded = true }
        }
        precondition(c.testHasThreadMutationWatchdog)
        c.testCompleteRevert()
        precondition(succeeded && !c.testHasThreadMutationWatchdog)
    }
    check("partial UTF-8 pipe reads preserve messages and terminal error") { c, r in
        c.testBegin()
        let records: [JSON] = [
            ["method": "item/agentMessage/delta", "params": ["turnId": "turn-a", "delta": "中文回复"]],
            ["method": "error", "params": failure(false)]
        ]
        for record in records {
            var data = try! JSONSerialization.data(withJSONObject: record)
            data.append(10)
            for byte in data { c.testConsume(Data([byte])) }
        }
        drain()
        precondition(r.text == "中文回复" && r.completions == ["failed"])
    }
    check("command output batches updates and delivers the exact final text") { c, r in
        c.testBegin()
        let item: JSON = ["type": "commandExecution", "id": "command-a", "command": "inspect"]
        c.testNotify("item/started", ["item": item])
        for _ in 0..<15 {
            c.testNotify("item/commandExecution/outputDelta", ["itemId": "command-a", "delta": "图纸\n"])
        }
        RunLoop.main.run(until: Date().addingTimeInterval(0.08))
        let partial = String(repeating: "图纸\n", count: 15)
        precondition(r.commandEvents.count == 2 && r.commandEvents.last?.0 == partial)
        c.testNotify("item/commandExecution/outputDelta", ["itemId": "command-a", "delta": "完成"])
        c.testNotify("item/completed", ["item": item])
        RunLoop.main.run(until: Date().addingTimeInterval(0.08))
        precondition(r.commandEvents.count == 3 && r.commandEvents.last?.0 == partial + "完成"
                     && r.commandEvents.last?.1 == true)
    }
    check("native attempt number remains accurate after partial progress") { c, r in
        c.testBegin()
        c.testNotify("error", failure(true))
        c.testNotify("item/agentMessage/delta", ["turnId": "turn-a", "delta": "部分输出"])
        var params = failure(true)
        params["error"] = ["message": "Reconnecting... 3/5", "additionalDetails": "stream lost"]
        c.testNotify("error", params)
        drain()
        precondition(r.connections.last == "重新连接 3/5")
    }
    check("silent connection and unresponsive cancellation are bounded") { c, r in
        c.testBegin()
        c.testFireWatchdog()
        precondition(c.testState.stopping == "failed")
        c.testFireWatchdog()
        drain()
        precondition(!c.testState.busy && !c.testState.hasWatchdog && r.completions == ["failed"])
    }
    check("long running commands are not model network timeouts") { c, _ in
        c.testBegin()
        c.testNotify("item/started", ["turnId": "turn-a", "item": ["type": "commandExecution", "id": "cmd-1"]])
        precondition(!c.testState.hasWatchdog)
        c.testFireWatchdog()
        precondition(c.testState.busy && c.testState.stopping == nil)
        c.testNotify("item/completed", ["turnId": "turn-a", "item": ["type": "commandExecution", "id": "cmd-1"]])
        precondition(c.testState.hasWatchdog)
    }
    check("stop during reconnect discards further retry events") { c, r in
        c.testBegin()
        c.testNotify("error", failure(true))
        c.interruptTurn()
        drain()
        precondition(r.completions == ["interrupted"] && !c.testState.busy)
        c.testNotify("error", failure(true))
        c.testNotify("turn/completed", ["turn": ["id": "turn-a", "status": "interrupted"]])
        drain()
        precondition(r.completions == ["interrupted"])
        precondition(!r.connections.contains("重新连接 2/5"))
    }
    check("stop before turn id is known is immediate") { c, r in
        c.testBegin(nil)
        c.interruptTurn()
        drain()
        precondition(r.completions == ["interrupted"] && !c.testState.busy)
        c.testNotify("turn/started", ["turn": ["id": "late-turn"]])
        c.testNotify("turn/completed", ["turn": ["id": "late-turn", "status": "completed"]])
        drain()
        precondition(r.completions == ["interrupted"])
    }
    check("old turn and foreign thread cannot end or revive current task") { c, r in
        c.testBegin()
        c.testNotify("error", failure(false))
        c.testBegin("turn-b")
        c.testNotify("error", failure(true))
        c.testNotify("error", failure(false, turn: "turn-b", thread: "foreign"))
        c.testNotify("turn/completed", ["turn": ["id": "turn-a", "status": "completed"]])
        drain()
        precondition(c.testState.busy && c.testState.retries == 0 && r.completions == ["failed"])
    }
    check("warnings are nonterminal") { c, r in
        c.testBegin()
        c.testNotify("warning", ["message": "Model metadata not found"])
        drain()
        precondition(c.testState.busy && r.completions.isEmpty)
    }
    check("invalid credentials stop without pointless reconnects") { c, r in
        c.testBegin()
        var params = failure(true)
        params["error"] = ["message": "Reconnecting... 1/5",
                           "codexErrorInfo": ["responseStreamDisconnected": ["httpStatusCode": 401]]]
        c.testNotify("error", params)
        precondition(c.testState.stopping == "failed")
        c.testNotify("turn/completed", ["turn": ["id": "turn-a", "status": "interrupted"]])
        drain()
        precondition(r.completions == ["failed"] && !r.connections.contains("重新连接 1/5"))
    }
    check("native pre-sampling compaction is reported inside the active turn") { c, r in
        c.testBegin()
        c.testNotify("item/started", ["threadId": "thread-a", "turnId": "turn-a", "item": ["type": "contextCompaction", "id": "compact-1"]])
        c.testNotify("item/completed", ["threadId": "thread-a", "turnId": "turn-a", "item": ["type": "contextCompaction", "id": "compact-1"]])
        drain()
        precondition(r.events.contains("正在压缩上下文"))
        precondition(r.events.contains("上下文压缩完成"))
        precondition(c.testState.busy)
    }
    check("native imageView events expose the localized image activity") { c, r in
        c.testBegin()
        c.testNotify("item/started", ["threadId": "thread-a", "turnId": "turn-a",
                                     "item": ["type": "imageView", "id": "img-1", "path": "/tmp/建模 截图.png"]])
        drain()
        precondition(r.events.contains("查看图片"))
    }
    check("native multi-question replies, resolved cleanup and late submit protection") { c, r in
        c.testBegin()
        let questions: [JSON] = [["id": "style", "question": "沟通方式？"], ["id": "scope", "question": "范围？"]]
        c.testReceive(["id": 701, "method": "item/tool/requestUserInput", "params": ["threadId": "thread-a", "turnId": "turn-a", "questions": questions]])
        drain()
        precondition(r.requests.last?.0 == "local/userQuestions" && !c.testState.hasWatchdog)
        c.respondToUserInput(701, answers: ["style": ["answers": ["简短直接"]], "scope": ["answers": ["当前项目"]]])
        precondition((c.testResponses.last?["result"] as? JSON)?["answers"] is JSON)
        let count = c.testResponses.count
        c.respondToUserInput(701, answers: [:])
        precondition(c.testResponses.count == count)
        c.testReceive(["id": 702, "method": "item/tool/requestUserInput", "params": ["questions": questions]])
        c.testNotify("serverRequest/resolved", ["requestId": 702])
        c.respondToUserInput(702, answers: [:])
        precondition(c.testResponses.count == count)
    }
    check("dynamic questions return tool output and reject invalid or stale requests") { c, r in
        c.testBegin()
        let args: JSON = ["questions": [["id": "style", "question": "沟通方式？"]]]
        c.testReceive(["id": 703, "method": "item/tool/call", "params": ["tool": "ask_user", "arguments": String(data: try! JSONSerialization.data(withJSONObject: args), encoding: .utf8)!]])
        drain()
        precondition(r.requests.last?.0 == "local/userQuestions")
        c.respondToUserInput(703, answers: ["style": ["answers": [] as [String]]])
        precondition((c.testResponses.last?["result"] as? JSON)?["success"] as? Bool == true)
        c.testReceive(["id": 704, "method": "item/tool/call", "params": ["tool": "ask_user", "arguments": ["questions": []]]])
        precondition((c.testResponses.last?["result"] as? JSON)?["success"] as? Bool == false)
        c.testReceive(["id": 705, "method": "item/tool/requestUserInput", "params": args])
        c.testNotify("turn/completed", ["turn": ["id": "turn-a", "status": "interrupted"]])
        let count = c.testResponses.count
        c.respondToUserInput(705, answers: [:])
        precondition(c.testResponses.count == count)
    }
    _ = NSApplication.shared
    NSApp.appearance = NSAppearance(named: .darkAqua)
    let questionWindow = MainWindowController()
    questionWindow.testUserQuestionsUI()
    print("PASS independent radio selection across questions, freeform, skip and lifecycle cleanup")
    MainWindowController().testModelSelectorUI()
    print("PASS combined GPT-only model and effort menu, separate saved choices and custom model")
    MainWindowController().testDefaultModelMigration()
    print("PASS default GPT 6.1 model and migration from saved GLM selection")
    let window = MainWindowController()
    let parallelApp = AppDelegate()
    parallelApp.testParallelHistoryAndSwitching()
    print("PASS shared history hides empty tasks, reuses rows, coalesces visible refreshes and rejects deleted snapshots")
    window.testPauseResumeUI()
    drain()
    print("PASS pause/start resumes automatically once without user input and preserves queued work")
    MainWindowController().testImageEditQueue()
    print("PASS image edit deduplication across active and pending turns")
    window.testPendingQueueUI()
    print("PASS queued messages preserve order, scroll, delete independently and pause on interruption")
    window.testConnectionUI()
    drain()
    print("PASS retry label, stop/send buttons, completion and marquee cleanup")
    MainWindowController().testCommandHighlightsUI()
    print("PASS in-flight command highlights survive unrelated events and stop on completion or pause")
    for revert in [true, false] {
        MainWindowController().testRetryPreservesEarlierMessages(revert: revert)
    }
    print("PASS retry preserves scrollable and deferred history for empty revert and rollback responses")
    window.testRetryMessageUI()
    drain()
    print("PASS only the latest user message can be edited and retried")
    window.testRetryFailureRestoresUI()
    drain()
    print("PASS failed retry restores the composer and latest message controls")
    window.testSidebarSelectionAndActivitySizing()
    drain()
    print("PASS selected history highlight, stable activity height and compact welcome")
    precondition(processingTimeText(0) == "已处理 0秒")
    precondition(processingTimeText(65.9) == "已处理 1分钟 5秒")
    precondition(processingTimeText(3600) == "已处理 1小时 0分钟 0秒")
    precondition(processingTimeText(.nan) == "已处理 0秒")
    precondition(processingDuration(from: ["durationMs": 1250]) == 1.25)
    precondition(processingDuration(from: ["startedAt": 100, "completedAt": 165]) == 65)
    precondition(processingDuration(from: ["durationMs": NSNull()]) == nil)
    window.testProcessingTimeUI()
    print("PASS processing time updates, completes once, restores from history and clears on reset")
    let links = MessageBubble(role: "Agent", text: "[下载模型](<文件 目录/", workspace: URL(fileURLWithPath: "/tmp", isDirectory: true))
    links.testAppendAssistantDelta("模型.zip>) 和 [说明](https://example.org)")
    links.testFinishAssistantText()
    precondition(links.label.stringValue == "下载模型 和 说明")
    let linkedText = links.label.superview!.subviews.compactMap { $0 as? NSTextView }.first!
    let target = linkedText.textStorage!.attribute(.link, at: 0, effectiveRange: nil) as? URL
    precondition(target?.path == "/tmp/文件 目录/模型.zip")
    precondition(links.sourceText.contains("模型.zip>"))
    print("PASS streamed reply preserves source links and resolves file paths containing spaces")
    let tableText = "| 排名 | 报价 |\n| --- | ---: |\n| 1 | 100 |\n| 2 | 200 |\n完成。"
    let parsedTables = markdownTables(in: tableText)
    precondition(parsedTables.count == 1)
    precondition(parsedTables[0].header == ["排名", "报价"])
    precondition(parsedTables[0].rows == [["1", "100"], ["2", "200"]])
    precondition(markdownTables(in: "| 只有表头 |\n| --- |\n").isEmpty)
    precondition(markdownTables(in: "普通文本\n|a|b|\n|---|---|").isEmpty)
    let tableBubble = MessageBubble(role: "Agent", text: tableText)
    precondition(tableBubble.label.isHidden)
    let renderedTableViews = tableBubble.contentView!.subviews
        .flatMap { ($0 as? NSStackView)?.arrangedSubviews ?? [] }
        .compactMap { $0 as? MarkdownTableView }
    precondition(renderedTableViews.count == 1)
    precondition(renderedTableViews[0].intrinsicContentSize.height > 60)
    print("PASS markdown pipe tables parse and render as native table views")
    let fencedTable = "好的，示例：\n\n```markdown\n| 姓名 | 年龄 |\n| --- | --- |\n| 张三 | 28 |\n```\n\n渲染如下：\n\n| 姓名 | 城市 |\n| --- | --- |\n| 李四 | 上海 |\n"
    let strippedTable = markdownTableFenceStripped(fencedTable)
    precondition(!strippedTable.contains("```"))
    precondition(markdownTables(in: strippedTable).count == 2)
    precondition(markdownTableFenceStripped("```\nplain code\n```") == "```\nplain code\n```")
    let fencedBubble = MessageBubble(role: "Agent", text: fencedTable)
    precondition(fencedBubble.label.isHidden)
    let fencedTableViews = fencedBubble.contentView!.subviews
        .flatMap { ($0 as? NSStackView)?.arrangedSubviews ?? [] }
        .compactMap { $0 as? MarkdownTableView }
    precondition(fencedTableViews.count == 2)
    let menuURL = URL(fileURLWithPath: "/tmp/筑手菜单测试.png")
    let menuBubbleView = GeneratedImageView(fileURL: menuURL)
    precondition(menuBubbleView.testContextMenuTitles() == ["复制图片", "另存为…", "查看图片", "在访达中显示"])
    print("PASS fenced markdown tables render without stray fences and images expose context menus")
    let spacedAssistantBubble = MessageBubble(role: "Agent", text: "\n\n改配置，然后查任务状态\n\n")
    precondition(spacedAssistantBubble.label.stringValue == "改配置，然后查任务状态")
    precondition(spacedAssistantBubble.label.alignment == .left)
    let streamedAssistantBubble = MessageBubble(role: "Agent", text: "\n\n")
    streamedAssistantBubble.testAppendAssistantDelta("\n\n流式回答")
    streamedAssistantBubble.testAppendAssistantDelta("完成\n\n")
    streamedAssistantBubble.testFinishAssistantText()
    precondition(streamedAssistantBubble.label.stringValue == "流式回答完成")
    precondition(streamedAssistantBubble.label.alignment == .left)
    precondition(streamedAssistantBubble.fittingSize.height < 50)
    print("PASS assistant text stays left aligned for history and streaming and trims outer blank lines")
    window.testAppendTranscriptMessages(130)
    precondition(window.testVisibleTranscriptCount == 120 && window.testDeferredTranscriptCount == 10)
    window.testLoadOlderTranscript()
    precondition(window.testVisibleTranscriptCount == 130 && window.testDeferredTranscriptCount == 0)
    print("PASS live transcript stays bounded and older messages can be loaded")
    window.testLongSessionScrollAnchors()
    print("PASS transcript follows new content and preserves the reading position in both panes")
    let reasoningCard = ReasoningSummaryView(text: "点击整块卡片都能展开");
    reasoningCard.frame = NSRect(x: 10, y: 10, width: 400, height: 80)
    let hitTestHost = NSView(frame: NSRect(x: 0, y: 0, width: 500, height: 120))
    hitTestHost.addSubview(reasoningCard)
    for localPoint in [NSPoint(x: 4, y: 4), NSPoint(x: 200, y: 40), NSPoint(x: 396, y: 76)] {
        let pointInHost = reasoningCard.convert(localPoint, to: hitTestHost)
        precondition(reasoningCard.hitTest(pointInHost) === reasoningCard)
    }
    reasoningCard.testToggle()
    precondition(reasoningCard.testIsExpanded)
    reasoningCard.testToggle()
    precondition(!reasoningCard.testIsExpanded)
    print("PASS whole reasoning card hit target and toggle")
    window.testLongHeaderTitleLayout()
    drain()
    print("PASS long header title stays on one line and truncates before API settings")
    let temporary = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
        .appendingPathComponent("筑水附件测试-\(UUID().uuidString)", isDirectory: true)
    try! FileManager.default.createDirectory(at: temporary, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: temporary) }
    let image = temporary.appendingPathComponent("平面图.png")
    let audio = temporary.appendingPathComponent("说明.mp3")
    let drawing = temporary.appendingPathComponent("设计 图纸.dwg")
    let note = temporary.appendingPathComponent("说明.txt")
    try! Data().write(to: image)
    try! Data().write(to: audio)
    try! Data("DWG".utf8).write(to: drawing)
    try! Data("附件正文".utf8).write(to: note)
    let inputs = window.testAttachmentInputs([image, audio, drawing, note, temporary], text: "分析附件")
    precondition(inputs[0]["type"] as? String == "text")
    precondition(inputs.contains { $0["type"] as? String == "localImage" && $0["path"] as? String == image.path })
    precondition(inputs.contains { $0["type"] as? String == "localAudio" && $0["path"] as? String == audio.path })
    precondition(inputs.contains { $0["type"] as? String == "mention" && $0["path"] as? String == drawing.path })
    precondition(inputs.contains { $0["type"] as? String == "mention" && $0["path"] as? String == temporary.path })
    precondition(inputs.contains { ($0["text"] as? String)?.contains("附件正文") == true })
    let attachmentContext = inputs.compactMap { $0["text"] as? String }
        .first { $0.contains("[筑手附件上下文]") }
    precondition(attachmentContext?.contains(drawing.path) == true)
    precondition(attachmentContext?.contains("不要回答“没有收到附件”") == true)
    print("PASS image, audio, DWG, text and folder attachment mapping with visible path context")
    let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 160, pixelsHigh: 90,
                                  bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true,
                                  isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    let previewFile = temporary.appendingPathComponent("建模 截图 #1.png")
    try! bitmap.representation(using: .png, properties: [:])!.write(to: previewFile)
    window.testImagePreviewUI(fileURL: previewFile)
    drain()
    print("PASS live/history image sidebar, rectangle mask coordinates, fullscreen, Escape and missing files")
    window.testComposerScrolling(imageURL: previewFile, documentURL: note)
    drain()
    print("PASS multiline sidebar titles and long composer scrolling at narrow/wide sizes with attachments")
    let generatedImageRoot = URL(fileURLWithPath: "/tmp/筑手 生图 #1.jpg")
    let generatedImageContent = imageGenerationToolContent([generatedImageRoot])
    precondition(generatedImageContent.count == 1)
    precondition(generatedImageContent.allSatisfy { $0["type"] as? String == "inputText" })
    precondition(generatedImageContent.allSatisfy { !((($0["imageUrl"] as? String)?.hasPrefix("file://")) ?? false) })
    precondition((generatedImageContent[0]["text"] as? String)?.contains(generatedImageRoot.path) == true)
    print("PASS generated image tool output stays textual and cannot reload local media")
    precondition(parseUpdateName("筑手-macOS-arm64-v0.8.1-build79.dmg", architecture: "arm64")?.build == 79)
    precondition(parseUpdateName("筑手-macOS-arm64-v0.8.1-build79.dmg", architecture: "arm64")?.version == "0.8.1")
    precondition(parseUpdateName("筑手-macOS-x86_64-v0.8.1-build79.dmg", architecture: "arm64") == nil)
    precondition(parseUpdateName("筑手-macOS-arm64-v0.8.1-buildX.dmg", architecture: "arm64") == nil)
    precondition(parseUpdateName("Zhushou-Windows-x64-v0.8.1-build79.zip", architecture: "arm64") == nil)
    let avatar = IdenticonView(frame: NSRect(x: 0, y: 0, width: 30, height: 30))
    let avatarRep = avatar.bitmapImageRepForCachingDisplay(in: NSRect(x: 0, y: 0, width: 30, height: 30))!
    avatar.cacheDisplay(in: NSRect(x: 0, y: 0, width: 30, height: 30), to: avatarRep)
    precondition(avatarSeed().count == 32)
    print("PASS desktop update package names and identicon avatar render")
    print("\(passed + 15) connection, attachment, settings and UI tests passed")
}

private func runImageGenerationLiveTests() {
    let root = URL(fileURLWithPath: ProcessInfo.processInfo.environment["ZHUSHOU_IMAGE_LIVE_TEST"]!)
    let generator = ImageGenerationService()
    let jobs: [JSON] = [
        ["prompt": "A simple architectural model of a small cream house with a blue door, on a pale green background, no text.", "quality": "1K", "size": "3:2"],
        ["prompt": "Keep the composition and the building. Turn the blue door into a red door.", "quality": "1K", "image_paths": [root.appendingPathComponent("base.png").path]],
        ["prompt": "Change only the blue door inside the white mask into a red door. Preserve everything outside the mask.", "quality": "1K", "image_paths": [root.appendingPathComponent("base.png").path], "mask_path": root.appendingPathComponent("mask.png").path]
    ]
    for (index, args) in jobs.enumerated() {
        if let selected = ProcessInfo.processInfo.environment["ZHUSHOU_IMAGE_LIVE_JOB"], selected != String(index+1) { continue }
        var finished = false
        var failure: Error?
        generator.generate(arguments: args,apiKey: "",apiOrigin: "https://toapis.cn",outputRoot: root,
            progress: { title, detail in print("LIVE \(index+1): \(title) \(detail ?? "")") },
            completion: { result in
                DispatchQueue.main.async {
                    switch result {
                    case .success(let urls): print("LIVE PASS \(index+1): \(urls.map(\.path))")
                    case .failure(let error): failure = error
                    }
                    finished = true
                }
            })
        let deadline = Date().addingTimeInterval(650)
        while !finished && Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.1)) }
        precondition(finished && failure == nil, "Live image job \(index+1) failed: \(failure?.localizedDescription ?? "timeout")")
    }
}
