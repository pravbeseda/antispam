import AntispamCore
import AppKit

/// Mail's Junk across all accounts, reached through its scripting interface: MailKit has no access to existing mail.
@MainActor
struct MailJunkMailbox: JunkMailbox {
    private static let mailID = "com.apple.mail"

    struct ScriptError: Error, CustomStringConvertible {
        let description: String
    }

    static var isMailRunning: Bool {
        !NSRunningApplication.runningApplications(withBundleIdentifier: mailID).isEmpty
    }

    func messages() throws -> [JunkMessage] {
        let result = try run("get {id, message id} of messages of junk mailbox")
        guard let ids = result.atIndex(1), let messageIDs = result.atIndex(2), ids.numberOfItems == messageIDs.numberOfItems
        else { throw ScriptError(description: "Unexpected list of junk messages") }
        return (0..<ids.numberOfItems).compactMap { index in
            guard let id = ids.atIndex(index + 1), let messageID = messageIDs.atIndex(index + 1)?.stringValue else { return nil }
            return JunkMessage(id: Int(id.int32Value), messageID: messageID)
        }
    }

    func source(of message: JunkMessage) throws -> Data {
        // Mail maps every byte of the source to one ISO Latin-1 character.
        guard let data = try run("get source of \(Self.reference(to: message))").stringValue?.data(using: .isoLatin1)
        else { throw ScriptError(description: "Unexpected message source") }
        return data
    }

    func moveToInbox(_ message: JunkMessage) throws {
        _ = try run("""
            set theMessage to \(Self.reference(to: message))
            set accountID to id of account of mailbox of theMessage
            repeat with candidate in mailboxes of inbox
                if id of account of candidate is accountID then
                    set junk mail status of theMessage to false
                    move theMessage to contents of candidate
                    return
                end if
            end repeat
            error "The message's account has no inbox"
            """)
    }

    /// Only the numeric ID goes into a script: a Message-ID is written by the sender and could carry code.
    private static func reference(to message: JunkMessage) -> String {
        "(first message of junk mailbox whose id is \(message.id))"
    }

    private func run(_ body: String) throws -> NSAppleEventDescriptor {
        var error: NSDictionary?
        let script = NSAppleScript(source: "tell application id \"\(Self.mailID)\"\n\(body)\nend tell")
        guard let result = script?.executeAndReturnError(&error), error == nil else {
            throw ScriptError(description: error?[NSAppleScript.errorMessage] as? String ?? "Mail script failed")
        }
        return result
    }
}
