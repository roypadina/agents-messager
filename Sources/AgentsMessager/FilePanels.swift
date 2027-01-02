import AgentsMessagerCore
import AppKit
import CryptoKit
import PadinaDesignSystem
import Quartz
import SwiftUI

/// The question about files: like the approval pop-up it has no timeout; Later hides it, the files keep waiting.
@MainActor
final class FilePanel {
    private var window: NoticeWindow?
    private var shown: String?
    private var move: PopupMove?
    private var questionID: String?
    private var wide: String?  // the second step, "all with this person", of this question
    private let model: AppModel
    private let openChat: (String) -> Void

    init(model: AppModel, openChat: @escaping (String) -> Void) { self.model = model; self.openChat = openChat }

    var isShowing: Bool { window != nil }

    func bringForward() { window?.bringForward() }

    func update() {
        guard let q = model.fileCard else {
            window?.close()
            if model.askedFiles.isEmpty, shown != nil { FileLook.shared.clear() }
            (window, shown, wide, move, questionID) = (nil, nil, nil, nil, nil)
            model.showFileNotice(nil)
            return
        }
        if questionID != q.id { questionID = q.id; move = PopupMove() }
        let changed = model.lookAgain == q.id  // back to the first step, where the user sees what is new
        if wide != q.id || !q.plain || changed { wide = nil }  // nor for files that are not everyday ones
        let signature = q.id + "/\(model.askedFiles.count)/\(wide != nil)/\(changed)/" + q.items.map { $0.id + ($0.note ?? "") }.joined(separator: ",")
        if window != nil, shown == signature { return }
        shown = signature
        let card = FileQuestionCard(q: q, more: model.askedFiles.count - 1, wide: wide != nil, changed: changed,
                                    answer: { [model] yes in Task { await model.answer(q, yes) } },
                                    allow: { [model] session, s in Task { await model.allowFiles(q.use, chat: session ? q.chat : nil, person: q.person, for: s, seen: q) } },
                                    widen: { [weak self, model] on in model.lookAgain = nil; self?.wide = on ? q.id : nil; self?.update() },
                                    show: { [openChat, model] in if q.use == .send { FileLook.shared.show(q) { model.error = $0; openChat(q.chat) } } else { openChat(q.chat) } },
                                    review: { [openChat, model] in openChat(q.chat); model.reviewingFiles = q.id },
                                    later: { [weak self, model] in self?.wide = nil; model.hideFiles(q.id) },
                                    snooze: { [weak self, model] seconds in self?.wide = nil; model.snoozeFiles(q.id, seconds: seconds) })
        window?.close()
        if let move { window = NoticeWindow(card, spoken: card.notice.spoken, move: move) }
        model.showFileNotice(q)
    }
}

/// Quick Look of the copies that would leave, under their names. Quick Look draws in a process of its own and starts nothing.
@MainActor
final class FileLook: NSObject, QLPreviewPanelDataSource {
    static let shared = FileLook()
    private var urls: [URL] = []
    private let dir = FileManager.default.temporaryDirectory.appendingPathComponent("AgentsMessager-look")

    /// The copies go when nothing waits any more.
    func clear() {
        urls = []
        try? FileManager.default.removeItem(at: dir)
    }

    /// The very bytes that were asked about, or nothing: any program of the user can write where the copy lies.
    func copies(_ q: FileQuestion) -> [URL] {
        try? FileManager.default.removeItem(at: dir)
        return q.items.compactMap { i in
            let to = dir.appendingPathComponent(i.id).appendingPathComponent(i.name)
            guard let from = i.copy, let d = try? Data(contentsOf: from), Enc.b64u(Data(SHA256.hash(data: d))) == i.sha,
                  (try? FileManager.default.createDirectory(at: to.deletingLastPathComponent(), withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])) != nil,
                  (try? d.write(to: to, options: .withoutOverwriting)) != nil else { return nil }
            return to
        }
    }

    func show(_ q: FileQuestion, failed: (String) -> Void = { _ in }) {
        urls = copies(q)
        if urls.count < q.items.count { urls = []; return failed("The copy of a file was changed or is gone. Do not send it: say no, and let the agent try again.") }
        guard !urls.isEmpty, let p = QLPreviewPanel.shared() else { return }
        NSApp.activate()
        p.dataSource = self
        p.reloadData()
        p.makeKeyAndOrderFront(nil)
    }

    nonisolated func numberOfPreviewItems(in panel: QLPreviewPanel!) -> Int { MainActor.assumeIsolated { urls.count } }
    nonisolated func previewPanel(_ panel: QLPreviewPanel!, previewItemAt index: Int) -> (any QLPreviewItem)! { MainActor.assumeIsolated { urls.indices.contains(index) ? urls[index] as NSURL : nil } }
}
