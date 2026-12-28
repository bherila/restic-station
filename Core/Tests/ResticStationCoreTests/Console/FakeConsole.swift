import Foundation
@testable import ResticStationCore

/// A console behind `curl`: reads the request as the real one would get it,
/// and answers as `docs/computer-api.yaml` in bherila/restic-station-web says.
final class FakeConsole: ProcessRunning, @unchecked Sendable {
    struct Request {
        let argv: [String]
        let env: [String: String]?
        let input: String
        let method: String
        let url: String
        let key: String
        let body: [String: Any]
        var what: String { method + " " + url.split(separator: "/v1").last! }
    }

    enum Reply {
        case http(Int, String)
        case curl(Int32)
        case raw(String)
    }

    static let notConnected = Reply.http(401, #"{"message":"x","code":"not_connected"}"#)

    private let lock = NSLock()
    private var _requests: [Request] = []
    private var _keys: Set<String> = []
    private var _replace: (@Sendable (Request) async -> Reply?)?
    private var _runs: [String: [String: Any]] = [:]
    private var _claimedAfter = 2
    private var _changes: [String]?

    var requests: [Request] { locked { _requests } }
    var checkIns: [Request] { requests.filter { $0.what == "POST /check-ins" } }
    /// What the console has, by id.
    var runs: [String: [String: Any]] { locked { _runs } }
    /// Keys that open something.
    var keys: Set<String> { get { locked { _keys } } set { locked { _keys = newValue } } }
    /// What someone asked for, as JSON. nil: a console from before that.
    var changes: [String]? { get { locked { _changes } } set { locked { _changes = newValue } } }
    /// What the computer said about them.
    var answers: [String] {
        requests.filter { $0.what.hasSuffix("/answer") }.map {
            ([$0.what.split(separator: "/")[2].description, $0.body["answer"] as? String, $0.body["reason"] as? String] as [String?])
                .compactMap { $0 }.joined(separator: " ")
        }
    }
    /// Takes the place of an answer. The console has not seen that request.
    var replace: (@Sendable (Request) async -> Reply?)? { get { locked { _replace } } set { locked { _replace = newValue } } }

    func run(
        _ argv: [String], env: [String: String]?, stdin: Data?, currentDirectory: String?,
        onStdoutLine: (@Sendable (String) -> Void)?, onStderrLine: (@Sendable (String) -> Void)?, timeout: TimeInterval?
    ) async throws -> ProcessResult {
        let input = String(decoding: stdin ?? Data(), as: UTF8.self)
        let request = Self.parse(argv, env, input)
        // As the real runner does: curl is stopped with the task.
        if Task.isCancelled { return ProcessResult(exitCode: 130, stdout: Data(), stderr: Data()) }
        locked { _requests.append(request) }
        var reply = await replace?(request)
        if reply == nil { reply = answer(request) }
        switch reply! {
        case .http(let status, let body): return ProcessResult(exitCode: 0, stdout: Data("\(body)\n\(status)".utf8), stderr: Data())
        case .curl(let code): return ProcessResult(exitCode: code, stdout: Data("\n000".utf8), stderr: Data())
        case .raw(let text): return ProcessResult(exitCode: 0, stdout: Data(text.utf8), stderr: Data())
        }
    }

    func answer(_ request: Request) -> Reply {
        locked {
            let person = #"{"name":"Alex Rivera","email":"alex@example.com"}"#
            switch request.what {
            case "POST /connection":
                return .http(201, #"{"data":{"code":"ABCD-EFGH","enterAt":"https://evil.example/x","expiresAt":"2026-01-01T00:15:00Z"}}"#)
            case "GET /connection":
                _claimedAfter -= 1
                return .http(200, _claimedAfter > 0
                    ? #"{"data":{"status":"waiting","owner":null}}"# : #"{"data":{"status":"claimed","owner":\#(person)}}"#)
            case "POST /connection/confirm":
                _keys.insert(request.key)
                return .http(200, #"{"data":{"status":"connected","owner":\#(person)}}"#)
            case "DELETE /connection":
                _keys.remove(request.key)
                return .http(204, "")
            case "POST /check-ins":
                guard _keys.contains(request.key) else { return Self.notConnected }
                for run in request.body["runs"] as! [[String: Any]] { _runs[run["id"] as! String] = run }
                return .http(204, "")
            case "GET /settings-changes":
                guard _keys.contains(request.key) else { return Self.notConnected }
                return _changes.map { .http(200, #"{"data":[\#($0.joined(separator: ","))]}"#) } ?? .http(404, "{}")
            case let what where what.hasPrefix("POST /settings-changes/") && what.hasSuffix("/answer"):
                guard _keys.contains(request.key) else { return Self.notConnected }
                let id = what.split(separator: "/")[2]
                guard let index = _changes?.firstIndex(where: { $0.contains(#""id":\#(id),"#) }) else { return .http(404, "{}") }
                if request.body["answer"] as? String != "waiting" { _changes?.remove(at: index) }
                return .http(204, "")
            default:
                return .http(404, "")
            }
        }
    }

    private static func parse(_ argv: [String], _ env: [String: String]?, _ input: String) -> Request {
        var values: [(String, String)] = []
        for line in input.split(separator: "\n") {
            let parts = line.split(separator: " = ", maxSplits: 1).map(String.init)
            values.append((parts[0], unquoted(parts[1])))
        }
        func first(_ name: String) -> String { values.first { $0.0 == name }?.1 ?? "" }
        let body = (try? JSONSerialization.jsonObject(with: Data(first("data-raw").utf8))) as? [String: Any] ?? [:]
        return Request(
            argv: argv, env: env, input: input, method: first("request"), url: first("url"),
            key: first("header").replacingOccurrences(of: "Authorization: Bearer ", with: ""), body: body
        )
    }

    private static func unquoted(_ text: String) -> String {
        var result = "", escaped = false
        for character in text.dropFirst().dropLast() {
            if escaped {
                result.append(character == "n" ? "\n" : character == "r" ? "\r" : character)
                escaped = false
            } else if character == "\\" {
                escaped = true
            } else {
                result.append(character)
            }
        }
        return result
    }

    private func locked<T>(_ work: () -> T) -> T {
        lock.lock()
        defer { lock.unlock() }
        return work()
    }
}
