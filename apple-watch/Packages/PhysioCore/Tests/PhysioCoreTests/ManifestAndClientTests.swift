import XCTest
@testable import PhysioCore

final class ManifestAndClientTests: XCTestCase {
    private let body = Data("sample_time_utc,metric,value,aux\n2026-10-31T00:00:00Z,heart_rate_bpm,72,\n".utf8)

    private func manifest() throws -> DeviceIngestManifest {
        try DeviceIngestManifest(sessionId: "11111111-2222-4333-8444-555555555555", device: Fixtures.device,
                                 sequence: 1, dataFormatVersion: VitalsFormat.dataFormatVersion,
                                 startTime: "2026-10-31T00:00:00Z", endTime: "2026-10-31T00:00:00Z",
                                 sampleCount: 1, source: VitalsFormat.source,
                                 syncStatus: VitalsFormat.syncStatus, body: body)
    }

    func testManifestHasExactlyTheWearOSFieldSet() throws {
        let m = try manifest()
        let decoded = try XCTUnwrap(Hashing.decodeBase64URL(m.headerValue()))
        XCTAssertEqual(String(decoding: decoded, as: UTF8.self), m.json())
        let object = try XCTUnwrap(try JSONSerialization.jsonObject(with: decoded) as? [String: Any])
        XCTAssertEqual(Set(object.keys), [
            "chunkId", "sessionId", "deviceIdentifiers", "contentType", "byteLength", "sha256",
            "dataFormatVersion", "startTime", "endTime", "sampleCount", "source", "syncStatus",
        ])
        let ids = try XCTUnwrap(object["deviceIdentifiers"] as? [[String: Any]])
        XCTAssertEqual(ids.count, 1)
        XCTAssertEqual(Set(ids[0].keys), ["namespace", "value", "platform", "model"])
        XCTAssertEqual(object["contentType"] as? String, "application/octet-stream")
        XCTAssertEqual(object["byteLength"] as? Int, body.count)
        XCTAssertEqual(object["sha256"] as? String, Hashing.sha256Hex(body))
        XCTAssertEqual(object["sampleCount"] as? Int, 1)
        XCTAssertNotNil(UUID(uuidString: object["chunkId"] as? String ?? ""))
        XCTAssertNotNil(UUID(uuidString: object["sessionId"] as? String ?? ""))
    }

    func testManifestCarriesNoParticipantOrCredentialField() throws {
        let text = try manifest().json().lowercased()
        for bad in ["participant", "patient", "jwt", "grant", "token", "password", "p0"] {
            XCTAssertFalse(text.contains("\"\(bad)"), bad)
        }
        // Server 55d4bd8 rejects these keys at any depth with 400.
        func keys(_ value: Any) -> [String] {
            if let d = value as? [String: Any] { return d.keys.map { $0.lowercased() } + d.values.flatMap(keys) }
            if let a = value as? [Any] { return a.flatMap(keys) }
            return []
        }
        let object = try JSONSerialization.jsonObject(with: Data(try manifest().json().utf8))
        let forbidden: Set<String> = ["participantid", "patientid", "patientreference", "jwt", "grant", "token",
                                      "accesstoken", "refreshtoken", "authorization", "clientsecret", "password",
                                      "credential", "credentials"]
        XCTAssertTrue(forbidden.isDisjoint(with: keys(object)))
    }

    func testChunkIdIsDeterministic() throws {
        XCTAssertEqual(try manifest().chunkId, try manifest().chunkId)
        XCTAssertEqual(try manifest().chunkId,
                       Hashing.nameUUID("apple-device-ingest:11111111-2222-4333-8444-555555555555:1"))
    }

    func testManifestRejectsInvalidInput() {
        XCTAssertThrowsError(try DeviceIngestManifest(sessionId: "not-a-guid", device: Fixtures.device, sequence: 1,
                                                      dataFormatVersion: "v", startTime: "a", endTime: "b",
                                                      sampleCount: 1, source: "s", syncStatus: "c", body: body))
        XCTAssertThrowsError(try DeviceIngestManifest(sessionId: UUID().uuidString, device: Fixtures.device, sequence: 1,
                                                      dataFormatVersion: "v", startTime: "a", endTime: "b",
                                                      sampleCount: 0, source: "s", syncStatus: "c", body: body))
        XCTAssertThrowsError(try DeviceIngestManifest(sessionId: UUID().uuidString, device: Fixtures.device, sequence: 1,
                                                      dataFormatVersion: "v", startTime: "a", endTime: "b",
                                                      sampleCount: 1, source: "s", syncStatus: "c", body: Data()))
        XCTAssertThrowsError(try DeviceIngestManifest(sessionId: UUID().uuidString, device: Fixtures.device, sequence: 1,
                                                      dataFormatVersion: "v", startTime: "2026-10-31T00:00:01Z",
                                                      endTime: "2026-10-31T00:00:00Z",
                                                      sampleCount: 1, source: "s", syncStatus: "c", body: body))
        let noId = DeviceIdentity(namespace: "n", value: " ", platform: "ios", model: "m")
        XCTAssertThrowsError(try DeviceIngestManifest(sessionId: UUID().uuidString, device: noId, sequence: 1,
                                                      dataFormatVersion: "v", startTime: "a", endTime: "b",
                                                      sampleCount: 1, source: "s", syncStatus: "c", body: body))
    }

    func testServerURLRules() throws {
        XCTAssertEqual(try ServerURL.make(base: "https://h.test/", path: "/api/x").absoluteString, "https://h.test/api/x")
        XCTAssertEqual(try ServerURL.make(base: "https://h.test/prefix//", path: "/api/x").absoluteString,
                       "https://h.test/prefix/api/x")
        XCTAssertEqual(try ServerURL.make(base: "http://127.0.0.1:8765", path: "/api/x").absoluteString,
                       "http://127.0.0.1:8765/api/x")
        for bad in ["", "http://h.test", "http://localhost:8765", "http://127.0.0.1.evil.test", "http://10.0.0.1",
                    "ftp://127.0.0.1", "https://u:p@h.test", "https://h.test?a=1", "https://h.test#f", "nonsense"] {
            XCTAssertThrowsError(try ServerURL.make(base: bad, path: "/x"), bad)
        }
    }

    func testPostSendsContractHeadersAndAcceptsStoredReceipt() async throws {
        let m = try manifest()
        let fake = FakeTransport([.http(200, Fixtures.storedReceipt(chunkId: m.chunkId, byteLength: m.byteLength, sha: m.sha256))])
        let client = DeviceIngestClient(baseURL: Fixtures.base, transport: fake)
        let receipt = try await client.postChunk(manifestHeader: m.headerValue(), chunkId: m.chunkId,
                                                 byteLength: m.byteLength, sha256: m.sha256, body: body)
        XCTAssertEqual(receipt.status, "stored")
        let request = try XCTUnwrap(fake.requests.first)
        XCTAssertEqual(request.httpMethod, "POST")
        XCTAssertEqual(request.url?.absoluteString, "https://server.example.test/api/v1/device-ingest/chunks")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Content-Type"), "application/octet-stream")
        XCTAssertEqual(request.value(forHTTPHeaderField: "X-Wearable-Manifest"), m.headerValue())
        XCTAssertNil(request.value(forHTTPHeaderField: "Authorization"))
        XCTAssertEqual(request.httpBody, body)
    }

    func testStoredReceiptWithWrongHashIsRejected() async throws {
        let m = try manifest()
        let fake = FakeTransport([.http(200, Fixtures.storedReceipt(chunkId: m.chunkId, byteLength: m.byteLength,
                                                                    sha: String(repeating: "0", count: 64)))])
        let client = DeviceIngestClient(baseURL: Fixtures.base, transport: fake)
        do {
            _ = try await client.postChunk(manifestHeader: m.headerValue(), chunkId: m.chunkId,
                                           byteLength: m.byteLength, sha256: m.sha256, body: body)
            XCTFail("expected badReceipt")
        } catch IngestError.badReceipt {
        }
    }

    func testProcessingReceiptAndReceiptLookup() async throws {
        let m = try manifest()
        let fake = FakeTransport([
            .http(202, "{\"receiptId\":\"r-1\",\"status\":\"processing\"}"),
            .http(200, "{\"receiptId\":\"r-1\",\"status\":\"stored\",\"createdAt\":\"2026-10-31T00:00:00Z\"}"),
        ])
        let client = DeviceIngestClient(baseURL: Fixtures.base, transport: fake)
        let first = try await client.postChunk(manifestHeader: m.headerValue(), chunkId: m.chunkId,
                                               byteLength: m.byteLength, sha256: m.sha256, body: body)
        XCTAssertEqual(first.statusCode, 202)
        XCTAssertEqual(first.status, "processing")
        let second = try await client.getReceipt(receiptId: "r-1", chunkId: m.chunkId)
        XCTAssertEqual(second.status, "stored")
        XCTAssertEqual(fake.requests[1].httpMethod, "GET")
        XCTAssertEqual(fake.requests[1].url?.path, "/api/v1/device-ingest/receipts/r-1")
    }

    func testErrorStatusIsReportedWithBody() async throws {
        let m = try manifest()
        let fake = FakeTransport([.http(409, "{\"code\":\"chunk_id_manifest_conflict\"}")])
        let client = DeviceIngestClient(baseURL: Fixtures.base, transport: fake)
        do {
            _ = try await client.postChunk(manifestHeader: m.headerValue(), chunkId: m.chunkId,
                                           byteLength: m.byteLength, sha256: m.sha256, body: body)
            XCTFail("expected server error")
        } catch IngestError.server(let code, let text) {
            XCTAssertEqual(code, 409)
            XCTAssertTrue(text.contains("chunk_id_manifest_conflict"))
        }
    }

    func testLocalBodyMismatchIsNotSent() async throws {
        let m = try manifest()
        let fake = FakeTransport([])
        let client = DeviceIngestClient(baseURL: Fixtures.base, transport: fake)
        do {
            _ = try await client.postChunk(manifestHeader: m.headerValue(), chunkId: m.chunkId,
                                           byteLength: m.byteLength, sha256: m.sha256, body: Data("x".utf8))
            XCTFail("expected mismatch")
        } catch IngestError.localChunkMismatch {
        }
        XCTAssertTrue(fake.requests.isEmpty)
    }
}
