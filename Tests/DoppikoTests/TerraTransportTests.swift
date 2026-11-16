import CoreGraphics
import ImageIO
import XCTest
@testable import Doppiko

final class TerraTransportTests: XCTestCase {
    func testSSEByteFramingPreservesBlankLinesAndSplitUTF8() throws {
        let wire = "data: {\"type\":\"transcript.text.delta\",\"delta\":\"Открой \"}\r\n\r\ndata: {\"type\":\"transcript.text.done\",\"text\":\"Открой калькулятор.\"}\n\n"
        var framer = TranscriptByteLineFramer()
        var stream = TranscriptStreamAccumulator()
        var previews: [String] = []
        var blanks = 0
        for byte in wire.utf8 {
            if let line = try framer.consume(byte:byte) {
                if line.isEmpty { blanks += 1 }
                if let text = try stream.consume(line:line) { previews.append(text) }
            }
        }
        XCTAssertEqual(blanks,2)
        XCTAssertEqual(previews,["Открой ","Открой калькулятор."])
        XCTAssertTrue(stream.complete)
        XCTAssertEqual(stream.eventCount,2)
    }

    @MainActor
    func testSpeechUsesOneOutOfBandResponseWithInlinePCMAndInput() throws {
        let event = OpenAIClient.speechResponseEvent(for:"Готово.")
        XCTAssertEqual(event["type"] as? String,"response.create")
        let response = try XCTUnwrap(event["response"] as? [String:Any])
        XCTAssertEqual(response["conversation"] as? String,"none")
        XCTAssertEqual(response["max_output_tokens"] as? Int,256)
        let input = try XCTUnwrap(response["input"] as? [[String:Any]])
        let content = try XCTUnwrap(input.first?["content"] as? [[String:Any]])
        XCTAssertEqual(input.first?["role"] as? String,"user")
        XCTAssertEqual(content.first?["text"] as? String,"Готово.")
        let audio = try XCTUnwrap(response["audio"] as? [String:Any])
        let output = try XCTUnwrap(audio["output"] as? [String:Any])
        let format = try XCTUnwrap(output["format"] as? [String:Any])
        XCTAssertEqual(output["voice"] as? String,"marin")
        XCTAssertEqual(format["type"] as? String,"audio/pcm")
        XCTAssertEqual(format["rate"] as? Int,24000)
    }

    private func imageURL(width: Int, height: Int) throws -> String {
        let context = try XCTUnwrap(CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
            bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        let image = try XCTUnwrap(context.makeImage())
        let bytes = NSMutableData()
        let destination = try XCTUnwrap(CGImageDestinationCreateWithData(bytes, "public.jpeg" as CFString, 1, nil))
        CGImageDestinationAddImage(destination, image, nil)
        XCTAssertTrue(CGImageDestinationFinalize(destination))
        return "data:image/jpeg;base64," + (bytes as Data).base64EncodedString()
    }

    @MainActor
    func testFullScreenshotAndGestureZoomFitUnchangedPerTaskGuard() throws {
        let parts: [[String:Any]] = [
            ["type":"input_text", "text":"Что я обвёл курсором?"],
            ["type":"input_image", "image_url":try imageURL(width:1280, height:800)],
            ["type":"input_image", "image_url":try imageURL(width:768, height:768)]
        ]
        let input: [[String:Any]] = [["role":"user", "content":parts]]
        let cost = OpenAIClient.reservationEstimate(input: input, tools: AppModel.tools,
            instructions: String(repeating:"a",count:4000), reasoningEffort:"low")
        XCTAssertGreaterThan(cost, 0)
        XCTAssertLessThan(cost, 0.008, "Economy model reserves this fixture below the previous Terra minimum")
        XCTAssertLessThan(cost, 0.05)
        let suite = "TerraReserveTests.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName:suite))
        defer { defaults.removePersistentDomain(forName:suite) }
        let ledger = BudgetLedger(defaults:defaults)
        ledger.taskLimitEnabled = true
        ledger.beginTask()
        XCTAssertNoThrow(try ledger.reserve(cost))
        XCTAssertEqual(ledger.taskLimit,0.05)
    }

    @MainActor
    func testUnknownImagesKeepReserveAndUTF8TextIsNotUndercounted() {
        XCTAssertEqual(OpenAIClient.imageTokenEstimate(dataURL:"https://example.com/image.jpg"),16_000)
        XCTAssertEqual(OpenAIClient.imageTokenEstimate(dataURL:"data:image/jpeg;base64,invalid"),16_000)
        let text = "Привет 😃"
        XCTAssertGreaterThanOrEqual(OpenAIClient.inputEstimate([["role":"user","content":text]]).tokens,text.utf8.count)
    }

    @MainActor
    func testRouterCooldownDoesNotBlockTheTerraAssistant() throws {
        let suite = "TerraRateTests.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName:suite))
        defer { defaults.removePersistentDomain(forName:suite) }
        let gate = APIRateLimitGate(defaults:defaults)
        gate.record(model:OpenAIClient.routingModel,delay:120)
        XCTAssertThrowsError(try gate.check(model:OpenAIClient.routingModel))
        XCTAssertNoThrow(try gate.check(model:OpenAIClient.model))
        let client = OpenAIClient(rateLimitGate:gate,keyProvider:{nil})
        XCTAssertNil(client.modelCooldownUntil)
        XCTAssertNil(client.lunaCooldownUntil)
        gate.record(model:OpenAIClient.model,delay:60)
        XCTAssertNotNil(client.modelCooldownUntil)
    }

    func testPartialTranscriptIsPreviewUntilAuthoritativeFinalEvent() throws {
        var stream = TranscriptStreamAccumulator()
        XCTAssertNil(try stream.consume(line:"event: transcript.text.delta"))
        XCTAssertNil(try stream.consume(line:"data: {\"type\":\"transcript.text.delta\",\"delta\":\"Открой \"}"))
        XCTAssertEqual(try stream.consume(line:""),"Открой ")
        XCTAssertFalse(stream.complete)
        _ = try stream.consume(line:"data: {\"type\":\"transcript.text.delta\",\"delta\":\"Safari\"}")
        XCTAssertEqual(try stream.consume(line:""),"Открой Safari")
        _ = try stream.consume(line:"data: {\"type\":\"transcript.text.done\",\"text\":\"Открой калькулятор.\"}")
        XCTAssertEqual(try stream.consume(line:""),"Открой калькулятор.")
        XCTAssertTrue(stream.complete)
    }

    func testMultilineAndCRLFFinalSSEEvent() throws {
        var stream = TranscriptStreamAccumulator()
        _ = try stream.consume(line:": keepalive\r")
        _ = try stream.consume(line:"data: {\"type\":\"transcript.text.done\",\r")
        _ = try stream.consume(line:"data: \"text\":\"Ready\"}\r")
        XCTAssertEqual(try stream.consume(line:"\r"),"Ready")
        XCTAssertTrue(stream.complete)
    }

    func testSSEErrorOrBareDoneCannotBecomeExecutableTranscript() throws {
        var failed = TranscriptStreamAccumulator()
        _ = try failed.consume(line:"data: {\"type\":\"error\",\"message\":\"private provider body\"}")
        XCTAssertThrowsError(try failed.consume(line:""))
        XCTAssertFalse(failed.complete)
        var missing = TranscriptStreamAccumulator()
        _ = try missing.consume(line:"data: [DONE]")
        _ = try missing.consume(line:"")
        XCTAssertFalse(missing.complete)
    }
}
