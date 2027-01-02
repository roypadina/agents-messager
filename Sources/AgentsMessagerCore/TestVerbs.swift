import Foundation

/// `agents-messager test <verb>`: the human-only actions (pairing confirm, block, remove, terminate) for a TEST home, run
/// in-process on the daemon's engine through `<home>/test.sock`. The daemon opens that socket only in a test home.
public enum TestVerbs {
    public static let usage = """
        verbs: invite [name] [hours] | open <link> | continue-pairing <id> | pairings | confirm <id> <alias> | reject <id> | revoke <inviteId> | alerts | dismiss-alert <id> |
        connections | chats | transcript <chat> | terminate <chat> | decline <chat> | block <alias> on|off | remove <alias> |
        continue <chat> | ask-join <chat> <sessionId> | sessions |
        files | files-answer <id> yes|no | files-allow send|save <alias> | own <alias> on|off | files-folder <path>
        """

    /// One request line `{"verb":..,"args":[..]}` -> `{"ok":bool,"text":..}`.
    public static func handle(_ engine: Engine, line: Data) async -> Data {
        guard let o = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any], let verb = o["verb"] as? String else {
            return AgentHost.reply(["ok": false, "text": "bad request"])
        }
        do { return AgentHost.reply(["ok": true, "text": try await run(engine, verb: verb, args: o["args"] as? [String] ?? [])]) }
        catch { return AgentHost.reply(["ok": false, "text": String(describing: error)]) }
    }

    static func key(_ engine: Engine, alias: String) async throws -> String {
        guard let c = await engine.connections().first(where: { !$0.alias.isEmpty && $0.alias.lowercased() == alias.lowercased() }) else {
            throw AMError("no connection named \(alias)")
        }
        return c.key
    }

    static func hours(_ s: String) throws -> Int {
        guard let h = Int(s) else { throw AMError("hours must be a number\n" + usage) }
        return h
    }

    static func line(_ p: PairingInfo) -> String {
        "\(p.id)\t\(p.role)\t\(p.state)\t\(p.codeDisplay)" + (p.reason.map { "\t\($0)" } ?? "")
    }

    public static func run(_ engine: Engine, verb: String, args a: [String]) async throws -> String {
        func arg(_ i: Int) throws -> String {
            guard a.indices.contains(i) else { throw AMError("missing argument\n" + usage) }
            return a[i]
        }
        switch verb {
        case "invite":
            let i = try await engine.createInvite(for: a.first, expiresIn: try a.count > 1 ? TimeInterval(try hours(a[1])) * 3600 : 72 * 3600)
            return i.link + "\n" + i.appLink
        case "open": return line(try await engine.openInvite(link: try arg(0)))
        case "continue-pairing": return line(try await engine.continuePairing(id: try arg(0)))
        case "pairings": return await engine.pairings().map(line).joined(separator: "\n")
        case "confirm":  // the pairing's CURRENT code: skips the user-presence check of the app, keeps the id + code binding check
            guard let p = await engine.pairings().first(where: { $0.id == (try? arg(0)) }) else { throw AMError("no such pairing") }
            try await engine.confirmPairing(id: p.id, code: p.code, alias: try arg(1))
            return "ok"
        case "reject": try await engine.rejectPairing(id: try arg(0)); return "ok"
        case "revoke": try await engine.revokeInvite(id: try arg(0)); return "ok"
        case "alerts": return await engine.alerts().map { "\($0.id)\t\($0.kind.rawValue)\t\($0.peerName ?? "-")\t\($0.nameHint ?? "-")" }.joined(separator: "\n")
        case "dismiss-alert": try await engine.dismissAlert(id: try arg(0)); return "ok"
        case "connections":
            return await engine.connections().map { "\($0.alias.isEmpty ? "-" : $0.alias)\t\($0.name)\t\($0.state.rawValue)\($0.blocked == true ? "\tblocked" : "")" }.joined(separator: "\n")
        case "chats":
            return await engine.chats().map { "\($0.info.id)\t\($0.state.rawValue)\t\($0.messages.count) msgs\t\($0.info.title)" }.joined(separator: "\n")
        case "transcript":
            return try await engine.transcript(chat: try arg(0)).map { "\($0.seq)\t\($0.mine ? "me" : "them")\t[\($0.agent)] \($0.text)" }.joined(separator: "\n")
        case "terminate": try await engine.terminate(chat: try arg(0)); return "ok"
        case "decline": try await engine.decline(chat: try arg(0)); return "ok"
        case "continue": try await engine.continueChat(try arg(0)); return "ok"
        case "block":
            guard ["on", "off"].contains(try arg(1)) else { throw AMError("block <alias> on|off") }
            try await engine.block(key: try await key(engine, alias: try arg(0)), on: a[1] == "on")
            return "ok"
        case "remove": try await engine.remove(key: try await key(engine, alias: try arg(0))); return "ok"
        case "ask-join": try await engine.askSessionToJoin(chat: try arg(0), session: try arg(1)); return "ok"
        case "sessions":
            return await engine.sessions.values.map { "\($0.info.id)\t\($0.info.agent)\t\($0.info.cwd)\twake=\($0.info.wake.map { "\($0.adapter):\($0.target)" }.joined(separator: ","))\tjoined=\($0.joined.keys.sorted().joined(separator: ","))" }.joined(separator: "\n")
        case "files": return await engine.fileQuestions().map { q in "\(q.id)\t\(q.use.rawValue)\t\(q.chat)\t\(q.plain)\t" + q.items.map(\.name).joined(separator: "|") }.joined(separator: "\n")
        case "files-answer":
            let id = try arg(0), yes = try arg(1) == "yes"
            guard let q = await engine.fileQuestions().first(where: { $0.id == id }) else { throw AMError("no question \(id)") }
            if q.use == .send { try await engine.answerSend(id: id, yes: yes) }
            else if let m = q.message { if yes { try await engine.saveFiles(chat: q.chat, message: m, shown: q.shown) } else { try await engine.refuseFiles(chat: q.chat, message: m) } }
            return "ok"
        case "files-allow":
            guard let use = FileUse(rawValue: try arg(0)) else { throw AMError("send or save") }
            try await engine.allowFiles(use, chat: nil, person: try await key(engine, alias: try arg(1)), for: nil); return "ok"
        case "own": try await engine.setOwnComputer(try await key(engine, alias: try arg(0)), try arg(1) == "on"); return "ok"
        case "files-folder": try await engine.setFileSettings(folder: try arg(0)); return "ok"
        default: throw AMError("unknown verb \(verb)\n" + usage)
        }
    }
}
