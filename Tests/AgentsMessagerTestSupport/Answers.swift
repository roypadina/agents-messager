import AgentsMessagerCore

/// Answers of a user who looked at the card just now. The app passes what its card showed; tests of that are in ApprovalAnswerTests.
public extension Engine {
    func decideApproval(id: String, _ choice: ApprovalChoice) throws {
        guard let r = approvalRequests().first(where: { $0.id == id }) else { throw AMError("this request is gone") }
        try decideApproval(r, choice)
    }

    func saveFiles(chat: String, message: String) throws {
        let files = chats().first { $0.info.id == chat }?.messages.first { $0.id == message }?.files ?? []
        try saveFiles(chat: chat, message: message, shown: Dictionary(uniqueKeysWithValues: files.map { ($0.ref.id, $0.mark?.why) }))
    }
}
