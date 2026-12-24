import XCTest
@testable import DropletMesh

/// The iPhone's peer against the real Linux reference peer (`droplet-agent run --dry-run`),
/// both ways, over loopback. Skipped unless DROPLET_TEST_AGENT_PY names the Python of a venv
/// with ./agent installed:
///
///     python3 -m venv /tmp/v && /tmp/v/bin/pip install ./agent
///     DROPLET_TEST_AGENT_PY=/tmp/v/bin/python swift test --filter InteropTests
final class InteropTests: NodeTestCase {
    let python = ProcessInfo.processInfo.environment["DROPLET_TEST_AGENT_PY"] ?? ""
    let script = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent().appendingPathComponent("Scripts/mesh_agent.py")
    var agents: [Agent] = []

    override func setUpWithError() throws {
        guard !python.isEmpty else { throw XCTSkip("set DROPLET_TEST_AGENT_PY to run the interop tests") }
        try super.setUpWithError()
    }

    override func tearDown() {
        agents.forEach { $0.stop() }
        agents = []
        super.tearDown()
    }

    @discardableResult
    func py(_ args: [String]) -> String {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: python)
        p.arguments = [script.path] + args
        let out = Pipe()
        p.standardOutput = out
        p.standardError = out
        try! p.run()
        let data = out.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        return String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    final class Agent {
        let t: InteropTests
        let name: String
        let root: URL
        let runtime: String
        var proc: Process?
        let logURL: URL

        init(_ t: InteropTests, _ name: String, maxRate: Int = 0) {
            self.t = t
            self.name = name
            root = t.tmp.appendingPathComponent(name)
            // a Unix socket's path must stay short
            runtime = "/tmp/dm-\(UUID().uuidString.prefix(6))"
            logURL = root.appendingPathComponent("agent.log")
            try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            var args = ["init", root.path, name, runtime]
            if maxRate > 0 { args.append(String(maxRate)) }
            t.py(args)
        }

        func start() async throws {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: t.python)
            p.arguments = [t.script.path, "run", root.path]
            FileManager.default.createFile(atPath: logURL.path, contents: nil)
            let fh = try FileHandle(forWritingTo: logURL)
            fh.seekToEndOfFile()
            p.standardOutput = fh
            p.standardError = fh
            try p.run()
            proc = p
            try await waitFor("\(name) to start", timeout: 60) { self.ctl(["cmd": "status"])["error"] == nil }
        }

        func stop(kill: Bool = false) {
            guard let p = proc else { return }
            if kill { Darwin.kill(p.processIdentifier, SIGKILL) } else { p.terminate() }
            p.waitUntilExit()
            proc = nil
        }

        func ctl(_ req: JSON) -> JSON {
            let s = String(data: try! JSONSerialization.data(withJSONObject: req), encoding: .utf8)!
            let out = t.py(["ctl", root.path, s])
            let last = out.split(separator: "\n").last.map(String.init) ?? ""
            return JSONCoding.decode(Data(last.utf8)) ?? ["error": out]
        }

        var fp: String { t.py(["fp", root.path]) }
        var port: UInt16 { UInt16(JSONCoding.int(ctl(["cmd": "status"])["port"]) ?? 0) }
        var logText: String { (try? String(contentsOf: logURL, encoding: .utf8)) ?? "" }
        var downloads: URL { root.appendingPathComponent("h/Downloads/droplet") }

        var chat: [JSON] {
            let f = root.appendingPathComponent("h/.local/share/droplet-agent/mesh/chat.jsonl")
            guard let text = try? String(contentsOf: f, encoding: .utf8) else { return [] }
            return text.split(separator: "\n").compactMap { JSONCoding.decode(Data($0.utf8)) }
        }

        func trusts(_ fp: String) -> String? {
            let f = root.appendingPathComponent("h/.config/droplet-agent/mesh/trust.json")
            guard let d = try? Data(contentsOf: f), let j = JSONCoding.decode(d), let peers = j["peers"] as? JSON,
                  let e = peers[fp] as? JSON else { return nil }
            return e["source"] as? String
        }
    }

    func agent(_ name: String, maxRate: Int = 0) -> Agent {
        let a = Agent(self, name, maxRate: maxRate)
        agents.append(a)
        return a
    }

    func testDirectWithTheLinuxAgent() async throws {
        let a = agent("linux-a")
        try await a.start()
        let (node, log) = try node("ios-phone")
        try await node.start()
        let aFP = a.fp
        let aPort = a.port
        XCTAssertGreaterThan(aPort, 0)

        // --- TLS: fingerprints both ways, strangers refused ---------------------------
        XCTAssertEqual(py(["handshake", "127.0.0.1", String(node.port)]), node.fingerprint, "the agent sees the phone's certificate")
        XCTAssertTrue(py(["request", a.root.path, "127.0.0.1", String(node.port), "GET", "/mesh/files/" + String(repeating: "0", count: 32)])
            .hasPrefix("refused"), "the agent's untrusted certificate fails the phone's handshake")
        XCTAssertEqual(py(["request", "-", "127.0.0.1", String(node.port), "GET", "/mesh"]), "403")
        XCTAssertEqual(py(["request", "-", "127.0.0.1", String(node.port), "POST", "/mesh/pair", "{}"]), "400")
        do {
            let c = try await MeshConnection.dial(host: "127.0.0.1", port: aPort,
                                                  tls: MeshTLS.clientOptions(node.identity, expect: String(repeating: "ab", count: 32)), timeout: 5)
            c.close()
            XCTFail("a server with another certificate was accepted")
        } catch {}

        // --- pairing: the phone asks ----------------------------------------------------
        let og = try await node.pairStart(host: "127.0.0.1", port: aPort, expect: aFP)
        let incoming = a.ctl(["cmd": "status"])["incoming"] as? [JSON] ?? []
        XCTAssertEqual(incoming.count, 1)
        XCTAssertEqual(incoming.first?["code"] as? String, og.code, "both sides show the same code")
        XCTAssertEqual(incoming.first?["name"] as? String, "ios-phone")
        node.pairConfirm(og.request, true)
        let ans = a.ctl(["cmd": "pair-answer", "request": incoming.first?["request"] as? String ?? "", "accept": true])
        XCTAssertEqual(ans["state"] as? String, "accepted", "\(ans)")
        let state = await node.pairResult(og.request, timeout: 20)
        XCTAssertEqual(state, .accepted)
        XCTAssertEqual(node.trust.get(aFP)?.source, .paired)
        XCTAssertEqual(a.trusts(node.fingerprint), "paired")

        // --- text, both ways ------------------------------------------------------------
        let t1 = try node.sendText(aFP, "hello from ios")
        let j1 = await node.awaitJob(t1.id, timeout: 20)
        XCTAssertEqual(j1?.state, .done, j1?.error ?? "")
        try await waitFor("the agent stores it") { a.chat.contains { $0["body"] as? String == "hello from ios" && $0["dir"] as? String == "in" } }
        let t2 = a.ctl(["cmd": "text", "peer": "ios-phone", "body": "hello from linux", "wait": 20])
        XCTAssertEqual(t2["state"] as? String, "done", "\(t2)")
        XCTAssertEqual(t2["route"] as? String, "lan")
        XCTAssertTrue(node.chat.recent().contains { $0.body == "hello from linux" && $0.dir == .incoming })

        // --- ring and clip, both ways ---------------------------------------------------------
        XCTAssertEqual(a.ctl(["cmd": "ring", "peer": "ios-phone"])["route"] as? String, "lan")
        try await waitFor("the phone rings") { log.all.contains { if case .ring = $0 { return true }; return false } }
        _ = try await node.ring(aFP)
        try await waitFor("the agent rings") { a.logText.contains("ring (dry run)") }
        _ = a.ctl(["cmd": "clip", "peer": "ios-phone", "text": "copied on linux"])
        try await waitFor("the phone's clipboard") { log.all.contains { if case .clipboard(let t, _) = $0 { return t == "copied on linux" }; return false } }
        _ = try await node.clip(aFP, "copied on ios")
        try await waitFor("the agent's clipboard") { a.logText.contains("would set 13 characters: 'copied on ios'") }

        // --- a link: opened on the agent, its own device -----------------------------------------
        let lr = try await node.sendLink(aFP, "https://example.com/from-ios")
        if case .link(let route) = lr { XCTAssertEqual(route, "lan") } else { XCTFail("sent as a message: \(lr)") }
        try await waitFor("the agent opens it") { a.logText.contains("would open (dry run): https://example.com/from-ios") }

        // --- files, both ways --------------------------------------------------------------------
        let out = tmp.appendingPathComponent("from-ios.bin")
        randomFile(out, megabytes: 5)
        let fj = try node.sendFile(aFP, out)
        let fd = await node.awaitJob(fj.id, timeout: 60)
        XCTAssertEqual(fd?.state, .done, fd?.error ?? "")
        let atAgent = a.downloads.appendingPathComponent("from-ios.bin")
        try await waitFor("the agent saved it") { FileManager.default.fileExists(atPath: atAgent.path) }
        XCTAssertEqual(sha256(of: atAgent), sha256(of: out))

        let back = tmp.appendingPathComponent("from-linux.bin")
        randomFile(back, megabytes: 3)
        let sent = a.ctl(["cmd": "send-file", "peer": "ios-phone", "path": back.path, "wait": 60])
        XCTAssertEqual(sent["state"] as? String, "done", "\(sent)")
        let atPhone = node.config.downloads.appendingPathComponent("from-linux.bin")
        try await waitFor("the phone saved it") { FileManager.default.fileExists(atPath: atPhone.path) }
        XCTAssertEqual(sha256(of: atPhone), sha256(of: back))

        // --- unpair and pairing the other way: the agent asks ------------------------------------
        let told = try await node.unpair(aFP)
        XCTAssertTrue(told, "the agent was told")
        try await waitFor("gone from the agent's trust list") { a.trusts(node.fingerprint) == nil }

        let start = a.ctl(["cmd": "pair-start", "target": "127.0.0.1:\(node.port)"])
        XCTAssertEqual((start["peer"] as? JSON)?["fp"] as? String, node.fingerprint, "\(start)")
        let req = node.incomingRequests
        XCTAssertEqual(req.count, 1)
        XCTAssertEqual(req.first?.code, start["code"] as? String, "both sides show the same code")
        XCTAssertEqual(req.first?.name, "linux-a")
        _ = a.ctl(["cmd": "pair-confirm", "request": start["request"] as? String ?? "", "yes": true])
        try node.pairAnswer(req[0].request, accept: true, relation: .other)
        try await waitFor("the agent sees it accepted") {
            a.ctl(["cmd": "pair-status", "request": start["request"] as? String ?? ""])["state"] as? String == "accepted"
        }
        XCTAssertEqual(a.trusts(node.fingerprint), "paired")
        XCTAssertEqual(node.trust.get(aFP)?.relation, .other)
        let t3 = a.ctl(["cmd": "text", "peer": "ios-phone", "body": "paired the other way", "wait": 30])
        XCTAssertEqual(t3["state"] as? String, "done", "\(t3)")
        // someone else's device: its clipboard is refused here and the agent is told why
        let c3 = a.ctl(["cmd": "clip", "peer": "ios-phone", "text": "not for you"])
        if let err = c3["error"] as? String {
            // the phone's perm (in its welcome) said no, so the agent didn't even send it
            XCTAssertTrue(err.contains("doesn't allow the clipboard from you"), err)
        } else {
            try await waitFor("the agent hears no") { a.logText.contains("doesn't allow the clipboard from you") }
        }
        XCTAssertFalse(log.all.contains { if case .clipboard(let t, _) = $0 { return t == "not for you" }; return false })
    }

    func testAFileResumesAfterTheAgentDies() async throws {
        let a = agent("linux-r")
        try await a.start()
        let (node, _) = try node("ios-resume", port: 0, maxRate: 4 << 20)
        try await node.start()
        let og = try await node.pairStart(host: "127.0.0.1", port: a.port, expect: a.fp)
        node.pairConfirm(og.request, true)
        let incoming = a.ctl(["cmd": "status"])["incoming"] as? [JSON] ?? []
        _ = a.ctl(["cmd": "pair-answer", "request": incoming.first?["request"] as? String ?? "", "accept": true])
        let pairState = await node.pairResult(og.request, timeout: 20)
        XCTAssertEqual(pairState, .accepted)

        let big = tmp.appendingPathComponent("big-out.bin")
        randomFile(big, megabytes: 20)
        let job = try node.sendFile(a.fp, big)
        func part() -> Int64 {
            let items = (try? FileManager.default.contentsOfDirectory(at: a.downloads, includingPropertiesForKeys: nil)) ?? []
            return items.first { $0.lastPathComponent.hasSuffix(".part") }.flatMap { MeshFiles.fileSize($0) } ?? 0
        }
        try await waitFor("the transfer is under way", timeout: 60) { part() > 5 << 20 }
        a.stop(kill: true)   // the receiver dies mid-transfer
        let cut = part()
        XCTAssertTrue(cut > 0 && cut < 20 << 20, "interrupted part-way (\(cut))")
        try await a.start()
        try await waitFor("delivered", timeout: 180) { node.outbox.get(job.id)?.state == .done }
        let saved = a.downloads.appendingPathComponent("big-out.bin")
        XCTAssertEqual(sha256(of: saved), sha256(of: big))
        XCTAssertTrue(a.logText.contains("resuming"), "the agent resumed rather than starting again")
    }
}
