import Foundation

/// Defence in depth for automatic fields. Report notes and contact addresses bypass this scanner.
enum Redactor {
    private static let routes: [[UInt8]] = [
        "tasks.google.com/task/", "/users/@me/lists/", "/r/eventedit/", "/tasks/v1/lists/",
        "/calendars/", "ical://ekevent/", "?eid=", "&eid="
    ].map { Array($0.utf8) }
    private static let taskSuffix = Array("/tasks/".utf8)
    private static let eventSuffix = Array("/events/".utf8)
    private static let authorization = Array("authorization:".utf8)
    private static let access = Array("ya29.".utf8)
    private static let refresh = Array("1//".utf8)
    private static let escapedRefresh = Array(#"1\/\/"#.utf8)
    private static let id = Array(#""id""#.utf8)
    private static let authKey = Array(#""authorization""#.utf8)

    static func clean(_ text: String) -> String {
        let input = Array(text.utf8)
        var output: [UInt8] = []
        var cursor = 0
        var start = 0

        func matches(_ pattern: [UInt8], at index: Int, ignoringCase: Bool = false) -> Bool {
            guard index + pattern.count <= input.count else { return false }
            for offset in pattern.indices {
                let byte = input[index + offset]
                if (ignoringCase && (65...90).contains(byte) ? byte + 32 : byte) != pattern[offset] { return false }
            }
            return true
        }

        func replace(_ range: Range<Int>, with marker: String) {
            guard !range.isEmpty else { return }
            output.append(contentsOf: input[start..<range.lowerBound])
            output.append(contentsOf: marker.utf8)
            start = range.upperBound
        }

        func endOfToken(from index: Int, pathSegment: Bool = false) -> Int {
            var end = index
            while end < input.count {
                let b = input[end]
                if b <= 32 || b == 34 || b == 39 || b == 60 || b == 62 || b == 38 || b == 44 ||
                    b == 59 || b == 93 || b == 125 || b == 41 || (pathSegment && (b == 47 || b == 63 || b == 35)) { break }
                end += 1
            }
            return end
        }

        func scrubSegment(at index: Int) -> Int {
            guard index < input.count, input[index] != 123 else { return index }
            let end = endOfToken(from: index, pathSegment: true)
            replace(index..<end, with: "<google-id>")
            return end
        }

        func skipSpace(from index: Int, acrossLines: Bool) -> Int {
            var end = index
            while end < input.count && (input[end] == 32 || input[end] == 9 ||
                  (acrossLines && (input[end] == 10 || input[end] == 13))) { end += 1 }
            return end
        }

        func endOfString(from index: Int) -> Int {
            var end = index
            while end < input.count && input[end] != 34 {
                end += input[end] == 92 && end + 1 < input.count ? 2 : 1
            }
            return end
        }

        while cursor < input.count {
            let byte = input[cursor]
            if byte == 34, let key = [Self.id, Self.authKey].first(where: { matches($0, at: cursor, ignoringCase: true) }) {
                var value = skipSpace(from: cursor + key.count, acrossLines: true)
                if value < input.count, input[value] == 58 {
                    value = skipSpace(from: value + 1, acrossLines: true)
                    if value < input.count {
                        let quoted = input[value] == 34
                        let end = quoted ? endOfString(from: value + 1) : endOfToken(from: value)
                        let marker = key == Self.id ? "<google-id>" : "<token>"
                        if quoted {
                            replace((value + 1)..<end, with: marker)
                        } else {
                            replace(value..<end, with: "\"" + marker + "\"")
                        }
                        cursor = quoted ? min(end + 1, input.count) : end
                        continue
                    }
                }
                cursor += key.count
                continue
            }
            if (byte == 65 || byte == 97), (cursor == 0 || !isWord(input[cursor - 1])),
               matches(authorization, at: cursor, ignoringCase: true) {
                let value = skipSpace(from: cursor + authorization.count, acrossLines: false)
                var end = value
                while end < input.count {
                    if input[end] == 10 || input[end] == 13 {
                        var next = end + 1
                        if input[end] == 13, next < input.count, input[next] == 10 { next += 1 }
                        guard next < input.count, input[next] == 32 || input[next] == 9 else { break }
                        end = next
                    } else {
                        end += 1
                    }
                }
                replace(value..<end, with: "<token>")
                cursor = end
                continue
            }
            if (byte == 121 || byte == 49), (cursor == 0 || !isWord(input[cursor - 1])),
               let prefix = [access, refresh, escapedRefresh].first(where: { matches($0, at: cursor) }) {
                let end = endOfToken(from: cursor + prefix.count)
                replace(cursor..<end, with: "<token>")
                cursor = end
                continue
            }
            if byte == 116 || byte == 84 || byte == 47 || byte == 105 || byte == 73 || byte == 63 || byte == 38,
               let route = routes.firstIndex(where: { matches($0, at: cursor, ignoringCase: true) }) {
                cursor = scrubSegment(at: cursor + routes[route].count)
                if route == 3, matches(taskSuffix, at: cursor) {
                    cursor = scrubSegment(at: cursor + taskSuffix.count)
                } else if route == 4, matches(eventSuffix, at: cursor) {
                    cursor = scrubSegment(at: cursor + eventSuffix.count)
                }
                continue
            }
            if byte == 64 || (byte == 37 && matches([37, 52, 48], at: cursor)) {
                let domainStart = cursor + (byte == 64 ? 1 : 3)
                var end = domainStart
                var dot: Int?
                while end < input.count && (isWord(input[end]) || input[end] == 45 || input[end] == 46) {
                    if input[end] == 46 && end + 1 < input.count && isWord(input[end + 1]) { dot = end }
                    end += 1
                }
                while end > domainStart && input[end - 1] == 46 { end -= 1 }
                if let dot, dot > domainStart, dot + 1 < end {
                    var local = cursor
                    while local > start, isEmailLocal(input[local - 1]) { local -= 1 }
                    if local < cursor {
                        replace(local..<end, with: "<email>")
                        cursor = end
                        continue
                    }
                }
            }
            cursor += 1
        }
        guard !output.isEmpty else { return text }
        output.append(contentsOf: input[start...])
        return String(decoding: output, as: UTF8.self)
    }

    private static func isWord(_ b: UInt8) -> Bool {
        (48...57).contains(b) || (65...90).contains(b) || (97...122).contains(b) || b == 95 || b >= 128
    }

    private static func isEmailLocal(_ b: UInt8) -> Bool {
        isWord(b) || b == 46 || b == 37 || b == 43 || b == 45 || b == 39
    }

    static func fields(_ object: [String: Any]) -> [String: Any] {
        func scrub(_ value: Any) -> Any {
            switch value {
            case let value as String: return clean(value)
            case let value as [String: Any]: return fields(value)
            case let value as [Any]: return value.map(scrub)
            default: return value
            }
        }
        return object.mapValues(scrub)
    }
}
