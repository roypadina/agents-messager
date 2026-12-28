import Foundation

/// The command line of the op client, generated from `Ops.table`: `agents-messager <group> <verb> [positionals] [--flags]`.
/// An op id `chats.list` is `chats list`; an id without a dot (`send`) is a top-level verb (docs/CLI.md).
struct CLIGlobals: Equatable {
    var json = false, help = false
    var session: String?, agent: String?
}

struct CLIUsage: Error { let text: String; init(_ t: String) { text = t } }

enum CLIParsed {
    case request(OpDef, [String: Any], CLIGlobals)  // text args that are "-" are still "-": the runner reads stdin
    case wait(CLIGlobals)
    case help(String, CLIGlobals)
    case usage(String, CLIGlobals)
}

extension OpDef {
    var words: [String] { id.split(separator: ".").map(String.init) }  // chats.list -> chats list
    var path: String { words.joined(separator: " ") }
    var positionals: [OpArg] { args.filter(\.positional) }
}

extension OpArg {
    var flagName: String { flag ?? "--" + name.replacingOccurrences(of: "_", with: "-") }
    var shown: String { positional ? "<\(name)>" : flagName }
}

enum CLIParse {
    static let maxText = 40000

    /// The groups (first words of dotted ids) in table order.
    static let groups: [String] = Ops.table.compactMap { $0.id.contains(".") ? $0.words[0] : nil }.reduce(into: []) { if !$0.contains($1) { $0.append($1) } }
    /// An agent-to-agent session was a chat: `session` and `sessions` are accepted for the `chats` group.
    static func canonGroup(_ w: String) -> String { w == "session" || w == "sessions" ? "chats" : w }
    static func ops(in group: String) -> [OpDef] { Ops.table.filter { $0.id.contains(".") && $0.words[0] == group } }
    static let topLevel: [OpDef] = Ops.table.filter { !$0.id.contains(".") }

    /// `--name=value` -> (`--name`, `value`)
    static func splitFlag(_ x: String) -> (String, String?) {
        guard x.hasPrefix("--"), let eq = x.firstIndex(of: "=") else { return (x, nil) }
        return (String(x[..<eq]), String(x[x.index(after: eq)...]))
    }

    /// The flags every command takes. Consumes the token at `i` (and its value) and returns true when it is one.
    static func scanGlobal(_ t: [String], _ i: inout Int, _ g: inout CLIGlobals) throws -> Bool {
        switch t[i] {
        case "--json": g.json = true
        case "--help", "-h": g.help = true
        default:
            let (name, inline) = splitFlag(t[i])
            guard name == "--session" || name == "--agent" else { return false }
            var v = inline ?? ""
            if inline == nil {
                guard i + 1 < t.count else { throw CLIUsage("\(name) needs a value") }
                i += 1; v = t[i]
            }
            if name == "--session" {
                guard (1...200).contains(v.count) else { throw CLIUsage("--session needs 1 to 200 characters") }
                g.session = v
            } else {
                guard !v.isEmpty else { throw CLIUsage("--agent needs a label") }
                g.agent = v
            }
        }
        i += 1
        return true
    }

    /// --json and --help count anywhere before `--`, even when another error comes first.
    static func prescan(_ t: [String]) -> CLIGlobals {
        let head = t.prefix(while: { $0 != "--" })
        return CLIGlobals(json: head.contains("--json"), help: head.contains("--help") || head.contains("-h"))
    }

    /// Up to three valid words that look like `w` (prefix, substring or a few edits away); none close = all of them.
    static func closest(_ w: String, _ all: [String]) -> [String] {
        guard !w.isEmpty else { return all }
        func dist(_ a: [Character], _ b: [Character]) -> Int {
            var row = Array(0...b.count)
            for i in 1...a.count {
                var prev = row[0]; row[0] = i
                for j in 1...b.count {
                    let cur = row[j]
                    row[j] = min(row[j] + 1, row[j - 1] + 1, prev + (a[i - 1] == b[j - 1] ? 0 : 1))
                    prev = cur
                }
            }
            return row[b.count]
        }
        let lw = w.lowercased()
        let scored = all.map { c -> (String, Int) in
            let lc = c.lowercased()
            return (c, lc.hasPrefix(lw) || lc.contains(lw) || lw.contains(lc) ? 0 : dist(Array(lw), Array(lc)))
        }.filter { $0.1 <= max(2, w.count / 3) }.sorted { ($0.1, $0.0) < ($1.1, $1.0) }
        return scored.isEmpty ? all : Array(scored.prefix(3).map(\.0))
    }

    static func usage(_ msg: String, hint: String = "") -> String {
        "agents-messager: \(msg)" + (hint.isEmpty ? "" : "\n" + hint)
    }

    static func convert(_ a: OpArg, _ v: String) throws -> Any {
        switch a.kind {
        case .string, .text: return v
        case .paths: return [v]
        case .int:
            guard let n = Int(v) else { throw CLIUsage("\(a.shown) needs a whole number, got '\(v.prefix(40))'") }
            if let r = a.range, !r.contains(n) { throw CLIUsage("\(a.shown) must be \(r.lowerBound) to \(r.upperBound)") }
            return n
        case .bool:
            guard v == "true" || v == "false" else { throw CLIUsage("\(a.shown) takes no value (or true/false)") }
            return v == "true"
        }
    }

    static func parse(_ t: [String]) -> CLIParsed {
        var g = prescan(t)
        var cmd: [Int] = []  // indices of the command words
        var first: String?
        do {
            let end = t.firstIndex(of: "--") ?? t.count
            var i = 0
            while i < end {
                if try scanGlobal(t, &i, &g) { continue }
                if t[i].hasPrefix("-"), t[i] != "-" { break }  // options of the command come after it
                cmd.append(i)
                if first == nil { first = canonGroup(t[i]) }
                i += 1
                if cmd.count == 1, groups.contains(first ?? "") { continue }  // a group takes a verb next
                break
            }
        } catch let e as CLIUsage { return .usage(usage(e.text), g) } catch { return .usage(usage("bad arguments"), g) }

        guard let word = first else {
            return g.help ? .help(CLIHelp.top(), g) : .usage(CLIHelp.top(), g)
        }
        if word == "wait" {  // not an op: the generic waiter, which takes the common flags only
            var rest = t
            rest.remove(at: cmd[0])
            return parseWait(rest)
        }
        var op: OpDef?
        if groups.contains(word) {
            guard cmd.count > 1 else {
                return g.help ? .help(CLIHelp.group(word), g) : .usage(usage("`\(word)` needs a verb", hint: CLIHelp.group(word)), g)
            }
            let verb = t[cmd[1]]
            op = Ops.byId["\(word).\(verb)"]
            if op == nil {
                let near = closest(verb, ops(in: word).map { $0.words[1] })
                return .usage(usage("unknown verb `\(word) \(verb)`. Closest: " + near.map { "\(word) \($0)" }.joined(separator: ", "),
                                    hint: "Run `agents-messager \(word) --help` for the verbs."), g)
            }
        } else {
            op = topLevel.first { $0.id == word }
        }
        guard let op else {
            let all = groups + topLevel.map(\.id) + CLIHelp.plumbing.map(\.name)
            return .usage(usage("unknown command `\(word.prefix(40))`. Closest: " + closest(word, all).joined(separator: ", "),
                                hint: "Run `agents-messager help` for all commands."), g)
        }
        if g.help { return .help(CLIHelp.detail(op), g) }

        do {
            var values: [String: Any] = [:], pos: [String] = []
            var ended = false, i = 0
            while i < t.count {
                if cmd.contains(i) { i += 1; continue }
                let x = t[i]
                if !ended {
                    if x == "--" { ended = true; i += 1; continue }
                    if try scanGlobal(t, &i, &g) { continue }
                    if x.hasPrefix("--") {  // a single dash is a value (ids can start with one), as is a lone `-`
                        let (name, inline) = splitFlag(x)
                        guard let a = op.args.first(where: { !$0.positional && $0.flagName == name }) else {
                            throw CLIUsage("unknown option `\(name.prefix(40))` for `\(op.path)` (a value that starts with -- goes after `--`)")
                        }
                        if a.kind == .bool { values[a.name] = try convert(a, inline ?? "true"); i += 1; continue }
                        var v = inline ?? ""
                        if inline == nil {
                            guard i + 1 < t.count else { throw CLIUsage("\(a.shown) needs a value") }
                            i += 1; v = t[i]
                        }
                        values[a.name] = try convert(a, v)
                        i += 1
                        continue
                    }
                }
                pos.append(x); i += 1
            }
            let slots = op.positionals
            var rest: [String] = []
            if slots.last?.kind == .paths, pos.count >= slots.count { rest = Array(pos[(slots.count - 1)...]); pos = Array(pos[..<(slots.count - 1)]) }
            if pos.count > slots.count {
                let quote = slots.last?.kind == .text ? " (quote the text, or use - to read it from stdin)" : ""
                throw CLIUsage("unexpected argument `\(pos[slots.count].prefix(40))`" + quote)
            }
            for (a, v) in zip(slots, pos) { values[a.name] = try convert(a, v) }
            if !rest.isEmpty, let a = slots.last { values[a.name] = rest }
            if let m = op.args.first(where: { $0.required && values[$0.name] == nil }) { throw CLIUsage("missing \(m.shown)") }
            return .request(op, values, g)
        } catch let e as CLIUsage {
            return .usage(usage(e.text, hint: "usage: " + CLIHelp.usageLine(op) + "\nrun `agents-messager \(op.path) --help` for details"), g)
        } catch {
            return .usage(usage("bad arguments"), g)
        }
    }

    /// `wait` takes only the common flags.
    static func parseWait(_ t: [String]) -> CLIParsed {
        var g = prescan(t), i = 0
        do {
            while i < t.count {
                if t[i] == "--" { break }
                guard try scanGlobal(t, &i, &g) else { throw CLIUsage("unexpected argument `\(t[i].prefix(40))` for `wait`") }
            }
        } catch let e as CLIUsage {
            return g.help ? .help(CLIHelp.waitHelp, g) : .usage(usage(e.text, hint: "usage: " + CLIHelp.waitUsage), g)
        } catch { return .usage(usage("bad arguments"), g) }
        return g.help ? .help(CLIHelp.waitHelp, g) : .wait(g)
    }
}
