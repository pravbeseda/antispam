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

    /// Skips a local Junk: without an account its mail has no Inbox to go to.
    func messages() throws -> [JunkMessage] {
        let mailboxes = try run("""
            set found to {}
            repeat with box in mailboxes of junk mailbox
                set owner to account of box
                if owner is not missing value then
                    set end of found to {id of owner, id of messages of box, message id of messages of box, sender of messages of box}
                end if
            end repeat
            return found
            """)
        return try mailboxes.items.flatMap { mailbox in
            let fields = mailbox.items
            guard fields.count == 4, let account = fields[0].stringValue, Set(fields[1...].map(\.numberOfItems)).count == 1
            else { throw ScriptError(description: "Unexpected list of junk messages") }
            return zip(fields[1].items, zip(fields[2].items, fields[3].items)).map { id, texts in
                JunkMessage(
                    id: Int(id.int32Value), account: account,
                    messageID: texts.0.stringValue ?? "", sender: texts.1.stringValue ?? ""
                )
            }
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
            set junk mail status of theMessage to false
            \(Self.move("theMessage", toInboxOf: "accountID"))
            if exists \(Self.reference(to: message)) then error "Mail did not move the message"
            """)
    }

    func sync() async throws {
        _ = try run("check for new mail")
        // Mail does not report the end of a check. Comparing Gmail took about 20 seconds when measured,
        // and the review does not rely on it: it looks again in its next run.
        try await Task.sleep(for: .seconds(60))
    }

    func inboxMessageIDs(account: String) throws -> Set<String> {
        let result = try run("""
            repeat with candidate in mailboxes of inbox
                if id of account of candidate is \(try Self.literal(account)) then return message id of messages of candidate
            end repeat
            error "The account has no inbox"
            """)
        return Set(result.items.compactMap(\.stringValue))
    }

    func moveFromArchiveToInbox(account: String, messageID: String) throws -> Bool {
        let accountID = try Self.literal(account)
        let archive = try run("""
            repeat with box in mailboxes of account id \(accountID)
                if name of box is "All Mail" then return {id of messages of box, message id of messages of box}
            end repeat
            return {{}, {}}
            """).items
        guard archive.count == 2, archive[0].numberOfItems == archive[1].numberOfItems
        else { throw ScriptError(description: "Unexpected list of archived messages") }
        guard let index = archive[1].items.firstIndex(where: { $0.stringValue == messageID }) else { return false }
        _ = try run("""
            repeat with box in mailboxes of account id \(accountID)
                if name of box is "All Mail" then
                    set theMessage to first message of box whose id is \(archive[0].items[index].int32Value)
                    \(Self.move("theMessage", toInboxOf: accountID))
                    return
                end if
            end repeat
            """)
        return true
    }

    private static func move(_ message: String, toInboxOf accountID: String) -> String {
        """
        set moved to false
        repeat with candidate in mailboxes of inbox
            if id of account of candidate is \(accountID) then
                move \(message) to contents of candidate
                set moved to true
                exit repeat
            end if
        end repeat
        if not moved then error "The message's account has no inbox"
        """
    }

    /// Account IDs come from Mail and are UUIDs; anything else does not belong in a script.
    private static func literal(_ accountID: String) throws -> String {
        guard UUID(uuidString: accountID) != nil else { throw ScriptError(description: "Unexpected account ID") }
        return "\"\(accountID)\""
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

private extension NSAppleEventDescriptor {
    var items: [NSAppleEventDescriptor] {
        (0..<numberOfItems).compactMap { atIndex($0 + 1) }
    }
}
