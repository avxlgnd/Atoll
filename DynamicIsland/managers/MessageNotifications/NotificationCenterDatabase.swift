//
//  NotificationCenterDatabase.swift
//  DynamicIsland
//
//  macOS keeps a record of the notifications it receives (the list in Notification Center), even
//  when the on-screen banner is switched off. For a WhatsApp message that record contains exactly the
//  lines macOS would show: the sender (for example "~Rayan Salman"), the group, and the message.
//  Read-only; needs Full Disk Access.
//

import Foundation
import SQLite3

enum NotificationCenterDatabase {
    private struct Entry {
        let title: String?
        let subtitle: String?
        let body: String?
    }

    /// Looks for a recent notification with this message text and returns its names.
    /// Retries for a moment, since the record can be written a little after WhatsApp's own database.
    static func names(forBody body: String, isGroup: Bool, attempts: Int = 5) -> NotificationBannerLookup.Names? {
        let target = NotificationBannerLookup.normalize(body)
        guard target.count >= 3 else { return nil }

        for attempt in 0..<max(attempts, 1) {
            // WhatsApp's own records first; if the table layout is not what is expected,
            // fall back to every recent record (the message text itself identifies the right one).
            var entries = recentEntries(whatsAppOnly: true)
            if entries.isEmpty { entries = recentEntries(whatsAppOnly: false) }

            for entry in entries {
                guard let entryBody = entry.body,
                      NotificationBannerLookup.matches(NotificationBannerLookup.normalize(entryBody), target)
                else { continue }

                let title = entry.title?.trimmingCharacters(in: .whitespacesAndNewlines)
                let subtitle = entry.subtitle?.trimmingCharacters(in: .whitespacesAndNewlines)
                if let title, !title.isEmpty {
                    // Group notifications: title = sender, subtitle = group name.
                    return NotificationBannerLookup.Names(
                        sender: title,
                        title: isGroup && subtitle?.isEmpty == false ? subtitle : nil
                    )
                }
            }
            if attempt < attempts - 1 { Thread.sleep(forTimeInterval: 0.5) }
        }
        return nil
    }

    // MARK: - Finding and reading the database

    private static func candidatePaths() -> [String] {
        let home = NSHomeDirectory()
        var paths = [
            home + "/Library/Group Containers/group.com.apple.usernoted/db2/db",
            home + "/Library/Group Containers/group.com.apple.usernoted/db/db"
        ]
        // Older macOS versions keep it under the per-user temporary area: .../T/ -> .../0/
        let temp = (NSTemporaryDirectory() as NSString).deletingLastPathComponent
        let base = (temp as NSString).deletingLastPathComponent
        paths.append(base + "/0/com.apple.notificationcenter/db2/db")
        return paths
    }

    private static func openDatabase() -> (db: OpaquePointer, path: String)? {
        for path in candidatePaths() where FileManager.default.fileExists(atPath: path) {
            var db: OpaquePointer?
            if sqlite3_open_v2(path, &db, SQLITE_OPEN_READONLY | SQLITE_OPEN_NOMUTEX, nil) == SQLITE_OK, let db {
                sqlite3_busy_timeout(db, 300)
                return (db, path)
            }
            if let db { sqlite3_close(db) }
        }
        return nil
    }

    private static func recentEntries(whatsAppOnly: Bool, limit: Int = 40) -> [Entry] {
        guard let (db, _) = openDatabase() else { return [] }
        defer { sqlite3_close(db) }

        let sql = whatsAppOnly
            ? """
              SELECT r.data FROM record r
              JOIN app a ON a.app_id = r.app_id
              WHERE a.identifier LIKE '%whatsapp%'
              ORDER BY r.rowid DESC LIMIT \(limit)
              """
            : "SELECT data FROM record ORDER BY rowid DESC LIMIT \(limit)"

        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { return [] }
        defer { sqlite3_finalize(stmt) }

        var entries: [Entry] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            guard let bytes = sqlite3_column_blob(stmt, 0) else { continue }
            let count = Int(sqlite3_column_bytes(stmt, 0))
            guard count > 0 else { continue }
            if let entry = parse(Data(bytes: bytes, count: count)) { entries.append(entry) }
        }
        return entries
    }

    /// The stored notification is a property list; somewhere inside it are titl / subt / body.
    private static func parse(_ data: Data) -> Entry? {
        guard let plist = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil) else {
            return nil
        }
        let title = findString(["titl", "title"], in: plist)
        let subtitle = findString(["subt", "subtitle"], in: plist)
        let body = findString(["body"], in: plist)
        guard title != nil || body != nil else { return nil }
        return Entry(title: title, subtitle: subtitle, body: body)
    }

    private static func findString(_ keys: [String], in object: Any, depth: Int = 0) -> String? {
        guard depth <= 6 else { return nil }
        if let dictionary = object as? [String: Any] {
            for key in keys {
                if let value = dictionary[key] as? String, !value.isEmpty { return value }
            }
            for value in dictionary.values {
                if let found = findString(keys, in: value, depth: depth + 1) { return found }
            }
        } else if let array = object as? [Any] {
            for value in array {
                if let found = findString(keys, in: value, depth: depth + 1) { return found }
            }
        }
        return nil
    }

    // MARK: - Report (for troubleshooting)

    /// What was found, with names and texts masked (letters become a/A, digits 9).
    static func diagnosticReport() -> String {
        var out = "macOS notification records check\n"
        for path in candidatePaths() {
            out += "\(path): \(FileManager.default.fileExists(atPath: path) ? "exists" : "not found")\n"
        }
        guard let (db, path) = openDatabase() else {
            out += "\nNo notification database could be opened (Full Disk Access needed, or a different location on this macOS).\n"
            return out
        }
        defer { sqlite3_close(db) }
        out += "\nOpened: \(path)\n"

        func rows(_ sql: String, _ read: (OpaquePointer) -> String) -> [String] {
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else {
                return ["(query failed: \(String(cString: sqlite3_errmsg(db))))"]
            }
            defer { sqlite3_finalize(stmt) }
            var result: [String] = []
            while sqlite3_step(stmt) == SQLITE_ROW { result.append(read(stmt)) }
            return result
        }
        func text(_ stmt: OpaquePointer, _ index: Int32) -> String {
            sqlite3_column_text(stmt, index).map { String(cString: $0) } ?? "nil"
        }

        out += "Tables: " + rows("SELECT name FROM sqlite_master WHERE type='table'") { text($0, 0) }.joined(separator: ", ") + "\n"
        out += "record columns: " + rows("PRAGMA table_info(record)") { text($0, 1) }.joined(separator: ", ") + "\n"
        out += "app columns: " + rows("PRAGMA table_info(app)") { text($0, 1) }.joined(separator: ", ") + "\n"
        out += "Records: " + rows("SELECT COUNT(*) FROM record") { text($0, 0) }.joined() + "\n"
        out += "WhatsApp-like apps: " + rows("SELECT identifier FROM app WHERE identifier LIKE '%whats%'") { text($0, 0) }.joined(separator: ", ") + "\n"
        out += "WhatsApp records: " + rows("SELECT COUNT(*) FROM record r JOIN app a ON a.app_id = r.app_id WHERE a.identifier LIKE '%whatsapp%'") { text($0, 0) }.joined() + "\n"

        // Shape of the newest few records (any app), masked.
        out += "\nNewest records (masked):\n"
        var stmt: OpaquePointer?
        if sqlite3_prepare_v2(db, "SELECT data FROM record ORDER BY rowid DESC LIMIT 5", -1, &stmt, nil) == SQLITE_OK, let stmt {
            defer { sqlite3_finalize(stmt) }
            var index = 0
            while sqlite3_step(stmt) == SQLITE_ROW {
                index += 1
                guard let bytes = sqlite3_column_blob(stmt, 0) else { out += "#\(index): empty\n"; continue }
                let data = Data(bytes: bytes, count: Int(sqlite3_column_bytes(stmt, 0)))
                guard let plist = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil) else {
                    out += "#\(index): not a property list (\(data.count) bytes)\n"
                    continue
                }
                let keys = (plist as? [String: Any]).map { Array($0.keys).sorted().joined(separator: ",") } ?? "(not a dictionary)"
                let reqKeys = ((plist as? [String: Any])?["req"] as? [String: Any]).map { Array($0.keys).sorted().joined(separator: ",") } ?? "(none)"
                let entry = parse(data)
                out += "#\(index): keys=\(keys) req=\(reqKeys) titl=\(mask(entry?.title)) subt=\(mask(entry?.subtitle)) body=\(mask(entry?.body))\n"
            }
        }
        return out
    }

    private static func mask(_ value: String?) -> String {
        guard let value, !value.isEmpty else { return "nil" }
        let shaped = value.prefix(40).map { character -> Character in
            if character.isNumber { return "9" }
            if character.isLetter { return character.isUppercase ? "A" : "a" }
            return character
        }
        return "\(String(shaped)) (\(value.count) chars)"
    }
}
