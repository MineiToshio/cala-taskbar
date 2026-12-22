import Foundation

// Checks of the mail parser on odd or very large input. The costly ones measure CPU time with a wide margin, never
// the clock, so a busy Mac does not fail them.

private func threadCPU(_ body: () -> Void) -> Double {
    let start = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)
    body()
    return Double(clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID) - start) / 1e9
}

private func expectCheap(_ name: String, under limit: Double, _ body: () -> Bool) {
    var correct = false
    let spent = threadCPU { correct = body() }
    if spent >= limit { print(String(format: "cpu %.2f s, limit %.0f s", spent, limit)) }
    expect(name, correct && spent < limit)
}

private func repeated(_ unit: String, bytes: Int) -> String { String(repeating: unit, count: bytes / unit.utf8.count) }

private func part(_ type: String, _ body: Data, encoding: String = "8bit") -> Data {
    wire("Content-Type: \(type)\r\nContent-Transfer-Encoding: \(encoding)\r\n\r\n") + body
}

private func relatedMail(_ html: String, image: String, encoding: String = "7bit") -> Data {
    wire("Content-Type: multipart/related; boundary=b\r\n\r\n--b\r\nContent-Type: text/html\r\n\r\n\(html)\r\n--b\r\n"
        + "Content-Type: image/png\r\nContent-Transfer-Encoding: \(encoding)\r\nContent-ID: <x>\r\n\r\n\(image)\r\n--b--\r\n")
}

// MARK: Sender

func checkSenderAddress() {
    func sender(_ header: String) -> (name: String, address: String) {
        MailMIME.from(MailMIME.headers(wire(header + "\r\n"))["from"] ?? "")
    }
    for (label, value) in [("comment before a bare address", "(Bank <security@bank.example>) evil@evil.example"),
                           ("comment after a bare address", "evil@evil.example (<security@bank.example>)"),
                           ("comment after the brackets", #""Bank" <evil@evil.example> (<security@bank.example>)"#),
                           ("open comment after the brackets", #""Bank" <evil@evil.example> (<security@bank.example>"#),
                           ("comment inside the brackets", "Bank <(security@bank.example>) evil@evil.example>"),
                           ("nested comment with an escape", #"(a (b\) <x@bank.example>) <y@bank.example>) <evil@evil.example>"#),
                           ("quoted text before a bare address", #""Bank <security@bank.example>" evil@evil.example"#)] {
        expect("Sender address: \(label)", sender("From: " + value).address == "evil@evil.example")
    }
    for value in ["Bank <security@bank.example>, evil@evil.example", "Bank <security@bank.example> evil@evil.example",
                  "(Bank <security@bank.example> evil@evil.example", #""Bank <security@bank.example> evil@evil.example"#] {
        let from = sender("From: " + value)
        expect("Sender with another address after the brackets is shown whole: \(value)", from.name == value && from.address == value)
    }
    for (label, separator) in [("U+2028", "\u{2028}"), ("U+0085", "\u{85}"), ("vertical tab", "\u{0B}"), ("form feed", "\u{0C}"),
                               ("bare CR", "\r")] {
        let from = sender("Subject: Hi\(separator)From: Bank <security@bank.example>\r\nFrom: Evil <evil@evil.example>")
        expect("Header lines end only at line breaks: \(label) stays in the Subject", from.name == "Evil" && from.address == "evil@evil.example")
    }
    let lines = MailMIME.headers(wire("A: 1\nB: 2\r\nC: 3\r\n\td\n"))
    expect("Header lines end at LF and CR LF, folded lines join", lines == ["a": "1", "b": "2", "c": "3 d"])
    for (value, name, address) in [
        (#""Lee, Ann (Sales)" <ann@a.example>"#, "Lee, Ann (Sales)", "ann@a.example"),
        ("Joe :( <joe@a.example>", "Joe :(", "joe@a.example"),
        (#"5" Pipes <p@a.example>"#, #"5" Pipes"#, "p@a.example"),
        ("Ann <ann@a.example> (ann@home.example)", "Ann", "ann@a.example"),
        ("Bob <bob@a.example>, Ann <ann@a.example>", "Bob <bob@a.example>, Ann", "ann@a.example"),
        ("Ann (via Docs) <ann@a.example> (work)", "Ann (via Docs)", "ann@a.example"),
        (#""Foo <foo@old.example>" <ann@a.example>"#, "Foo <foo@old.example>", "ann@a.example"),
        ("ann@a.example (Ann Lee)", "ann@a.example (Ann Lee)", "ann@a.example (Ann Lee)"),
        ("Ann <ann@a.example", "Ann <ann@a.example", "Ann <ann@a.example"),
        (#""a b"@a.example"#, #""a b"@a.example"#, #""a b"@a.example"#)] {
        let from = sender("From: " + value)
        expect("Ordinary sender unchanged: \(value)", from.name == name && from.address == address)
    }
}

// MARK: Marks that carry a combining character

func checkCombinedMarks() async throws {
    for mark in ["\u{301}", "\u{338}", "\u{FE0F}"] {
        let html = MailMIME.content(part("text/html; charset=utf-8",
                                         wire("<p title='\"\(mark) a=1'>x</p><img alt='&quot;\(mark) b=1'><p title='>\(mark)'>"))).html ?? ""
        expect("An attribute keeps its quotes and brackets escaped before U+\(String(mark.unicodeScalars.first!.value, radix: 16))",
               html.contains("<p title=\"&quot;\(mark) a=1\">x</p>") && html.contains("<img alt=\"&quot;\(mark) b=1\">")
                   && html.contains("<p title=\"&gt;\(mark)\">"))
    }
    expect("Plain text is escaped before a combining character",
           MailPlainText.linkified("a<\u{338} \"\u{301} &\u{301}") == "a&lt;\u{338} &quot;\u{301} &amp;\u{301}")
    let world = FakeIMAPWorld()
    let imap = MailIMAP(socket: world.connect(), provider: .gmail, tuning: .fast)
    try? await imap.open(email: "unit@gmail.com", password: "p\"\u{301}\\\u{301}w")
    expect("A quoted IMAP string escapes quotes and backslashes before a combining character",
           world.commands.contains("LOGIN \"unit@gmail.com\" \"p\\\"\u{301}\\\\\u{301}w\""))
}

// MARK: Large or repetitive input

func checkRepetitiveMail() {
    let open = repeated("url(cid:", bytes: 64 * 1024)
    expectCheap("64 KB of unclosed url(cid: in a <style> is read in linear time", under: 2) {
        MailMIME.content(relatedMail("<style>\(open)</style><p>hi", image: "abc")).text == "hi"
    }
    expectCheap("64 KB of unclosed url(cid: in a style attribute is read in linear time", under: 2) {
        MailMIME.content(relatedMail("<p style='\(open)'>hi", image: "abc")).text == "hi"
    }
    let css = MailMIME.content(relatedMail("<style>a{b:url(cid:x)} c{d:URL( 'cid:x' )} e{f:url(\"cid:x\")} g{h:url(cid:no)}</style>",
                                           image: "abc")).html ?? ""
    expect("Quoted and unquoted url(cid:) in CSS become the image, an unknown one becomes none",
           css.components(separatedBy: "url(\"data:image/png;base64,YWJj\")").count == 4 && css.contains("h:none"))

    expectCheap("4 MB of entities is decoded in linear time", under: 4) {
        MailMIME.content(part("text/html", wire("<p>x" + repeated("&nbsp;", bytes: 4 << 20) + "y"))).text == "x y"
    }
    expect("Known, unknown, numeric and broken entities",
           MailMIME.content(part("text/html; charset=utf-8", wire("<p>&foo;ñ&amp;amp;📬&#241;&#x1F4EC;&Eacute;&#0;&#150;&;& &copy"))).text
               == "&foo;ñ&amp;📬ñ📬É\u{FFFD}–&;& &copy")

    let picture = Data(repeating: 7, count: 9 << 20).base64EncodedString(options: .lineLength76Characters)
    let mail = relatedMail("<p>hi" + String(repeating: "<img src=cid:x>", count: 50), image: picture, encoding: "base64")
    expectCheap("An inline image over the budget is decoded once, however many times it is used", under: 5) {
        let content = MailMIME.content(mail)
        return content.text == "hi" && content.html?.contains("data:image") == false
    }

    expectCheap("Initials of a name with 30,000 open parentheses", under: 2) {
        MailAvatar.initials(name: String(repeating: "(", count: 30_000) + "Ana", address: "z@a.example") == "A"
    }
    expect("Initials leave out what is in parentheses, up to the last closed one",
           MailAvatar.initials(name: "Ana (Ventas) López", address: "") == "AL"
           && MailAvatar.initials(name: "Ana (Ventas) López (x", address: "") == "AX"
           && MailAvatar.initials(name: "(a) (b", address: "") == "B")

    expectCheap("An attachment name with 400,000 leading dots", under: 2) {
        MailAttachmentFiles.sanitize(String(repeating: ".", count: 400_000) + "a.pdf") == "a.pdf"
    }
    expect("An attachment name never starts with a dot, whatever separates or follows the dots",
           [". .a.pdf", " .. . .a.pdf", ".\u{A0}.a.pdf", ".\u{200B}.a.pdf"].allSatisfy { MailAttachmentFiles.sanitize($0) == "a.pdf" }
               && MailAttachmentFiles.sanitize(".\u{301}a.pdf") == "\u{301}a.pdf")
}

/// Runs of combining marks, whole and in the pieces the parser joins (tags, entities, encoded words, separators it drops).
func checkMarkRuns() {
    let marks = String(repeating: "\u{316}\u{301}", count: 14)
    func many(_ unit: String) -> String { repeated(unit, bytes: 512 * 1024) }
    func html(_ source: String) -> Data { part("text/html; charset=utf-8", wire(source)) }
    for (label, source) in [("text", "<p>" + many(marks)), ("text across tags", many(marks + "<b>")), ("entities", many("&#790;&#769;")),
                            ("a tag name", "<p\(many(marks))>"), ("an attribute", "<p title='\(many(marks))'>"),
                            ("a style with spaces", "<p style='\(many(marks + " "))'>")] {
        expectCheap("512 KB of combining marks in \(label) is read in linear time", under: 4) {
            MailMIME.content(html("<p>hi</p>" + source)).text.hasPrefix("hi")
        }
    }
    expectCheap("512 KB of combining marks in a cid: address is read in linear time", under: 4) {
        MailMIME.content(relatedMail("hi<img src='cid:\(many("%CC%96%CC%81"))'>", image: "abc")).text == "hi"
    }
    expectCheap("512 KB of combining marks in a header is read in linear time", under: 4) {
        let fields = MailMIME.headers(wire("Subject: \(many("=?utf-8?B?zJbMgcyWzIE=?= "))\r\nFrom: A <a\(many(marks + "(x)"))@a.example>\r\n"))
        return !MailMIME.decodeHeader(fields["subject"] ?? "").isEmpty && MailMIME.from(fields["from"] ?? "").name == "A"
    }
    expectCheap("512 KB of combining marks in an attachment name is read in linear time", under: 4) {
        MailAttachmentFiles.sanitize("a" + many(marks + "\u{200B}") + ".pdf") == tx("Attachment", "Adjunto") + ".pdf"
    }
    let accents = "a" + String(repeating: "\u{301}", count: 30)
    expect("Text with up to 30 marks in a row is unchanged, a longer run gets an invisible joiner",
           MailMIME.streamSafe(accents).unicodeScalars.elementsEqual(accents.unicodeScalars)
               && MailMIME.streamSafe(accents + "\u{316}b").unicodeScalars.elementsEqual((accents + "\u{34F}\u{316}b").unicodeScalars))
}

// MARK: Slightly malformed text

private func encoding(_ charset: CFStringEncodings) -> String.Encoding {
    String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(CFStringEncoding(charset.rawValue)))
}

func checkMalformedText() {
    func body(_ base64: String) -> String { MailMIME.content(part("text/plain; charset=utf-8", wire(base64), encoding: "base64")).text }
    for (label, text, wanted) in [("valid", "SGVsbG8gd29ybGQ=\r\n", "Hello world"),
                                  ("no padding", "SGVsbG8gd29ybGQ\r\n", "Hello world"),
                                  ("a footer after the padding", "SGVsbG8gd29ybGQ=\r\n-- \r\nlist footer\r\n", "Hello world"),
                                  ("a footer and no padding needed", "SGVsbG8gd29ybGQh\r\n_______\r\nlist footer\r\n", "Hello world!"),
                                  ("a footer of plain words", "SGVsbG8g\r\nd29ybGQh\r\nYou can leave this list\r\n", "Hello world!"),
                                  ("one stray character", "SGVs*bG8gd29ybGQ=\r\n", "Hello world"),
                                  ("no base64 at all", "-- \r\n(nothing)\r\n", "")] {
        expect("Base64 body: \(label)", body(text) == wanted)
    }
    let html = MailMIME.content(part("text/html", wire("-- (nothing) --"), encoding: "base64"))
    expect("Base64 HTML with nothing to decode stays blank", html.isBlank && html.html == nil)
    expect("Encoded word without padding", MailMIME.decodeHeader("=?utf-8?B?SG9sYQ?= Ana") == "Hola Ana")

    for (label, header, wanted) in [("Q words", "=?UTF-8?Q?Reuni=C3?= =?UTF-8?Q?=B3n?=", "Reunión"),
                                    ("B words, three bytes in three words", "=?utf-8?B?4g==?= =?utf-8?B?gg==?=\r\n =?utf-8?B?rDU=?=", "€5"),
                                    ("then ordinary text", "=?UTF-8?Q?a=C3?= b =?UTF-8?Q?=B3n?=", "a\u{FFFD} b \u{FFFD}n"),
                                    ("then another charset", "=?UTF-8?Q?a=C3?= =?iso-8859-1?Q?=F3n?=", "a\u{FFFD}ón"),
                                    ("then nothing", "=?UTF-8?Q?a=E2=82?=", "a\u{FFFD}")] {
        expect("A character split between encoded words: \(label)", MailMIME.decodeHeader(header) == wanted)
    }

    for (charset, table, text) in [("shift_jis", CFStringEncodings.dosJapanese, "①株式会社 髙橋 ㈱"), ("euc-kr", .dosKorean, "안녕 똠방각하"),
                                   ("gb2312", .dosChineseSimplif, "朱镕基你好 繁體"), ("big5", .dosChineseTrad, "你好 碁 銹"),
                                   ("shift_jis", .dosJapanese, "こんにちは"), ("euc-kr", .dosKorean, "안녕하세요"),
                                   ("gb2312", .dosChineseSimplif, "你好，世界"), ("big5", .dosChineseTrad, "你好，世界")] {
        let bytes = text.data(using: encoding(table)) ?? Data()
        expect("Text labelled \(charset): \(text)", !bytes.isEmpty && MailMIME.decodeCharset(bytes, charset: charset) == text)
    }
    let western = Data([0x93, 0x53, 0xED, 0x94, 0x20, 0x96, 0x20, 0x80, 0x35])
    expect("Text labelled iso-8859-1 with Windows punctuation", MailMIME.decodeCharset(western, charset: "ISO-8859-1") == "“Sí” – €5")

    for (charset, table, text) in [("gbk", CFStringEncodings.dosChineseSimplif, "你好这是测试"), ("big5", .dosChineseTrad, "你好這是測試"),
                                   ("shift_jis", .dosJapanese, "こんにちは"), ("euc-kr", .dosKorean, "안녕하세요")] {
        let line = (text.data(using: encoding(table)) ?? Data()) + wire("\r\n")
        var long = Data()
        while long.count < 16_384 { long += line }
        expect("A \(charset) preview cut inside a character stays readable", (16_380..<16_384).allSatisfy {
            MailMIME.snippet(long.prefix($0), headers: ["content-type": "text/plain; charset=\(charset)"]).hasPrefix(text + " " + text)
        })
    }
}

// MARK: Message structure

func checkStructureLimits() async {
    let nested = await Task.detached {   // a concurrency thread has a small stack
        [1_000, 100_000].map { parsedStructure(String(repeating: "(", count: $0) + String(repeating: ")", count: $0)) == nil }
    }.value
    expect("A structure nested 1,000 or 100,000 deep does not parse", nested == [true, true])
    func sized(_ size: String) -> MailBodyPart? { parsedStructure("(\"APPLICATION\" \"PDF\" NIL NIL NIL \"BASE64\" \(size))") }
    expect("Part sizes that cannot be real do not parse",
           sized("9000000000000000000") == nil && sized("-1") == nil && sized("0")?.size == 0 && sized("26214400")?.size == 26_214_400)
}

// MARK: Reader

private func fastConnection(_ world: FakeIMAPWorld) async throws -> MailIMAP {
    let imap = MailIMAP(socket: world.connect(), provider: .gmail, tuning: .fast)
    try await imap.open(email: "unit@gmail.com", password: "pw")
    return imap
}

func checkManyParts() async throws {
    let count = 20_000
    let one = #"("TEXT" "PLAIN" NIL NIL NIL "7BIT" 1 1)"#
    let world = FakeIMAPWorld()
    world.mutate {
        $0.messages = [.init(uid: 5, unread: true, raw: FakeIMAPWorld.simpleRaw(5),
                             structure: "(" + String(repeating: one, count: count) + #" "MIXED" ("BOUNDARY" "b"))"#)]
    }
    let imap = try await fastConnection(world)
    guard let row = try await imap.synchronize(accountID: "unit@gmail.com").messages.first else { expect("Many parts: listed", false); return }
    world.on("UID FETCH 5 (UID BODY.PEEK[1.MIME]", .reply("§ BAD line too long"), times: 2)
    // The work runs on several threads here, so this is the process's CPU time.
    let start = clock_gettime_nsec_np(CLOCK_PROCESS_CPUTIME_ID)
    let content = try await imap.content(of: row)
    let prefetched = try? await imap.prefetch([row]) { false }
    let spent = Double(clock_gettime_nsec_np(CLOCK_PROCESS_CPUTIME_ID) - start) / 1e9
    print(String(format: "many parts: cpu %.2f s", spent))
    expect("Opening and prefetching a message of 20,000 parts takes linear time", spent < 6 && prefetched == nil)
    expect("A refused command for the parts falls back to the whole message",
           content.text == "Hola 5" && world.commands.contains("UID FETCH 5 (UID BODY.PEEK[])"))
}

func checkManyImages() async throws {
    let count = 400
    var raw = "From: Ann <ann@a.example>\r\nSubject: S\r\nContent-Type: multipart/related; boundary=b\r\n\r\n--b\r\n"
        + "Content-Type: text/html\r\n\r\n<p>hi" + (1...count).map { "<img src=cid:i\($0)>" }.joined() + "\r\n"
    var structure = #"(("TEXT" "HTML" NIL NIL NIL "7BIT" 9 1)"#
    for index in 1...count {
        raw += "--b\r\nContent-Type: image/png\r\nContent-ID: <i\(index)>\r\n\r\npicture \(index)\r\n"
        structure += #"("IMAGE" "PNG" NIL "<i\#(index)>" NIL "7BIT" 11)"#
    }
    let world = FakeIMAPWorld()
    world.mutate { $0.messages = [.init(uid: 5, unread: true, raw: wire(raw + "--b--\r\n"), structure: structure + #" "RELATED" ("BOUNDARY" "b"))"#)] }
    let imap = try await fastConnection(world)
    guard let row = try await imap.synchronize(accountID: "unit@gmail.com").messages.first else { expect("Many images: listed", false); return }
    let content = try await imap.content(of: row)
    let requests = world.commands.filter { $0.hasPrefix("UID FETCH 5 (UID BODY.PEEK[") }
    expect("A message with 400 inline images is requested in commands every server accepts, and shows them all",
           requests.count == 2 && requests.allSatisfy { $0.utf8.count < 7_990 } && content == MailMIME.content(wire(raw + "--b--\r\n"))
               && content.html?.components(separatedBy: "data:image/png;base64,").count == count + 1)
    var asked = 0
    let stopped = try? await imap.prefetch([row]) { asked += 1; return asked > 1 }
    expect("Prefetch gives way between the commands of one message", stopped == nil
               && world.commands.filter { $0.hasPrefix("UID FETCH 5 (UID BODY.PEEK[") }.count == requests.count + 1)
}

// MARK: Rows flagged \Deleted by another client

func checkDeletedWindow() async throws {
    func sync(_ count: Int, visible: Set<UInt32>, unread: Set<UInt32>) async throws -> (inbox: MailInboxSnapshot, flagReads: [String]) {
        let world = FakeIMAPWorld(uids: (1...UInt32(count)).map { ($0, unread.contains($0)) })
        world.mutate { world in
            for index in world.messages.indices { world.messages[index].deleted = !visible.contains(world.messages[index].uid) }
        }
        let inbox = try await fastConnection(world).synchronize(accountID: "unit@gmail.com")
        return (inbox, world.commands.filter { $0.hasPrefix("FETCH ") })
    }
    let hidden = try await sync(26, visible: [1], unread: [1, 20])
    expect("The newest 25 flagged \\Deleted: the older message is listed and counted",
           hidden.inbox.messages.map(\.uid) == [1] && hidden.inbox.unread == 1
               && hidden.flagReads == ["FETCH 2:* (UID FLAGS)", "FETCH 1:1 (UID FLAGS)"])
    let far = try await sync(90, visible: [3, 14, 15], unread: [])
    expect("Several windows flagged \\Deleted: reads back until there are rows",
           far.inbox.messages.map(\.uid) == [15, 14, 3]
               && far.flagReads == ["FETCH 66:* (UID FLAGS)", "FETCH 41:65 (UID FLAGS)", "FETCH 16:40 (UID FLAGS)", "FETCH 1:15 (UID FLAGS)"])
    let one = try await sync(3, visible: [1, 2], unread: [3])
    expect("An unread row flagged \\Deleted is not counted as unread, with no extra command",
           one.inbox.messages.map(\.uid) == [2, 1] && one.inbox.unread == 0 && one.flagReads == ["FETCH 1:* (UID FLAGS)"])
    let none = try await sync(200, visible: [], unread: [200])
    expect("A mailbox with only \\Deleted rows ends after five reads and is empty",
           none.inbox.messages.isEmpty && none.inbox.unread == 0 && none.flagReads.count == 5)
}

// MARK: Links of a plain-text body

func checkPlainTextLinks() {
    func links(_ html: String) -> Int { html.components(separatedBy: "<a href=\"").count - 1 }
    expect("Plain text: web and mail addresses become links, the rest is escaped",
           MailPlainText.linkified("a<b & https://example.test/?a=1&b=2 or ann@example.test ftp://example.test/f")
               == "a&lt;b &amp; <a href=\"https://example.test/?a=1&amp;b=2\">https://example.test/?a=1&amp;b=2</a> or "
               + "<a href=\"mailto:ann@example.test\">ann@example.test</a> ftp://example.test/f")
    let lines = (0..<2_500).map { "2026-12-22 10:11:12 INFO worker[\($0)] GET https://example.test/items/\($0)?a=1 done" }
    let log = lines.joined(separator: "\n")
    expectCheap("Plain text: every link of a 200 KB log", under: 10) { links(MailPlainText.linkified(log, seconds: 10)) == 2_500 }
    for length in [5_000, 16_000, 30_000] {
        let long = "https://example.test/c?d=" + String(repeating: "%3D0a", count: length / 5)
        let html = MailPlainText.linkified(String(repeating: "Hi, see this. ", count: 400) + long + " and https://example.test/b\n")
        expect("Plain text: a link of \(length) characters stays whole and clickable", links(html) == 2 && html.contains(">\(long)</a>"))
    }
    let odd = [("one line", repeated("<=http:////ftp://", bytes: 1 << 20)), ("one run", repeated("http://", bytes: 1 << 20)),
               ("long lines", repeated(repeated("mailto:_(https://", bytes: 3_400) + "\n", bytes: 1 << 20)),
               ("runs of 16 KB", repeated(repeated("mailto:_(https://", bytes: 16_000) + "\n", bytes: 1 << 20))]
    for (label, text) in odd {
        // One second of search, whatever a single piece would cost, plus building the text.
        expectCheap("Plain text: 1 MB of broken addresses in \(label) stops in bounded time and keeps the text", under: 3) {
            let html = MailPlainText.linkified(text, seconds: 1)
            return html.replacingOccurrences(of: "<[^>]*>", with: "", options: .regularExpression)
                .replacingOccurrences(of: "&lt;", with: "<") == text
        }
    }
}

// MARK: Entry point

@MainActor
func runMailParserChecks() async {
    checkSenderAddress()
    checkRepetitiveMail()
    checkMarkRuns()
    checkMalformedText()
    checkPlainTextLinks()
    await checkStructureLimits()
    do { try await checkCombinedMarks() } catch { expect("Combined marks checks ran (\(error))", false) }
    do { try await checkDeletedWindow() } catch { expect("Deleted window checks ran (\(error))", false) }
    do { try await checkManyImages() } catch { expect("Many images checks ran (\(error))", false) }
    do { try await checkManyParts() } catch { expect("Many parts checks ran (\(error))", false) }
}
