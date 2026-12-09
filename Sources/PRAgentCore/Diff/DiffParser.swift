import Foundation

public struct FileDiff: Equatable, Sendable {
    public let path: String
    public let additions: Int
    public let deletions: Int
    public let patch: String
    /// New-side line numbers of `+` and context lines: the only anchors GitHub accepts for inline comments.
    public let commentableLines: Set<Int>

    public init(path: String, additions: Int, deletions: Int, patch: String, commentableLines: Set<Int>) {
        self.path = path
        self.additions = additions
        self.deletions = deletions
        self.patch = patch
        self.commentableLines = commentableLines
    }
}

public enum DiffParser {
    public static func parse(_ unified: String) -> [FileDiff] {
        var files: [FileDiff] = []
        var builder: Builder?

        // Split on the "\n" scalar: Swift treats "\r\n" as one Character, which would fuse CRLF lines.
        var rawLines = unified.unicodeScalars.split(separator: "\n", omittingEmptySubsequences: false).map { String($0) }
        if rawLines.last == "" { rawLines.removeLast() }

        for line in rawLines {
            if builder?.consumesAsHunkBody(line) == true { builder?.addHunkLine(line); continue }
            if line.hasPrefix("diff --git ") {
                if let done = builder?.build() { files.append(done) }
                builder = Builder(header: line)
            } else {
                builder?.addMetaLine(line)
            }
        }
        if let done = builder?.build() { files.append(done) }
        return files
    }

    private struct Builder {
        var path: String
        var lines: [String]
        var additions = 0
        var deletions = 0
        var commentable: Set<Int> = []
        var oldRemaining = 0
        var newRemaining = 0
        var newLine = 0

        init(header: String) {
            // "diff --git a/<old> b/<new>": take the new side; ---/+++ and rename lines refine it later.
            if let r = header.range(of: " b/", options: .backwards) {
                path = Self.cleanPath(String(header[r.upperBound...]))
            } else {
                path = header
            }
            lines = [header]
        }

        /// Inside a hunk the counts from the `@@` header decide where it ends, so
        /// a removed line such as `--- x` is never mistaken for a file header.
        func consumesAsHunkBody(_ line: String) -> Bool {
            (oldRemaining > 0 || newRemaining > 0) && !line.hasPrefix("diff --git ")
        }

        mutating func addHunkLine(_ line: String) {
            lines.append(line)
            switch line.first {
            case "+":
                additions += 1; newRemaining -= 1
                commentable.insert(newLine); newLine += 1
            case "-":
                deletions += 1; oldRemaining -= 1
            case "\\":
                break
            default: // context; some tools strip the lone space of blank lines
                oldRemaining -= 1; newRemaining -= 1
                commentable.insert(newLine); newLine += 1
            }
        }

        mutating func addMetaLine(_ line: String) {
            lines.append(line)
            if line.hasPrefix("@@") {
                startHunk(line)
            } else if line.hasPrefix("+++ b/") {
                path = Self.cleanPath(String(line.dropFirst(6)))
            } else if line.hasPrefix("+++ \"b/") {
                path = String(Self.cleanPath(String(line.dropFirst(4))).dropFirst(2))
            } else if line.hasPrefix("rename to ") {
                path = Self.cleanPath(String(line.dropFirst(10)))
            }
        }

        /// git appends a tab after paths containing spaces and C-quotes unusual paths.
        private static func unquote(_ s: String) -> String {
            var bytes: [UInt8] = []
            var it = Array(s.utf8)[...]
            while let c = it.popFirst() {
                guard c == UInt8(ascii: "\\"), let n = it.popFirst() else { bytes.append(c); continue }
                if n >= 48 && n <= 55 {
                    var v = Int(n - 48)
                    for _ in 0..<2 {
                        if let d = it.first, d >= 48, d <= 55 { v = v * 8 + Int(d - 48); it.removeFirst() }
                    }
                    bytes.append(UInt8(truncatingIfNeeded: v))
                } else {
                    switch n {
                    case UInt8(ascii: "t"): bytes.append(9)
                    case UInt8(ascii: "n"): bytes.append(10)
                    default: bytes.append(n)
                    }
                }
            }
            return String(decoding: bytes, as: UTF8.self)
        }

        private static func cleanPath(_ raw: String) -> String {
            var p = raw
            while p.hasSuffix("\t") { p.removeLast() }
            if p.hasPrefix("\"") && p.hasSuffix("\"") && p.count >= 2 {
                p = Self.unquote(String(p.dropFirst().dropLast()))
            }
            return p
        }

        private mutating func startHunk(_ header: String) {
            // "@@ -a[,b] +c[,d] @@"
            let parts = header.split(separator: " ")
            guard parts.count >= 3 else { return }
            let old = parts[1].dropFirst().split(separator: ",")
            let new = parts[2].dropFirst().split(separator: ",")
            oldRemaining = old.count > 1 ? Int(old[1]) ?? 1 : 1
            newRemaining = new.count > 1 ? Int(new[1]) ?? 1 : 1
            newLine = Int(new.first ?? "") ?? 1
        }

        func build() -> FileDiff {
            FileDiff(path: path, additions: additions, deletions: deletions,
                     patch: lines.joined(separator: "\n"), commentableLines: commentable)
        }
    }
}
