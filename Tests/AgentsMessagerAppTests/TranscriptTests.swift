import AgentsMessagerCore
import XCTest
@testable import AgentsMessager

/// The transcript's pure logic: grouping into cards, day rows, the divider, receipts, default open state, Markdown helpers.
final class TranscriptTests: XCTestCase {
    var cal = Calendar(identifier: .gregorian)
    override func setUp() { cal.timeZone = TimeZone(identifier: "UTC")! }

    func ms(_ day: Int, _ h: Int, _ m: Int) -> Int64 { Int64(DateComponents(calendar: cal, timeZone: cal.timeZone, year: 2026, month: 12, day: day, hour: h, minute: m).date!.timeIntervalSince1970 * 1000) }
    /// The core types have no public initialisers: build them the way the app does, by decoding.
    func msg(_ seq: Int, mine: Bool, agent: String = "", at: Int64, seen: Int64? = nil, failed: Bool? = nil, text: String = "hi") -> ChatMsg {
        var m = try! JSONDecoder().decode(ChatMsg.self, from: Data(#"{"seq":\#(seq),"mine":\#(mine),"agent":"\#(agent)","text":"\#(text)","ts":\#(at),"id":"m\#(seq)"}"#.utf8))
        m.seenAt = seen; m.failed = failed
        return m
    }
    func chat(_ msgs: [ChatMsg], state: ChatState = .open) -> Chat {
        var c = try! JSONDecoder().decode(Chat.self, from: Data(#"{"info":{"id":"c","salt":"s","members":[],"title":"T"},"with":"k","state":"\#(state.rawValue)","closedByMe":false,"createdAt":0}"#.utf8))
        c.messages = msgs
        return c
    }
    func cards(_ rows: [TranscriptRow]) -> [TranscriptCard] { rows.compactMap { if case .card(let c) = $0 { return c } else { return nil } } }
    func rows(_ c: Chat, divider: Int? = nil) -> [TranscriptRow] { Transcript.rows(for: c, who: "Dana", dividerSeq: divider, calendar: cal, now: Date(timeIntervalSince1970: Double(ms(15, 12, 0)) / 1000)) }

    func testRunsGroupBySideAgentAndFiveMinuteGap() {
        let r = rows(chat([
            msg(1, mine: false, agent: "cb", at: ms(14, 16, 41)),
            msg(2, mine: true, agent: "api", at: ms(14, 16, 44)), msg(3, mine: true, agent: "api", at: ms(14, 16, 46)), msg(4, mine: true, agent: "api", at: ms(14, 16, 52)),
            msg(5, mine: true, agent: "docs", at: ms(14, 16, 53)),
        ]))
        XCTAssertEqual(cards(r).map { $0.msgs.map(\.seq) }, [[1], [2, 3], [4], [5]], "a 6 min gap and a new agent each start a card")
    }

    func testDayRowsAndFirstMessageEventsAndOrderBySeqNotTs() {
        let r = rows(chat([
            msg(2, mine: false, agent: "cb", at: ms(14, 9, 0)),
            msg(1, mine: false, agent: "cb", at: ms(14, 8, 0)),  // stored out of order, sender's clock earlier
            msg(3, mine: false, agent: "cb", at: ms(13, 9, 0)),  // sender's clock jumped back a day: never an earlier day row
        ]))
        XCTAssertEqual(r.compactMap { if case .day(let t, _) = $0 { return t } else { return nil } }, ["Yesterday"])
        let older = Transcript.dayTitle(ms(10, 9, 0), calendar: cal, now: Date(timeIntervalSince1970: Double(ms(15, 12, 0)) / 1000))
        for part in ["Thursday", "10", "December"] { XCTAssertTrue(older.contains(part), older) }  // word order follows the Mac's locale
        XCTAssertEqual(r.filter { if case .firstFrom = $0 { return true } else { return false } }.count, 1, "once per agent and side")
        XCTAssertEqual(cards(r).flatMap { $0.msgs.map(\.seq) }, [1, 2, 3])
    }

    func testDividerBeforeFirstUnreadIncomingAndCount() {
        let c = chat([msg(1, mine: false, at: ms(14, 9, 0)), msg(2, mine: true, at: ms(14, 9, 1)), msg(3, mine: false, at: ms(14, 9, 2)), msg(4, mine: false, at: ms(14, 9, 3))])
        let r = rows(c, divider: 2)
        let i = r.firstIndex { if case .newMessages = $0 { return true } else { return false } }!
        XCTAssertEqual(r[i], .newMessages(2))
        if case .card(let next) = r[i + 1] { XCTAssertEqual(next.msgs.first?.seq, 3) } else { XCTFail() }
        XCTAssertFalse(rows(c, divider: 4).contains { if case .newMessages = $0 { return true } else { return false } })
        XCTAssertFalse(rows(c, divider: nil).contains { if case .newMessages = $0 { return true } else { return false } })
    }

    func testIncomingGroupingUsesReceivedTimeNotTheSendersClock() {
        var a = msg(1, mine: false, agent: "x", at: ms(14, 10, 0)); a.rts = ms(14, 9, 0)  // the sender's clock is 1 h ahead
        let b = msg(2, mine: true, agent: "y", at: ms(14, 9, 1)), c = msg(3, mine: true, agent: "y", at: ms(14, 9, 2))
        XCTAssertEqual(cards(rows(chat([a, b, c]))).map { $0.msgs.map(\.seq) }, [[1], [2, 3]])
        XCTAssertEqual(Transcript.when(b), ms(14, 9, 1))
    }

    func testProseIsOneSelectableTextWithBoldHeadings() {
        let t = Transcript.prose("# Title\nplain **bold**")
        XCTAssertEqual(String(t.characters), "Title\nplain bold")
    }

    /// Markdown turns codes like `&#x202E;` into the character itself, after the message was cleaned.
    func testProseHasNoHiddenCharactersFromCodes() {
        for (src, want) in [("a &#x202E;b", "a b"), ("a &#8238;b", "a b"), ("&rlm;a&lrm;b&zwnj;c&ZeroWidthSpace;d", "abcd"), ("&#x2066;x &#xE0041;y", "x y"), ("a&#7;b", "ab"),
                            ("**a&#x202E;b** _c&#x200B;d_", "ab cd"), ("[x&#x202E;y](https://e.com)", "xy"), ("# T&#x202E;itle", "Title"),
                            ("a &amp;#x202E;b", "a &#x202E;b"), ("e" + String(repeating: "&#x301;", count: 50), "e\u{301}\u{301}\u{301}"), ("a &amp; b &lt;", "a & b <")] {
            XCTAssertEqual(Array(String(Transcript.prose(src).characters).unicodeScalars), Array(want.unicodeScalars), src)
        }
        XCTAssertEqual(Transcript.prose("a **b&#x202E;c** d").runs.count, 3, "bold stays")
    }

    func testEndedRowOnlyWhenClosed() {
        XCTAssertEqual(rows(chat([], state: .open)), [])
        var c = chat([], state: .closed); c.reason = "terminated"; c.closedByMe = true
        XCTAssertEqual(rows(c), [.ended("You ended the session")])
        c.closedByMe = false
        XCTAssertEqual(rows(c), [.ended("Dana ended the session")])
        c.reason = "declined"
        XCTAssertEqual(rows(c), [.ended("Dana declined the session")])
    }

    func testOnlyARealHeadingLosesItsHashes() {
        XCTAssertEqual(Transcript.headingText("## 1. Access"), "1. Access")
        XCTAssertNil(Transcript.headingText("#42 merged")); XCTAssertNil(Transcript.headingText("#!/bin/sh")); XCTAssertNil(Transcript.headingText("####### seven"))
        XCTAssertEqual(Transcript.preview("#42 merged"), "#42 merged")
        XCTAssertEqual(Transcript.preview("# Staging API setup"), "Staging API setup")
    }

    func testLastSendFailedHoldsTheSupportCard() {
        let now = Date(timeIntervalSince1970: 1_800_000_000), nowMs = Int64(now.timeIntervalSince1970 * 1000)
        XCTAssertTrue(AppModel.lastSendFailed(chat([msg(1, mine: true, at: nowMs - 60_000, failed: true)]), now: now))
        XCTAssertFalse(AppModel.lastSendFailed(chat([msg(1, mine: true, at: nowMs - 60_000, failed: true), msg(2, mine: true, at: nowMs)]), now: now), "a resend that went out ends the hold")
        XCTAssertFalse(AppModel.lastSendFailed(chat([msg(1, mine: false, at: nowMs)]), now: now))
        XCTAssertFalse(AppModel.lastSendFailed(chat([msg(1, mine: true, at: nowMs - 25 * 3_600_000, failed: true)]), now: now), "a day later it no longer holds the card")
        XCTAssertFalse(AppModel.lastSendFailed(chat([msg(1, mine: true, at: nowMs - 60_000, failed: true)], state: .closed), now: now), "an ended session never holds it")
    }

    func testReceipts() {
        func r(_ m: ChatMsg, closed: Bool = false) -> Receipt { Transcript.receipt(m, closed: closed) }
        XCTAssertEqual(r(msg(1, mine: true, at: 0)), .sent)
        XCTAssertEqual(r(msg(1, mine: true, at: 0, seen: 5)), .seenMine(5))
        XCTAssertEqual(r(msg(1, mine: true, at: 0, failed: true)), .failed)
        XCTAssertEqual(r(msg(1, mine: false, at: 0)), .waiting)
        XCTAssertEqual(r(msg(1, mine: false, at: 0), closed: true), .neverSeen)
        XCTAssertEqual(r(msg(1, mine: false, at: 0, seen: 7)), .seenTheirs(7))
        XCTAssertTrue(Receipt.failed.needsAttention && Receipt.waiting.needsAttention && !Receipt.sent.needsAttention)
        XCTAssertEqual(Transcript.receiptText(.sent), "Sent"); XCTAssertEqual(Transcript.receiptText(.failed), "Not delivered")
    }

    func testAutoOpenIsNewestThreeFailedAndNewOnes() {
        var l: [ChatMsg] = []
        for i in 1...6 { l.append(msg(i, mine: i % 2 == 0, agent: i % 2 == 0 ? "a" : "b", at: ms(14, 9, i * 10))) }
        l[1] = msg(2, mine: true, agent: "a", at: ms(14, 9, 20), failed: true)
        XCTAssertEqual(Transcript.autoOpen(rows(chat(l), divider: 4), dividerSeq: 4), ["m2", "m4", "m5", "m6"], "failed m2, newest three m4 to m6, new m5")
    }

    func testAutoOpenWithoutDividerLeavesOldOnesClosed() {
        var l: [ChatMsg] = []
        for i in 1...6 { l.append(msg(i, mine: i % 2 == 0, agent: i % 2 == 0 ? "a" : "b", at: ms(14, 9, i * 10))) }
        XCTAssertEqual(Transcript.autoOpen(rows(chat(l)), dividerSeq: nil), ["m4", "m5", "m6"])
    }

    func testLongMessageClipKeepsFencesBalanced() {
        let long = (["# T", "a", "```sh", "x", "y", "z"] + (0..<20).map { "line \($0)" } + ["```"]).joined(separator: "\n")
        XCTAssertTrue(Transcript.isLong(long))
        let c = Transcript.clipped(long)
        XCTAssertEqual(Transcript.lineCount(c), 7, "6 lines plus the closing fence")
        let wide = String(repeating: "word ", count: 250)  // one line, 1250 characters: long, and the clip really shortens it
        XCTAssertTrue(Transcript.isLong(wide)); XCTAssertLessThan(Transcript.clipped(wide).count, wide.count)
        XCTAssertTrue(c.hasSuffix("```"))
        XCTAssertFalse(Transcript.isLong("short"))
        XCTAssertTrue(Transcript.isLong(String(repeating: "x", count: 901)))
    }

    func testBlocksPreviewAndLinkStripping() {
        XCTAssertEqual(Transcript.blocks("hi\n```json\n{}\n```\nbye"), [.prose("hi"), .code("{}", lang: "json"), .prose("bye")])
        XCTAssertEqual(Transcript.blocks("a\n```\nunclosed"), [.prose("a"), .code("unclosed", lang: "")])
        XCTAssertEqual(Transcript.preview("\n## Staging **API** `setup`\nrest"), "Staging API setup")
        XCTAssertEqual(Transcript.code(in: "x\n```\none\n```\n```\ntwo\n```"), "one\n\ntwo")
        let a = Transcript.prose("see [docs](https://evil.example) now")
        XCTAssertTrue(a.runs.allSatisfy { $0.link == nil }, "a stranger's text never gets a live link")
        XCTAssertEqual(String(a.characters), "see docs now")
    }
}
