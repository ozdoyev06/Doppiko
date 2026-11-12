import Foundation
import AppKit
import ImageIO
import UniformTypeIdentifiers

/// Explicit opt-in integration check. Never runs at ordinary app launch and
/// never logs credentials, request bodies, recordings, or generated text.
enum LiveAPISmoke {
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
        let model = AppModel(persistenceEnabled:false,networkEnabled:true)
        model.isKeyConfigured = KeychainStore.containsKey()
        model.screenEnabled = false; model.computerEnabled = true
        model.decisionsEnabled = false; model.soundEnabled = true
        defer { model.stop() }
        print("CANVAS_SMOKE START actual_app_pipeline")
        model.send("любой детский красивый рисунок: домик, дерево, солнце и цветы. Используй 12–18 простых цветных фигур. Создай на отдельном чистом холсте, ничего не меняй в открытых документах.",showConversation:false)
        var modes = Set<String>()
        while model.isBusy && Date().timeIntervalSince(started) < 75 {
            modes.insert(model.mode.rawValue)
            if ledger.estimatedSpent - cost > 0.05 { model.stop(); break }
            try? await Task.sleep(nanoseconds:30_000_000)
        }
        let workspace = DrawingWorkspace.shared
        let directory = FileManager.default.urls(for:.applicationSupportDirectory,in:.userDomainMask)[0].appendingPathComponent("Doppiko/Diagnostics")
        var imageSaved = false
        if workspace.shapeCount > 0 {
            do {
                try FileManager.default.createDirectory(at:directory,withIntermediateDirectories:true)
                try workspace.snapshotPNG(to:directory.appendingPathComponent("canvas-smoke.png"))
                imageSaved = true
            } catch { }
        }
        let passed = !model.isBusy && model.lastError == nil && workspace.isVisible && workspace.shapeCount >= 8 && imageSaved && modes.contains("speaking")
        let fields: [String:Any] = ["passed":passed,"shapes":workspace.shapeCount,"imageSaved":imageSaved,"canvasVisible":workspace.isVisible,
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
    static func runModel() async -> Int32 {
        let ledger = BudgetLedger.shared
        let start = ledger.estimatedSpent
        let model = AppModel(persistenceEnabled:false, networkEnabled:true)
        // Live QA disables history, but uses configured-key state so speech
        // preparation follows the same path as the installed application.
        model.isKeyConfigured = KeychainStore.containsKey()
        model.screenEnabled = false
        model.computerEnabled = false
        model.soundEnabled = true
        model.decisionsEnabled = false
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
