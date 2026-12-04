import Foundation

/// Rex (superlogical.com/rex) runs every pane under one server,
/// `rex server run`, parented to launchd and shipped as its own
/// `Rex Server.app` (an `LSUIElement` agent), so the walk from an agent in a
/// pane never reaches the Rex app it is shown in. A pane is a *block*; the
/// app is a *client* of the server, attached to sessions.
///
/// The server says everything needed through its control API, asked with
/// the server's own executable (`rex api call`, fixed arguments, checked
/// ids, no shell, an empty environment): which session and window hold the
/// agent's block (`target.resolve`), that the block's program is the pane's
/// root (`process`), and which app clients are attached to that session
/// (`client.list`). The block is named by the agent's own `REX_BLOCK`; its
/// `process` reply decides, so a value inherited into another pane is not
/// taken. At the click the block is focused (`session.focus_block`) and the
/// client shows its session (`client.perform` of `session.select`).
///
/// Measured with Rex 1.0.1 (API revision 31), macOS 27.2: one call takes
/// about 28 ms; no permission is asked.
enum Rex: Multiplexer {
    static func isServer(_ pid: Int32, path: String, _ probe: SessionHost.Probe) -> Bool {
        isExecutable(path) && Array(probe.arguments(pid).dropFirst().prefix(2)) == ["server", "run"]
    }

    /// The server's own bundle stands for the app: with no client found,
    /// the walk's bundle pass names `Rex Server.app`, a background agent
    /// that is never "running" as an app, and would call Rex closed.
    static func appBundle(_ bundle: (bundleID: String, name: String)) -> (bundleID: String, name: String) {
        bundle.bundleID == "com.superlogical.rex.server" ? ("com.superlogical.rex", "Rex") : bundle
    }

    /// Rex's CLI and server are one executable, `rex`.
    static func isExecutable(_ path: String) -> Bool {
        (path as NSString).lastPathComponent == "rex"
    }

    static func clients(server: Int32, path: String, agent: Int32, _ probe: SessionHost.Probe) -> [Int32] {
        lookup(server: server, path: path, agent: agent, probe)?.clients.map(\.pid) ?? []
    }

    static func finish(_ app: inout SessionHost.App, server: Int32, root: Int32, agent: Int32,
                       _ probe: SessionHost.Probe) {
        guard let path = probe.executablePath(server),
              let found = lookup(server: server, path: path, agent: agent, probe) else { return }
        let client = found.clients.first { $0.pid == app.pid }?.id
        app.rex = RexPane(server: found.server, session: found.session, window: found.window,
                          block: found.block, client: client, call: probe.rex)
    }

    struct Lookup {
        let server: RexServer
        let session: String
        let window: String?
        let block: String
        /// The app clients attached to the block's session, newest first.
        let clients: [(id: String, pid: Int32)]
    }

    /// The agent's block, checked against the server, and the clients that
    /// may show it.
    static func lookup(server: Int32, path: String, agent: Int32, _ probe: SessionHost.Probe) -> Lookup? {
        guard path.hasPrefix("/"),
              let root = root(of: agent, under: server, probe),
              let block = SessionHost.value("REX_BLOCK", in: probe.environment(agent)),
              RexPane.isID(block, kind: "block") else { return nil }
        let rex = RexServer(executable: path, listen: listen(arguments: probe.arguments(server)))
        guard let resolved = probe.rex(rex, "target.resolve", ["queries": [block], "kinds": ["block"]]),
              let target = (resolved["results"] as? [[String: Any]])?.first,
              target["status"] as? String == "resolved",
              let body = target["target"] as? [String: Any],
              let session = body["session_id"] as? String, RexPane.isID(session, kind: "session")
        else { return nil }
        let window = (body["window_id"] as? String).flatMap { RexPane.isID($0, kind: "window") ? $0 : nil }
        // The block's own program is the pane's root: a `REX_BLOCK` carried
        // into another pane (a shell started from this one, then moved) names
        // a block this agent is not in.
        guard let process = probe.rex(rex, "block.method",
                                      ["session_id": session, "block_id": block, "method": "process"]),
              let child = (process["child"] as? [String: Any])?["pid"] as? NSNumber,
              Int32(exactly: child.int64Value) == root else { return nil }
        let listed = probe.rex(rex, "client.list", [:])?["clients"] as? [[String: Any]] ?? []
        let apps = listed.compactMap { client -> (id: String, pid: Int32, at: String, sessions: [String])? in
            guard let id = client["client_id"] as? String, RexPane.isID(id, kind: "client"),
                  (client["info"] as? [String: Any])?["kind"] as? String == "app",
                  client["connection_state"] as? String ?? "connected" == "connected",
                  let number = (client["principal"] as? [String: Any])?["pid"] as? NSNumber,
                  let pid = Int32(exactly: number.int64Value), pid > 1 else { return nil }
            return (id, pid, client["connected_at"] as? String ?? "", client["session_ids"] as? [String] ?? [])
        }
        // An app attached to the session first; any app at all after it,
        // since `session.select` brings a session it is not attached to.
        let ordered = apps.filter { $0.sessions.contains(session) }.sorted { $0.at > $1.at }
            + apps.filter { !$0.sessions.contains(session) }.sorted { $0.at > $1.at }
        return Lookup(server: rex, session: session, window: window, block: block,
                      clients: ordered.map { ($0.id, $0.pid) })
    }

    /// The pane's root: the agent's ancestor whose parent is the server.
    static func root(of agent: Int32, under server: Int32, _ probe: SessionHost.Probe) -> Int32? {
        var current = agent
        for _ in 0..<SessionHost.maxSteps {
            guard let up = probe.parent(current), up != current, up > 1 else { return nil }
            if up == server { return current }
            current = up
        }
        return nil
    }

    /// The server's `--listen` address, only a unix socket's: the server
    /// may listen elsewhere too, and the CLI is not sent off this Mac.
    static func listen(arguments: [String]) -> String? {
        var value: String?
        for (index, word) in arguments.enumerated() {
            if word == "--listen", index + 1 < arguments.count { value = arguments[index + 1] }
            if word.hasPrefix("--listen=") { value = String(word.dropFirst("--listen=".count)) }
            if let found = value, found.hasPrefix("unix:///") { return found }
            value = nil
        }
        return nil
    }
}

/// A Rex server as its CLI reaches it: its executable and the unix socket
/// it listens on (`nil` is the CLI's default).
struct RexServer: Equatable {
    let executable: String
    let listen: String?

    /// The CLI's arguments for one call. `--autostart=false`: a lookup never
    /// starts a server.
    func arguments(method: String, params: String) -> [String] {
        ["--autostart=false"] + (listen.map { ["-S", $0] } ?? []) + ["--timeout", "1s", "api", "call", method, params]
    }
}

/// One call to a Rex server's API: the reply's JSON object, `nil` for an
/// error, a timeout or anything that is not one.
enum RexAPI {
    typealias Call = (_ server: RexServer, _ method: String, _ params: [String: Any]) -> [String: Any]?

    /// How long the card waits for one call, on the main thread.
    static let timeout: TimeInterval = 0.5

    static func run(_ server: RexServer, _ method: String, _ params: [String: Any]) -> [String: Any]? {
        guard let data = try? JSONSerialization.data(withJSONObject: params, options: [.sortedKeys]) else {
            return nil
        }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: server.executable)
        process.arguments = server.arguments(method: method, params: String(decoding: data, as: UTF8.self))
        process.environment = [:]
        let output = Pipe()
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        // The output is read while the CLI runs: left unread in the pipe,
        // the CLI (1.0.1) never exits, whatever the reply's size (seen with a
        // 600-byte reply).
        let done = DispatchGroup()
        var reply = Data()
        done.enter()
        done.enter()
        process.terminationHandler = { _ in done.leave() }
        guard (try? process.run()) != nil else { return nil }
        DispatchQueue.global(qos: .userInitiated).async {
            reply = output.fileHandleForReading.readDataToEndOfFile()
            done.leave()
        }
        guard done.wait(timeout: .now() + timeout) == .success else {
            process.terminate()
            return nil
        }
        guard process.terminationStatus == 0 else { return nil }
        return (try? JSONSerialization.jsonObject(with: reply)) as? [String: Any]
    }
}

/// The Rex block an agent runs in, and how to bring it up: focus it in its
/// session, then have the app client show that session.
struct RexPane: Equatable {
    let server: RexServer
    let session: String
    let window: String?
    let block: String
    /// The app client the walk reached; `nil` when the server named none
    /// for its pid, and then only the block is focused.
    let client: String?
    let call: RexAPI.Call

    init(server: RexServer, session: String, window: String?, block: String, client: String?,
         call: @escaping RexAPI.Call) {
        self.server = server
        self.session = session
        self.window = window
        self.block = block
        self.client = client
        self.call = call
    }

    static func == (a: RexPane, b: RexPane) -> Bool {
        a.server == b.server && a.session == b.session && a.window == b.window && a.block == b.block
            && a.client == b.client
    }

    /// `<kind>:` and a UUID's 36 hex digits and dashes: an id from the
    /// server's reply or the agent's environment goes into the next request
    /// only once it is one.
    static func isID(_ value: String, kind: String) -> Bool {
        guard value.hasPrefix(kind + ":") else { return false }
        let rest = value.dropFirst(kind.count + 1)
        return rest.count == 36 && rest.allSatisfy { $0.isHexDigit || $0 == "-" }
    }

    /// Whether the block was focused. The client is asked to show the
    /// session either way; a block closed since leaves the app on whatever
    /// it shows.
    @discardableResult
    func focus() -> Bool {
        let focused = call(server, "session.focus_block", ["session_id": session, "block_id": block]) != nil
        if let client {
            var args: [String: Any] = ["session_id": session]
            if let window { args["window_id"] = window }
            _ = call(server, "client.perform", ["client_id": client, "action": "session.select",
                                                 "args": args, "timeout_ms": 400])
        }
        return focused
    }

    var diagnostic: String { "rex block \(block.suffix(12))" }
}
