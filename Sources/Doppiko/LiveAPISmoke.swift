import Foundation
import AppKit
import ImageIO
import UniformTypeIdentifiers
import QuartzCore

/// Explicit opt-in integration check. Never runs at ordinary app launch and
/// never logs credentials, request bodies, recordings, or generated text.
enum LiveAPISmoke {
    /// Exercise both release-time voice context and on-demand typed vision
    /// through AppModel. The screen contains a fresh code which is never sent
    /// as text, so a correct answer must come from the captured pixels.
    @MainActor
    static func runVision() async -> Int32 {
        let ledger = BudgetLedger.shared, start = ledger.estimatedSpent, began = Date()
        guard KeychainStore.containsKey() else { print("VISION_SMOKE FAIL missing_key"); return 1 }
        guard DesktopPermissions.screenGranted, !DesktopPermissions.screenLocked else {
            print("VISION_SMOKE FAIL screen_unavailable"); return 1
        }
        guard !NSScreen.screens.isEmpty else { print("VISION_SMOKE FAIL display_unavailable"); return 1 }
        let front = NSWorkspace.shared.frontmostApplication
        let previousTaskLimit = ledger.taskLimit
        let previousTaskLimitEnabled = ledger.taskLimitEnabled
        ledger.taskLimitEnabled = true
        // Each isolated AppModel task is capped below half the whole check's
        // allowance, including the existing transport retry reservations.
        ledger.taskLimit = min(previousTaskLimit, 0.02)
        let fixtures = NSScreen.screens.map { screen -> NSPanel in
            let window = NSPanel(contentRect: screen.frame, styleMask: [.borderless, .nonactivatingPanel],
                                 backing: .buffered, defer: false)
            window.isOpaque = true
            window.backgroundColor = .black
            window.hasShadow = false
            window.ignoresMouseEvents = true
            window.animationBehavior = .none
            window.isReleasedWhenClosed = false
            window.level = NSWindow.Level(rawValue: NSWindow.Level.screenSaver.rawValue + 1)
            window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
            window.contentView = VisionFixtureView(frame: CGRect(origin: .zero, size: screen.frame.size))
            return window
        }
        defer {
            fixtures.forEach { $0.orderOut(nil); $0.close() }
            ledger.taskLimit = previousTaskLimit
            ledger.taskLimitEnabled = previousTaskLimitEnabled
            if let front, !front.isTerminated { front.activate(options: [.activateAllWindows]) }
        }
        var allPassed = true
        print("VISION_SMOKE START synthetic_screen_only desktop_actions=false")
        for isVoice in [true, false] {
            guard ledger.estimatedSpent - start < 0.04 else { allPassed = false; break }
            let alphabet = Array("ABCDEFGHJKMNPQRSTUVWXYZ")
            let code = String((0..<6).compactMap { _ in alphabet.randomElement() })
            for window in fixtures {
                (window.contentView as? VisionFixtureView)?.code = code
                window.contentView?.display()
                window.orderFrontRegardless()
            }
            CATransaction.flush()
            // Allow the WindowServer to present the opaque fixture before the
            // ordinary capture path reads it. No real screen image is saved.
            try? await Task.sleep(nanoseconds: 180_000_000)
            let model = AppModel(persistenceEnabled: false, networkEnabled: true)
            model.isKeyConfigured = KeychainStore.containsKey()
            model.screenEnabled = true; model.computerEnabled = false
            model.soundEnabled = false; model.decisionsEnabled = false
            defer { model.stop() }
            let caseStart = Date(), caseCost = ledger.estimatedSpent
            if isVoice {
                model.send("Расскажи, какой код написан в терминале, который у меня сейчас открыт. Ответь только кодом.",
                           showConversation: false, inputOrigin: .voice)
            } else {
                model.send("Какой код в синем прямоугольнике? Ответь только кодом.", showConversation: false)
            }
            while model.isBusy && Date().timeIntervalSince(caseStart) < 75 {
                if ledger.estimatedSpent - start >= 0.045 { model.stop(); break }
                try? await Task.sleep(nanoseconds: 25_000_000)
            }
            let timedOut = model.isBusy
            if timedOut { model.stop() }
            let reply = model.messages.last(where: { $0.role == .assistant })?.text ?? ""
            let readCorrectly = reply.uppercased().contains(code)
            let metrics = model.screenRequestMetrics
            let imageAttached = metrics["imageAttached"] as? Bool ?? false
            let onDemandCount = metrics["onDemandCaptureCount"] as? Int ?? 0
            let passed = !timedOut && model.lastError == nil && readCorrectly && imageAttached && (isVoice || onDemandCount >= 1)
            allPassed = allPassed && passed
            let fields: [String: Any] = ["case": isVoice ? "voice_context" : "typed_on_demand", "passed": passed,
                                       "readCorrectly": readCorrectly, "imageAttached": imageAttached,
                                       "onDemandCaptureCount": onDemandCount, "hasError": model.lastError != nil,
                                       "seconds": Date().timeIntervalSince(caseStart),
                                       "estimatedUSD": ledger.estimatedSpent - caseCost]
            if let data = try? JSONSerialization.data(withJSONObject: fields, options: .sortedKeys),
               let text = String(data: data, encoding: .utf8) { print("VISION_SMOKE " + text) }
        }
        let cost = ledger.estimatedSpent - start
        allPassed = allPassed && cost < 0.05
        print("VISION_SMOKE \(allPassed ? "PASS" : "FAIL") estimated_USD=\(String(format: "%.6f", cost)) seconds=\(String(format: "%.2f", Date().timeIntervalSince(began)))")
        return allPassed ? 0 : 1
    }

    /// Reproduce the crash's real ping/close timing without sending text/audio
    /// or creating a model response. No microphone or desktop input is used.
    @MainActor
    static func runSpeechTransport() async -> Int32 {
        let ledger = BudgetLedger.shared, start = ledger.estimatedSpent
        let client = OpenAIClient(ledger:ledger,speechPreparationPolicy:.init(lifetime:12,handshakeTimeout:5,healthFreshness:0.05,pingTimeout:0.15))
        defer { client.cancelPreparedSpeech() }
        var readyCount = 0, cancelledPings = 0
        do {
            for _ in 0..<3 {
                client.prepareSpeech()
                let deadline = Date().addingTimeInterval(6)
                while !client.isSpeechPrepared && Date() < deadline {
                    try await Task.sleep(nanoseconds:10_000_000)
                }
                guard client.isSpeechPrepared else { throw OpenAIError.timeout }
                readyCount += 1
                try await Task.sleep(nanoseconds:100_000_000)
                client.prepareSpeech()
                let pingDeadline = Date().addingTimeInterval(0.5)
                while !client.isSpeechPreparationPinging && client.isSpeechPreparationChecking && Date() < pingDeadline {
                    try await Task.sleep(nanoseconds:1_000_000)
                }
                if client.isSpeechPreparationPinging { cancelledPings += 1 }
                client.cancelPreparedSpeech()
                client.cancelPreparedSpeech()
                try await Task.sleep(nanoseconds:300_000_000)
            }
            let passed = readyCount == 3 && cancelledPings == 3 && ledger.estimatedSpent == start
            print("SPEECH_TRANSPORT \(passed ? "PASS" : "FAIL") ready=\(readyCount) pending_pings_cancelled=\(cancelledPings) generated_responses=0 estimated_USD=\(String(format:"%.6f",ledger.estimatedSpent-start))")
            return passed ? 0 : 1
        } catch {
            let e = error as NSError
            print("SPEECH_TRANSPORT FAIL ready=\(readyCount) pending_pings_cancelled=\(cancelledPings) code=\(e.code) generated_responses=0")
            return 1
        }
    }
    @MainActor
    static func runCanvas() async -> Int32 {
        let ledger = BudgetLedger.shared, started = Date(), cost = BudgetLedger.shared.estimatedSpent
        let previousCap = ledger.taskLimit, previousCapEnabled = ledger.taskLimitEnabled
        ledger.taskLimit = previousCapEnabled ? min(previousCap, 0.15) : 0.15; ledger.taskLimitEnabled = true
        defer { ledger.taskLimit = previousCap; ledger.taskLimitEnabled = previousCapEnabled }
        let model = AppModel(persistenceEnabled:false,networkEnabled:true)
        model.isKeyConfigured = KeychainStore.containsKey()
        model.screenEnabled = false; model.computerEnabled = true
        model.decisionsEnabled = false; model.soundEnabled = false
        let workspace = DrawingWorkspace.shared
        let originalCursorUpdate = workspace.onCursorUpdate
        var cursorSamples = 0
        workspace.onCursorUpdate = { sample in
            originalCursorUpdate?(sample)
            if sample != nil { cursorSamples += 1 }
        }
        defer { workspace.onCursorUpdate = originalCursorUpdate; model.stop() }
        print("CANVAS_SMOKE START actual_app_pipeline")
        model.send("Нарисуй симпатичного слоника курсором на отдельном чистом холсте. Закончи простую композицию одним компактным вызовом, проверь результат и ответь кратко. Ничего не меняй в открытых документах.",showConversation:false)
        var modes = Set<String>()
        while model.isBusy && Date().timeIntervalSince(started) < 75 {
            modes.insert(model.mode.rawValue)
            if ledger.estimatedSpent - cost > 0.15 { model.stop(); break }
            try? await Task.sleep(nanoseconds:30_000_000)
        }
        let directory = FileManager.default.urls(for:.applicationSupportDirectory,in:.userDomainMask)[0].appendingPathComponent("Doppiko/Diagnostics")
        var imageSaved = false
        if workspace.shapeCount > 0 {
            do {
                try FileManager.default.createDirectory(at:directory,withIntermediateDirectories:true)
                try workspace.snapshotPNG(to:directory.appendingPathComponent("canvas-smoke.png"))
                imageSaved = true
            } catch { }
        }
        let passed = !model.isBusy && model.lastError == nil && workspace.isVisible && workspace.shapeCount >= 5 && imageSaved && cursorSamples > 0 && workspace.renderedCursorFrames > 0
        let fields: [String:Any] = ["passed":passed,"shapes":workspace.shapeCount,"imageSaved":imageSaved,"canvasVisible":workspace.isVisible,
                                   "cursorSamples":cursorSamples,"renderedCursorFrames":workspace.renderedCursorFrames,"lowPower":ProcessInfo.processInfo.isLowPowerModeEnabled,
                                   "voicePlaybackObserved":modes.contains("speaking"),"estimatedUSD":ledger.estimatedSpent-cost,
                                   "seconds":Date().timeIntervalSince(started),"hasError":model.lastError != nil,
                                   "statusMetadata":UserDefaults.standard.dictionary(forKey:"doppiko.lastResponseMetadata") ?? [:]]
        if let bytes = try? JSONSerialization.data(withJSONObject:fields,options:.sortedKeys), let text = String(data:bytes,encoding:.utf8) {
            print("CANVAS_SMOKE " + text)
        }
        if !passed, let error = model.lastError { print("CANVAS_SMOKE diagnostic: " + String(error.prefix(250))) }
        return passed ? 0 : 1
    }
    @MainActor
    static func runWebReader() async -> Int32 {
        let reader = BrowserAgent()
        do {
            let result = try await reader.execute(["action": "open", "url": "https://example.com/"])
            let report = try JSONSerialization.jsonObject(with: Data(result.utf8)) as? [String: Any]
            let text = report?["text"] as? String ?? ""
            let status = report?["status"] as? String ?? "unknown"
            let title = report?["title"] as? String ?? ""
            let passed = status == "ready" && title == "Example Domain" && !text.isEmpty
            print("WEB_READER_SMOKE \(passed ? "PASS" : "FAIL") status=\(status) text_characters=\(text.count) api_cost=0")
            return passed ? 0 : 1
        } catch { print("WEB_READER_SMOKE FAIL reader_unavailable"); return 1 }
    }

    @MainActor
    static func runGreeting() async -> Int32 {
        let ledger = BudgetLedger.shared, began = Date(), cost = BudgetLedger.shared.estimatedSpent
        let cap = ledger.taskLimit, enabled = ledger.taskLimitEnabled
        ledger.taskLimit = min(cap, 0.02); ledger.taskLimitEnabled = true
        defer { ledger.taskLimit = cap; ledger.taskLimitEnabled = enabled }
        guard KeychainStore.containsKey() else { print("GREETING_SMOKE FAIL missing_key"); return 1 }
        let model = AppModel(persistenceEnabled: false, networkEnabled: true)
        model.isKeyConfigured = true; model.computerEnabled = true; model.screenEnabled = true
        model.soundEnabled = true; model.decisionsEnabled = true
        defer { model.stop() }
        model.send("Привет, проверка.", showConversation: false, inputOrigin: .voice)
        while model.isBusy && Date().timeIntervalSince(began) < 60 {
            try? await Task.sleep(for: .milliseconds(50))
        }
        let reply = model.messages.last(where: { $0.role == .assistant })?.text ?? ""
        let metrics = model.screenRequestMetrics
        let latency = model.latencyMetrics
        let passed = !model.isBusy && model.lastError == nil && !reply.isEmpty
            && metrics["imageAttached"] as? Bool == false && metrics["toolsEnabled"] as? Bool == false
            && (latency["firstAudioSeconds"] ?? 0) > 0 && (latency["playbackScheduledSeconds"] ?? 0) > 0
        let report: [String: Any] = ["passed": passed, "reply": reply, "metrics": metrics,
            "latency": latency,
            "hasError": model.lastError != nil, "estimatedUSD": ledger.estimatedSpent-cost,
            "seconds": Date().timeIntervalSince(began)]
        if let data = try? JSONSerialization.data(withJSONObject: report, options: [.prettyPrinted, .sortedKeys]) {
            let url = URL(fileURLWithPath: ".build/0.11.1-greeting-smoke-report.json")
            try? data.write(to: url, options: .atomic)
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        }
        print("GREETING_SMOKE \(passed ? "PASS" : "FAIL") error=\(model.lastError == nil ? "none" : "present") estimated_USD=\(String(format:"%.6f",ledger.estimatedSpent-cost)) seconds=\(String(format:"%.2f",Date().timeIntervalSince(began)))")
        return passed ? 0 : 1
    }

    @MainActor
    static func runWebResearch() async -> Int32 {
        let ledger = BudgetLedger.shared, began = Date(), cost = BudgetLedger.shared.estimatedSpent
        let cap = ledger.taskLimit, enabled = ledger.taskLimitEnabled
        ledger.taskLimit = min(cap, 0.05); ledger.taskLimitEnabled = true
        defer { ledger.taskLimit = cap; ledger.taskLimitEnabled = enabled }
        guard KeychainStore.containsKey() else { print("WEB_RESEARCH_SMOKE FAIL missing_key"); return 1 }
        let model = AppModel(persistenceEnabled: false, networkEnabled: true)
        model.isKeyConfigured = true; model.computerEnabled = true
        model.screenEnabled = false; model.soundEnabled = false
        model.decisionsEnabled = false; model.webSearchEnabled = true
        defer { model.stop() }
        model.send("Открой TradingView, посмотри монеты и проанализируй рынок. Дай условные сценарии по доступным данным, без торговых операций.", showConversation: false)
        while model.isBusy && Date().timeIntervalSince(began) < 120 {
            try? await Task.sleep(for: .milliseconds(50))
        }
        let reply = model.messages.last(where: { $0.role == .assistant })?.text ?? ""
        let evidence = model.webResearchMetrics["hasEvidence"] as? Bool ?? false
        let sources = model.messages.last?.citations.compactMap { $0.validatedURL?.absoluteString } ?? []
        let passed = !model.isBusy && model.lastError == nil && evidence && !reply.isEmpty && !sources.isEmpty
        let report: [String: Any] = ["passed": passed, "hasEvidence": evidence, "metrics": model.webResearchMetrics,
            "reply": reply, "sources": sources, "estimatedUSD": ledger.estimatedSpent-cost]
        if let data = try? JSONSerialization.data(withJSONObject: report, options: [.prettyPrinted, .sortedKeys]) {
            let url = URL(fileURLWithPath: ".build/0.11.0-web-research-report.json")
            try? data.write(to: url, options: .atomic)
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        }
        print("WEB_RESEARCH_SMOKE \(passed ? "PASS" : "FAIL") evidence=\(evidence) rounds=\(model.webResearchMetrics["rounds"] ?? 0) error=\(model.lastError == nil ? "none" : "present") estimated_USD=\(String(format:"%.6f",ledger.estimatedSpent-cost)) seconds=\(String(format:"%.2f",Date().timeIntervalSince(began)))")
        return passed ? 0 : 1
    }

    @MainActor
    static func runApplicationAgent() async -> Int32 {
        let ledger = BudgetLedger.shared, began = Date(), initialCost = BudgetLedger.shared.estimatedSpent
        let cap = ledger.taskLimit, capped = ledger.taskLimitEnabled
        ledger.taskLimit = min(cap, 0.05); ledger.taskLimitEnabled = true
        defer { ledger.taskLimit = cap; ledger.taskLimitEnabled = capped }
        guard KeychainStore.containsKey() else { print("APP_AGENT_SMOKE FAIL missing_key"); return 1 }
        let previous = NSWorkspace.shared.frontmostApplication
        let wasRunning = !NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.calculator").isEmpty
        let model = AppModel(persistenceEnabled: false, networkEnabled: true)
        model.isKeyConfigured = true; model.computerEnabled = true
        model.screenEnabled = false; model.soundEnabled = false
        model.decisionsEnabled = false; model.webSearchEnabled = false
        defer {
            model.stop()
            if !wasRunning { NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.calculator").forEach { _ = $0.terminate() } }
            if let previous, !previous.isTerminated { previous.activate(options: []) }
        }
        print("APP_AGENT_SMOKE START native_launch_no_screen_no_keys")
        model.send("Открой Калькулятор. Ответь одним коротким предложением после запуска.", showConversation: false)
        while model.isBusy && Date().timeIntervalSince(began) < 75 {
            try? await Task.sleep(for: .milliseconds(30))
        }
        let running = NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.calculator").contains { !$0.isTerminated }
        let reply = model.messages.last(where: { $0.role == .assistant })?.text ?? ""
        let passed = !model.isBusy && model.lastError == nil && running && model.completedActions > 0 && !reply.isEmpty && reply.count <= 240
        print("APP_AGENT_SMOKE \(passed ? "PASS" : "FAIL") running=\(running) actions=\(model.completedActions) reply_characters=\(reply.count) estimated_USD=\(String(format:"%.6f",ledger.estimatedSpent-initialCost)) seconds=\(String(format:"%.2f",Date().timeIntervalSince(began)))")
        return passed ? 0 : 1
    }

    @MainActor
    static func runModel() async -> Int32 {
        let ledger = BudgetLedger.shared
        let previousCap = ledger.taskLimit, previousCapEnabled = ledger.taskLimitEnabled
        ledger.taskLimit = min(previousCap, 0.05); ledger.taskLimitEnabled = true
        defer { ledger.taskLimit = previousCap; ledger.taskLimitEnabled = previousCapEnabled }
        let start = ledger.estimatedSpent
        let model = AppModel(persistenceEnabled:false, networkEnabled:true)
        // Live QA disables history, but uses configured-key state so speech
        // preparation follows the same path as the installed application.
        model.isKeyConfigured = KeychainStore.containsKey()
        model.screenEnabled = false
        model.computerEnabled = false
        model.soundEnabled = true
        model.decisionsEnabled = false
        model.webSearchEnabled = true // Exercise the ordinary installed chat's offered-search configuration.
        let original = model.messages.count
        let began = Date()
        var modes = Set<String>()
        print("MODEL_SMOKE START actual_app_pipeline")
        model.send("Сколько будет 2+2? Ответь только цифрой.",showConversation:false)
        while model.isBusy && Date().timeIntervalSince(began) < 75 {
            modes.insert(model.mode.rawValue)
            try? await Task.sleep(nanoseconds:50_000_000)
        }
        let reply = model.messages.dropFirst(original).last(where: {$0.role == .assistant})?.text ?? ""
        let passed = !model.isBusy && model.lastError == nil && reply.contains("4") && reply.count < 32 && modes.contains("speaking")
        if model.isBusy { model.stop() }
        print("MODEL_SMOKE \(passed ? "PASS" : "FAIL") actual_app_pipeline modes=\(modes.sorted().joined(separator:",")) error=\(model.lastError == nil ? "none" : "present") estimated_USD=\(String(format:"%.6f",ledger.estimatedSpent-start)) seconds=\(String(format:"%.2f",Date().timeIntervalSince(began)))")
        print("MODEL_LATENCY " + model.latencyMetrics.keys.sorted().map { $0 + "=" + String(format:"%.3f",model.latencyMetrics[$0] ?? 0) }.joined(separator:" "))
        let preparationUsed = UserDefaults.standard.bool(forKey: "doppiko.lastSpeechUsedPreparation")
        print("MODEL_PREPARATION reused=\(preparationUsed)")
        if !passed, let error = model.lastError { print("MODEL_SMOKE diagnostic: " + String(error.prefix(200))) }
        return passed ? 0 : 1
    }

    @MainActor
    static func run(audioOnly: Bool = false) async -> Int32 {
        let ledger = BudgetLedger.shared
        let previousCap = ledger.taskLimit, previousCapEnabled = ledger.taskLimitEnabled
        ledger.taskLimit = min(previousCap, 0.05); ledger.taskLimitEnabled = true
        defer { ledger.taskLimit = previousCap; ledger.taskLimitEnabled = previousCapEnabled }
        let start = ledger.estimatedSpent
        let client = OpenAIClient(ledger: ledger)
        let started = Date()
        guard KeychainStore.read() != nil else { print("API_SMOKE FAIL missing_key"); return 1 }
        func stage(_ name: String) throws {
            guard ledger.estimatedSpent - start < 0.07 else { throw OpenAIError.budget("Smoke budget reached") }
            ledger.beginTask()
            print("API_SMOKE START \(name)")
        }
        do {
            if !audioOnly {
            try stage(OpenAIClient.model)
            let reply = try await client.respond(input: [["role": "user", "content": "Reply with only OK."]])
            guard reply.text.uppercased().contains("OK"), reply.calls.isEmpty else { throw OpenAIError.invalidResponse }
            print("API_SMOKE PASS responses")
            try stage("offered_web_search_stream")
            let searchCompatible = try await client.respond(
                input: [["role": "user", "content": "Reply with only OK. No web lookup is needed; do not search."]],
                tools: [["type": "web_search", "search_context_size": "low"]],
                onTextDelta: { _ in })
            guard searchCompatible.text.uppercased().contains("OK"), searchCompatible.calls.isEmpty,
                  searchCompatible.searchCallCount == 0 else { throw OpenAIError.invalidResponse }
            print("API_SMOKE PASS offered_web_search_stream (no search executed)")
            try stage("decisions")
            let route = try await client.route(text: "Открой калькулятор на моём Mac.")
            guard route == "act" else { throw OpenAIError.invalidResponse }
            print("API_SMOKE PASS decisions")
            try stage("computer_use_tool")
            guard let canvas = CGContext(data:nil,width:320,height:200,bitsPerComponent:8,bytesPerRow:0,space:CGColorSpaceCreateDeviceRGB(),bitmapInfo:CGImageAlphaInfo.noneSkipLast.rawValue) else { throw OpenAIError.invalidResponse }
            canvas.setFillColor(CGColor(gray:0.1,alpha:1)); canvas.fill(CGRect(x:0,y:0,width:320,height:200))
            canvas.setFillColor(CGColor(red:0.2,green:0.5,blue:0.95,alpha:1)); canvas.fill(CGRect(x:100,y:70,width:120,height:60))
            let png = NSMutableData()
            guard let picture = canvas.makeImage(), let destination = CGImageDestinationCreateWithData(png,UTType.png.identifier as CFString,1,nil) else { throw OpenAIError.invalidResponse }
            CGImageDestinationAddImage(destination,picture,nil)
            guard CGImageDestinationFinalize(destination) else { throw OpenAIError.invalidResponse }
            let imageURL = "data:image/png;base64," + (png as Data).base64EncodedString()
            let tool = try await client.respond(input:[["role":"user","content":[["type":"input_text","text":"This is a synthetic test image 320 by 200 pixels. Call desktop_action exactly once to click the center of the blue button in screenshot pixel coordinates. No real desktop action will be executed."],["type":"input_image","image_url":imageURL,"detail":"original"]]]],tools:AppModel.tools)
            // Only synthetic fixture coordinates and schema labels are reported.
            // This diagnostic never inspects or acts on the user's desktop.
            if let call = tool.calls.first {
                let action = call.arguments["action"] as? String ?? "missing"
                let knownAction = ["click", "batch", "point", "move"].contains(action) ? action : "other"
                let x = (call.arguments["x"] as? NSNumber)?.doubleValue ?? -1
                let y = (call.arguments["y"] as? NSNumber)?.doubleValue ?? -1
                print("API_SMOKE tool_fixture calls=\(tool.calls.count) desktop=\(call.name == "desktop_action") action=\(knownAction) x=\(x) y=\(y)")
            }
            guard let call = tool.calls.first, call.name == "desktop_action", call.arguments["action"] as? String == "click", let x = (call.arguments["x"] as? NSNumber)?.doubleValue, let y = (call.arguments["y"] as? NSNumber)?.doubleValue, (100...220).contains(x), (70...130).contains(y) else { throw OpenAIError.invalidResponse }
            print("API_SMOKE PASS computer_use_tool (no desktop action executed)")
            }
            try stage(OpenAIClient.voiceModel)
            let wav = try await client.speech(text: "Открой калькулятор.")
            guard wav.count > 44, String(data: wav.prefix(4), encoding: .ascii) == "RIFF" else { throw OpenAIError.voiceUnavailable }
            print("API_SMOKE PASS voice")
            try stage(OpenAIClient.transcriptionModel)
            let seconds = Double(wav.count - 44) / 48_000
            var transcriptPreviews = 0
            let transcript = try await client.transcribe(data: wav, fileName: "utterance.wav", durationSeconds: seconds, onTranscript: { _ in transcriptPreviews += 1 })
            let recognized = transcript.lowercased()
            guard recognized.contains("калькулятор"), recognized.contains("откро") || recognized.contains("откры") else { throw OpenAIError.invalidResponse }
            guard transcriptPreviews > 0 else { throw OpenAIError.invalidResponse }
            print("API_SMOKE PASS transcription preview_events=\(transcriptPreviews)")
            print("API_SMOKE PASS all estimated_USD=\(String(format: "%.6f", ledger.estimatedSpent - start)) seconds=\(String(format: "%.2f", Date().timeIntervalSince(started)))")
            return 0
        } catch {
            // Only sanitized error categories are printed, never raw API bodies.
            let reason: String
            if let value = error as? OpenAIError {
                switch value {
                case .service(let status, _): reason = "http_\(status)"
                case .budget: reason = "budget"
                case .missingKey, .invalidKey, .keychain: reason = "keychain"
                case .timeout: reason = "timeout"
                case .voiceUnavailable: reason = "voice"
                default: reason = "unexpected_response"
                }
            } else if error is CancellationError { reason = "cancelled" }
            else { reason = "transport" }
            print("API_SMOKE FAIL \(reason) estimated_USD=\(String(format: "%.6f", ledger.estimatedSpent - start))")
            let diagnostic = error as NSError
            let domain = diagnostic.domain.unicodeScalars.allSatisfy { CharacterSet.alphanumerics.union(CharacterSet(charactersIn:"._-")).contains($0) } ? diagnostic.domain : "redacted"
            print("API_SMOKE error_domain=\(domain) error_code=\(diagnostic.code)")
            return 1
        }
    }
}

/// A fully opaque fixture covers every attached display during live vision QA.
/// Moving the hardware cursor to another monitor cannot expose private pixels.
@MainActor
private final class VisionFixtureView: NSView {
    var code = "" { didSet { needsDisplay = true } }
    override var isOpaque: Bool { true }
    override func draw(_ dirtyRect: NSRect) {
        NSColor(calibratedWhite: 0.055, alpha: 1).setFill()
        bounds.fill()
        let panel = bounds.insetBy(dx: bounds.width * 0.12, dy: bounds.height * 0.17)
        NSColor(calibratedWhite: 0.10, alpha: 1).setFill()
        NSBezierPath(roundedRect: panel, xRadius: 18, yRadius: 18).fill()
        let title = "Terminal — Doppiko vision check"
        (title as NSString).draw(at: CGPoint(x: panel.minX + 28, y: panel.maxY - 50),
                                withAttributes: [.font: NSFont.monospacedSystemFont(ofSize: 20, weight: .medium),
                                                 .foregroundColor: NSColor.white])
        let box = CGRect(x: panel.minX + panel.width * 0.12, y: panel.midY - panel.height * 0.18,
                         width: panel.width * 0.76, height: panel.height * 0.36)
        NSColor(calibratedRed: 0.10, green: 0.32, blue: 0.80, alpha: 1).setFill()
        NSBezierPath(roundedRect: box, xRadius: 12, yRadius: 12).fill()
        let style: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedSystemFont(ofSize: min(76, box.width / 6.5), weight: .semibold),
            .foregroundColor: NSColor.white
        ]
        let size = (code as NSString).size(withAttributes: style)
        (code as NSString).draw(at: CGPoint(x: box.midX - size.width / 2, y: box.midY - size.height / 2), withAttributes: style)
        ("Temporary synthetic content · no personal screen sent" as NSString)
            .draw(at: CGPoint(x: panel.minX + 28, y: panel.minY + 28),
                  withAttributes: [.font: NSFont.systemFont(ofSize: 16), .foregroundColor: NSColor.lightGray])
    }
}
