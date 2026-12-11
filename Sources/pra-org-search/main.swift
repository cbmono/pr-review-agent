import Foundation

// Read-only MCP server (stdio, newline-delimited JSON-RPC) for the review runs: one tool, GitHub code search across
// the given orgs. The query goes to `gh search code` after `--`, so it can never become a flag.
// Usage: pra-org-search --gh <path> --owner <org> [--owner <org> ...] [--token-command <path> [--token-arg <arg> ...]]
// With a token command, gh runs with the token it prints (GH_TOKEN), so searches use the reviewer's identity.

var ghPath = "gh"
var owners: [String] = []
var tokenCommand: String?
var tokenArgs: [String] = []
var argv = CommandLine.arguments.dropFirst()
while let arg = argv.popFirst() {
    switch arg {
    case "--gh": if let v = argv.popFirst() { ghPath = v }
    case "--owner": if let v = argv.popFirst() { owners.append(v) }
    case "--token-command": if let v = argv.popFirst() { tokenCommand = v }
    case "--token-arg": if let v = argv.popFirst() { tokenArgs.append(v) }
    default: break
    }
}

/// Same lifetime as the app's: the command hands out tokens valid for at least 45 minutes.
let tokenTTL: TimeInterval = 45 * 60
var cachedToken: (value: String, at: Date)?

/// The token command's token, cached; an error text when it fails. The token itself is never written anywhere.
@MainActor func reviewerToken() -> Result<String, TokenFailure> {
    if let cached = cachedToken, Date().timeIntervalSince(cached.at) < tokenTTL { return .success(cached.value) }
    guard let tokenCommand else { return .failure(TokenFailure(message: "no token command")) }
    let process = Process()
    process.executableURL = URL(fileURLWithPath: tokenCommand)
    process.arguments = tokenArgs
    let out = Pipe()
    process.standardOutput = out
    process.standardError = FileHandle.nullDevice
    do { try process.run() } catch { return .failure(TokenFailure(message: "token command could not start")) }
    let deadline = Date().addingTimeInterval(30)
    while process.isRunning && Date() < deadline { Thread.sleep(forTimeInterval: 0.05) }
    if process.isRunning {
        process.terminate()
        return .failure(TokenFailure(message: "token command timed out"))
    }
    let token = String(decoding: out.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        .trimmingCharacters(in: .whitespacesAndNewlines)
    guard process.terminationStatus == 0 else {
        return .failure(TokenFailure(message: "token command exited \(process.terminationStatus)"))
    }
    guard !token.isEmpty, !token.contains(where: \.isWhitespace) else {
        return .failure(TokenFailure(message: "token command printed no single token"))
    }
    cachedToken = (token, Date())
    return .success(token)
}

struct TokenFailure: Error { let message: String }

let maxFiles = 30
let maxLinesPerFile = 3

let tool: [String: Any] = [
    "name": "search_code",
    "description": """
        GitHub code search over the default branch of every repository in the organisation. Use it to find uses of a \
        name in other repositories. The query is exact words or an identifier, optionally with qualifiers such as \
        repo:owner/name, path:apps/ or language:typescript. Returns up to \(maxFiles) files with their matching lines. \
        GitHub allows about 10 searches a minute, so search the exact names that matter.
        """,
    "inputSchema": [
        "type": "object",
        "required": ["query"],
        "properties": ["query": ["type": "string", "description": "Search terms, e.g. MyEnum or \"MyEnum\" -repo:org/self"]],
    ],
]

@MainActor func send(_ message: [String: Any]) {
    guard var data = try? JSONSerialization.data(withJSONObject: message) else { return }
    data.append(0x0A)
    FileHandle.standardOutput.write(data)
}

@MainActor func reply(_ id: Any, _ result: [String: Any]) {
    send(["jsonrpc": "2.0", "id": id, "result": result])
}

/// Runs gh; on a rate limit waits and retries twice, since GitHub's code search allows about 10 calls a minute. A
/// token-command token GitHub refuses is fetched again once.
@MainActor func search(_ query: String) -> (text: String, isError: Bool) {
    var refetched = false
    for attempt in 0..<3 {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: ghPath)
        if tokenCommand != nil {
            switch reviewerToken() {
            case .success(let token):
                process.environment = ProcessInfo.processInfo.environment.merging(["GH_TOKEN": token]) { _, new in new }
            case .failure(let failure):
                return ("Search unavailable: \(failure.message). Continue without it.", true)
            }
        }
        process.arguments = ["search", "code", "--limit", "\(maxFiles)", "--json", "repository,path,textMatches"]
            + owners.flatMap { ["--owner", $0] } + ["--", query]
        let out = Pipe(), err = Pipe()
        process.standardOutput = out
        process.standardError = err
        do { try process.run() } catch { return ("Search failed to start: \(error)", true) }
        let data = out.fileHandleForReading.readDataToEndOfFile()
        let errText = String(decoding: err.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        process.waitUntilExit()
        if process.terminationStatus == 0 { return (format(data), false) }
        if tokenCommand != nil, !refetched, errText.range(of: #"(?i)HTTP 401|bad credentials"#, options: .regularExpression) != nil {
            cachedToken = nil
            refetched = true
            continue
        }
        let limited = errText.range(of: #"(?i)rate limit|HTTP 403|HTTP 429"#, options: .regularExpression) != nil
        if limited, attempt < 2 { Thread.sleep(forTimeInterval: 20); continue }
        return (limited ? "GitHub code search rate limit reached. Continue without it." : "Search failed: \(errText.prefix(300))", true)
    }
    return ("Search failed.", true)
}

@MainActor func format(_ data: Data) -> String {
    guard let hits = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] else { return "Search returned no readable results." }
    if hits.isEmpty { return "No matches on the default branches." }
    var lines = ["Default-branch matches (\(hits.count) file\(hits.count == 1 ? "" : "s")\(hits.count == maxFiles ? ", more may exist" : "")):"]
    for hit in hits {
        let repo = (hit["repository"] as? [String: Any])?["nameWithOwner"] as? String ?? "?"
        let path = hit["path"] as? String ?? "?"
        lines.append("\(repo) \(path)")
        let fragments = (hit["textMatches"] as? [[String: Any]] ?? []).compactMap { $0["fragment"] as? String }
        var seen = Set<String>()
        let matching = fragments.flatMap { $0.split(separator: "\n") }
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty && seen.insert($0).inserted }
        for line in matching.prefix(maxLinesPerFile) { lines.append("  " + String(line.prefix(200))) }
    }
    return lines.joined(separator: "\n")
}

while let line = readLine() {
    guard let message = (try? JSONSerialization.jsonObject(with: Data(line.utf8))) as? [String: Any],
          let id = message["id"] else { continue }  // notifications need no answer
    let params = message["params"] as? [String: Any] ?? [:]
    switch message["method"] as? String ?? "" {
    case "initialize":
        reply(id, [
            "protocolVersion": params["protocolVersion"] as? String ?? "2025-06-18",
            "capabilities": ["tools": [String: Any]()],
            "serverInfo": ["name": "org", "version": "1"],
        ])
    case "tools/list":
        reply(id, ["tools": [tool]])
    case "tools/call":
        let query = ((params["arguments"] as? [String: Any])?["query"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard params["name"] as? String == "search_code", !query.isEmpty else {
            reply(id, ["content": [["type": "text", "text": "Unknown tool or empty query."]], "isError": true])
            continue
        }
        let (text, isError) = search(query)
        reply(id, ["content": [["type": "text", "text": text]], "isError": isError])
    case "ping":
        reply(id, [:])
    default:
        send(["jsonrpc": "2.0", "id": id, "error": ["code": -32601, "message": "Method not found"]])
    }
}
