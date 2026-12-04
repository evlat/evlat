import XCTest
@testable import EvlatApp

/// A Rex block is hosted in the Rex app that the server says is attached
/// to the block's session, and the click focuses the block there (`Rex`).
extension SessionHostTests {
    static let rexPath = "/Users/u/Library/Application Support/com.superlogical.rex/RexServer/Versions/2275/"
        + "Rex Server.app/Contents/MacOS/rex"
    static let rexListen = "unix:///Users/u/Library/Application%20Support/rex/server.sock"
    static let rexSession = "session:01a23fdb-af5b-7d94-bcea-813e48cad7a8"
    static let rexWindow = "window:01a23fdb-af79-7167-837e-edb3277fdb59"
    static let rexBlock = "block:01a23fdb-af5e-7789-bf5e-e799b021a284"
    static let rexClient = "client:01a23ef1-a626-7b69-887d-e4928738c832"

    var rexApp: SessionHost.App { SessionHost.App(bundleID: "com.superlogical.rex", name: "Rex", pid: 5587) }

    /// the agent → -zsh → login → `rex server run` (launchd's), as measured
    /// with Rex 1.0.1; the app is a client of the server, not an ancestor.
    var rexTable: [Int32: Proc] {
        [
            900: Proc(parent: 800, path: "/Users/u/.local/bin/agent"),
            800: Proc(parent: 700, path: "/bin/zsh"),
            700: Proc(parent: 5357, path: "/usr/bin/login"),
            5357: Proc(parent: 1, path: Self.rexPath),
            5587: Proc(parent: 1, path: "/Applications/Rex.app/Contents/MacOS/Rex", app: rexApp),
        ]
    }

    /// The server's replies, as Rex 1.0.1 gives them; `child` is the
    /// block's own program.
    func rexServer(child: Int32 = 700, sessions: [String] = [rexSession],
                   asked: ((String, [String: Any]) -> Void)? = nil) -> RexAPI.Call {
        { server, method, params in
            XCTAssertEqual(server, RexServer(executable: Self.rexPath, listen: Self.rexListen))
            asked?(method, params)
            switch method {
            case "target.resolve":
                return ["results": [["status": "resolved",
                                     "target": ["kind": "block", "session_id": Self.rexSession,
                                                "window_id": Self.rexWindow, "block_id": Self.rexBlock]]]]
            case "block.method":
                return ["child": ["pid": NSNumber(value: child), "path": "/usr/bin/login"]]
            case "client.list":
                return ["clients": [
                    ["client_id": "client:01a23fdf-7673-7242-81df-d2abcf2c5048", "info": ["kind": "cli"],
                     "principal": ["pid": 7015], "connection_state": "connected"],
                    ["client_id": Self.rexClient, "info": ["kind": "app"], "principal": ["pid": 5587],
                     "connected_at": "2026-12-04T11:45:53+09:00", "connection_state": "connected",
                     "session_ids": sessions],
                ]]
            default:
                return [:]
            }
        }
    }

    func rexProbe(environment: [String] = ["REX_BLOCK=\(rexBlock)"], _ call: @escaping RexAPI.Call) -> SessionHost.Probe {
        var probe = probe(rexTable, environment: [900: environment],
                          arguments: [5357: [Self.rexPath, "server", "run", "--listen", Self.rexListen,
                                             "--log-format", "text"]])
        probe.rex = call
        return probe
    }

    func testARexBlockIsHostedInTheRexAppAndNamesItsBlock() {
        var asked: [String] = []
        let host = SessionHost.resolve(pid: 900, rexProbe(rexServer(asked: { method, _ in asked.append(method) })))
        guard case .app(let app) = host else { return XCTFail("\(host)") }
        XCTAssertEqual(app.bundleID, "com.superlogical.rex")
        XCTAssertEqual(app.rex?.session, Self.rexSession)
        XCTAssertEqual(app.rex?.window, Self.rexWindow)
        XCTAssertEqual(app.rex?.block, Self.rexBlock)
        XCTAssertEqual(app.rex?.client, Self.rexClient, "the app client, never the CLI's")
        XCTAssertNil(app.herdr)
        XCTAssertEqual(DetailCard.button(for: host, in: "en").title, "Open in Rex")
        XCTAssertTrue(Set(asked).isSuperset(of: ["target.resolve", "block.method", "client.list"]))
    }

    /// A `REX_BLOCK` the agent inherited from another pane names a block
    /// whose program is not this pane's root: no block, no client.
    func testAnInheritedRexBlockIsNotTaken() {
        var probe = rexProbe(rexServer(child: 4242))
        probe.bundle = { $0.hasSuffix("Rex Server.app") ? ("com.superlogical.rex.server", "Rex Server") : nil }
        XCTAssertEqual(SessionHost.resolve(pid: 900, probe), .closed(name: "Rex"))
        probe.running = { [rexApp] in $0 == "com.superlogical.rex" ? rexApp : nil }
        XCTAssertEqual(SessionHost.resolve(pid: 900, probe), .app(rexApp), "the app alone, no block")
    }

    func testARexAgentWithoutItsBlockIsNotLookedUp() {
        var asked = false
        for environment in [[], ["REX_BLOCK=block:nope"], ["REX_BLOCK=window:01a23fdb-af79-7167-837e-edb3277fdb59"]] {
            _ = SessionHost.resolve(pid: 900, rexProbe(environment: environment, rexServer(asked: { _, _ in asked = true })))
        }
        XCTAssertFalse(asked)
    }

    /// The click focuses the block, then has the app show its session.
    func testFocusingARexPaneSelectsTheBlockThenTheSession() {
        var calls: [(String, [String: Any])] = []
        let pane = RexPane(server: RexServer(executable: Self.rexPath, listen: Self.rexListen),
                           session: Self.rexSession, window: Self.rexWindow, block: Self.rexBlock,
                           client: Self.rexClient, call: { _, method, params in
                               calls.append((method, params)); return ["revision": 3] })
        XCTAssertTrue(pane.focus())
        XCTAssertEqual(calls.map(\.0), ["session.focus_block", "client.perform"])
        XCTAssertEqual(calls[0].1 as? [String: String], ["session_id": Self.rexSession, "block_id": Self.rexBlock])
        XCTAssertEqual(calls[1].1["action"] as? String, "session.select")
        XCTAssertEqual(calls[1].1["client_id"] as? String, Self.rexClient)
        XCTAssertEqual(calls[1].1["args"] as? [String: String],
                       ["session_id": Self.rexSession, "window_id": Self.rexWindow])
    }

    func testRexServerArgumentsAndListenAddress() {
        XCTAssertEqual(Rex.listen(arguments: ["rex", "server", "run", "--listen", Self.rexListen]), Self.rexListen)
        XCTAssertEqual(Rex.listen(arguments: ["rex", "server", "run", "--listen=\(Self.rexListen)"]), Self.rexListen)
        XCTAssertNil(Rex.listen(arguments: ["rex", "server", "run", "--listen", "tcp://0.0.0.0:7000"]))
        XCTAssertEqual(RexServer(executable: Self.rexPath, listen: Self.rexListen).arguments(method: "client.list", params: "{}"),
                       ["--autostart=false", "-S", Self.rexListen, "--timeout", "1s", "api", "call", "client.list", "{}"])
        XCTAssertFalse(Rex.isServer(5357, path: Self.rexPath,
                                    probe(rexTable, arguments: [5357: [Self.rexPath, "server", "logs", "--follow"]])))
        XCTAssertTrue(RexPane.isID(Self.rexBlock, kind: "block"))
        XCTAssertFalse(RexPane.isID(Self.rexBlock + "\"", kind: "block"))
        XCTAssertFalse(RexPane.isID(Self.rexSession, kind: "block"))
    }
}
