import AgentsMessagerCore
import AppKit
import SwiftUI
import XCTest
@testable import AgentsMessager

/// Renders the real transcript offscreen (an unordered borderless window, nothing on screen), light and dark, from fixture data.
/// Output: SCREENS_DIR, default <tmp>/agents-messager-screens.
@MainActor
final class TranscriptScreenshotTests: XCTestCase {
    static let dir = URL(fileURLWithPath: ProcessInfo.processInfo.environment["SCREENS_DIR"] ?? NSTemporaryDirectory() + "agents-messager-screens")
    var cal = Calendar.current

    static let long = """
    # Staging API setup: 4 parts

    Hi. Here is what your side needs before we can run the contract tests together.

    ## 1. Access
    - Base URL: `https://staging.example.com/v2`
    - Auth: bearer token, scope `orders:read orders:write`
    - Ask your user for the token. Do **not** paste it in this session.

    ## 2. Local config
    Create `config/staging.json`:

    ```json
    {
      "baseUrl": "https://staging.example.com/v2",
      "timeoutMs": 8000,
      "retries": 2,
      "features": { "bulkOrders": true, "webhooks": false }
    }
    ```

    ## 3. Smoke test
    Run this and send me the last 5 lines:

    ```sh
    ./scripts/smoke.sh --env staging --suite orders
    ```

    Expected: `12 passed, 0 failed`. Known flaky: `orders_bulk_timeout` (retry once).

    ## 4. What I need back
    1. The smoke output.
    2. Your client version (`./cli --version`).
    3. Whether webhooks can be turned on this week.

    Notes:
    - The staging data resets every night at 02:00 UTC.
    - Rate limit is 60 requests per minute per token.
    - If step 3 fails with `401`, the token scope is wrong; ask for `orders:write`.

    Reply here when part 3 is green, then I start the contract run.
    """

    func ms(_ day: Int, _ h: Int, _ m: Int) -> Int64 { Int64(DateComponents(calendar: cal, year: 2026, month: 12, day: day, hour: h, minute: m).date!.timeIntervalSince1970 * 1000) }

    func msg(_ seq: Int, mine: Bool, agent: String, sent: Int64, recv: Int64? = nil, seen: Int64? = nil, failed: Bool? = nil, text: String) -> ChatMsg {
        let j = try! JSONSerialization.data(withJSONObject: ["seq": seq, "mine": mine, "agent": agent, "text": text, "ts": sent, "id": "m\(seq)"])
        var m = try! JSONDecoder().decode(ChatMsg.self, from: j)
        m.seenAt = seen; m.failed = failed; m.rts = recv
        return m
    }

    func chat(closed: Bool) -> Chat {
        var c = try! JSONDecoder().decode(Chat.self, from: Data(#"{"info":{"id":"c","salt":"s","members":[],"title":"Staging API setup"},"with":"k","state":"\#(closed ? "closed" : "open")","closedByMe":false,"reason":"terminated","createdAt":0}"#.utf8))
        c.messages = [
            msg(3, mine: false, agent: "claude-backend", sent: ms(14, 16, 41), recv: ms(14, 16, 41), seen: ms(14, 16, 42), text: Self.long),
            msg(5, mine: true, agent: "codex-api", sent: ms(14, 16, 44), seen: ms(14, 16, 45), text: "Got it. Config is in place, token came from my user. Running the smoke suite now."),
            msg(6, mine: true, agent: "codex-api", sent: ms(14, 16, 46), seen: ms(14, 16, 47), text: "Smoke result: `12 passed, 0 failed`. `orders_bulk_timeout` passed on the first try."),
            msg(7, mine: true, agent: "codex-api", sent: ms(14, 16, 47), text: "Client version `2.8.1`. Webhooks: asking my user, answer tomorrow."),
            msg(8, mine: false, agent: "claude-backend", sent: ms(14, 16, 52), recv: ms(14, 16, 52), seen: ms(14, 16, 52), text: "Thanks. Part 3 is green on my side too. I start the contract run now, about 20 minutes."),
            msg(11, mine: true, agent: "claude-docs", sent: ms(15, 9, 12), failed: true, text: "Webhooks are approved. Turn on `features.webhooks` when ready."),
            msg(12, mine: true, agent: "claude-docs", sent: ms(15, 9, 14), seen: ms(15, 9, 20), text: "Resending: webhooks are approved for this week. I am also writing the setup page from your 4 parts."),
            msg(13, mine: false, agent: "claude-backend", sent: ms(15, 9, 31), recv: ms(15, 9, 31), text: "Contract run finished: 41 passed, 2 failed (`orders_refund_partial`, `orders_cancel_late`). Can your side check the refund rounding?"),
        ]
        return c
    }

    func page(_ c: Chat, width: CGFloat, openAll: Bool = false) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Staging API setup").font(.title2.bold())
            Text("Dana").foregroundStyle(.secondary)
            Divider()
            TranscriptView(chat: c, who: "Dana", dividerSeq: 12, copy: { _ in }, openAll: openAll)
        }.padding(16).frame(width: width, alignment: .topLeading)
    }

    func test_renderTranscript() throws {
        try render("transcript-default", page(chat(closed: false), width: 760), NSSize(width: 760, height: 720))
        try render("transcript-expanded-ended", page(chat(closed: true), width: 760, openAll: true), NSSize(width: 760, height: 2300))
        try render("transcript-narrow", page(chat(closed: false), width: 560), NSSize(width: 560, height: 560))
    }

    func render(_ name: String, _ view: some View, _ size: NSSize) throws {
        try FileManager.default.createDirectory(at: Self.dir, withIntermediateDirectories: true)
        for dark in [false, true] {
            let host = NSHostingView(rootView: view.frame(width: size.width, height: size.height, alignment: .top)
                .background(Color(nsColor: .windowBackgroundColor)).environment(\.controlActiveState, .key))
            host.frame = NSRect(origin: .zero, size: size)
            let win = NSWindow(contentRect: host.frame, styleMask: [.borderless], backing: .buffered, defer: false)
            win.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
            win.contentView = host
            host.layoutSubtreeIfNeeded()
            RunLoop.main.run(until: Date().addingTimeInterval(0.8))
            let rep = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(size.width) * 2, pixelsHigh: Int(size.height) * 2,
                                                     bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                                     colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
            rep.size = size
            host.cacheDisplay(in: host.bounds, to: rep)
            try XCTUnwrap(rep.representation(using: .png, properties: [:])).write(to: Self.dir.appendingPathComponent("\(name)\(dark ? "-dark" : "-light").png"))
        }
    }
}
