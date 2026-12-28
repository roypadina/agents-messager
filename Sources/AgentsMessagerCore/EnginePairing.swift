import Foundation

public struct InviteInfo: Equatable, Sendable {
    public let inviteId: String
    public let link: String  // web link
    public let appLink: String
    public let expires: Date
    public let state: String  // InvState raw value
    public let nameHint: String?
    public let createdBy: String?  // agent session label, when an agent made it
    public var byLine: String? { Engine.byLine(createdBy) }
}

/// A pairing run, or (state "ended", with `reason`) one that ended in the last 24 h. For the app and the test verbs:
/// `code` must never reach an agent tool.
public struct PairingInfo: Equatable, Sendable {
    public let id: String
    public let role: String  // inviter | acceptor
    public let state: String  // PairState raw value, or "ended"
    public let peerKey: String
    public let peerName: String  // remote text: the agent layer must frame it
    public let code: [Int]  // empty until revealed
    public let expires: Date
    public let reason: String?  // set when ended
    public let createdBy: String?, openedBy: String?
    public var replaces: String? = nil  // alias of the active connection this pairing will replace at activation
    public var requestedAt: Date? = nil  // inviter: when the other app used the invite
    public var nameHint: String? = nil  // inviter: the invite's "who is it for" note (yours, not theirs)
    public var byLine: String? { Engine.byLine(createdBy ?? openedBy) }
    public var codeDisplay: String { PairingCode.display(code) }
}

// Pairing v2, both roles (PAIRING-V2.md, PROTOCOL.md section 4). Only the app and the test verbs confirm a pairing; nothing here reads the code for the user.
extension Engine {
    static let dayMs: Int64 = 86_400_000
    static let tokenUses = 20  // Y, R and `s` before activation: a hostile pairing cannot fill the mailbox
    static let tripwireUses = 10, tripwireMs = 30 * dayMs

    static func agentLabel(_ i: SessionInfo) -> String { String(TrustFrame.clean(i.name ?? i.agent).prefix(40)) }

    /// "agent session: <label>" for an agent-set label (cleaned and capped again here); the only form in which it is shown.
    static func byLine(_ label: String?) -> String? {
        guard let label else { return nil }
        let l = String(TrustFrame.clean(label).trimmingCharacters(in: .whitespacesAndNewlines).prefix(40))
        return l.isEmpty ? "agent session" : "agent session: " + l
    }

    static func constantTimeEqual(_ a: Data, _ b: Data) -> Bool {
        a.count == b.count && zip(a, b).reduce(0) { $0 | ($1.0 ^ $1.1) } == 0
    }

    func pairing(with key: String) -> Pairing? { s.pairings.values.first { $0.peerKey == key } }

    func inviteFor(_ pr: Pairing) -> Inv? { Enc.fromB64u(pr.k).flatMap { s.invites[InviteV2.inviteHash(k: $0)] } }

    /// The pending connection of a pairing; also the "address" every pairing post is prepared against.
    func pendingConn(_ pr: Pairing) -> Connection {
        Connection(key: pr.peerKey, alias: "", name: pr.peerName, box: pr.peerBox, relay: pr.peerRelay, sendToken: pr.peerToken,
                   myTokenHash: Self.hash(pr.myToken), state: .pending)
    }

    func info(_ pr: Pairing) -> PairingInfo {
        PairingInfo(id: pr.id, role: pr.role.rawValue, state: pr.state.rawValue, peerKey: pr.peerKey, peerName: pr.peerName, code: pr.code,
                    expires: Date(timeIntervalSince1970: Double(pr.exp) / 1000), reason: nil, createdBy: pr.createdBy, openedBy: pr.openedBy,
                    replaces: pr.replacesActive, requestedAt: pr.at.map { Date(timeIntervalSince1970: Double($0) / 1000) }, nameHint: pr.nameHint)
    }

    func inviteInfo(_ i: Inv) -> InviteInfo {
        InviteInfo(inviteId: i.hashS, link: InviteV2.webBase + "#" + i.inviteString, appLink: InviteV2.linkPrefix + i.inviteString,
                   expires: Date(timeIntervalSince1970: Double(i.exp) / 1000), state: i.state.rawValue, nameHint: i.nameHint, createdBy: i.createdBy)
    }

    public func invites() -> [InviteInfo] { s.invites.values.filter { !$0.dismissed }.sorted { $0.exp < $1.exp }.map(inviteInfo) }

    public func pairings() -> [PairingInfo] {
        s.pairings.values.sorted { $0.exp < $1.exp }.map(info) + endedPairings.values.filter { $0.at > nowMs - Self.dayMs }.sorted { $0.at < $1.at }.map { $0.info }
    }

    /// Warnings the user has not dismissed yet, newest first. Only the app and the test verbs read or dismiss them: no socket op or tool.
    public func alerts() -> [AlertInfo] { s.alerts.values.filter { !$0.dismissed }.sorted { $0.at > $1.at } }

    public func dismissAlert(id: String) throws {
        guard var a = s.alerts[id] else { throw AMError("no such alert") }
        a.dismissed = true
        try append(Rec(t: "alert", at: nowMs, alert: a))
    }

    func raiseAlert(_ kind: AlertKind, inv: Inv? = nil, peerName: String? = nil) {
        let a = AlertInfo(id: Enc.b64u(Enc.random(8)), kind: kind, inviteId: inv?.hashS, peerName: peerName.map(Self.cleanName),
                          nameHint: inv?.nameHint.map { String(TrustFrame.clean($0).prefix(100)) }, at: nowMs, dismissed: false,
                          firstKey: kind == .lateUse ? inv?.firstKey : nil)
        try? append(Rec(t: "alert", at: nowMs, alert: a))
    }

    /// A post made with an invite's `s` that is not a valid request or reject (junk, wrong `k`, other kinds): acked, logged without text,
    /// counted on the invite. One alert per invite until the user dismisses it (the count keeps growing).
    func junkPost(_ inv: Inv, _ m: RelayMessage, _ why: String, from: String? = nil, id: String? = nil) {
        var i = inv
        i.junkPosts += 1
        guard (try? append(Rec(t: "inv", at: nowMs, inv: i))) != nil else { return }
        if !s.alerts.values.contains(where: { $0.kind == .junk && $0.inviteId == i.hashS && !$0.dismissed }) { raiseAlert(.junk, inv: i) }
        drop(m, why, from: from, id: id)
    }

    /// Reject reasons the user must hear about, also when no pairing is left to show them on.
    static func rejectAlert(_ reason: String?) -> AlertKind? {
        switch reason { case "used": return .used; case "conflict": return .conflict; case "mismatch": return .mismatch; default: return nil }
    }

    /// Alias of the connection this pairing became (since this app started), if it did.
    public func connectedAlias(pairing id: String) -> String? { connectedPairings[id] }

    func pairingInfo(_ id: String) -> PairingInfo? { s.pairings[id].map(info) ?? endedPairings[id]?.info }

    /// Returns when this pairing's info changed (any state change), or after `timeout` seconds. nil: no such pairing (or it is long gone).
    public func waitPairing(id: String, timeout: TimeInterval) async -> PairingInfo? {
        let before = pairingInfo(id), end = Date().addingTimeInterval(timeout)
        while pairingInfo(id) == before, Date() < end, !Task.isCancelled {
            let w = UUID()
            await withTaskCancellationHandler {
                await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
                    pairWaiters[w] = c
                    Task {
                        try? await Task.sleep(nanoseconds: UInt64(max(0, end.timeIntervalSinceNow) * 1e9))
                        dropPairWaiter(w)
                    }
                }
            } onCancel: {
                Task { await self.dropPairWaiter(w) }
            }
        }
        return pairingInfo(id)
    }

    func dropPairWaiter(_ w: UUID) { pairWaiters.removeValue(forKey: w)?.resume() }

    func wakePairWaiters() {
        let ws = pairWaiters
        pairWaiters = [:]
        for c in ws.values { c.resume() }
    }

    /// Drops invites past their window and pairings past `invite exp + 1 day` (no message: the other side expires on its own clock).
    /// Used / dead / conflict invites are kept until their tripwire runs out (`tripwireUntil`, 30 days after the end), then `s` is revoked.
    func expire() {
        let n = nowMs
        for i in s.invites.values {
            switch i.state {
            case .waiting, .revoked, .expired:
                guard i.exp < n else { continue }
                if i.state == .waiting { revokeInBackground(i.hashS) }
            case .used, .dead, .conflict:
                guard (i.tripwireUntil ?? i.exp + Self.tripwireMs) < n else { continue }
                revokeInBackground(i.hashS)
            case .inUse:  // no inviter pairing left (a crash between the two records): it would count as open for ever
                if !s.pairings.values.contains(where: { $0.role == .inviter && $0.peerKey == i.firstKey }) { endInvite(i, .dead) }
                continue
            }
            try? append(Rec(t: "inv-del", at: n, hashS: i.hashS))
        }
        for pr in s.pairings.values where pr.exp < n { teardown(pr, reason: nil) }
        endedPairings = endedPairings.filter { $0.value.at > n - Self.dayMs }
    }

    func revokeInBackground(_ hash: String) { Task { [transport] in try? await transport.revoke(hash: hash) } }

    /// The one place an invite becomes `used`, `dead` or `conflict`: from now `s` stays allowed (uses 10) for 30 days after
    /// max(exp, now), so a later post reaches the app (late-use or junk alert). Best effort: a failed allow leaves `s` as it was.
    func endInvite(_ inv: Inv, _ state: InvState) {
        var i = inv
        i.state = state
        let until = max(i.exp, nowMs) + Self.tripwireMs
        i.tripwireUntil = until
        guard (try? append(Rec(t: "inv", at: nowMs, inv: i))) != nil else { return }
        let h = i.hashS
        Task { [transport] in try? await transport.allow(hash: h, uses: Self.tripwireUses, exp: until) }
    }

    /// Limits of PAIRING-V2.md section 9, from persisted records: the invites and pairings still there, and `cap` records (kept 24 h in the log).
    func checkCap(_ kind: String, per day: Int, open: Int, openNow: Int, soonest: Int64?, what: String) throws {
        let times = (s.caps[kind] ?? []).filter { $0 > nowMs - Self.dayMs }
        func limit(_ text: String, reset: Int64) -> AMError {
            AMError("limit: \(text); try again after \(ISO8601DateFormatter().string(from: Date(timeIntervalSince1970: Double(reset) / 1000)))")
        }
        if openNow >= open { throw limit("at most \(open) open \(what)", reset: soonest ?? nowMs + Self.dayMs) }
        if times.count >= day { throw limit("at most \(day) \(what) per 24 hours", reset: (times.min() ?? nowMs) + Self.dayMs) }
    }

    func validAlias(_ a: String, for pairing: String? = nil, keeping key: String? = nil) throws -> String {
        let t = TrustFrame.clean(a).trimmingCharacters(in: .whitespacesAndNewlines)
        guard (1...40).contains(t.count) else { throw AMError("the name must be 1 to 40 characters") }
        let replaced = pairing.flatMap { s.pairings[$0]?.peerKey } ?? key  // the connection a pairing replaces (or the one being renamed) keeps its alias
        guard !s.connections.values.contains(where: { $0.key != replaced && $0.alias.lowercased() == t.lowercased() }),
              !s.pairings.values.contains(where: { $0.id != pairing && $0.alias?.lowercased() == t.lowercased() })  // chosen by another pairing that is not active yet
        else { throw AMError("you already have a connection named \(t)") }
        return t
    }

    /// Local end of a pairing run: records gone, held frames acked, own token revoked in the background. An inviter's invite becomes `dead`.
    /// `reason` shows in `pairings()` for 24 h.
    func teardown(_ pr: Pairing, reason: String?) {
        try? append(Rec(t: "pairing-del", at: nowMs, id: pr.id))
        if s.connections[pr.peerKey]?.state == .pending { try? append(Rec(t: "conn-del", at: nowMs, key: pr.peerKey)) }
        for (_, m) in pendingFrames.removeValue(forKey: pr.peerKey) ?? [:] { transport.ack(m.id) }
        if pr.role == .inviter, let inv = inviteFor(pr), inv.state == .inUse { endInvite(inv, .dead) }
        if let reason {
            endedPairings[pr.id] = (PairingInfo(id: pr.id, role: pr.role.rawValue, state: "ended", peerKey: pr.peerKey, peerName: pr.peerName, code: [],
                                                expires: Date(timeIntervalSince1970: Double(pr.exp) / 1000), reason: reason, createdBy: pr.createdBy,
                                                openedBy: pr.openedBy, replaces: pr.replacesActive), nowMs)
        }
        let h = Self.hash(pr.myToken)
        Task { [transport] in try? await transport.revoke(hash: h) }
        wakePairWaiters()
    }

    // MARK: Inviter

    /// Step 1. `expiresIn` 1 h to 72 h; `by` = the agent session that made it.
    public func createInvite(for nameHint: String? = nil, expiresIn: TimeInterval = 72 * 3600, by: String? = nil) async throws -> InviteInfo {
        try requireName()
        try requireCurrent()
        expire()
        guard (3600...72 * 3600).contains(expiresIn) else { throw AMError("an invite lasts 1 to 72 hours") }
        let open = s.invites.values.filter { [.waiting, .inUse].contains($0.state) }
        try checkCap("invite", per: 20, open: 10, openNow: open.count, soonest: open.map(\.exp).min(), what: "invites")
        let k = Enc.random(16), nI = Enc.random(16), exp = nowMs + Int64(expiresIn * 1000)
        let invite = InviteV2.make(relay: identity.relay, box: identity.box, keyRaw: myPubRaw, nI: nI, k: k, exp: exp, name: identity.name)
        let hash = InviteV2.inviteHash(k: k)
        let inv = Inv(hashS: hash, k: Enc.b64u(k), nI: Enc.b64u(nI), inviteString: try invite.encoded(), exp: exp, nameHint: nameHint, createdBy: by, state: .waiting)
        try append(Rec(t: "inv", at: nowMs, inv: inv))  // before the await: concurrent calls (the actor is re-entrant) must see this one in the limits
        try append(Rec(t: "cap", at: nowMs, why: "invite"))
        do { try await transport.allow(hash: hash, uses: Self.tokenUses, exp: exp) }  // single use is the app's rule (one reveal); the extra uses are the leak detector
        catch {
            try? append(Rec(t: "inv-del", at: nowMs, hashS: hash))
            throw error
        }
        return inviteInfo(inv)
    }

    /// An agent may revoke only a `waiting` invite (`byAgent`). A revealed one is cancelled through its pairing.
    public func revokeInvite(id: String, byAgent: Bool = false) async throws {
        guard var inv = s.invites[id] else { throw AMError("no such invite") }
        if byAgent, inv.state != .waiting { throw AMError("only your user can revoke an invite that was already used") }
        switch inv.state {
        case .waiting:
            try await transport.revoke(hash: id)
            guard s.invites[id]?.state == .waiting else { throw AMError("the invite changed, try again") }  // used while we waited for the relay
            inv.state = .revoked
            try append(Rec(t: "inv", at: nowMs, inv: inv))
        case .inUse:
            guard let pr = s.pairings.values.first(where: { $0.role == .inviter && $0.peerKey == inv.firstKey }) else { throw AMError("no such pairing") }
            try rejectPairing(id: pr.id, reason: "cancelled")
        default:
            throw AMError("this invite is already \(inv.state.rawValue)")
        }
    }

    /// The connection record of a running pairing: `pending`. A key that is already an active connection keeps that record untouched until activation.
    func putPending(_ pr: Pairing) -> Bool {
        pr.replacesActive != nil || (try? append(Rec(t: "conn", at: nowMs, conn: pendingConn(pr)))) != nil
    }

    /// An active, not blocked connection with this key: opening or requesting from it starts a pairing that replaces it at activation.
    func replaceable(_ key: String) -> Connection? { s.connections[key].flatMap { $0.state == .active && $0.blocked != true ? $0 : nil } }

    /// Inviter: a pair-request (PAIRING-V2.md 5.1 step 3, section 6). The invite is claimed (`inUse`, fsynced) before anything is awaited and before the
    /// reveal exists: one reveal per invite, ever. Posts on `s` that are not a valid request count as junk on the invite.
    func pairRequest(_ p: Payload, from: String, theirs: Data, _ m: RelayMessage) {
        guard let kb = p.k.flatMap(Enc.fromB64u), let nA = Enc.fromB64u(p.nonce ?? ""), let box = p.box, let relay = p.relay, let token = p.token,
              let inv = s.invites[InviteV2.inviteHash(k: kb)], Self.constantTimeEqual(Enc.fromB64u(inv.k) ?? Data(), kb)
        else {  // also a v1 request, and a request with the wrong k
            if let i = m.tok.flatMap({ s.invites[$0] }) { return junkPost(i, m, "bad pair-request", from: from, id: p.id) }
            return drop(m, "unknown invite", from: from, id: p.id)
        }
        if inv.state == .waiting ? inv.exp <= nowMs : [.revoked, .expired].contains(inv.state) { return drop(m, "invite not open", from: from, id: p.id) }
        let name = Self.cleanName(p.name ?? "")
        let trusted = relay == Identity.defaultRelay  // anything else needs the user's Continue first: no post to a relay a stranger chose
        func reject(_ reason: String) {  // to the sender's box with the sender's own token; no pairing exists for it
            guard trusted else { return }
            var r = Payload(ts: nowMs, kind: .pairReject)
            r.reason = reason
            let conn = Connection(key: from, alias: "", name: name, box: box, relay: relay, sendToken: token, myTokenHash: "", state: .pending)
            if let post = try? prepare(r, to: conn) { try? enqueue(post) }
        }
        func finish() {
            guard (try? append(Rec(t: "seen", at: nowMs, id: p.id, from: from))) != nil else { return }
            transport.ack(m.id)
        }
        guard p.invite == inv.inviteString else {  // the holder of the link changed its fields; an invite in use keeps its pairing
            if inv.state == .waiting { endInvite(inv, .dead) }
            raiseAlert(.mismatch, inv: inv, peerName: name)
            reject("mismatch")
            return finish()
        }
        switch inv.state {
        case .waiting:
            guard pairing(with: from) == nil, s.connections[from] == nil || replaceable(from) != nil else {
                reject("used")  // crossed invites (or a connection we do not replace): no alert
                return finish()
            }
        case .inUse:
            if let first = s.pairings.values.first(where: { $0.role == .inviter && $0.peerKey == inv.firstKey }), first.myConfirmAt == nil {
                if from == first.peerKey, p.nonce == first.nA { return finish() }  // the same request again
                // A second app used the link before the user confirmed the first: nobody gets connected (PAIRING-V2.md section 6).
                endInvite(inv, .conflict)
                raiseAlert(.conflict, inv: inv)
                reject("conflict")
                var r = Payload(ts: nowMs, kind: .pairReject)
                r.reason = "conflict"; r.t = first.t
                if first.state != .needsContinue, let post = try? prepare(r, to: pendingConn(first)) { try? enqueue(post) }
                teardown(first, reason: "conflict")
                return finish()
            }
            fallthrough
        default:  // in use and confirmed, used, dead, conflict: no reveal, and the user hears of it
            raiseAlert(.lateUse, inv: inv, peerName: name)
            reject("used")
            return finish()
        }
        var claimed = inv
        claimed.state = .inUse
        claimed.firstKey = from
        guard (try? append(Rec(t: "inv", at: nowMs, inv: claimed))) != nil else { return }
        let sas = AMCrypto.sas(inviteString: inv.inviteString, inviterKeyRaw: myPubRaw, acceptorKeyRaw: theirs, nI: Enc.fromB64u(inv.nI) ?? Data(), nA: nA, k: kb,
                               acceptorBox: box, acceptorRelay: relay)
        let pr = Pairing(id: Enc.b64u(Enc.random(16)), role: .inviter, peerKey: from, peerName: name, peerBox: box, peerRelay: relay, peerToken: token,
                         myToken: Enc.b64u(Enc.random(32)), nI: inv.nI, nA: p.nonce ?? "", k: inv.k, inviteString: inv.inviteString, code: sas.code,
                         t: Enc.b64u(sas.t), state: trusted ? .revealed : .needsContinue, exp: inv.exp + Self.dayMs, createdBy: inv.createdBy, replacesActive: replaceable(from)?.alias, at: nowMs, nameHint: inv.nameHint)
        guard (try? append(Rec(t: "pairing", at: nowMs, pairing: pr))) != nil, putPending(pr) else { return }
        finish()
        if trusted { Task { await sendReveal(pr.id) } }
    }

    /// R must be allowed before the acceptor can post with it. If that fails nothing was revealed: cancel, the invite is dead.
    func sendReveal(_ id: String) async {
        guard let pr = s.pairings[id] else { return }
        do { try await transport.allow(hash: Self.hash(pr.myToken), uses: Self.tokenUses, exp: pr.exp) }
        catch { try? rejectPairing(id: id, reason: "cancelled"); return }
        guard s.pairings[id] != nil else { try? await transport.revoke(hash: Self.hash(pr.myToken)); return }  // rejected meanwhile
        var rev = Payload(ts: nowMs, kind: .pairReveal)
        rev.nonce = pr.nI; rev.token = pr.myToken
        if let post = try? prepare(rev, to: pendingConn(pr)) {
            try? enqueue(post)
            if var now = s.pairings[id] { now.revealSent = true; try? append(Rec(t: "pairing", at: nowMs, pairing: now)) }
        }
    }

    // MARK: Acceptor

    /// Opens an invite (link, app link or bare invite). The first request attempt is awaited so a revoked or expired invite says so.
    public func openInvite(link: String, by: String? = nil) async throws -> PairingInfo {
        try requireName()
        try requireCurrent()
        expire()
        let (inv, str) = try InviteV2.parse(link, now: clock())
        guard inv.key != myPub else { throw AMError("that is your own invite") }
        if let ex = s.pairings.values.first(where: { $0.peerKey == inv.key && $0.k == inv.k }) { return info(ex) }  // a double open sends nothing
        guard pairing(with: inv.key) == nil, s.connections[inv.key] == nil || replaceable(inv.key) != nil else {
            throw AMError("you are already connected, or pairing, with this user")
        }
        let mine = s.pairings.values.filter { $0.role == .acceptor }
        try checkCap("open", per: 10, open: 3, openNow: mine.count, soonest: mine.map(\.exp).min(), what: "pairings you opened")
        let isDefault = inv.resolvedRelay == Identity.defaultRelay
        let pr = Pairing(id: Enc.b64u(Enc.random(16)), role: .acceptor, peerKey: inv.key, peerName: Self.cleanName(inv.name), peerBox: inv.box,
                         peerRelay: inv.resolvedRelay, peerToken: InviteV2.sendToken(k: Enc.fromB64u(inv.k) ?? Data()), myToken: Enc.b64u(Enc.random(32)),
                         nI: "", nA: Enc.b64u(Enc.random(16)), k: inv.k, inviteString: str, code: [], t: "", state: isDefault ? .requested : .needsContinue,
                         exp: inv.exp + Self.dayMs, openedBy: by, replacesActive: replaceable(inv.key)?.alias)
        try append(Rec(t: "pairing", at: nowMs, pairing: pr))  // before any await: a concurrent open of the same link finds it
        try append(Rec(t: "cap", at: nowMs, why: "open"))
        return isDefault ? try await sendRequest(pr) : info(pr)
    }

    /// App / tests only: the user agreed to talk to a non-default relay (the acceptor sends its request, the inviter its reveal).
    public func continuePairing(id: String) async throws -> PairingInfo {
        guard var pr = s.pairings[id], pr.state == .needsContinue else { throw AMError("nothing to continue") }
        if pr.role == .inviter {
            pr.state = .revealed
            try append(Rec(t: "pairing", at: nowMs, pairing: pr))
            Task { await sendReveal(pr.id) }
            return info(pr)
        }
        pr.state = .requested
        try append(Rec(t: "pairing", at: nowMs, pairing: pr))
        return try await sendRequest(pr)
    }

    func sendRequest(_ pr: Pairing) async throws -> PairingInfo {
        var req = Payload(ts: nowMs, kind: .pairRequest)
        req.k = pr.k; req.invite = pr.inviteString; req.name = identity.name; req.box = identity.box; req.relay = identity.relay
        req.token = pr.myToken; req.nonce = pr.nA
        let post: PostRec
        do {
            post = try prepare(req, to: pendingConn(pr))
            try await transport.allow(hash: Self.hash(pr.myToken), uses: Self.tokenUses, exp: pr.exp)
        } catch {
            try? append(Rec(t: "pairing-del", at: nowMs, id: pr.id))
            throw error
        }
        guard s.pairings[pr.id] != nil else {
            try? await transport.revoke(hash: Self.hash(pr.myToken))
            throw AMError("the pairing was cancelled")
        }
        guard putPending(pr) else { throw AMError("cannot write the log") }
        try enqueue(post, hold: true)
        if await attempt(post.pid) == .forbidden {
            teardown(pr, reason: nil)
            throw AMError(nowMs >= pr.exp - Self.dayMs ? "This invite has expired" : "This invite was revoked. Ask the person who sent it for a new one")  // no remote name: errors reach agents unframed
        }
        kickOutbox()
        return s.pairings[pr.id].map(info) ?? info(pr)
    }

    /// Acceptor: the reveal. The commitment in the invite must open to the revealed nonce, else the link was changed on its way.
    func pairReveal(_ p: Payload, from: String, theirs: Data, _ m: RelayMessage) {
        guard var pr = pairing(with: from), pr.role == .acceptor, pr.state == .requested, pr.nI.isEmpty, let nI = Enc.fromB64u(p.nonce ?? ""),
              let kd = Enc.fromB64u(pr.k), let c = (Enc.fromB64u(pr.inviteString).flatMap { try? JSONDecoder().decode(InviteV2.self, from: $0) })?.c
        else { return drop(m, "unexpected pair-reveal", from: from, id: p.id) }
        let sas = AMCrypto.sas(inviteString: pr.inviteString, inviterKeyRaw: theirs, acceptorKeyRaw: myPubRaw, nI: nI, nA: Enc.fromB64u(pr.nA) ?? Data(), k: kd,
                               acceptorBox: identity.box, acceptorRelay: identity.relay)
        guard (try? append(Rec(t: "seen", at: nowMs, id: p.id, from: from))) != nil else { return }
        guard Enc.b64u(InviteV2.commitment(nI: nI, keyRaw: theirs, k: kd)) == c else {
            var r = Payload(ts: nowMs, kind: .pairReject)
            r.reason = "mismatch"; r.t = Enc.b64u(sas.t)
            if let post = try? prepare(r, to: pendingConn(pr)) { try? enqueue(post) }  // with the invite's own token `s`, not the revealed one
            transport.ack(m.id)
            return teardown(pr, reason: "mismatch")
        }
        pr.nI = p.nonce ?? ""; pr.peerToken = p.token ?? ""; pr.code = sas.code; pr.t = Enc.b64u(sas.t); pr.state = .revealed
        guard (try? append(Rec(t: "pairing", at: nowMs, pairing: pr))) != nil, putPending(pr) else { return }
        transport.ack(m.id)
        activate(from)  // re-runs the frames held for this key: an early pair-accept is processed now
    }

    // MARK: Both roles

    /// Either side's `pair-accept` (the peer's human pressed confirm). Before the reveal it is held un-acked in `pendingFrames` (the relay redelivers it after a restart).
    func pairAccept(_ p: Payload, from: String, _ m: RelayMessage) {
        guard let pr0 = pairing(with: from), let t = p.t else { return drop(m, "unexpected pair-accept", from: from, id: p.id) }
        if pr0.t.isEmpty { pendingFrames[from, default: [:]][m.id] = m; return }
        guard t == pr0.t else { return drop(m, "pair-accept for another run", from: from, id: p.id) }
        guard pr0.peerAcceptName == nil, [.revealed, .confirmedByMe].contains(pr0.state) else { return drop(m, "unexpected pair-accept", from: from, id: p.id) }
        var pr = pr0
        pr.peerAcceptName = Self.cleanName(p.name ?? "")
        if pr.state == .revealed { pr.state = .confirmedByPeer }
        guard (try? append(Rec(t: "pairing", at: nowMs, pairing: pr))) != nil,
              (try? append(Rec(t: "seen", at: nowMs, id: p.id, from: from))) != nil else { return }
        transport.ack(m.id)
        if pr.myConfirmAt != nil { finishInBackground(pr.id) }
    }

    /// `t` must match the run. An acceptor that has no reveal yet has no `t` to compare: it takes the reject (a stray one only ends a not-yet-started pairing).
    /// Without a pairing it can only be a late reject of an active connection (`lateReject`).
    func pairReject(_ p: Payload, from: String, _ m: RelayMessage) {
        if let inv = m.tok.flatMap({ s.invites[$0] }), from != inv.firstKey { return junkPost(inv, m, "reject on an invite from another key", from: from, id: p.id) }  // only the acceptor that got the reveal may reject on `s`
        guard let pr = pairing(with: from) else { return lateReject(p, from: from, m) }
        // an acceptor that cancels before it has the reveal has no `t` yet: accepted from the pairing's own peer until its accept is in
        let beforeReveal = p.t == nil && pr.role == .inviter && pr.peerAcceptName == nil
        guard pr.t.isEmpty || p.t == pr.t || beforeReveal else { return drop(m, "pair-reject for another run", from: from, id: p.id) }
        guard (try? append(Rec(t: "seen", at: nowMs, id: p.id, from: from))) != nil else { return }
        transport.ack(m.id)
        if let kind = Self.rejectAlert(p.reason) { raiseAlert(kind, inv: pr.role == .inviter ? inviteFor(pr) : nil, peerName: pr.peerName) }
        teardown(pr, reason: p.reason)
    }

    /// A reject for the run that made an active connection, within 24 h of activation (`pairUntil`): the peer says that run was wrong. The
    /// connection goes like Remove does it, but nothing is sent to the peer. Later rejects are dropped; Remove covers the rest.
    func lateReject(_ p: Payload, from: String, _ m: RelayMessage) {
        guard let c = s.connections[from], c.state != .pending, let t = c.pairT, p.t == t, let until = c.pairUntil else {
            return drop(m, "unexpected pair-reject", from: from, id: p.id)
        }
        guard nowMs < until else { return drop(m, "late pair-reject", from: from, id: p.id) }
        guard (try? append(Rec(t: "seen", at: nowMs, id: p.id, from: from))) != nil else { return }
        transport.ack(m.id)
        raiseAlert(Self.rejectAlert(p.reason) ?? .revoked, peerName: c.name)
        revokeInBackground(c.myTokenHash)
        for ch in s.chats.values where ch.with == from && ch.state != .closed { close(ch, reason: "removed") }  // no `left` to a peer that rejected us
        pendingFrames[from] = nil
        try? append(Rec(t: "conn-del", at: nowMs, key: from))
    }

    /// "Same code: connect" (app + test verbs only). `code` must be what the user saw: a swapped card is refused.
    /// Calling it again on a confirmed pairing retries a failed activation (and may pick a new name).
    public func confirmPairing(id: String, code: [Int], alias rawAlias: String) async throws {
        expire()
        guard var pr = s.pairings[id] else { throw AMError("no such pairing (expired, or already handled)") }
        guard [.revealed, .confirmedByPeer, .confirmedByMe].contains(pr.state) else { throw AMError("not yet: the code is not ready") }
        guard code == pr.code else { throw AMError("the code changed: look again") }
        let blank = rawAlias.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        pr.alias = try validAlias(blank ? (pr.replacesActive ?? rawAlias) : rawAlias, for: id)  // a replacing pairing keeps the alias unless another is chosen
        if pr.myConfirmAt == nil {
            var acc = Payload(ts: nowMs, kind: .pairAccept)
            acc.t = pr.t; acc.name = identity.name
            let post = try prepare(acc, to: pendingConn(pr))
            pr.myConfirmAt = nowMs; pr.state = .confirmedByMe
            try enqueue(post)  // first: a confirm on record without its accept is never sent again, a second accept is dropped by the peer
            try append(Rec(t: "pairing", at: nowMs, pairing: pr))
        } else {
            try append(Rec(t: "pairing", at: nowMs, pairing: pr))
        }
        try await finish(id)
    }

    /// "Don't match" / cancel. Posts the reject, then forgets the pairing; an inviter's invite becomes `dead`, never `waiting`.
    public func rejectPairing(id: String, reason: String = "declined", by agent: String? = nil) throws {
        guard let pr = s.pairings[id] else { throw AMError("no such pairing (expired, or already handled)") }
        var p = Payload(ts: nowMs, kind: .pairReject)
        p.reason = agent == nil ? reason : "cancelled"
        if !pr.t.isEmpty { p.t = pr.t }
        if pr.state != .needsContinue { try enqueue(try prepare(p, to: pendingConn(pr))) }  // never a post to a relay the user has not agreed to
        if agent != nil { raiseAlert(.cancelledByAgent, inv: pr.role == .inviter ? inviteFor(pr) : nil, peerName: pr.peerName) }
        teardown(pr, reason: nil)
    }

    /// Activation, once both confirms are in. The own token becomes permanent first; only the relay's ok makes the connection `active`.
    func finish(_ id: String) async throws {
        guard let pr = s.pairings[id], pr.myConfirmAt != nil, let peerName = pr.peerAcceptName, !finishing.contains(id) else { return }
        finishing.insert(id)
        defer { finishing.remove(id) }
        try await transport.allow(hash: Self.hash(pr.myToken), uses: nil, exp: nil)
        guard s.pairings[id] != nil else { try? await transport.revoke(hash: Self.hash(pr.myToken)); return }  // rejected while we waited
        let old = s.connections[pr.peerKey].flatMap { $0.state == .pending ? nil : $0 }  // a replaced connection (whatever state it reached meanwhile): same key, its chats and block stay; new tokens, and the old token stops working
        let conn = Connection(key: pr.peerKey, alias: try validAlias(pr.alias ?? "", for: id), name: Self.cleanName(peerName), box: pr.peerBox, relay: pr.peerRelay,
                              sendToken: pr.peerToken, myTokenHash: Self.hash(pr.myToken), state: .active, blocked: old?.blocked, pairT: pr.t,
                              pairUntil: nowMs + Self.dayMs)
        try append(Rec(t: "conn", at: nowMs, conn: conn))
        dropRules(of: pr.peerKey)  // a new pairing starts without the old one's wide approvals
        dropFileRules(of: pr.peerKey)
        dropChanges(where: ApprovalChange.connection(pr.peerKey).contains)
        try append(Rec(t: "pairing-del", at: nowMs, id: id))
        connectedPairings[id] = conn.alias
        if let old, old.myTokenHash != conn.myTokenHash { revokeInBackground(old.myTokenHash) }
        if pr.role == .inviter, let inv = inviteFor(pr) { endInvite(inv, .used) }
        activate(pr.peerKey)
        sendHello(pr.peerKey)
    }

    /// From the receive path (no caller to tell). A failed relay allow keeps the pairing confirmed; one retry after the first outbox delay,
    /// then on every reconnect and restart (`retryNow`, `start`), or when the user presses confirm again.
    func finishInBackground(_ id: String) {
        Task {
            do { try await finish(id) } catch {
                try? await Task.sleep(nanoseconds: UInt64(config.retryBase * 1e9))
                try? await finish(id)
            }
        }
    }

    /// At start: an opened invite whose request was never logged (its pending connection is written just before) has nothing to send. It goes, so
    /// the link can be opened again. A pairing that replaces a connection has no such trace: the user cancels that one.
    func dropUnsentRequests() {
        for pr in s.pairings.values where pr.role == .acceptor && pr.state == .requested && pr.replacesActive == nil && s.connections[pr.peerKey] == nil {
            teardown(pr, reason: nil)
        }
    }

    func resumePairings() {
        for pr in s.pairings.values where pr.myConfirmAt != nil && pr.peerAcceptName != nil { finishInBackground(pr.id) }
        // a crash between "request acked" and "reveal posted" left the acceptor waiting: send the reveal now
        for pr in s.pairings.values where pr.role == .inviter && pr.state == .revealed && pr.revealSent != true { Task { await sendReveal(pr.id) } }
    }

    /// v1 -> v2 (PAIRING-V2.md section 8), in the background after `start`: revoke the token hashes v1 left allowed (live invites, pending Y), then
    /// delete the v1 pending connections (a pending connection with no pairing) and write the `v1-revoked` marker. Any failed revoke stops it
    /// before anything is deleted, so it is tried again on the next reconnect (`retryNow`) or start; until the marker exists compaction keeps
    /// the v1 records (`State.keepIndices`).
    func startMigration() {
        guard v1Todo != nil, !v1Running else { return }
        Task { await migrateV1() }
    }

    func migrateV1() async {
        guard let (hashes, any) = v1Todo, !v1Running else { return }
        v1Running = true
        defer { v1Running = false }
        let pend = s.connections.values.filter { $0.state == .pending && pairing(with: $0.key) == nil }
        guard any || !pend.isEmpty else { v1Todo = nil; return }
        let live = Set(s.connections.values.filter { $0.state != .pending }.map(\.myTokenHash))  // never an active connection's token
        for h in hashes.union(pend.map(\.myTokenHash)).subtracting(live) where !h.isEmpty {
            guard (try? await transport.revoke(hash: h)) != nil else { return }
        }
        for c in pend where s.connections[c.key]?.state == .pending && pairing(with: c.key) == nil { try? append(Rec(t: "conn-del", at: nowMs, key: c.key)) }
        try? append(Rec(t: "v1-revoked", at: nowMs))
        v1Todo = nil
    }
}
