// SPDX-License-Identifier: AGPL-3.0-only
// The real core in this process (D-152, D-237): `antenna-mobile` linked into the app, reached over its C ABI
// (AntennaCore.h, crates/antenna-mobile/src/ffi.rs). The same lines as every other client of the control protocol
// (docs/CONTROL.md), line for line what the Flutter app's Dart client does (lib/protocol/src/embedded_core.dart,
// client.dart, core_gate.dart):
//
// - One C callback for every connection; it copies the core's bytes, hands them back to `antenna_mobile_free` and
//   passes them to the connection by its ID. It never calls back into the core (that would answer ERR_THREAD).
// - A connection per request: `hello` (`x-control/9`, stepping down to an older version the core names unsupported,
//   as `XControlClient._connect` does), one `req`, events, one final `ok`/`err`. The owner session's token, once held,
//   goes into every hello.
// - The owner session held on its own connection (`login {hold: true}`, CONTROL §3) and the subscription on another;
//   `events()` fans the subscription out to any number of listeners.
// - The gate (core_gate.dart): while the core is parked or locked under the app, a request that needs the owner waits
//   until the host opens it again (at most `openWait`), then goes; the way in (status, unlock, login, …) never waits.

import Foundation

// MARK: - Connections by ID

/// Where the core's bytes go: one sink per open connection, called on a core thread.
final class CoreConnections: @unchecked Sendable {
    static let shared = CoreConnections()
    private let lock = NSLock()
    private var sinks: [Int64: CoreLink] = [:]

    func add(_ link: CoreLink) { lock.withLock { sinks[link.id] = link } }
    /// Takes [link] out only if it is still the one under its ID: a closed connection must not take out a newer one
    /// that the core gave the same number after a stop and start.
    func remove(_ link: CoreLink) {
        lock.withLock {
            if sinks[link.id] === link { sinks.removeValue(forKey: link.id) }
        }
    }

    func deliver(_ id: Int64, _ bytes: Data?) {
        let link = lock.withLock { bytes == nil ? sinks.removeValue(forKey: id) : sinks[id] }
        link?.receive(bytes)
    }

    /// The core stopped: every connection ends.
    func endAll() {
        let all = lock.withLock { () -> [CoreLink] in
            let v = Array(sinks.values)
            sinks.removeAll()
            return v
        }
        for l in all { l.receive(nil) }
    }
}

/// The C callback: a plain function (no captures), as the ABI wants.
private let coreOnData: antenna_on_data = { conn, bytes, len in
    var data: Data?
    if let bytes, len > 0 {
        data = Data(bytes: bytes, count: Int(len))
        antenna_mobile_free(bytes, len)
    }
    CoreConnections.shared.deliver(conn, data)
}

/// One in-process connection: JSON lines both ways.
final class CoreLink: @unchecked Sendable {
    let id: Int64
    private let lock = NSLock()
    private var buffer = Data()
    private var closed = false
    /// The core ended the connection (or this side closed it): `nextLine` answers nil once the queue is empty.
    private var ended = false
    private var queue: [Data] = []
    private var waiter: CheckedContinuation<Data?, Never>?

    init() throws {
        let id = antenna_mobile_open()
        guard id > 0 else { throw CoreError(code: "unavailable", message: "the core is not running (\(id))") }
        self.id = id
        CoreConnections.shared.add(self)
    }

    fileprivate func receive(_ bytes: Data?) {
        var wake: (CheckedContinuation<Data?, Never>, Data?)?
        lock.withLock {
            if let bytes {
                buffer.append(bytes)
                while let nl = buffer.firstIndex(of: 0x0A) {
                    let line = Data(buffer[buffer.startIndex..<nl])
                    buffer.removeSubrange(buffer.startIndex...nl)
                    if !line.isEmpty { queue.append(line) }
                }
            } else {
                ended = true
                closed = true
            }
            if let w = waiter {
                if !queue.isEmpty {
                    waiter = nil
                    wake = (w, queue.removeFirst())
                } else if ended {
                    waiter = nil
                    wake = (w, nil)
                }
            }
        }
        if let (w, line) = wake { w.resume(returning: line) }
    }

    /// The next line from the core, in order; nil once the connection ended. One reader at a time.
    func nextLine() async -> Data? {
        await withCheckedContinuation { (c: CheckedContinuation<Data?, Never>) in
            let now = lock.withLock { () -> (Bool, Data?) in
                if !queue.isEmpty { return (true, queue.removeFirst()) }
                if ended { return (true, nil) }
                waiter = c
                return (false, nil)
            }
            if now.0 { c.resume(returning: now.1) }
        }
    }

    /// Writes one line (a `\n` is added).
    func write(_ line: Data) throws {
        if lock.withLock({ closed }) { throw CoreError(code: "closed", message: "the connection is closed") }
        var data = line
        data.append(0x0A)
        let rc = data.withUnsafeBytes { raw -> Int32 in
            guard let p = raw.bindMemory(to: UInt8.self).baseAddress else { return -1 }
            return antenna_mobile_write(id, p, Int64(raw.count))
        }
        if rc != 0 { throw CoreError(code: "closed", message: "the connection is closed (\(rc))") }
    }

    /// Ends this side; the core sees the end of the stream (a pairing's refusal, the held session's end).
    func close() {
        let was = lock.withLock { () -> Bool in
            let w = closed
            closed = true
            return w
        }
        CoreConnections.shared.remove(self)
        if !was { antenna_mobile_close(id) }
        receive(nil)
    }

    deinit { close() }
}

// MARK: - Lines

/// One line from the core, sorted.
enum CoreLine {
    case helloOk(CoreValue)
    case event(CoreValue)
    case ok(CoreValue)
    case err(CoreError)
    case other

    init(_ data: Data) {
        guard let v = try? JSONDecoder().decode(CoreValue.self, from: data) else {
            self = .other
            return
        }
        if let h = v["hello_ok"] { self = .helloOk(h) }
        else if let e = v["event"] { self = .event(e) }
        else if let o = v["ok"] { self = .ok(o) }
        else if let e = v["err"] { self = .err(CoreError(code: e["code"]?.string ?? "internal", message: e["message"]?.string ?? "")) }
        else { self = .other }
    }
}

extension CoreValue {
    /// The JSON text of this value (keys in no particular order: the core hashes the bytes it reads, CONTROL §22.2).
    var jsonText: String {
        let enc = JSONEncoder()
        enc.outputFormatting = [.withoutEscapingSlashes]
        return (try? enc.encode(self)).flatMap { String(data: $0, encoding: .utf8) } ?? "null"
    }

    var bool: Bool? { if case .bool(let b) = self { return b }; return nil }
    var int: Int64? {
        switch self {
        case .int(let i): return i
        case .double(let d): return Int64(d)
        default: return nil
        }
    }
    var array: [CoreValue]? { if case .array(let a) = self { return a }; return nil }
    var object: [String: CoreValue]? { if case .object(let o) = self { return o }; return nil }
}

/// The text of a request line's `req` value: `{"cmd":…, …args}`.
func requestText(_ cmd: String, _ args: [String: CoreValue]) -> String {
    var o = args
    o["cmd"] = .string(cmd)
    return CoreValue.object(o).jsonText
}

/// A dialog on its own connection: the events as they come, and the final reply (none for a subscription or a held
/// session, which end with `err` or the connection's end).
final class CoreDialog: @unchecked Sendable {
    let link: CoreLink
    /// The events of the dialog, then finished.
    let events: AsyncStream<CoreValue>
    private let eventsOut: AsyncStream<CoreValue>.Continuation
    private let lock = NSLock()
    private var final: Result<CoreValue, CoreError>?
    private var waiters: [CheckedContinuation<CoreValue, Error>] = []

    init(link: CoreLink) {
        self.link = link
        (events, eventsOut) = AsyncStream.makeStream(of: CoreValue.self)
    }

    /// Reads the dialog's lines until its end (run once, by the opener).
    fileprivate func pump() async {
        while let data = await link.nextLine() {
            switch CoreLine(data) {
            case .event(let e): eventsOut.yield(e)
            case .ok(let o):
                finish(.success(o))
                return
            case .err(let e):
                finish(.failure(e))
                return
            case .helloOk, .other: continue
            }
        }
        finish(.failure(CoreError(code: "closed", message: "the core ended the connection")))
    }

    private func finish(_ r: Result<CoreValue, CoreError>) {
        let ws = lock.withLock { () -> [CheckedContinuation<CoreValue, Error>] in
            if final == nil { final = r }
            let w = waiters
            waiters = []
            return w
        }
        eventsOut.finish()
        link.close()
        for w in ws { w.resume(with: r.mapError { $0 as Error }) }
    }

    /// The final `ok` object, or the `err`.
    func result() async throws -> CoreValue {
        try await withCheckedThrowingContinuation { (c: CheckedContinuation<CoreValue, Error>) in
            let done = lock.withLock { () -> Result<CoreValue, CoreError>? in
                if let f = final { return f }
                waiters.append(c)
                return nil
            }
            if let done { c.resume(with: done.mapError { $0 as Error }) }
        }
    }

    /// Sends a line on the dialog's connection (a pairing's `input`).
    func send(_ object: CoreValue) throws { try link.write(Data(object.jsonText.utf8)) }

    /// Ends this side: a held session closes, a subscription stops, a pairing is refused.
    func cancel() { link.close() }
}

// MARK: - The core

/// The core of this process over its C ABI. One per process (the ABI's own rule).
final class EmbeddedCore: CoreCalling, @unchecked Sendable {
    static let shared = EmbeddedCore()

    /// The versions this client speaks, newest first (lib/protocol/src/requests.dart `controlProtos`).
    static let protos = ["x-control/9", "x-control/8", "x-control/7", "x-control/6", "x-control/5"]

    /// Commands that never wait for the core to open: the way in, the lock, the subscription (core_gate.dart).
    static let freeCommands: Set<String> = [
        "status", "init", "unlock", "lock", "login", "logout", "pin_status", "owner_challenge", "owner_key_remove",
        "call_session", "subscribe", "agent_watch", "agent_terminal",
    ]

    /// What a calls-only session (`call_session`, CONTROL §50) may send: they go without waiting for the owner's gate
    /// while one holds the node (`callsOpen`).
    static let callCommands: Set<String> = [
        "calls", "call_servers", "call_answer", "call_ice", "call_renegotiate", "call_hangup",
    ]

    /// How long a request waits for a parked or locked core (core_gate.dart's `coreOpenWait`).
    var openWait: Duration = .seconds(120)

    private let lock = NSLock()
    private var proto = EmbeddedCore.protos[0]
    private var token: String?
    private var running = false
    private var isOpen = false
    private var callsOnly = false
    private var parkedNow = false
    private var openWaiters: [UUID: CheckedContinuation<Bool, Never>] = [:]
    private var listeners: [UUID: AsyncStream<CoreEventLine>.Continuation] = [:]

    /// The owner session's token (`xos_…`), sent in every hello; nil without a session.
    var sessionToken: String? {
        get { lock.withLock { token } }
        set { lock.withLock { token = newValue } }
    }

    var isRunning: Bool { lock.withLock { running } }

    // MARK: Start and stop

    /// Starts the node on these folders (`relay`: `n0`, `disabled` or a URL; `bindIp`: nil for every interface). The
    /// node starts locked. Throws with the core's own words when it did not start.
    func start(dataDir: String, linksDir: String, relay: String = "n0", bindIp: String? = nil) throws {
        if isRunning { return }
        let rc: Int32 = dataDir.withCString { d in
            linksDir.withCString { l in
                relay.withCString { r in
                    if let bindIp {
                        return bindIp.withCString { b in antenna_mobile_start(d, l, r, b, coreOnData) }
                    }
                    return antenna_mobile_start(d, l, r, nil, coreOnData)
                }
            }
        }
        // -2: a core already runs in this process; it is this app's own (the callback is a plain function)
        guard rc == 0 || rc == -2 else {
            throw CoreError(code: "start_failed", message: rc == -3 ? Self.lastError() : "the core did not start (\(rc))")
        }
        lock.withLock { running = true }
    }

    func stop() {
        guard isRunning else { return }
        _ = antenna_mobile_stop()
        CoreConnections.shared.endAll()
        lock.withLock {
            running = false
            token = nil
        }
    }

    static func lastError() -> String {
        var buf = [UInt8](repeating: 0, count: 1024)
        let n = buf.withUnsafeMutableBufferPointer { antenna_mobile_last_error($0.baseAddress, 1024) }
        return String(decoding: buf.prefix(Int(max(0, min(n, 1024)))), as: UTF8.self)
    }

    // MARK: The gate

    /// A calls-only session holds the node (CoreHost's call hold): a call's own requests go at once.
    var callsOpen: Bool {
        get { lock.withLock { callsOnly } }
        set { lock.withLock { callsOnly = newValue } }
    }

    /// The host parked the node (the app is in the background): the data folder is free for the extension's run.
    var parked: Bool {
        get { lock.withLock { parkedNow } }
        set { lock.withLock { parkedNow = newValue } }
    }

    /// This process's node holds the data folder now: running and not parked. A VoIP push's read cannot run then.
    var holdsFolder: Bool { lock.withLock { running && !parkedNow } }

    /// The host says whether requests that need the owner may go now (unlocked and not parked).
    func setOpen(_ open: Bool) {
        let ws = lock.withLock { () -> [CheckedContinuation<Bool, Never>] in
            isOpen = open
            guard open else { return [] }
            let w = Array(openWaiters.values)
            openWaiters.removeAll()
            return w
        }
        for w in ws { w.resume(returning: true) }
    }

    /// Waits until the host opens the core, at most `openWait`.
    private func waitOpen() async -> Bool {
        if lock.withLock({ isOpen }) { return true }
        let id = UUID()
        let limit = openWait
        return await withTaskGroup(of: Bool.self) { group in
            group.addTask {
                await withCheckedContinuation { (c: CheckedContinuation<Bool, Never>) in
                    let now = self.lock.withLock { () -> Bool in
                        if self.isOpen { return true }
                        self.openWaiters[id] = c
                        return false
                    }
                    if now { c.resume(returning: true) }
                }
            }
            group.addTask {
                try? await Task.sleep(for: limit)
                let w = self.lock.withLock { self.openWaiters.removeValue(forKey: id) }
                w?.resume(returning: false)
                return false
            }
            let first = await group.next() ?? false
            group.cancelAll()
            let w = self.lock.withLock { self.openWaiters.removeValue(forKey: id) }
            w?.resume(returning: first)
            return first
        }
    }

    // MARK: Connections

    /// A connection after its hello, stepping down through older versions when the core refuses a newer one.
    func connect() async throws -> (CoreLink, CoreValue) {
        var tried = lock.withLock { proto }
        while true {
            let link = try CoreLink()
            var hello: [String: CoreValue] = ["proto": .string(tried), "role": "owner"]
            if let t = sessionToken { hello["session"] = .string(t) }
            do {
                try link.write(Data(CoreValue.object(["hello": .object(hello)]).jsonText.utf8))
                while let data = await link.nextLine() {
                    switch CoreLine(data) {
                    case .helloOk(let h): return (link, h)
                    case .err(let e): throw e
                    default: continue
                    }
                }
                throw CoreError(code: "closed", message: "the core ended the connection before hello_ok")
            } catch let e as CoreError {
                link.close()
                guard e.code == "bad_request", e.message.contains("unsupported control protocol"),
                      let i = Self.protos.firstIndex(of: tried), i + 1 < Self.protos.count
                else { throw e }
                tried = Self.protos[i + 1]
                lock.withLock {
                    if (Self.protos.firstIndex(of: tried) ?? 0) > (Self.protos.firstIndex(of: proto) ?? 0) { proto = tried }
                }
            }
        }
    }

    /// The hello alone: the core's state and the connection's session (`hello_ok`).
    func hello() async throws -> CoreValue {
        let (link, h) = try await connect()
        link.close()
        return h
    }

    /// Opens a dialog with this exact `req` text, and the proof when there is one (CONTROL §22.2).
    func dialog(requestText req: String, cmd: String, proof: CoreValue? = nil) async throws -> CoreDialog {
        if !Self.freeCommands.contains(cmd), !(callsOpen && Self.callCommands.contains(cmd)), !(await waitOpen()) {
            throw CoreError(code: "locked", message: "the core did not open in time")
        }
        let (link, _) = try await connect()
        var line = "{\"req\":" + req
        if let proof { line += ",\"proof\":" + proof.jsonText }
        line += "}"
        do {
            try link.write(Data(line.utf8))
        } catch {
            link.close()
            throw error
        }
        let d = CoreDialog(link: link)
        Task.detached { await d.pump() }
        return d
    }

    func dialog(_ cmd: String, _ args: [String: CoreValue] = [:]) async throws -> CoreDialog {
        try await dialog(requestText: requestText(cmd, args), cmd: cmd)
    }

    // MARK: CoreCalling

    func call(_ cmd: String, _ args: [String: CoreValue]) async throws -> CoreValue {
        // A `locked` answer while the gate looked open: the core parked under the request; it waits and goes again
        for attempt in 1...20 {
            do {
                return try await dialog(cmd, args).result()
            } catch let e as CoreError where e.code == "locked" && !Self.freeCommands.contains(cmd) && attempt < 20 {
                try await Task.sleep(for: .milliseconds(500))
                _ = await waitOpen()
            }
        }
        throw CoreError(code: "locked", message: "the core stayed locked")
    }

    /// One request with a proof over its exact text.
    func call(requestText req: String, cmd: String, proof: CoreValue) async throws -> CoreValue {
        try await dialog(requestText: req, cmd: cmd, proof: proof).result()
    }

    func events() -> AsyncStream<CoreEventLine> {
        let (stream, cont) = AsyncStream.makeStream(of: CoreEventLine.self)
        let id = UUID()
        lock.withLock { listeners[id] = cont }
        cont.onTermination = { [weak self] _ in
            _ = self?.lock.withLock { self?.listeners.removeValue(forKey: id) }
        }
        return stream
    }

    /// An event of the subscription, to every listener.
    func publish(_ event: CoreValue) {
        guard let kind = event["kind"]?.string else { return }
        let line = CoreEventLine(kind: kind, body: event)
        let all = lock.withLock { Array(listeners.values) }
        for c in all { c.yield(line) }
    }
}
