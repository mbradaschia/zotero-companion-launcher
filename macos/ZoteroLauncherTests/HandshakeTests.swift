import XCTest
@testable import ZoteroLauncher

final class HandshakeTests: XCTestCase {
    let token = String(repeating: "ab", count: 32)

    func testParsesTheBridgesFile() {
        let json = #"{"port": 23119, "token": "\#(token)", "bridgeVersion": "0.2.1", "zoteroVersion": "10.0"}"#
        XCTAssertEqual(Handshake.parse(Data(json.utf8)), Handshake(port: 23119, token: token, bridgeVersion: "0.2.1", zoteroVersion: "10.0"))
    }

    func testRefusesABadTokenOrPort() {
        XCTAssertNil(Handshake.parse(Data(#"{"port": 23119, "token": "short"}"#.utf8)))
        XCTAssertNil(Handshake.parse(Data(#"{"port": 0, "token": "\#(token)"}"#.utf8)))
        XCTAssertNil(Handshake.parse(Data("not json".utf8)))
    }

    func testLooksWhereZoteroWritesIt() {
        XCTAssertEqual(Handshake.url(environment: ["XDG_RUNTIME_DIR": "/run/user/501"], temporaryDirectory: "/var/folders/x/T/").path,
                       "/run/user/501/oma-zotero/bridge.json")
        XCTAssertEqual(Handshake.url(environment: [:], temporaryDirectory: "/var/folders/x/T/").path,
                       "/var/folders/x/T/oma-zotero/bridge.json")
    }

    func testLoadsFromAFile() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let file = dir.appendingPathComponent("bridge.json")
        try Data(#"{"port": 23119, "token": "\#(token)"}"#.utf8).write(to: file)
        XCTAssertEqual(Handshake.load(from: file)?.port, 23119)
        XCTAssertNil(Handshake.load(from: dir.appendingPathComponent("missing.json")))
    }
}

final class BridgeClientTests: XCTestCase {
    func testClassifiesAnswersAsTheLinuxLauncherDoes() {
        if case .ok = BridgeClient.classify(status: 200, data: Data(#"{"ok": true, "results": []}"#.utf8), error: nil) {} else { XCTFail("ok") }
        if case .zoteroDown = BridgeClient.classify(status: 0, data: nil, error: nil) {} else { XCTFail("down") }
        if case .bridgeMissing = BridgeClient.classify(status: 404, data: Data("No endpoint found".utf8), error: nil) {} else { XCTFail("missing") }
        if case .unauthorized = BridgeClient.classify(status: 401, data: nil, error: nil) {} else { XCTFail("401") }
        if case .timeout = BridgeClient.classify(status: 0, data: nil, error: URLError(.timedOut)) {} else { XCTFail("timeout") }
        if case .error(let message) = BridgeClient.classify(status: 400, data: Data(#"{"error": {"code": "bad", "message": "bad query"}}"#.utf8), error: nil) {
            XCTAssertEqual(message, "bad query")
        } else { XCTFail("error") }
    }

    func testSendsTheHeadersZoteroRequires() {
        let headers = Dictionary(uniqueKeysWithValues: BridgeClient.headers(Handshake(port: 1, token: "t", bridgeVersion: "", zoteroVersion: "")))
        XCTAssertEqual(headers["Zotero-Allowed-Request"], "1")
        XCTAssertEqual(headers["Authorization"], "Bearer t")
        XCTAssertFalse(headers["User-Agent"]!.hasPrefix("Mozilla/"))
    }
}

// macOS deletes the handshake file in $TMPDIR after three days unread while Zotero runs: the client
// keeps what it read and writes the file back once Zotero still takes the token.
final class HandshakeKeeperTests: XCTestCase {
    let token = String(repeating: "cd", count: 32)
    var dir: URL!
    var file: URL!
    var bytes: Data!

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).appendingPathComponent("oma-zotero")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        file = dir.appendingPathComponent("bridge.json")
        bytes = Data(#"{"port": 23119, "token": "\#(token)", "bridgeVersion": "0.2.7", "zoteroVersion": "10.0", "pid": 7, "startedAt": "2026-12-03T09:00:00.000Z"}"#.utf8)
        try bytes.write(to: file)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: dir.deletingLastPathComponent())
    }

    let same: [String: Any] = ["ok": true, "bridgeVersion": "0.2.7", "zoteroVersion": "10.0"]

    func mode(_ url: URL) -> Int {
        ((try? FileManager.default.attributesOfItem(atPath: url.path))?[.posixPermissions] as? NSNumber)?.intValue ?? -1
    }

    func testAMissingFileKeepsTheHandshakeReadBefore() throws {
        let client = BridgeClient(handshakeURL: file, keepEvery: nil)
        XCTAssertEqual(client.handshake?.token, token)
        try FileManager.default.removeItem(at: file)
        client.reload()
        XCTAssertEqual(client.handshake?.token, token, "Zotero still runs: the launcher keeps working")
    }

    func testForgetsItWhenZoteroRefusedTheTokenOrAtStart() throws {
        let client = BridgeClient(handshakeURL: file, keepEvery: nil)
        try FileManager.default.removeItem(at: file)
        client.reload(forget: true)
        XCTAssertNil(client.handshake)
        XCTAssertNil(BridgeClient(handshakeURL: file, keepEvery: nil).handshake, "no file at start: no handshake")
    }

    func testANewFileWins() throws {
        let client = BridgeClient(handshakeURL: file, keepEvery: nil)
        let other = String(repeating: "ef", count: 32)
        try Data(#"{"port": 23120, "token": "\#(other)"}"#.utf8).write(to: file)
        client.reload()
        XCTAssertEqual(client.handshake?.token, other)
        XCTAssertEqual(client.handshake?.port, 23120)
    }

    func testWritesTheFileBackAsItWasOnceZoteroTakesTheToken() throws {
        let client = BridgeClient(handshakeURL: file, keepEvery: nil)
        try FileManager.default.removeItem(at: dir) // (the folder too, as a cleaner app might)
        var pings = 0
        client.keepHandshakeFile { done in pings += 1; done(.ok(self.same)) }
        XCTAssertEqual(pings, 1)
        XCTAssertEqual(try Data(contentsOf: file), bytes, "the bridge's own bytes, pid and start time included")
        XCTAssertEqual(mode(file), 0o600)
        XCTAssertEqual(mode(dir), 0o700)
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path + ".restore"))
    }

    func testLeavesItAloneAndForgetsTheTokenWhenZoteroDoesntTakeIt() throws {
        let answers: [BridgeResult] = [.zoteroDown, .bridgeMissing, .unauthorized,
                                       .ok(["ok": true, "bridgeVersion": "0.2.8", "zoteroVersion": "10.0"])] // (the plugin was updated)
        for answer in answers {
            try bytes.write(to: file)
            let client = BridgeClient(handshakeURL: file, keepEvery: nil)
            try FileManager.default.removeItem(at: file)
            client.keepHandshakeFile { done in done(answer) }
            XCTAssertFalse(FileManager.default.fileExists(atPath: file.path), "\(answer)")
            XCTAssertNil(client.handshake, "\(answer): the token isn't sent to that port again")
        }
    }

    func testASlowAnswerKeepsItForTheNextTry() throws {
        let client = BridgeClient(handshakeURL: file, keepEvery: nil)
        try FileManager.default.removeItem(at: file)
        client.keepHandshakeFile { done in done(.timeout) }
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
        XCTAssertEqual(client.handshake?.token, token)
        client.keepHandshakeFile { done in done(.ok(self.same)) }
        XCTAssertEqual(try Data(contentsOf: file), bytes)
    }

    func testTheSameSessionIsTheVersionsTheFileNames() {
        let kept = Handshake(port: 23119, token: token, bridgeVersion: "0.2.7", zoteroVersion: "10.0")
        XCTAssertTrue(BridgeClient.sameSession(kept, same))
        XCTAssertFalse(BridgeClient.sameSession(kept, ["bridgeVersion": "0.2.7", "zoteroVersion": "10.1"]))
        XCTAssertFalse(BridgeClient.sameSession(kept, [:]))
        XCTAssertTrue(BridgeClient.sameSession(Handshake(port: 1, token: token, bridgeVersion: "", zoteroVersion: ""), [:]),
                      "a file without versions: nothing to compare")
    }

    func testNeverWritesOverAFileThatAppeared() throws {
        let newer = Data(#"{"port": 23119, "token": "\#(String(repeating: "01", count: 32))"}"#.utf8)
        try newer.write(to: file)
        XCTAssertFalse(BridgeClient.write(bytes, to: file))
        XCTAssertEqual(try Data(contentsOf: file), newer)
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path + ".restore"))
    }

    func testNoPingWhileTheFileIsThereOrNothingWasRead() throws {
        let client = BridgeClient(handshakeURL: file, keepEvery: nil)
        var pings = 0
        client.keepHandshakeFile { done in pings += 1; done(.ok(self.same)) }
        XCTAssertEqual(pings, 0, "the file is there")
        try FileManager.default.removeItem(at: file)
        let fresh = BridgeClient(handshakeURL: file, keepEvery: nil)
        fresh.keepHandshakeFile { done in pings += 1; done(.ok(self.same)) }
        XCTAssertEqual(pings, 0, "nothing read: nothing to write back")
    }

    func testDoesntOverwriteAFileZoteroWroteMeanwhile() throws {
        let client = BridgeClient(handshakeURL: file, keepEvery: nil)
        try FileManager.default.removeItem(at: file)
        let newer = Data(#"{"port": 23119, "token": "\#(String(repeating: "01", count: 32))"}"#.utf8)
        client.keepHandshakeFile { done in
            try? newer.write(to: self.file) // Zotero restarted while the ping was out
            done(.ok(self.same))
        }
        XCTAssertEqual(try Data(contentsOf: file), newer)
    }
}
