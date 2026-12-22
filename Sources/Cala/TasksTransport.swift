import Foundation
import SQLite3

enum TasksTransport {
    static func configuration() -> URLSessionConfiguration {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.urlCache = nil
        configuration.httpCookieStorage = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        return configuration
    }

    /// Deletes the saved sign-in and returns its token for the caller to revoke. Throws only when it is still saved.
    static func removeCredentials(token: String?, read: () async throws -> String?,
                                  delete: () async throws -> Void) async throws -> String? {
        var saved = token
        if saved == nil { saved = try? await read() }
        try await delete()
        return saved
    }

    /// False when Google may still keep the access: the saved token was unreadable or the request failed.
    static func endAccess(token: String?, revoke: (String) async throws -> Void) async -> Bool {
        guard let token else { return false }
        do { try await revoke(token); return true } catch { return false }
    }

    static func revocationSucceeded(status: Int, body: Data) -> Bool {
        if status == 200 { return true }
        return status == 400 && (try? JSONDecoder().decode(GoogleTokenResponse.self, from: body))?.error == "invalid_token"
    }

    /// True once none is left. URLCache removes them on disk a little later, so the next launch confirms it.
    static func removeLegacyResponses(database: URL, cache: URLCache) -> Bool {
        guard let urls = cachedTasksURLs(database: database) else { return false }
        for url in urls { cache.removeCachedResponse(for: URLRequest(url: url)) }
        return urls.isEmpty
    }

    // URLCache removes responses by request. Read the old request URLs without changing its database.
    private static func cachedTasksURLs(database: URL) -> [URL]? {
        do { _ = try FileManager.default.attributesOfItem(atPath: database.path) } catch let error as CocoaError {
            return error.code == .fileNoSuchFile || error.code == .fileReadNoSuchFile ? [] : nil
        } catch { return nil }
        var db: OpaquePointer?
        let status = sqlite3_open_v2(database.path, &db, SQLITE_OPEN_READONLY, nil)
        defer { sqlite3_close(db) }
        guard status == SQLITE_OK else { return nil }
        sqlite3_busy_timeout(db, 2000)
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, "SELECT request_key FROM cfurl_cache_response", -1, &statement, nil) == SQLITE_OK else { return nil }
        defer { sqlite3_finalize(statement) }
        var urls: [URL] = []
        while true {
            switch sqlite3_step(statement) {
            case SQLITE_DONE: return urls
            case SQLITE_ROW:
                if let key = sqlite3_column_text(statement, 0), let url = URL(string: String(cString: key)),
                   let host = url.host?.lowercased(), host == "tasks.googleapis.com" || host == "oauth2.googleapis.com" {
                    urls.append(url)
                }
            default: return nil
            }
        }
    }
}
