// SPDX-License-Identifier: Apache-2.0
//
// The front door's shapes and guards (plan §5, M3; §11 R1, R12, R13, R16),
// checked without starting an engine: requests that are refused before the
// lease, and the model lists.

import Darwin
import Foundation
import XCTest
@testable import MLXBarCore

final class FrontDoorGuardTests: XCTestCase {
    var world: FakeOptiqWorld!
    var door: RunningDoor!
    var plain: ServableModel!
    var vision: ServableModel!
    var tooBig: ServableModel!

    override func setUp() async throws {
        world = try FakeOptiqWorld()
        plain = try world.model()
        vision = try world.model(vision: true, thinking: true)
        tooBig = try world.model(weightGB: 30)
        let c = world.core(models: [plain, vision, tooBig], budgetGB: 12)
        door = try await RunningDoor.start(c.core, logsDir: world.logs, allowedOrigins: ["http://allowed.test"])
    }

    override func tearDown() async throws {
        await door?.stop()
        XCTAssertTrue(world.events("start").isEmpty, "a guard test started an engine")
    }

    private func raw(_ address: String = "127.0.0.1", _ text: String) -> ServingTestSupport.RawResponse? {
        ServingTestSupport.raw(address, port: door.port, Data(text.utf8))
    }

    private func status(_ request: URLRequest) async throws -> (Int, HTTPURLResponse, Data) {
        let (data, response) = try await ServingTestSupport.session.data(for: request)
        let http = try XCTUnwrap(response as? HTTPURLResponse)
        return (http.statusCode, http, data)
    }

    private func errorMessage(_ data: Data) -> String? {
        let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        return (obj?["error"] as? [String: Any])?["message"] as? String
    }

    // MARK: The lists

    /// Shaped as oMLX's: id, object, created, owned_by, max_model_len.
    /// Too-big models aren't listed.
    func testModelListShape() async throws {
        let (code, json) = try await door.get("v1/models")
        XCTAssertEqual(code, 200)
        let obj = try XCTUnwrap(json as? [String: Any])
        XCTAssertEqual(obj["object"] as? String, "list")
        let data = try XCTUnwrap(obj["data"] as? [[String: Any]])
        XCTAssertEqual(data.compactMap { $0["id"] as? String }, [plain.id, vision.id].sorted())
        for row in data {
            XCTAssertEqual(Set(row.keys), ["id", "object", "created", "owned_by", "max_model_len"])
            XCTAssertEqual(row["object"] as? String, "model")
            XCTAssertEqual(row["created"] as? Int, 1_700_000_000)
            XCTAssertEqual(row["owned_by"] as? String, "fake")
            XCTAssertEqual(row["max_model_len"] as? Int, FakeOptiqWorld.nativeContext)
        }
    }

    /// `models[]` with id, model_type (vlm for vision) and thinking_default
    /// (null unless the model's generation config says).
    func testModelStatusShape() async throws {
        let (code, json) = try await door.get("v1/models/status")
        XCTAssertEqual(code, 200)
        let models = try XCTUnwrap((json as? [String: Any])?["models"] as? [[String: Any]])
        let byID = Dictionary(uniqueKeysWithValues: models.map { ($0["id"] as! String, $0) })
        XCTAssertEqual(Set(byID.keys), [plain.id, vision.id])
        XCTAssertEqual(byID[plain.id]?["model_type"] as? String, "llm")
        XCTAssertTrue(byID[plain.id]?["thinking_default"] is NSNull, "unknown thinking must be null")
        XCTAssertEqual(byID[vision.id]?["model_type"] as? String, "vlm")
        XCTAssertEqual(byID[vision.id]?["thinking_default"] as? Bool, true)
        for row in models { XCTAssertNotNil(row["id"]); XCTAssertNotNil(row["model_type"]); XCTAssertTrue(row.keys.contains("thinking_default")) }
    }

    // MARK: R13

    func testBothAddressesAnswer() async throws {
        let v4 = raw("127.0.0.1", "GET /v1/models HTTP/1.1\r\nHost: 127.0.0.1:\(door.port)\r\nConnection: close\r\n\r\n")
        XCTAssertEqual(v4?.status, 200)
        let v6 = raw("::1", "GET /v1/models HTTP/1.1\r\nHost: [::1]:\(door.port)\r\nConnection: close\r\n\r\n")
        XCTAssertEqual(v6?.status, 200)
        let name = raw("::1", "GET /v1/models HTTP/1.1\r\nHost: localhost:\(door.port)\r\nConnection: close\r\n\r\n")
        XCTAssertEqual(name?.status, 200)
        let (code, _, _) = try await status(URLRequest(url: URL(string: "http://[::1]:\(door.port)/v1/models")!))
        XCTAssertEqual(code, 200)
    }

    // MARK: R1

    func testAForeignHostIsRefused() {
        for host in ["evil.example:\(door.port)", "127.0.0.1:\(door.port + 1)", "localhost", "192.168.1.2:\(door.port)"] {
            let r = raw("127.0.0.1", "GET /v1/models HTTP/1.1\r\nHost: \(host)\r\nConnection: close\r\n\r\n")
            XCTAssertEqual(r?.status, 403, host)
            XCTAssertFalse(r?.body.contains(plain.id) ?? true, "the model list leaked to \(host)")
        }
    }

    func testABrowserOriginIsRefusedUnlessAllowed() async throws {
        let evil = door.request("v1/models", method: "GET", contentType: nil, headers: ["Origin": "https://evil.example"])
        let (code, _, _) = try await status(evil)
        XCTAssertEqual(code, 403)
        let post = door.request("v1/chat/completions", body: RunningDoor.chatBody(plain.id, stream: false),
                                headers: ["Origin": "https://evil.example"])
        let (postCode, _, _) = try await status(post)
        XCTAssertEqual(postCode, 403)
        let allowed = door.request("v1/models", method: "GET", contentType: nil, headers: ["Origin": "http://allowed.test"])
        let (ok, http, _) = try await status(allowed)
        XCTAssertEqual(ok, 200)
        XCTAssertFalse(http.allHeaderFields.keys.contains { "\($0)".lowercased().hasPrefix("access-control-") },
                       "a CORS header was sent")
    }

    func testANonJSONBodyIsRefused() async throws {
        let r = door.request("v1/chat/completions", body: RunningDoor.chatBody(plain.id, stream: false), contentType: "text/plain")
        let (code, _, _) = try await status(r)
        XCTAssertEqual(code, 415)
        let none = door.request("v1/chat/completions", body: RunningDoor.chatBody(plain.id, stream: false), contentType: nil)
        let (noneCode, _, _) = try await status(none)
        XCTAssertNotEqual(noneCode, 200)
    }

    // MARK: R16

    func testAnOversizedBodyIs413() {
        let size = FrontDoor.maxBody + 1
        var request = Data("POST /v1/chat/completions HTTP/1.1\r\nHost: 127.0.0.1:\(door.port)\r\nContent-Type: application/json\r\nContent-Length: \(size)\r\nConnection: close\r\n\r\n".utf8)
        request.append(Data(repeating: 0x20, count: size))
        let r = ServingTestSupport.raw("127.0.0.1", port: door.port, request, timeout: 30)
        XCTAssertEqual(r?.status, 413)
        // And the front door is still up.
        XCTAssertEqual(raw("127.0.0.1", "GET /v1/models HTTP/1.1\r\nHost: 127.0.0.1:\(door.port)\r\nConnection: close\r\n\r\n")?.status, 200)
    }

    func testBrokenJSONAndMissingFieldsAre400() async throws {
        let cases: [(String, Data)] = [
            ("broken JSON", Data("{\"model\": ".utf8)),
            ("not an object", Data("[1, 2]".utf8)),
            ("no model", try JSONSerialization.data(withJSONObject: ["messages": [["role": "user", "content": "x"]]])),
            ("empty model", try JSONSerialization.data(withJSONObject: ["model": "", "messages": []])),
            ("no messages", try JSONSerialization.data(withJSONObject: ["model": plain.id])),
        ]
        for (name, body) in cases {
            let (code, _, data) = try await status(door.request("v1/chat/completions", body: body))
            XCTAssertEqual(code, 400, name)
            XCTAssertNotNil(errorMessage(data), "\(name): not OpenAI-shaped")
        }
    }

    func testUnknownModelsAndRoutesAre404() async throws {
        let (code, _, data) = try await status(door.request("v1/chat/completions", body: RunningDoor.chatBody("nobody/nothing", stream: true)))
        XCTAssertEqual(code, 404)
        XCTAssertTrue(errorMessage(data)?.contains("nobody/nothing") ?? false)
        // /v1/embeddings exists since M5; /v1/messages comes in M6.
        for (method, path) in [("POST", "v1/messages"), ("POST", "v1/rerank"), ("GET", "v1/nope"), ("DELETE", "v1/models")] {
            let (c, _, d) = try await status(door.request(path, method: method, body: method == "POST" ? Data("{}".utf8) : nil))
            XCTAssertEqual(c, 404, path)
            XCTAssertTrue(errorMessage(d)?.contains("available in this version of mlx-bar") ?? false, "\(path): \(String(decoding: d, as: UTF8.self))")
        }
    }

    /// A too-big model gets a clear 400 naming it and the shortfall.
    func testATooBigModelIs400() async throws {
        let (code, _, data) = try await status(door.request("v1/chat/completions", body: RunningDoor.chatBody(tooBig.id, stream: true)))
        XCTAssertEqual(code, 400)
        let message = errorMessage(data) ?? ""
        XCTAssertTrue(message.contains(tooBig.id) && message.contains("too big for this Mac"), message)
    }

    // MARK: R12

    /// If either address is taken, the front door fails, naming that
    /// address, and the other listener doesn't stay up.
    func testATakenPortIsReportedNamingTheAddress() async throws {
        for address in ["::1", "127.0.0.1"] {
            guard let free = OptiqEngine.freePort(), let held = ServingTestSupport.holdPort(address, port: free) else {
                return XCTFail("couldn't hold a port on \(address)")
            }
            defer { close(held.fd) }
            let c = world.core(models: [])
            let door = FrontDoor(core: c.core, port: held.port, log: RequestLog(url: world.logs.appendingPathComponent("requests.log")))
            let run = Task { try await door.run() }
            let result = await withTaskGroup(of: Result<Void, Error>?.self) { group in
                group.addTask { await run.result }
                group.addTask { try? await Task.sleep(for: .seconds(15)); return nil }
                defer { group.cancelAll() }
                return await group.next() ?? nil
            }
            guard let result else { run.cancel(); return XCTFail("the front door started on a taken \(address)") }
            guard case .failure(let error) = result, let e = error as? FrontDoorError else {
                return XCTFail("expected a FrontDoorError, got \(result)")
            }
            let expected = address == "::1" ? "[::1]:\(held.port)" : "127.0.0.1:\(held.port)"
            XCTAssertEqual(e.address, expected)
            XCTAssertEqual(e.description, "Something else is already using \(expected).")

            // The listener that did start was stopped: its address is free.
            let other = address == "::1" ? "127.0.0.1" : "::1"
            let freed = await ServingTestSupport.waitFor(10) {
                guard let h = ServingTestSupport.holdPort(other, port: held.port) else { return false }
                close(h.fd)
                return true
            }
            XCTAssertTrue(freed, "\(other):\(held.port) stayed in use after the front door failed")
        }
    }
}

/// Commit security review, 2026-11-15: a client's model string can't forge
/// log lines or carry text into the log.
final class RequestLogCleaningTests: XCTestCase {
    func testControlCharactersAndLengthAreCleaned() {
        let hostile = "evil\nmodel=forged 200 streamed\r" + String(repeating: "x", count: 500)
        let cleaned = RequestLog.clean(hostile)
        XCTAssertFalse(cleaned.contains("\n"))
        XCTAssertFalse(cleaned.contains("\r"))
        XCTAssertFalse(cleaned.contains(" "))
        XCTAssertLessThanOrEqual(cleaned.count, 121)
        XCTAssertEqual(RequestLog.clean("mlx-community/Qwen3.5-9B-4bit"), "mlx-community/Qwen3.5-9B-4bit")
    }
}
