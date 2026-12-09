import Testing
@testable import PRAgentCore

struct DiffTests {
    // Built from explicit lines: a multi-line literal would strip the leading space of context lines.
    static let sample = [
        "diff --git a/src/a.ts b/src/a.ts",
        "--- a/src/a.ts",
        "+++ b/src/a.ts",
        "@@ -10,4 +10,4 @@",
        " a",
        "+b",
        " c",
        "-d",
        " e",
        "diff --git a/old.ts b/new.ts",
        "similarity index 90%",
        "rename from old.ts",
        "rename to new.ts",
        "diff --git a/gone.ts b/gone.ts",
        "deleted file mode 100644",
        "--- a/gone.ts",
        "+++ /dev/null",
        "@@ -1,2 +0,0 @@",
        "-x",
        "-y",
        "diff --git a/pnpm-lock.yaml b/pnpm-lock.yaml",
        "--- a/pnpm-lock.yaml",
        "+++ b/pnpm-lock.yaml",
        "@@ -1 +1 @@",
        "-old",
        "+new",
    ].joined(separator: "\n")

    @Test func test_parse_pathsCountsAndCommentableLines() {
        let f = DiffParser.parse(Self.sample)
        #expect(f.map(\.path) == ["src/a.ts", "new.ts", "gone.ts", "pnpm-lock.yaml"])
        #expect(f[0].additions == 1 && f[0].deletions == 1 && f[0].commentableLines == [10, 11, 12, 13])
        #expect(f[1].additions == 0 && f[1].deletions == 0 && f[1].commentableLines.isEmpty)
        #expect(f[2].deletions == 2 && f[2].commentableLines.isEmpty)
    }

    @Test func test_parse_deletedLineStartingWithDashesIsNotAHeader() {
        let diff = [
            "diff --git a/s.sql b/s.sql",
            "--- a/s.sql",
            "+++ b/s.sql",
            "@@ -1,2 +1,2 @@",
            "--- comment",
            "+++ other",
            " keep",
        ].joined(separator: "\n")
        let f = DiffParser.parse(diff)
        #expect(f.count == 1)
        #expect(f[0].additions == 1 && f[0].deletions == 1 && f[0].commentableLines == [1, 2])
    }

    @Test func test_parse_multipleHunksTrackNewLineNumbers() {
        let diff = [
            "diff --git a/m.ts b/m.ts",
            "--- a/m.ts",
            "+++ b/m.ts",
            "@@ -1,1 +1,2 @@",
            " a",
            "+b",
            "@@ -20,1 +21,2 @@",
            " x",
            "+y",
            "\\ No newline at end of file",
        ].joined(separator: "\n")
        #expect(DiffParser.parse(diff)[0].commentableLines == [1, 2, 21, 22])
    }

    @Test func test_parse_crlfContentKeepsFilesSeparate() {
        let diff = [
            "diff --git a/w.txt b/w.txt",
            "--- a/w.txt",
            "+++ b/w.txt",
            "@@ -1,2 +1,3 @@",
            " x\r",
            " y\r",
            "+z\r",
            "diff --git a/n.txt b/n.txt",
            "--- a/n.txt",
            "+++ b/n.txt",
            "@@ -5 +5 @@",
            "-o",
            "+p",
        ].joined(separator: "\n") + "\n"
        let f = DiffParser.parse(diff)
        #expect(f.map(\.path) == ["w.txt", "n.txt"])
        #expect(f[0].additions == 1 && f[0].deletions == 0 && f[0].commentableLines == [1, 2, 3])
        #expect(f[1].additions == 1 && f[1].deletions == 1 && f[1].commentableLines == [5])
        #expect(!DiffFilter.render(f).contains("\n\n"))
    }

    @Test func test_parse_pathWithSpaceDropsTrailingTab() {
        let diff = [
            "diff --git a/my file.ts b/my file.ts",
            "--- a/my file.ts\t",
            "+++ b/my file.ts\t",
            "@@ -1 +1 @@",
            "-a",
            "+b",
            "diff --git a/old name.ts b/new name.ts",
            "rename from old name.ts",
            "rename to new name.ts",
        ].joined(separator: "\n")
        #expect(DiffParser.parse(diff).map(\.path) == ["my file.ts", "new name.ts"])
    }

    @Test func test_parse_quotedPathIsUnquoted() {
        let diff = [
            "diff --git \"a/caf\\303\\251.ts\" \"b/caf\\303\\251.ts\"",
            "--- \"a/caf\\303\\251.ts\"",
            "+++ \"b/caf\\303\\251.ts\"",
            "@@ -1 +1 @@",
            "-a",
            "+b",
        ].joined(separator: "\n")
        #expect(DiffParser.parse(diff).map(\.path) == ["caf\u{e9}.ts"])
    }

    @Test func test_filter_dropsLockfilesAndGenerated() {
        #expect(DiffFilter.isExcluded("apps/web/pnpm-lock.yaml"))
        #expect(DiffFilter.isExcluded("packages/x/dist/index.js"))
        #expect(DiffFilter.isExcluded("dist/index.js"))
        #expect(DiffFilter.isExcluded("a/b.min.js"))
        #expect(!DiffFilter.isExcluded("src/distance.ts"))
        #expect(!DiffFilter.isExcluded("src/a.ts"))
    }

    @Test func test_filter_removesExcludedFiles() {
        let kept = DiffFilter.filter(DiffParser.parse(Self.sample))
        #expect(kept.map(\.path) == ["src/a.ts", "new.ts", "gone.ts"])
    }

    @Test func test_changedLines_sumsAdditionsAndDeletions() {
        #expect(DiffFilter.changedLines(DiffParser.parse(Self.sample)) == 6)
        #expect(DiffFilter.changedLines(DiffFilter.filter(DiffParser.parse(Self.sample))) == 4)
    }

    @Test func test_render_keepsPatchTextOfKeptFiles() {
        let out = DiffFilter.render(DiffFilter.filter(DiffParser.parse(Self.sample)))
        #expect(out.contains("+b"))
        #expect(out.contains("diff --git a/src/a.ts b/src/a.ts"))
        #expect(!out.contains("pnpm-lock"))
    }
}
