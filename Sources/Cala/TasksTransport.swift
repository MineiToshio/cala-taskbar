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

    static func removeLegacyResponses(database: URL, cache: URLCache) -> Bool {
        guard let urls = cachedTasksURLs(database: database) else { return false }
        for url in urls { cache.removeCachedResponse(for: URLRequest(url: url)) }
        return true
    }

    // URLCache removes responses by request. Read the old request URLs without changing its database.
    private static func cachedTasksURLs(database: URL) -> [URL]? {
        var db: OpaquePointer?
        let status = sqlite3_open_v2(database.path, &db, SQLITE_OPEN_READONLY | SQLITE_OPEN_NOFOLLOW, nil)
        defer { sqlite3_close(db) }
        guard status == SQLITE_OK else {
            // In an installation that never had a shared cache, there is nothing to migrate.
            if status == SQLITE_CANTOPEN, (try? database.checkResourceIsReachable()) == false { return [] }
            return nil
        }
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
