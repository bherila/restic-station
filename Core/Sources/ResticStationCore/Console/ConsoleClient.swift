import Foundation

/// Talks to a console's API for computers (`docs/computer-api.yaml` in
/// bherila/restic-station-web), through `curl`.
///
/// `curl` because Core has no HTTP code of its own: it uses the system's
/// certificates and proxy settings, and it runs in a process that can be
/// stopped. The key and the body go in through standard input, so they are
/// never in an argument list or a file. Redirects are not followed.
public struct ConsoleClient: Sendable {
    public struct Answer: Equatable, Sendable {
        public let status: Int
        public let body: Data

        /// Only with the code: a proxy on the way may also answer 401.
        var saysNotConnected: Bool {
            struct Refusal: Decodable { let code: String }
            return status == 401 && (try? JSONDecoder().decode(Refusal.self, from: body))?.code == "not_connected"
        }
    }

    static let timeout: TimeInterval = 20

    let runner: any ProcessRunning
    let curl: String?

    public init(runner: any ProcessRunning = DefaultProcessRunner()) {
        self.init(runner: runner, curl: Self.findCurl())
    }

    init(runner: any ProcessRunning, curl: String?) {
        self.runner = runner
        self.curl = curl
    }

    static func findCurl(searchPath: String? = ProcessInfo.processInfo.environment["PATH"]) -> String? {
        let folders = ["/usr/bin", "/bin", "/usr/local/bin"] + (searchPath ?? "").split(separator: ":").map(String.init)
        return folders.lazy.filter { $0.hasPrefix("/") }.map { $0 + "/curl" }.first(where: FileManager.default.isExecutableFile)
    }

    func send(_ method: String, _ path: String, address: String, key: String, body: Data? = nil) async throws -> Answer {
        guard let curl else { throw ConsoleError.curlMissing }
        var settings = [
            ("url", address + "/api/computer/v1" + path),
            ("request", method),
            ("header", "Authorization: Bearer " + key),
            ("header", "Accept: application/json"),
        ]
        if let body {
            settings += [("header", "Content-Type: application/json"), ("data-raw", String(decoding: body, as: UTF8.self))]
        }
        let input = settings.map { "\($0.0) = \(Self.quoted($0.1))\n" }.joined()
        let argv = [
            curl, "--disable", "--config", "-", "--silent", "--show-error", "--globoff",
            "--proto", address.hasPrefix("http://") ? "=http" : "=https",
            "--connect-timeout", "10", "--max-time", String(Int(Self.timeout)),
            // With the time limit, also a limit on how much a console can make us read.
            "--limit-rate", "500K", "--write-out", "\\n%{http_code}",
        ]
        // Without TLS a proxy would see the key. This is this computer only.
        let direct = address.hasPrefix("http://") ? ["--noproxy", "*"] : []
        let result: ProcessResult
        do {
            result = try await runner.run(
                argv + direct, env: nil, stdin: Data(input.utf8), currentDirectory: nil,
                onStdoutLine: nil, onStderrLine: nil, timeout: Self.timeout + 5
            )
        } catch let error as ProcessRunnerError {
            throw ConsoleError.unreachable(error == .timeout ? "it took too long." : "curl couldn't be started.")
        }
        guard result.exitCode == 0 else {
            throw ConsoleError.unreachable(Self.reason(result.exitCode))
        }
        guard result.outputComplete, let end = result.stdout.lastIndex(of: UInt8(ascii: "\n")),
              let status = Int(String(decoding: result.stdout[result.stdout.index(after: end)...], as: UTF8.self)) else {
            throw ConsoleError.unexpectedAnswer
        }
        return Answer(status: status, body: Data(result.stdout[..<end]))
    }

    /// curl's config file format: a value in quotes, with these escapes.
    static func quoted(_ value: String) -> String {
        let escaped = value.replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
            .replacingOccurrences(of: "\n", with: "\\n")
            .replacingOccurrences(of: "\r", with: "\\r")
        return "\"\(escaped)\""
    }

    private static func reason(_ exitCode: Int32) -> String {
        switch exitCode {
        case 5, 6: return "its name wasn't found."
        case 7: return "nothing answers there."
        case 28: return "it took too long."
        case 35, 51, 53, 54, 58, 59, 60, 66, 77, 80, 82, 83, 90, 91: return "its HTTPS certificate can't be trusted."
        default: return "curl stopped with code \(exitCode)."
        }
    }
}
