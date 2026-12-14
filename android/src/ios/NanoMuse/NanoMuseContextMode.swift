//
//  NanoMuseContextMode.swift
//  nanoMuse
//
//  A native port of mksglu/context-mode for this app: tool output above a threshold goes
//  into a local SQLite FTS5 index instead of the request, and the model gets the head of it
//  plus the two calls that read the rest back, ctx_search and ctx_read.
//
//  What differs from the upstream plugin, and why:
//   - No sandbox and no hooks: nanoMuse already runs its own tools. Interception happens
//     where a request is assembled, so the history, the database and the chat UI keep the
//     whole output; only the bytes sent to the model shrink.
//   - No ctx_execute or ctx_batch: the app's own shell_execute already runs code, and
//     routing it through an index would hide its output from the user.
//

import CryptoKit
import Foundation
import SQLite3
import SwiftUI

// MARK: - Policy

enum NanoMuseContextMode {
    /// UserDefaults key for the switch (absent = on).
    static let enabledKey = "nanomuse.contextMode.enabled"
    /// Upstream REPLACE_TRIGGER_BYTES: output at or above this is kept out of the request.
    static let triggerBytes = 4_096
    /// How much of the head travels with the stub.
    static let headChars = 1_200
    /// Longest snippet a search returns.
    static let snippetChars = 800
    /// Chunk size for the index, in characters.
    static let chunkChars = 3_800
    /// ctx_read defaults and ceiling.
    static let readDefaultChars = 4_096
    static let readMaxChars = 32_768

    static var isEnabled: Bool {
        let defaults = UserDefaults.standard
        guard defaults.object(forKey: enabledKey) != nil else { return true }
        return defaults.bool(forKey: enabledKey)
    }

    static func setEnabled(_ enabled: Bool) {
        UserDefaults.standard.set(enabled, forKey: enabledKey)
    }

    // MARK: Request rewrite

    /// Replace every tool result too large to belong in a request with a stub that names the
    /// index entry. Fail-open: anything the store cannot take stays as it was.
    static func applyRequestBudget(_ messages: [AgentMessage]) -> [AgentMessage] {
        guard isEnabled else { return messages }
        var result = messages
        var rewritten = 0
        for (index, message) in messages.enumerated() {
            var parts = message.parts
            var touched = false
            for (partIndex, part) in parts.enumerated() {
                guard case .toolResult(let id, let name, let content, let isError,
                                       let imageData, let imageMime, let pageURL, let linuxPath) = part,
                      content.utf8.count > triggerBytes,
                      !content.contains("<context-mode source=") else { continue }
                guard let stub = stub(label: name + " output", text: content) else { continue }
                parts[partIndex] = .toolResult(
                    id: id, name: name, content: stub, isError: isError,
                    imageData: imageData, imageMimeType: imageMime,
                    pageURL: pageURL, imageLinuxPath: linuxPath
                )
                touched = true
                rewritten += 1
            }
            if touched {
                result[index].parts = parts
            }
        }
        if rewritten > 0 {
            AppLogger(category: "ContextMode").info("[ctx] kept \(rewritten) tool result(s) out of the request")
        }
        return rewritten > 0 ? result : messages
    }

    /// Store the text and answer with what the model sees instead of it.
    private static func stub(label: String, text: String) -> String? {
        guard let stored = NanoMuseContextStore.shared.remember(label: label, text: text) else { return nil }
        let head = String(text.prefix(headChars))
        let kept = max(0, stored.bytes - head.utf8.count)
        return """
        <context-mode source="\(stored.id)" bytes="\(stored.bytes)" kept-out="\(kept)">
        \(head)
        …
        \(kept) bytes of this output stayed out of the request. Search it with ctx_search, or read it with ctx_read(id: \(stored.id)). The whole output is still in the app.
        </context-mode>
        """
    }

    // MARK: Tools

    /// Definitions appended to the agent's tool list while the switch is on.
    static func toolDefinitions() -> [AgentToolDefinition] {
        [
            AgentToolDefinition(
                name: "ctx_search",
                description: "Search output that was kept out of the request: shell, file_read and browser results above 4 KB are indexed locally. Returns the matching parts, each with its source id and position, at most 800 characters each.",
                parameters: [
                    "tool_title": AgentToolParam(type: .string, description: "A concise 5-10 word summary of what this call does, shown to the user. Use the same language as the user."),
                    "queries": AgentToolParam(type: .string, description: "One search query, or several separated by | or a newline. Each is matched against the index on its own."),
                    "limit": AgentToolParam(type: .integer, description: "How many matches to return in total (default 8, at most 20)."),
                ],
                required: ["tool_title", "queries"],
                propertyOrdering: ["tool_title", "queries", "limit"]
            ),
            AgentToolDefinition(
                name: "ctx_read",
                description: "Read a kept-out output by its source id, in slices. The id comes from a context-mode stub or from ctx_search.",
                parameters: [
                    "tool_title": AgentToolParam(type: .string, description: "A concise 5-10 word summary of what this call does, shown to the user. Use the same language as the user."),
                    "id": AgentToolParam(type: .string, description: "The source id, for example ctx-1a2b3c4d5e6f."),
                    "offset": AgentToolParam(type: .integer, description: "Character offset to start at (default 0); the stub's head is the first part of the source."),
                    "length": AgentToolParam(type: .integer, description: "Characters to return (default 4096, at most 32768)."),
                ],
                required: ["tool_title", "id"],
                propertyOrdering: ["tool_title", "id", "offset", "length"]
            ),
            AgentToolDefinition(
                name: "ctx_stats",
                description: "How much tool output this device's context-mode index holds.",
                parameters: [
                    "tool_title": AgentToolParam(type: .string, description: "A concise 5-10 word summary of what this call does, shown to the user. Use the same language as the user."),
                ],
                required: ["tool_title"],
                propertyOrdering: ["tool_title"]
            ),
        ]
    }

    static func runSearch(_ arguments: String) -> String {
        guard let object = jsonObject(arguments),
              let queries = splitQueries(object["queries"]),
              !queries.isEmpty else {
            return "Error: ctx_search needs queries, for example {\"queries\": \"timeout | retry\"}."
        }
        let limit = min(max((object["limit"] as? Int) ?? 8, 1), 20)
        return NanoMuseContextStore.shared.search(queries: queries, limit: limit)
    }

    static func runRead(_ arguments: String) -> String {
        guard let object = jsonObject(arguments),
              let id = object["id"] as? String, !id.isEmpty else {
            return "Error: ctx_read needs an id, for example {\"id\": \"ctx-1a2b3c4d5e6f\"}."
        }
        let offset = max((object["offset"] as? Int) ?? 0, 0)
        let length = min(max((object["length"] as? Int) ?? readDefaultChars, 1), readMaxChars)
        return NanoMuseContextStore.shared.read(id: id, offset: offset, length: length)
    }

    static func runStats() -> String {
        NanoMuseContextStore.shared.stats()
    }

    private static func jsonObject(_ text: String) -> [String: Any]? {
        guard let data = text.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        return object
    }

    /// The parameter is one string: a single query, or several split on | or newlines.
    private static func splitQueries(_ value: Any?) -> [String]? {
        if let list = value as? [String] { return list.filter { !$0.isEmpty } }
        if let list = value as? [Any] {
            let strings = list.compactMap { $0 as? String }.filter { !$0.isEmpty }
            return strings.isEmpty ? nil : strings
        }
        guard let text = value as? String else { return nil }
        let parts = text
            .replacingOccurrences(of: "\n", with: "|")
            .components(separatedBy: "|")
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        return parts.isEmpty ? nil : parts
    }
}

// MARK: - Store

/// One SQLite file per install, under the config directory: sources, their chunks, and an
/// FTS5 table over the chunks.
final class NanoMuseContextStore {
    static let shared = NanoMuseContextStore()

    private let queue = DispatchQueue(label: "nanomuse.context-mode.store")
    private var handle: OpaquePointer?

    private var databaseURL: URL {
        AIChatViewModel.minisConfigRoot
            .appendingPathComponent("context-mode", isDirectory: true)
            .appendingPathComponent("context.db")
    }

    // MARK: Open

    private func database() -> OpaquePointer? {
        if let handle { return handle }
        let url = databaseURL
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        var opened: OpaquePointer?
        let status = url.path.withCString { path in
            sqlite3_open_v2(path, &opened,
                            SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX,
                            nil)
        }
        guard status == SQLITE_OK, let opened else { return nil }
        sqlite3_busy_timeout(opened, 5_000)
        let schema = """
        PRAGMA journal_mode=WAL;
        CREATE TABLE IF NOT EXISTS source(id TEXT PRIMARY KEY, label TEXT NOT NULL, bytes INTEGER NOT NULL, created REAL NOT NULL, text TEXT NOT NULL);
        CREATE TABLE IF NOT EXISTS chunk(source TEXT NOT NULL, seq INTEGER NOT NULL, text TEXT NOT NULL, PRIMARY KEY(source, seq));
        CREATE VIRTUAL TABLE IF NOT EXISTS chunk_fts USING fts5(text, source UNINDEXED, seq UNINDEXED, tokenize='unicode61');
        """
        let schemaStatus = schema.withCString { sqlite3_exec(opened, $0, nil, nil, nil) }
        guard schemaStatus == SQLITE_OK else {
            sqlite3_close(opened)
            return nil
        }
        handle = opened
        return opened
    }

    private static let transientDestructor = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

    @discardableResult
    private func run(_ sql: String, _ bind: (OpaquePointer) -> Void = { _ in }) -> Bool {
        guard let db = database() else { return false }
        var statement: OpaquePointer?
        let status = sql.withCString { sqlite3_prepare_v2(db, $0, -1, &statement, nil) }
        guard status == SQLITE_OK, let statement else { return false }
        defer { sqlite3_finalize(statement) }
        bind(statement)
        return sqlite3_step(statement) == SQLITE_DONE
    }

    private func bind(_ statement: OpaquePointer, _ index: Int32, _ value: String) {
        _ = value.withCString { sqlite3_bind_text(statement, index, $0, -1, Self.transientDestructor) }
    }

    private func bind(_ statement: OpaquePointer, _ index: Int32, _ value: Int) {
        sqlite3_bind_int64(statement, index, Int64(value))
    }

    private func bind(_ statement: OpaquePointer, _ index: Int32, _ value: Double) {
        sqlite3_bind_double(statement, index, value)
    }

    // MARK: Remember

    /// Index the text under a content-addressed id. Answers nil when the store cannot take it.
    func remember(label: String, text: String) -> (id: String, bytes: Int)? {
        let bytes = text.utf8.count
        let digest = SHA256.hash(data: Data(text.utf8))
        let sourceID = "ctx-" + String(digest.map { String(format: "%02x", $0) }.joined().prefix(12))
        return queue.sync { () -> (id: String, bytes: Int)? in
            guard let db = database() else { return nil }
            var check: OpaquePointer?
            if sqlite3_prepare_v2(db, "SELECT 1 FROM source WHERE id = ? LIMIT 1", -1, &check, nil) == SQLITE_OK,
               let check {
                bind(check, 1, sourceID)
                let found = sqlite3_step(check) == SQLITE_ROW
                sqlite3_finalize(check)
                if found { return (sourceID, bytes) }
            }
            let inserted = run("INSERT INTO source(id, label, bytes, created, text) VALUES(?, ?, ?, ?, ?)") { statement in
                self.bind(statement, 1, sourceID)
                self.bind(statement, 2, label)
                self.bind(statement, 3, bytes)
                self.bind(statement, 4, Date().timeIntervalSince1970)
                self.bind(statement, 5, text)
            }
            guard inserted else { return nil }
            for (seq, piece) in Self.chunks(of: text).enumerated() {
                run("INSERT OR REPLACE INTO chunk(source, seq, text) VALUES(?, ?, ?)") { statement in
                    self.bind(statement, 1, sourceID)
                    self.bind(statement, 2, seq)
                    self.bind(statement, 3, piece)
                }
                run("INSERT INTO chunk_fts(text, source, seq) VALUES(?, ?, ?)") { statement in
                    self.bind(statement, 1, piece)
                    self.bind(statement, 2, sourceID)
                    self.bind(statement, 3, seq)
                }
            }
            return (sourceID, bytes)
        }
    }

    /// Split on line boundaries, at most chunkChars characters a piece.
    static func chunks(of text: String) -> [String] {
        var pieces: [String] = []
        var current = ""
        for line in text.split(separator: "\n", omittingEmptySubsequences: false) {
            let addition = current.isEmpty ? String(line) : "\n" + line
            if current.count + addition.count > NanoMuseContextMode.chunkChars, !current.isEmpty {
                pieces.append(current)
                current = String(line)
            } else {
                current += addition
            }
            while current.count > NanoMuseContextMode.chunkChars {
                let cut = current.index(current.startIndex, offsetBy: NanoMuseContextMode.chunkChars)
                pieces.append(String(current[current.startIndex..<cut]))
                current = String(current[cut...])
            }
        }
        if !current.isEmpty { pieces.append(current) }
        return pieces
    }

    // MARK: Search

    func search(queries: [String], limit: Int) -> String {
        queue.sync {
            guard let db = database() else { return "The context index is not available on this device." }
            var seen = Set<String>()
            var lines: [String] = []
            for query in queries {
                let match = Self.matchExpression(query)
                guard !match.isEmpty else { continue }
                var statement: OpaquePointer?
                let sql = "SELECT source, seq, snippet(chunk_fts, 0, '[', ']', '…', 14) FROM chunk_fts WHERE chunk_fts MATCH ? ORDER BY bm25(chunk_fts) LIMIT ?"
                let prepared = sql.withCString { sqlite3_prepare_v2(db, $0, -1, &statement, nil) }
                guard prepared == SQLITE_OK, let statement else { continue }
                defer { sqlite3_finalize(statement) }
                bind(statement, 1, match)
                sqlite3_bind_int64(statement, 2, Int64(max(limit, 1)))
                while sqlite3_step(statement) == SQLITE_ROW, lines.count < limit {
                    let source = sqlite3_column_text(statement, 0).map { String(cString: $0) } ?? ""
                    let seq = Int(sqlite3_column_int64(statement, 1))
                    let snippet = sqlite3_column_text(statement, 2).map { String(cString: $0) } ?? ""
                    guard seen.insert(source + "#" + String(seq)).inserted else { continue }
                    let label = self.label(for: source) ?? source
                    lines.append(label + " · " + source + " #" + String(seq) + "\n" + String(snippet.prefix(NanoMuseContextMode.snippetChars)))
                }
            }
            guard !lines.isEmpty else {
                return "Nothing in the index matches " + queries.joined(separator: ", ") + ". The kept-out output is whole: ctx_read(id: …) reads one by id."
            }
            return "Kept-out output that matches:\n\n" + lines.joined(separator: "\n\n")
        }
    }

    private func label(for source: String) -> String? {
        guard let db = database() else { return nil }
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, "SELECT label FROM source WHERE id = ? LIMIT 1", -1, &statement, nil) == SQLITE_OK,
              let statement else { return nil }
        defer { sqlite3_finalize(statement) }
        bind(statement, 1, source)
        guard sqlite3_step(statement) == SQLITE_ROW, let text = sqlite3_column_text(statement, 0) else { return nil }
        return String(cString: text)
    }

    /// FTS5 syntax from a plain sentence: every word quoted, joined with OR.
    static func matchExpression(_ query: String) -> String {
        let words = query.split { $0.isWhitespace || $0.isPunctuation }
            .map { $0.replacingOccurrences(of: "\"", with: "") }
            .filter { !$0.isEmpty }
        guard !words.isEmpty else { return "" }
        return words.map { "\"" + $0 + "\"" }.joined(separator: " OR ")
    }

    // MARK: Read

    func read(id: String, offset: Int, length: Int) -> String {
        queue.sync {
            guard let db = database() else { return "The context index is not available on this device." }
            var statement: OpaquePointer?
            guard sqlite3_prepare_v2(db, "SELECT text FROM source WHERE id = ? LIMIT 1", -1, &statement, nil) == SQLITE_OK,
                  let statement else { return "Could not read " + id + "." }
            defer { sqlite3_finalize(statement) }
            bind(statement, 1, id)
            guard sqlite3_step(statement) == SQLITE_ROW, let text = sqlite3_column_text(statement, 0) else {
                return "No kept-out output with id " + id + ". Call ctx_search first, or read the tool output in the chat."
            }
            let full = String(cString: text)
            let total = full.count
            guard offset < total else {
                return id + " is " + String(total) + " characters long; offset " + String(offset) + " is past its end."
            }
            let start = full.index(full.startIndex, offsetBy: offset)
            let end = full.index(start, offsetBy: min(length, total - offset))
            let slice = String(full[start..<end])
            let last = offset + slice.count
            let footer = last < total
                ? "\n… (" + String(total - last) + " more characters; ctx_read(id: " + id + ", offset: " + String(last) + ") reads the next part)"
                : ""
            return id + " [" + String(offset) + "..<" + String(last) + " of " + String(total) + " characters]\n" + slice + footer
        }
    }

    // MARK: Stats

    func stats() -> String {
        queue.sync {
            guard let db = database() else { return "The context index is not available on this device." }
            var sources = 0
            var bytes = 0
            var chunks = 0
            var statement: OpaquePointer?
            if sqlite3_prepare_v2(db, "SELECT COUNT(*), COALESCE(SUM(bytes), 0) FROM source", -1, &statement, nil) == SQLITE_OK,
               let statement {
                if sqlite3_step(statement) == SQLITE_ROW {
                    sources = Int(sqlite3_column_int64(statement, 0))
                    bytes = Int(sqlite3_column_int64(statement, 1))
                }
                sqlite3_finalize(statement)
            }
            statement = nil
            if sqlite3_prepare_v2(db, "SELECT COUNT(*) FROM chunk", -1, &statement, nil) == SQLITE_OK, let statement {
                if sqlite3_step(statement) == SQLITE_ROW { chunks = Int(sqlite3_column_int64(statement, 0)) }
                sqlite3_finalize(statement)
            }
            return "context-mode: " + String(sources) + " output(s), " + String(chunks) + " chunk(s), "
                + Self.size(bytes) + " kept out of requests. Switch is "
                + (NanoMuseContextMode.isEnabled ? "on" : "off") + " (Settings, Context mode)."
        }
    }

    static func size(_ bytes: Int) -> String {
        let formatter = ByteCountFormatter()
        formatter.countStyle = .file
        return formatter.string(fromByteCount: Int64(bytes))
    }

    // MARK: Purge

    func purge() {
        queue.sync {
            guard let db = database() else { return }
            _ = sqlite3_exec(db, "DELETE FROM chunk_fts; DELETE FROM chunk; DELETE FROM source; VACUUM;", nil, nil, nil)
        }
    }
}

// MARK: - Settings page

/// Settings, Context mode: the switch, what the index holds, and the way to empty it.
struct NanoMuseContextModeView: View {
    @AppStorage(NanoMuseContextMode.enabledKey) private var enabled = true
    @State private var summary = ""
    @State private var cleared = false

    var body: some View {
        NanoMusePage(title: AppLocalized("Context mode")) {
            VStack(alignment: .leading, spacing: 0) {
                NanoMuseCard {
                    NanoMuseToggleRow(title: AppLocalized("Keep tool output out of requests"), isOn: $enabled)
                    NanoMuseRowDivider()
                    NanoMuseActionRow(title: cleared ? AppLocalized("Cleared") : AppLocalized("Clear the index"), chevron: false) {
                        NanoMuseContextStore.shared.purge()
                        cleared = true
                        summary = NanoMuseContextStore.shared.stats()
                    }
                }
                NanoMuseCaption(text: AppLocalized("Shell, file and browser output above 4 KB is indexed on this iPhone instead of being sent whole. The model gets the beginning and the two calls that read the rest, ctx_search and ctx_read, so a long log no longer fills the context window. The chat still shows every output in full."))
            }
            NanoMuseCard {
                Text(summary)
                    .font(.system(size: 12, design: .monospaced))
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(16)
            }
        }
        .onAppear { summary = NanoMuseContextStore.shared.stats() }
    }
}

