import Foundation

@objc(CalaLoginFocusXPC) protocol LoginFocusXPC {
    func version(withReply reply: @escaping (Int32, Int32) -> Void)
    func prioritize(_ shortName: String, before deadline: UInt64, withReply reply: @escaping (Int32) -> Void)
}

let loginFocusServiceSuffix = ".login-focus"
// Increase the helper revision for changes to the daemon. Change the protocol only for incompatible requests.
let loginFocusRevision: Int32 = 1
let loginFocusProtocol: Int32 = 1
