import Foundation

/// The body of a message that has no HTML: escaped text with its web and mail addresses as links.
enum MailPlainText {
    /// Link detection costs far more on some long texts than on ordinary mail, so it reads pieces of this many UTF-16
    /// units and stops after `seconds` of CPU time; the rest is shown without links. Call it off the main thread.
    static let piece = 4096
    /// A longer run without a place to cut (one very long address) is still searched whole up to this length.
    static let longestRun = 16 * 1024

    static func linkified(_ text: String, seconds: Double = 3) -> String {
        let source = text as NSString
        let detector = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue)
        var result = ""
        var previousEnd = 0
        var start = 0
        let started = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)
        while let range = nextPiece(of: source, from: start),
              Double(clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID) - started) / 1e9 < seconds {
            start = NSMaxRange(range)
            let part = source.substring(with: range)
            for match in detector?.matches(in: part, range: NSRange(location: 0, length: range.length)) ?? [] {
                guard let url = match.url, canOpen(url) else { continue }
                let found = NSRange(location: range.location + match.range.location, length: match.range.length)
                result += escape(source.substring(with: NSRange(location: previousEnd, length: found.location - previousEnd)))
                result += "<a href=\"\(escape(url.absoluteString))\">\(escape(source.substring(with: found)))</a>"
                previousEnd = NSMaxRange(found)
            }
        }
        return result + escape(source.substring(from: previousEnd))
    }

    /// Characters no address contains, as in minified JSON or markup.
    private static let marks = CharacterSet(charactersIn: "\"<>")

    /// The next range to search at or after `start`: it ends after a line break, else after a space, else after a mark,
    /// so no address is cut in two. A run with none of those is one range, or skipped when over `longestRun`.
    private static func nextPiece(of source: NSString, from start: Int) -> NSRange? {
        var start = start
        while start < source.length {
            let rest = NSRange(location: start, length: source.length - start)
            guard rest.length > piece else { return rest }
            let window = NSRange(location: start, length: piece)
            for cuts in [CharacterSet.newlines, .whitespaces, marks] {
                let cut = source.rangeOfCharacter(from: cuts, options: .backwards, range: window)
                if cut.location != NSNotFound { return NSRange(location: start, length: NSMaxRange(cut) - start) }
            }
            let next = source.rangeOfCharacter(from: marks.union(.whitespacesAndNewlines),
                                               range: NSRange(location: start + piece, length: rest.length - piece))
            let end = next.location == NSNotFound ? source.length : NSMaxRange(next)
            if end - start <= longestRun { return NSRange(location: start, length: end - start) }
            start = end
        }
        return nil
    }

    private static func escape(_ value: String) -> String {
        value.replacingOccurrences(of: "&", with: "&amp;", options: .literal)
            .replacingOccurrences(of: "<", with: "&lt;", options: .literal)
            .replacingOccurrences(of: ">", with: "&gt;", options: .literal)
            .replacingOccurrences(of: "\"", with: "&quot;", options: .literal)
    }

    /// What a message may open: in the browser or the mail app.
    static func canOpen(_ url: URL) -> Bool {
        switch url.scheme?.lowercased() {
        case "http", "https", "mailto": true
        default: false
        }
    }
}
