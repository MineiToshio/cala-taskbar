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
        ("Ann (via Docs) <ann@a.example> (work)", "Ann (via Docs)", "ann@a.example"),
        (#""Foo <foo@old.example>" <ann@a.example>"#, "Foo <foo@old.example>", "ann@a.example"),
        ("ann@a.example (Ann Lee)", "ann@a.example (Ann Lee)", "ann@a.example (Ann Lee)"),
        ("Ann <ann@a.example", "Ann <ann@a.example", "Ann <ann@a.example"),
        (#""a b"@a.example"#, #""a b"@a.example"#, #""a b"@a.example"#)] {
        let from = sender("From: " + value)
        expect("Ordinary sender unchanged: \(value)", from.name == name && from.address == address)
    }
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
}

// MARK: Entry point

@MainActor
func runMailParserChecks() async {
    checkSenderAddress()
    checkRepetitiveMail()
}
