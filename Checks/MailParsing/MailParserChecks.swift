import Foundation

// Checks of the mail parser on odd or very large input.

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

// MARK: Entry point

@MainActor
func runMailParserChecks() async {
    checkSenderAddress()
}
