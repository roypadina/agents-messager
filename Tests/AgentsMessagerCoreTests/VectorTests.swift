import CryptoKit
import XCTest
@testable import AgentsMessagerCore

/// The shared test vectors in `vectors/` (see `vectors/README.md`): what this engine computes for fixed inputs, read by the C# tests
/// in `tests/Core/VectorTests.cs` of agents-messager-windows. A failure here means this engine changed: when that is wanted, write the files again
/// with `AM_WRITE_VECTORS=1 swift test --filter VectorTests` and look at the diff, it is a change the other engine needs too.
final class VectorTests: XCTestCase {
    typealias Obj = [String: Any]

    static let dir = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent("vectors")
    static let write = ProcessInfo.processInfo.environment["AM_WRITE_VECTORS"] == "1"

    // MARK: Files

    /// ASCII only: invisible characters and the two spellings of an accent stay visible, and no editor or git filter changes them.
    static func text(_ v: Any) throws -> String {
        let d = try JSONSerialization.data(withJSONObject: v, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
        var out = ""
        for u in String(decoding: d, as: UTF8.self).unicodeScalars {
            if u.value < 0x7F { out.unicodeScalars.append(u) } else { for x in String(u).utf16 { out += String(format: "\\u%04x", x) } }
        }
        return out + "\n"
    }

    static func read(_ url: URL) throws -> [String: [Obj]] {
        try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: [Obj]], "\(url.lastPathComponent) is not groups of entries")
    }

    /// Compares entry by entry, not the bytes of the files: another macOS may print the same JSON with other white space.
    func check(_ file: String, _ groups: [String: [Obj]]) throws {
        for (g, list) in groups {
            let names = list.compactMap { $0["name"] as? String }
            XCTAssertEqual(names.count, list.count, "\(file) \(g): an entry has no name")
            XCTAssertEqual(Set(names).count, names.count, "\(file) \(g): two entries have the same name")
        }
        let url = Self.dir.appendingPathComponent(file)
        if Self.write {
            try FileManager.default.createDirectory(at: Self.dir, withIntermediateDirectories: true)
            try Data(Self.text(groups).utf8).write(to: url)
        }
        guard FileManager.default.fileExists(atPath: url.path) else { return XCTFail("vectors/\(file) is missing: run with AM_WRITE_VECTORS=1") }
        let stored = try Self.read(url)
        XCTAssertEqual(stored.keys.sorted(), groups.keys.sorted(), "\(file): groups")
        for (g, list) in groups.sorted(by: { $0.key < $1.key }) {
            let old = stored[g] ?? []
            XCTAssertEqual(old.count, list.count, "\(file) \(g): number of entries")
            for (now, was) in zip(list, old) {
                // both through the reader: it drops a byte order mark at the start of a text
                let a = try Self.text(JSONSerialization.jsonObject(with: Data(Self.text(now).utf8))), b = try Self.text(was)
                // bytes, not `==`: that calls the two spellings of an accent equal
                if !a.utf8.elementsEqual(b.utf8) { XCTFail("vectors/\(file), \(g), \"\(now["name"] ?? "?")\": this engine and the file differ\nengine: \(a.prefix(1500))\nfile: \(b.prefix(1500))") }
            }
        }
    }

    // MARK: Fixed inputs

    /// Bytes that look random and are the same on every run.
    func bytes(_ label: String, _ n: Int) -> Data {
        var out = Data(), i = 0
        while out.count < n { out += Data(SHA256.hash(data: Data("vectors \(label) \(i)".utf8))); i += 1 }
        return Data(out.prefix(n))
    }

    func opt(_ v: Any?) -> Any { v ?? NSNull() }

    /// Lists of cases become entries here, with every type written out: long literals in one expression are too much for the compiler.
    func each<T>(_ list: [T], _ f: (T) throws -> Obj) rethrows -> [Obj] { try list.map(f) }
    typealias Case = (name: String, text: String)

    let now = Date(timeIntervalSince1970: 1_800_000_000)
    let nowMs: Int64 = 1_800_000_000_000
    let family = "\u{1F468}\u{200D}\u{1F469}\u{200D}\u{1F467}\u{200D}\u{1F466}"  // one character, 25 bytes
    let smile = "\u{1F600}"  // one character, 4 bytes
    let hebrew = "\u{5EA}\u{5DB}\u{5E0}\u{5D9}\u{5EA}"

    func priv(_ who: String) -> Curve25519.KeyAgreement.PrivateKey { try! .init(rawRepresentation: bytes("private \(who)", 32)) }
    func pub(_ who: String) -> Data { priv(who).publicKey.rawRepresentation }

    // MARK: encoding.json

    func testEncoding() throws {
        var b64: [Obj] = each(Array(0...8)) { n in let d = bytes("b64", n); return ["name": "\(n) bytes", "in": Enc.b64u(d), "hex": Enc.hex(d)] }
        b64.append(["name": "both url characters", "in": Enc.b64u(Data([0xfb, 0xff, 0xfe, 0x01])), "hex": "fbfffe01"])
        let more: [Case] = [("one stray bit, 2 characters", "AR"), ("one stray bit, 3 characters", "AAB"), ("all stray bits", "__"), ("1 character", "A"),
                          ("5 characters", "AAAAA"), ("padding", "AQ=="), ("one padding character", "AAA="), ("only padding", "="), ("standard plus", "a+bb"),
                          ("standard slash", "a/bb"), ("space inside", "AA AA"), ("space around", " AAAA "), ("newline at the end", "AAAA\n"),
                          ("newline inside", "AA\nAA"), ("comma", "AAA,"), ("accented letter", "AAA\u{E9}"), ("letter with a mark", "AAAA\u{301}"),
                          ("full-width letter", "AAA\u{FF21}"), ("zero byte", "AAA\u{0}"), ("Kelvin sign", "AAA\u{212A}"), ("at sign", "AAA@"),
                          ("bracket", "AAA["), ("backtick", "AAA`"), ("brace", "AAA{")]
        b64 += each(more) { ["name": $0.name, "in": $0.text, "hex": opt(Enc.fromB64u($0.text).map(Enc.hex))] }
        for e in b64 { XCTAssertEqual(Enc.fromB64u(e["in"] as! String).map(Enc.hex), e["hex"] as? String) }

        let d = bytes("base32", 32)
        let bits = [0, 1, 3, 4, 5, 6, 7, 8, 9, 10, 11, 13, 16, 24, 33, 40, 64, 79, 80, 81, 127, 128, 255, 256, 300]
        var b32: [Obj] = each(bits) { ["name": "\($0) bits", "hex": Enc.hex(d), "bits": $0, "out": Enc.base32(d, bits: $0)] }
        b32.append(["name": "all ones, 9 bits", "hex": "ffff", "bits": 9, "out": Enc.base32(Data([0xff, 0xff]), bits: 9)])
        b32.append(["name": "no data", "hex": "", "bits": 80, "out": Enc.base32(Data(), bits: 80)])

        let codes: [Case] = [("empty", ""), ("letters that look like digits", "oOiIlL"), ("spaces and dashes", " ab-cd - ef "), ("tab stays", "a\tb"), ("no-break space stays", "a\u{A0}b"),
                     ("en dash stays", "a\u{2013}b"), ("dotted capital I", "\u{130}"),
                     ("I with an accent is another letter", "I\u{301}O\u{308}"), ("space with a mark stays", "a \u{301}b"), ("Greek final sigma", "\u{3C2}\u{3C3}"),
                     ("Hebrew", hebrew), ("emoji", family + "o"), ("all of the alphabet", "0123456789abcdefghjkmnpqrstvwxyz"), ("u is not in the alphabet", "u")]
        let good = Enc.base32(bytes("chat id", 10), bits: 80)
        let shown = Enc.displayChatId(good)
        let mixed = good.map(String.init).joined(separator: " "), rest = String(good.dropFirst())
        let ids: [Case] = [("dashed", shown), ("plain", good), ("lower case", shown.lowercased()), ("spaces", mixed), ("look-alikes", "OIL0-oil0-1111-AAAA"),
                   ("15 characters", String(good.dropLast())), ("17 characters", good + "0"), ("a letter outside the alphabet", "U" + rest), ("empty", ""), ("only dashes", "----"),
                   ("newline at the end", good + "\n"), ("tab at the end", good + "\t"), ("full-width digit", "\u{FF11}" + rest), ("Arabic digit", "\u{661}" + rest),
                   ("a mark on the last character", good + "\u{301}"), ("invisible character", good + "\u{200B}"), ("underscore", String(good.dropLast(8)) + "_" + String(good.dropFirst(8)))]
        let display: [String] = ["", "A", "ABC", "ABCD", "ABCDE", good, good + "X", shown, smile + family + "ab" + "e\u{301}"]
        var groups: [String: [Obj]] = ["base64url": b64, "base32": b32]
        groups["normalize_code"] = each(codes) { ["name": $0.name, "in": $0.text, "out": Enc.normalizeCode($0.text)] }
        groups["display_chat_id"] = each(Array(display.enumerated())) { ["name": "\($0.offset): \($0.element.count) characters", "in": $0.element, "out": Enc.displayChatId($0.element)] }
        // Upper case turns these into letters of the alphabet: nobody types them, the C# engine may refuse them.
        let odd: [Case] = [("sharp s", "\u{DF}" + good.dropLast(2)), ("ligature", "\u{FB06}" + good.dropLast(2)), ("dotless i", "\u{131}" + rest)]
        groups["parse_chat_id_odd"] = each(odd) { ["name": $0.name, "in": $0.text, "out": opt(Enc.parseChatId($0.text))] }
        for e in groups["parse_chat_id_odd"]! { XCTAssertNotNil(e["out"] as? String) }
        groups["parse_chat_id"] = each(ids) { ["name": $0.name, "in": $0.text, "out": opt(Enc.parseChatId($0.text))] }
        try check("encoding.json", groups)
    }

    // MARK: crypto.json

    func testCrypto() throws {
        let people = ["a", "b", "c", "d"]
        let keys: [Obj] = people.map { ["name": $0, "private": Enc.hex(priv($0).rawRepresentation), "public": Enc.hex(pub($0))] }
        var pairs: [Obj] = []
        for x in people { for y in people where x != y {
            let k = try AMCrypto.pairKey(myPrivate: priv(x), theirPublic: pub(y))
            XCTAssertEqual(k, try AMCrypto.pairKey(myPrivate: priv(y), theirPublic: pub(x)))
            pairs.append(["name": "\(x) to \(y)", "my_private": Enc.hex(priv(x).rawRepresentation), "their_public": Enc.hex(pub(y)), "key": Enc.hex(k.withUnsafeBytes { Data($0) })])
        } }
        // Public keys no honest side has. Low-order points give a secret of zeros, the same for everybody: refused.
        var one = Data(count: 32); one[0] = 1
        let bad: [(String, Data)] = [("all zero", Data(count: 32)), ("one", one), ("order 8", Data(hex: "e0eb7a7c3b41b8ae1656e3faf19fc46ada098deb9c32b1fd866205165f49b800")),
                              ("p - 1", Data(hex: "ecffffffffffffffffffffffffffffffffffffffffffffffffffffffffffff7f")), ("31 bytes", pub("b").dropLast()), ("33 bytes", pub("b") + [0]), ("empty", Data())]
        let refused: [Obj] = try each(bad) { name, k in
            XCTAssertThrowsError(try AMCrypto.pairKey(myPrivate: priv("a"), theirPublic: Data(k)), name)
            return ["name": name, "my_private": Enc.hex(priv("a").rawRepresentation), "their_public": Enc.hex(Data(k))]
        }

        let titles: [Case] = [("plain", "Plan"), ("one space", " "), ("Hebrew", hebrew), ("Hebrew and Latin", "\(hebrew) v2, 50%"), ("family emoji", family), ("flags", "\u{1F1EE}\u{1F1F1}\u{1F1FA}\u{1F1F8}"),
                      ("accent as one code point", "caf\u{E9}"), ("accent as two code points", "cafe\u{301}"), ("skin tone", "\u{1F44D}\u{1F3FD}"), ("newline and quote", "a\n\"b\"\\/"),
                      ("200 characters", String(repeating: "t", count: 200)), ("empty", "")]
        var chats: [Obj] = []
        for (i, (name, title)) in titles.enumerated() {
            let salt = bytes("salt \(i)", 16)
            for (x, y) in [("a", "b"), ("b", "a")] {
                chats.append(["name": "\(name), \(x) and \(y)", "salt": Enc.hex(salt), "key_a": Enc.hex(pub(x)), "key_b": Enc.hex(pub(y)), "title": title,
                              "id": AMCrypto.chatId(salt: salt, keyA: pub(x), keyB: pub(y), title: title)])
            }
        }

        // Sealing takes a random nonce, so an envelope is sealed once and kept as long as it opens to the plaintext it stands for.
        let file = Self.dir.appendingPathComponent("crypto.json")
        let kept = (FileManager.default.fileExists(atPath: file.path) ? try Self.read(file) : [:])["envelopes"] ?? []
        var envelopes: [Obj] = [], first: Envelope?
        let box = "BoxBoxBoxBoxBoxBox"
        let plains: [(String, String, Int)] = [
            ("empty", "", 0), ("1 byte", "x", 1), ("1023 bytes", "x", 1023), ("1024 bytes", "x", 1024), ("1025 bytes", "x", 1025), ("2047 bytes", "x", 2047), ("2048 bytes", "x", 2048),
            ("2049 bytes", "x", 2049), ("Hebrew", hebrew, 100), ("a family", family, 41), ("spaces at the end are stripped", "ab   ", 1), ("only spaces", " ", 1500), ("newline at the end stays", "ab \n", 1),
            ("space before the border", "0123456789abcde ", 64), ("12 KB", "{\"a\":1}", 1755), ("47 blocks: the most that fits", "x", 48128)]
        for (i, (name, unit, times)) in plains.enumerated() {
            let (from, to) = i % 2 == 0 ? ("a", "b") : ("b", "c")
            let plain = Data(String(repeating: unit, count: times).utf8), key = try AMCrypto.pairKey(myPrivate: priv(from), theirPublic: pub(to))
            var stripped = plain
            while stripped.last == 0x20 { stripped.removeLast() }
            var env = try AMCrypto.seal(plaintext: plain, key: key, recipientBox: box, fromKeyB64u: Enc.b64u(pub(from)))
            if let e = kept.first(where: { $0["name"] as? String == name })?["envelope"], let d = try? JSONSerialization.data(withJSONObject: e),
               let old = try? JSONDecoder().decode(Envelope.self, from: d), old.from == env.from, old.ct.utf8.count == env.ct.utf8.count,
               (try? AMCrypto.open(old, key: key, recipientBox: box)) == stripped { env = old }
            else if !Self.write { XCTFail("vectors/crypto.json, envelopes, \"\(name)\": the stored envelope does not open to its plaintext") }
            XCTAssertEqual(try AMCrypto.open(env, key: AMCrypto.pairKey(myPrivate: priv(to), theirPublic: pub(from)), recipientBox: box), stripped, name)
            if name == "1 byte" { first = env }
            envelopes.append(["name": name, "from": from, "to": to, "box": box, "plain_unit": unit, "plain_times": times, "opened_bytes": stripped.count,
                              "opened_sha256": Enc.hex(Data(SHA256.hash(data: stripped))), "body_bytes": try env.encoded().count, "envelope": obj(env)])
        }

        // "1 byte" went from b to c.
        let ok = try XCTUnwrap(first), open = try AMCrypto.pairKey(myPrivate: priv("c"), theirPublic: pub("b"))
        func flip(_ s: String, _ i: Int) -> String { var d = Enc.fromB64u(s)!; d[i < 0 ? d.count + i : i] ^= 1; return Enc.b64u(d) }
        func cut(_ s: String, _ n: Int) -> String { Enc.b64u(Data(Enc.fromB64u(s)!.prefix(n))) }
        func changed(_ f: (inout Envelope) -> Void) -> Envelope { var e = ok; f(&e); return e }
        let changes: [(String, String, Envelope)] = [
            ("ciphertext, first byte", box, changed { $0.ct = flip($0.ct, 0) }), ("ciphertext, a padding byte", box, changed { $0.ct = flip($0.ct, 1000) }), ("tag, last byte", box, changed { $0.ct = flip($0.ct, -1) }),
            ("ciphertext cut by one byte", box, changed { $0.ct = cut($0.ct, 1039) }), ("ciphertext of 16 bytes", box, changed { $0.ct = cut($0.ct, 16) }), ("ciphertext of 15 bytes", box, changed { $0.ct = cut($0.ct, 15) }),
            ("no ciphertext", box, changed { $0.ct = "" }), ("ciphertext with padding", box, changed { $0.ct += "=" }), ("ciphertext with a newline", box, changed { $0.ct += "\n" }),
            ("nonce changed", box, changed { $0.n = flip($0.n, 3) }), ("nonce of 11 bytes", box, changed { $0.n = cut($0.n, 11) }), ("nonce of 13 bytes", box, changed { $0.n = Enc.b64u(Enc.fromB64u($0.n)! + [0]) }),
            ("no nonce", box, changed { $0.n = "" }), ("nonce not base64url", box, changed { $0.n = "*" + $0.n.dropFirst() }), ("another sender", box, changed { $0.from = Enc.b64u(pub("a")) }),
            ("no sender", box, changed { $0.from = "" }), ("another box", "BoxBoxBoxBoxBoxBoy", ok), ("v 2", box, changed { $0.v = 2 }), ("v 0", box, changed { $0.v = 0 }),
        ]
        let tampered: [Obj] = try each(changes) { name, b, e in
            XCTAssertThrowsError(try AMCrypto.open(e, key: open, recipientBox: b), name)
            return ["name": name, "from": "b", "to": "c", "box": b, "envelope": obj(e)]
        }

        // The body limit, with an envelope that only has the right length.
        let empty = try Envelope(v: 1, from: ok.from, n: ok.n, ct: "").encoded().count
        let limits: [Obj] = try each([Envelope.maxBytes - 1, Envelope.maxBytes, Envelope.maxBytes + 1]) { n in
            let e = Envelope(v: 1, from: ok.from, n: ok.n, ct: String(repeating: "A", count: n - empty))
            return ["name": "\(n) bytes", "from": e.from, "n": e.n, "ct_characters": n - empty, "result": outcome { _ = try e.encoded() }]
        }
        let big = try AMCrypto.seal(plaintext: Data(repeating: 0x78, count: 48129), key: open, recipientBox: box, fromKeyB64u: ok.from)
        XCTAssertThrowsError(try big.encoded())  // one byte more than the last envelope above does not fit

        let j = #"{"v":1,"from":"f","n":"n","ct":"c"}"#
        let texts: [Case] = [("good", j), ("unknown field", #"{"v":1,"from":"f","n":"n","ct":"c","x":{"y":[1]}}"#), ("other order and white space", "\n{ \"ct\":\"c\", \"n\":\"n\",\t\"from\":\"f\", \"v\":1 }\n"),
                           ("v 2 decodes", #"{"v":2,"from":"f","n":"n","ct":"c"}"#), ("v as text", #"{"v":"1","from":"f","n":"n","ct":"c"}"#), ("v missing", #"{"from":"f","n":"n","ct":"c"}"#),
                           ("from missing", #"{"v":1,"n":"n","ct":"c"}"#), ("n missing", #"{"v":1,"from":"f","ct":"c"}"#), ("ct missing", #"{"v":1,"from":"f","n":"n"}"#), ("ct null", #"{"v":1,"from":"f","n":"n","ct":null}"#),
                           ("ct a number", #"{"v":1,"from":"f","n":"n","ct":5}"#), ("other case", #"{"V":1,"From":"f","N":"n","Ct":"c"}"#), ("empty", ""), ("a list", "[\(j)]"), ("null", "null"), ("cut", String(j.dropLast())),
                           ("text after it", j + "x")]
        let json = each(texts) { ["name": $0.name, "json": $0.text, "decodes": (try? JSONDecoder().decode(Envelope.self, from: Data($0.text.utf8))) != nil] }
        try check("crypto.json", ["keys": keys, "pair_keys": pairs, "refused_keys": refused, "chat_ids": chats, "envelopes": envelopes, "tampered": tampered, "body_limit": limits, "envelope_json": json])
    }

    func obj(_ e: Envelope) -> Obj { ["v": e.v, "from": e.from, "n": e.n, "ct": e.ct] }

    /// "valid", or the text of the error.
    func outcome(_ f: () throws -> Void) -> String {
        do { try f(); return "valid" } catch let e as AMError { return e.description } catch { XCTFail("not an AMError: \(error)"); return "\(error)" }
    }

    // MARK: pairing.json

    func testPairing() throws {
        let relay = "https://relay.example", box = "BoxBoxBoxBoxBoxBox", day: Int64 = 86_400_000
        let key = pub("a"), nI = bytes("nI", 16), k = bytes("k", 16)
        func invite(_ name: String = "Dana", relay: String = Identity.defaultRelay, exp: Int64? = nil) -> InviteV2 {
            .make(relay: relay, box: box, keyRaw: key, nI: nI, k: k, exp: exp ?? nowMs + day, name: name)
        }
        func fields(_ i: InviteV2) -> Obj {
            ["v": i.v, "relay": opt(i.relay), "resolved_relay": i.resolvedRelay, "box": i.box, "key": i.key, "k": i.k, "c": i.c, "exp": i.exp, "name": i.name]
        }
        let made: [(String, InviteV2)] = [
            ("default relay", invite()), ("own relay", invite(relay: relay)), ("own relay with a port and a slash", invite(relay: "https://relay.example:8443/")), ("Hebrew name", invite(hebrew)),
            ("accent as two code points", invite("Rene\u{301}")), ("family emoji", invite(family)), ("quote, backslash and slash", invite("a\"b\\c/d")), ("characters of HTML", invite("<b>&'+`")),
            ("100 characters", invite(String(repeating: "n", count: 100))), ("control characters", invite("a\n\t\r\u{8}\u{C}\u{1}\u{1F}b\u{7F}")), ("line separators", invite("a\u{2028}b\u{2029}c\u{85}d")),
        ]
        let invites: [Obj] = try each(made) { name, i in
            let s = try i.encoded()
            return ["name": name, "nonce": Enc.hex(nI), "key_hex": Enc.hex(key), "k_hex": Enc.hex(k), "now_ms": nowMs, "invite": fields(i), "string": s, "json": String(decoding: Enc.fromB64u(s)!, as: UTF8.self),
                    "app_link": try i.appLink(), "web_link": try i.webLink(), "commitment": Enc.hex(InviteV2.commitment(nI: nI, keyRaw: key, k: k)),
                    "send_token": InviteV2.sendToken(k: k), "hash": InviteV2.inviteHash(k: k)]
        }
        let secrets: [Obj] = each(Array(0..<10)) { i in
            let k = bytes("secret \(i)", 16), n = bytes("nonce \(i)", 16), key = bytes("key \(i)", 32)
            return ["name": "\(i)", "k": Enc.hex(k), "nonce": Enc.hex(n), "key": Enc.hex(key), "send_token": InviteV2.sendToken(k: k), "hash": InviteV2.inviteHash(k: k),
                    "commitment": Enc.hex(InviteV2.commitment(nI: n, keyRaw: key, k: k))]
        }

        // parse: the invite as JSON fields, changed one at a time
        let base: Obj = ["v": 2, "box": box, "key": Enc.b64u(key), "k": Enc.b64u(k), "c": invite().c, "exp": nowMs + day, "name": "Dana"]
        func enc(_ change: Obj = [:], without: String? = nil) throws -> String {
            var o = base.merging(change) { $1 }
            if let without { o[without] = nil }
            return Enc.b64u(try JSONSerialization.data(withJSONObject: o, options: [.sortedKeys, .withoutEscapingSlashes]))
        }
        let s = try enc(), long = String(repeating: "A", count: 4096)
        let inputs: [Case] = try [
            ("bare", s), ("white space around", " \t\n\(s)\r\n "), ("app link", InviteV2.linkPrefix + s), ("web link", InviteV2.webBase + "#" + s), ("https page of somebody else", "https://x.example/join/#" + s),
            ("newline after a link", "https://x.example/#\(s)\n"), ("app link with another path", "agents-messager://x#" + s), ("unknown field", enc(["zz": ["a": 1]])), ("relay named", enc(["relay": relay])),
            ("default relay named", enc(["relay": Identity.defaultRelay])), ("relay null", enc(["relay": NSNull()])), ("expires in 1 ms", enc(["exp": nowMs + 1])), ("expires in 73 hours", enc(["exp": nowMs + 73 * 3_600_000])),
            ("name of 100 characters", enc(["name": String(repeating: "n", count: 100)])), ("name of 100 families", enc(["name": String(repeating: family, count: 100)])),
            ("box of 16", enc(["box": String(repeating: "b", count: 16)])), ("box of 64", enc(["box": String(repeating: "b", count: 64)])),
            ("v 1", Enc.b64u(Data(#"{"v":1,"relay":"https://relay.example","s":"x"}"#.utf8))), ("v 1 in a link", InviteV2.linkPrefix + enc(["v": 1])), ("v 3", enc(["v": 3])), ("v 0", enc(["v": 0])), ("v as text", enc(["v": "2"])),
            ("v missing", enc(without: "v")), ("expired", enc(["exp": nowMs - 1])), ("expires now", enc(["exp": nowMs])), ("expired in 1970", enc(["exp": 1])), ("negative expiry", enc(["exp": -1])),
            ("1 ms more than 73 hours", enc(["exp": nowMs + 73 * 3_600_000 + 1])), ("10 days", enc(["exp": nowMs + 10 * day])), ("largest expiry", enc(["exp": Int64.max])),
            ("key of 31 bytes", enc(["key": Enc.b64u(bytes("x", 31))])), ("key of 33 bytes", enc(["key": Enc.b64u(bytes("x", 33))])), ("key with a stray bit", enc(["key": String(Enc.b64u(key).dropLast()) + "_"])),
            ("k of 15 bytes", enc(["k": Enc.b64u(bytes("x", 15))])), ("k of 17 bytes", enc(["k": Enc.b64u(bytes("x", 17))])), ("c of 31 bytes", enc(["c": Enc.b64u(bytes("x", 31))])), ("c of 33 bytes", enc(["c": Enc.b64u(bytes("x", 33))])),
            ("box of 15", enc(["box": String(repeating: "b", count: 15)])), ("box of 65", enc(["box": String(repeating: "b", count: 65)])), ("box with a space", enc(["box": "BoxBoxBox BoxBoxBox"])),
            ("empty name", enc(["name": ""])), ("name of 101 characters", enc(["name": String(repeating: "n", count: 101)])),
            ("http relay", enc(["relay": "http://relay.example"])), ("relay with a path", enc(["relay": "https://relay.example/x"])), ("relay on this network", enc(["relay": "https://192.168.1.1"])), ("empty relay", enc(["relay": ""])),
            ("key missing", enc(without: "key")), ("name missing", enc(without: "name")), ("exp as text", enc(["exp": "1800000100000"])), ("name null", enc(["name": NSNull()])),
            ("http page", "http://x.example/#" + s), ("ftp page", "ftp://x.example/#" + s), ("page without a scheme", "x.example/#" + s), ("HTTPS in capitals", "HTTPS://x.example/#" + s), ("only a fragment", "#" + s),
            ("web link without a fragment", InviteV2.webBase), ("two fragments", "https://x.example/##" + s), ("empty", ""), ("only white space", " \n"), ("garbage", "garbage"), ("base64 with padding", s + "="),
            ("space inside", String(s.prefix(20)) + " " + String(s.dropFirst(20))), ("JSON, not base64url", "{\"v\":2}"), ("a list", Enc.b64u(Data("[2]".utf8))), ("4096 characters", long), ("4097 characters", long + "A"),
            ("too long link", InviteV2.webBase + "#" + long), ("too long for its bytes, not its characters", String(repeating: hebrew, count: 410)),
        ]
        var good: [Obj] = [], refused: [Obj] = []
        for (name, input) in inputs {
            do {
                let (i, str) = try InviteV2.parse(input, now: now)
                good.append(["name": name, "input": input, "now_ms": nowMs, "invite": fields(i), "string": str])
            } catch let e as AMError { refused.append(["name": name, "input": input, "now_ms": nowMs, "error": e.description]) }
        }
        XCTAssertEqual(good.last?["name"] as? String, "box of 64", "the first 17 inputs are good ones, all others are refused")

        let sas: [Obj] = each(Array(0..<100)) { i in
            let r = i == 0 ? "" : i == 1 ? "https://" + String(repeating: "r", count: 300) + ".example" : "https://r\(i).example"
            let b = i == 0 ? "" : i == 2 ? hebrew : Enc.b64u(bytes("sas box \(i)", 12 + i % 37))
            let str = i == 0 ? "" : i == 3 ? s : Enc.b64u(bytes("sas invite \(i)", 40 + i * 3))
            let d = ["inviter_key", "acceptor_key", "nonce_i", "nonce_a", "k"].map { bytes("sas \($0) \(i)", $0.hasSuffix("key") ? 32 : 16) }
            let (t, code) = AMCrypto.sas(inviteString: str, inviterKeyRaw: d[0], acceptorKeyRaw: d[1], nI: d[2], nA: d[3], k: d[4], acceptorBox: b, acceptorRelay: r)
            return ["name": "\(i)", "invite_string": str, "inviter_key": Enc.hex(d[0]), "acceptor_key": Enc.hex(d[1]), "nonce_i": Enc.hex(d[2]), "nonce_a": Enc.hex(d[3]), "k": Enc.hex(d[4]),
                    "box": b, "relay": r, "t": Enc.hex(t), "code": PairingCode.display(code)]
        }

        let bad = "ffffffff", limit = "fa56ea00"
        let words: [Case] = [
            ("zeros", String(repeating: "0", count: 64)), ("largest good word", "fa56e9ff" + String(repeating: "0", count: 56)), ("first word is the limit", limit + "00000002" + String(repeating: "0", count: 48)),
            ("first word too large", bad + "00000001" + String(repeating: "0", count: 48)), ("three words too large", bad + limit + "fb000000" + "05f5e100" + String(repeating: "0", count: 32)),
            ("only the last word is good", String(repeating: bad, count: 7) + "075bcd15"), ("all 8 words too large", String(repeating: bad, count: 8)), ("all 8 words at the limit", String(repeating: limit, count: 8)),
            ("all 8 words too large, not the same", (0..<8).map { "ff00000\($0)" }.joined()),
        ]
        let codes: [Obj] = each(words) { name, t in
            let code = PairingCode.derive(t: Data(hex: t))
            return ["name": name, "t": t, "digits": code, "display": PairingCode.display(code), "spoken": PairingCode.spoken(code)]
        }
        let digits: [[Int]] = [[1, 2, 3, 4, 5, 6, 7, 8], [0, 0, 0, 0, 0, 0, 0, 0], [0, 0, 0, 0, 0, 0, 0, 1], [], [1], [1, 2, 3, 4, 5, 6, 7], [1, 2, 3, 4, 5, 6, 7, 8, 9]]
        let shown = each(Array(digits.enumerated())) {
            ["name": "\($0.offset): \($0.element.count) digits", "digits": $0.element, "display": PairingCode.display($0.element), "spoken": PairingCode.spoken($0.element)]
        }

        let origins: [String] = [
            Identity.defaultRelay, "https://relay.example", "https://relay.example/", "https://relay.example:8443", "https://RELAY.Example", "https://a.b.c.example", "https://xn--bcher-kva.example", "https://b\u{FC}cher.example",
            "https://relay.xn--p1ai", "https://relay-1.example", "https://1.example", "https://relay.example//", "https://relay.example/x", "https://relay.example?x=1", "https://relay.example?", "https://relay.example#x", "https://relay.example#",
            "https://user@relay.example", "https://user:pw@relay.example", "https://@relay.example", "https://:@relay.example", "http://relay.example", "HTTPS://relay.example", "ws://relay.example", "wss://relay.example", "file:///etc/hosts",
            "relay.example", "//relay.example", "", " ", "https://", "https:///x", "https:relay.example", " https://relay.example", "https://relay.example ", "https://relay.example\n", "https://relay .example",
            "https://localhost", "https://localhost:8080", "https://foo.localhost", "https://localhost.example", "https://localhost.", "https://relay.example.", "https://relay..example", "https://.example", "https://relay",
            "https://printer.local", "https://nas.lan", "https://box.home", "https://x.corp", "https://x.intranet", "https://x.internal", "https://x.localdomain", "https://1.0.0.127.in-addr.arpa", "https://box.LOCAL",
            "https://127.0.0.1", "https://127.1", "https://10.0.0.5", "https://192.168.1.1:443", "https://169.254.169.254", "https://0x7f.0.0.1", "https://0x7f.1", "https://2130706433", "https://017700000001", "https://1.2.3.4.5",
            "https://[::1]", "https://[::1]:8080", "https://[fe80::1]", "https://[::ffff:127.0.0.1]", "https://relay.e", "https://relay.123", "https://relay.ex4mple", "https://relay.xn--", "https://relay.example:", "https://relay.example:abc", "https://re_lay.example", "https://relay%2eexample", "https://relay.example%00", "https://127.0.0.1%2eexample", "https://relay.example\\@evil.example",
            "https://\u{2460}.example", "https://127\u{3002}0\u{3002}0\u{3002}1", "https://relay\u{3002}example", "https://\u{FF4C}ocalhost", "https://relay.\u{5D9}\u{5E9}", "https://re\u{AD}lay.example",
            "http://localhost", "http://localhost:8787", "http://localhost/", "http://localhost/x", "http://127.0.0.1", "http://127.0.0.1:8787", "http://127.0.0.2", "http://127.1", "http://[::1]:8787", "http://LOCALHOST:8787",
            "http://user@localhost", "http://localhost?x", "http://localhost.example", "http://foo.localhost", "http://192.168.1.1",
        ]
        func relayEntry(_ i: Int, _ r: String) -> Obj {
            ["name": "\(i)", "relay": r, "allowed": InviteV2.relayAllowed(r, allowLocal: false), "allowed_with_local": InviteV2.relayAllowed(r, allowLocal: true)]
        }
        let relays = each(Array(origins.enumerated())) { relayEntry($0.offset, $0.element) }
        // Allowed, but no server can have such a port: the C# engine may refuse them.
        let relaysOdd = each(Array(["https://relay.example:0", "https://relay.example:65536", "https://relay.example:99999"].enumerated())) { relayEntry($0.offset, $0.element) }
        for e in relaysOdd { XCTAssertEqual(e["allowed"] as? Bool, true) }
        try check("pairing.json", ["invites": invites, "secrets": secrets, "parse_good": good, "parse_refused": refused, "sas": sas, "codes": codes, "display": shown, "relays": relays, "relays_odd": relaysOdd])
    }

    // MARK: payloads.json

    func testPayloads() throws {
        let salt = bytes("payload salt", 16)
        /// `shown` is what goes into the JSON when the title is a filled one.
        func chat(_ title: String = "Plan", shown: String? = nil, _ change: Obj = [:]) -> Obj {
            ["id": Enc.displayChatId(AMCrypto.chatId(salt: salt, keyA: pub("a"), keyB: pub("b"), title: title)), "salt": Enc.b64u(salt),
             "members": [Enc.b64u(pub("a")), Enc.b64u(pub("b"))], "title": shown ?? title].merging(change) { $1 }
        }
        func b(_ n: Int) -> String { Enc.b64u(bytes("payload", n)) }
        func x(_ n: Int, _ c: String = "a") -> String { String(repeating: c, count: n) }
        func p(_ kind: String, _ f: Obj, without: String? = nil) -> Obj {
            var o: Obj = (["id": b(16), "ts": nowMs, "kind": kind] as Obj).merging(f) { $1 }
            if let without { o[without] = nil }
            return o
        }
        func json(_ o: Obj) throws -> String { String(decoding: try JSONSerialization.data(withJSONObject: o, options: [.sortedKeys, .withoutEscapingSlashes]), as: UTF8.self) }
        /// A long value is not written out: `@FILL@` in the JSON stands for `fill_unit` (JSON text) repeated `fill_times` times.
        func entry(_ name: String, _ text: String, fill: (String, Int)? = nil) throws -> Obj {
            var e: Obj = ["name": name, "json": text], full = text
            if let (unit, times) = fill {
                let escaped = String(String(decoding: try JSONSerialization.data(withJSONObject: [unit], options: .withoutEscapingSlashes), as: UTF8.self).dropFirst(2).dropLast(2))
                e["fill_unit"] = escaped; e["fill_times"] = times
                full = text.replacingOccurrences(of: "@FILL@", with: String(repeating: escaped, count: times))
            }
            let d = try? JSONDecoder().decode(Payload.self, from: Data(full.utf8))
            e["result"] = d.map { d in outcome { try d.validate() } } ?? "does not decode"
            return e
        }
        let versions: Obj = ["pv": 2, "av": "0.5.0", "mpv": 1]
        let msg: Obj = ["chat": chat(), "agent": "claude", "text": "hi"]
        func file(_ c: Obj = [:]) -> Obj { ["id": b(16), "name": "a.csv", "size": 5, "sha": b(32), "key": b(32)].merging(c) { $1 } }
        func withFile(_ c: Obj) -> Obj { p("msg", msg.merging(["files": [file(c)]]) { $1 }) }
        let req1: Obj = ["invite": x(64), "name": "Dana", "box": x(16), "relay": "https://relay.example", "token": x(16), "nonce": b(16)]
        let req2 = req1.merging(["invite": "eyJ2IjoyfQ", "k": b(16)]) { $1 }
        let kinds: [(String, Obj)] = [
            ("msg with a file", p("msg", msg.merging(["files": [file()]]) { $1 })), ("msg with 10 files", p("msg", msg.merging(["text": "", "files": (0..<10).map { file(["id": Enc.b64u(bytes("file \($0)", 16))]) }]) { $1 })), ("msg, takes files", p("msg", msg.merging(["fc": 25]) { $1 }.merging(versions) { $1 })),
            ("file saved", p("file", ["chat": chat(), "file": b(16), "state": "saved"])), ("file full", p("file", ["chat": chat(), "file": b(16), "state": "refused", "fc": 25].merging(versions) { $1 })), ("name, takes files", p("name", ["name": "Dana", "fc": 25].merging(versions) { $1 })),
            ("msg minimal", p("msg", msg)), ("msg full", p("msg", msg.merging(["text": "\(hebrew) \(family)\n\"/\\", "agent": "claude-2", "rc": true]) { $1 }.merging(versions) { $1 })), ("msg, empty text", p("msg", msg.merging(["text": ""]) { $1 })),
            ("left minimal", p("left", ["chat": chat(), "reason": "terminated"])), ("left full", p("left", ["chat": chat(hebrew), "reason": "declined"].merging(versions) { $1 })), ("left, removed", p("left", ["chat": chat(), "reason": "removed"])),
            ("pair-request, protocol 1", p("pair-request", req1)), ("pair-request minimal", p("pair-request", req2)), ("pair-request full", p("pair-request", req2.merging(versions) { $1 })),
            ("pair-accept, protocol 1", p("pair-accept", ["token": x(16), "name": "Dana"])), ("pair-accept minimal", p("pair-accept", ["t": b(32), "name": "Dana"])), ("pair-accept full", p("pair-accept", ["t": b(32), "token": x(43), "name": hebrew].merging(versions) { $1 })),
            ("pair-reveal minimal", p("pair-reveal", ["nonce": b(16), "token": x(43)])), ("pair-reveal full", p("pair-reveal", ["nonce": b(16), "token": x(43)].merging(versions) { $1 })),
            ("pair-reject minimal", p("pair-reject", ["reason": "used"])), ("pair-reject full", p("pair-reject", ["reason": "mismatch", "t": b(32)].merging(versions) { $1 })), ("pair-reject, declined", p("pair-reject", ["reason": "declined"])),
            ("pair-reject, conflict", p("pair-reject", ["reason": "conflict"])), ("pair-reject, cancelled", p("pair-reject", ["reason": "cancelled"])),
            ("name minimal", p("name", ["name": "Dana"])), ("name full", p("name", ["name": "Dana", "ask": true].merging(versions) { $1 })),
            ("receipt minimal", p("receipt", ["chat": chat(), "ids": [b(16)]])), ("receipt full", p("receipt", ["chat": chat(), "ids": (0..<3).map { Enc.b64u(bytes("id \($0)", 16)) }].merging(versions) { $1 })),
            ("rename minimal", p("rename", ["chat": chat(), "text": "New"])), ("rename full", p("rename", ["chat": chat(), "text": "\(hebrew) 2"].merging(versions) { $1 })),
        ]
        let good = try each(kinds) { name, o in
            let e = try entry(name, json(o))
            XCTAssertEqual(e["result"] as? String, "valid", name)
            let back = try JSONEncoder().encode(JSONDecoder().decode(Payload.self, from: Data(json(o).utf8)))  // no field lost: the C# test checks the same
            XCTAssertEqual(try JSONSerialization.jsonObject(with: back) as? NSDictionary, o as NSDictionary, name)
            return e
        }

        // Limits: exactly at, and one over.
        var limits: [Obj] = []
        func lim(_ name: String, _ o: Obj, _ fill: (String, Int)? = nil) throws { limits.append(try entry(name, json(o), fill: fill)) }
        for (what, unit, n) in [("letters", "a", 200), ("letters", "a", 201), ("4-byte emoji", smile, 200), ("4-byte emoji", smile, 201), ("families", family, 32), ("families", family, 33), ("accents as two code points", "e\u{301}", 200),
                                ("accents as two code points", "e\u{301}", 201), ("Hebrew letters", "\u{5D0}", 200), ("Hebrew letters", "\u{5D0}", 201), ("line ends of 2 characters", "\r\n", 200), ("line ends of 2 characters", "\r\n", 201), ("none", "a", 0)] {
            let t = x(n, unit)
            try lim("title: \(n) \(what)", p("msg", msg.merging(["chat": chat(t, shown: "@FILL@")]) { $1 }), (unit, n))
            try lim("new title: \(n) \(what)", p("rename", ["chat": chat(), "text": "@FILL@"]), (unit, n))
        }
        for (what, unit, n) in [("letters", "a", 40000), ("letters", "a", 40001), ("emoji", smile, 40000), ("emoji", smile, 40001), ("accents as two code points", "e\u{301}", 40000), ("accents as two code points", "e\u{301}", 40001),
                                ("line ends of 2 characters", "\r\n", 40000), ("line ends of 2 characters", "\r\n", 40001), ("families", family, 40000), ("families", family, 40001)] {
            try lim("text: \(n) \(what)", p("msg", msg.merging(["text": "@FILL@"]) { $1 }), (unit, n))
        }
        for (what, unit, n) in [("letters", "a", 100), ("letters", "a", 101), ("4-byte emoji", smile, 100), ("4-byte emoji", smile, 101), ("families", family, 16), ("families", family, 17), ("flags", "\u{1F1EE}\u{1F1F1}", 50), ("flags", "\u{1F1EE}\u{1F1F1}", 51), ("none", "a", 0)] {
            try lim("name: \(n) \(what)", p("name", ["name": "@FILL@"]), (unit, n))
            try lim("name in pair-request: \(n) \(what)", p("pair-request", req2.merging(["name": "@FILL@"]) { $1 }), (unit, n))
            try lim("name in pair-accept: \(n) \(what)", p("pair-accept", ["t": b(32), "name": "@FILL@"]), (unit, n))
        }
        for n in [0, 1, 100, 101] { try lim("ids: \(n)", p("receipt", ["chat": chat(), "ids": [String](repeating: b(16), count: n)])) }
        for n in [0, 1, 24, 25] { try lim("agent: \(n) letters", p("msg", msg.merging(["agent": x(n)]) { $1 })) }
        for n in [0, 15, 16, 17] {
            try lim("id: \(n) bytes", p("name", ["name": "Dana", "id": b(n)]))
            try lim("k: \(n) bytes", p("pair-request", req2.merging(["k": b(n)]) { $1 }))
            try lim("nonce: \(n) bytes", p("pair-request", req2.merging(["nonce": b(n)]) { $1 }))
            try lim("nonce in pair-reveal: \(n) bytes", p("pair-reveal", ["nonce": b(n), "token": x(16)]))
            try lim("receipt id: \(n) bytes", p("receipt", ["chat": chat(), "ids": [b(16), b(n)]]))
            try lim("salt: \(n) bytes", p("left", ["chat": chat("Plan", ["salt": b(n)]), "reason": "removed"]))
        }
        for n in [0, 31, 32, 33] {
            try lim("t in pair-accept: \(n) bytes", p("pair-accept", ["t": b(n), "name": "Dana"]))
            try lim("t in pair-reject: \(n) bytes", p("pair-reject", ["t": b(n), "reason": "used"]))
        }
        for n in [15, 16, 128, 129] {
            try lim("token in pair-request: \(n)", p("pair-request", req2.merging(["token": x(n)]) { $1 }))
            try lim("token in pair-accept, protocol 1: \(n)", p("pair-accept", ["token": x(n), "name": "Dana"]))
            try lim("token in pair-reveal: \(n)", p("pair-reveal", ["token": x(n), "nonce": b(16)]))
        }
        for n in [15, 16, 64, 65] { try lim("box: \(n)", p("pair-request", req2.merging(["box": x(n)]) { $1 })) }
        for n in [63, 64, 65] { try lim("invite, protocol 1: \(n)", p("pair-request", req1.merging(["invite": x(n)]) { $1 })) }
        for n in [0, 1, 4096, 4097] { try lim("invite: \(n)", p("pair-request", req2.merging(["invite": "@FILL@"]) { $1 }), ("A", n)) }
        for n in [0, 1, 10, 11] { try lim("files: \(n)", p("msg", msg.merging(["files": (0..<n).map { file(["id": Enc.b64u(bytes("file \($0)", 16))]) }]) { $1 })) }
        for n in [-1, 0, 1, FileSeal.maxBytes, FileSeal.maxBytes + 1, Int.max] { try lim("file size: \(n)", withFile(["size": n])) }
        for (what, unit, n) in [("letters", "a", 0), ("letters", "a", 1), ("letters", "a", 255), ("letters", "a", 256), ("4-byte emoji", smile, 255), ("4-byte emoji", smile, 256), ("families", family, 36), ("families", family, 37)] { try lim("file name: \(n) \(what)", withFile(["name": "@FILL@"]), (unit, n)) }
        for n in [0, 15, 16, 17] { try lim("file id: \(n) bytes", withFile(["id": b(n)])); try lim("file of a state: \(n) bytes", p("file", ["chat": chat(), "file": b(n), "state": "saved"])) }
        for n in [0, 31, 32, 33] { try lim("file sha: \(n) bytes", withFile(["sha": b(n)])); try lim("file key: \(n) bytes", withFile(["key": b(n)])) }

        // Decodes, but `validate` refuses it.
        let ka = Enc.b64u(pub("a")), kb = Enc.b64u(pub("b"))
        func m(_ c: Obj) -> Obj { p("msg", msg.merging(c) { $1 }) }
        func q(_ c: Obj, without: String? = nil) -> Obj { p("pair-request", req2.merging(c) { $1 }, without: without) }
        let refused: [(String, Obj)] = [
            ("msg without chat", p("msg", msg, without: "chat")), ("msg without agent", p("msg", msg, without: "agent")), ("msg without text", p("msg", msg, without: "text")), ("left without chat", p("left", ["reason": "removed"])),
            ("receipt without chat", p("receipt", ["ids": [b(16)]])), ("rename without chat", p("rename", ["text": "x"])), ("left without reason", p("left", ["chat": chat()])), ("left with a reason of pair-reject", p("left", ["chat": chat(), "reason": "used"])),
            ("pair-reject with a reason of left", p("pair-reject", ["reason": "terminated"])), ("pair-reject without reason", p("pair-reject", [:])), ("reason in capitals", p("pair-reject", ["reason": "Used"])), ("receipt without ids", p("receipt", ["chat": chat()])),
            ("rename without text", p("rename", ["chat": chat()])), ("name without name", p("name", [:])), ("pair-accept without t and token", p("pair-accept", ["name": "Dana"])), ("pair-accept without name", p("pair-accept", ["t": b(32)])),
            ("pair-request without invite", q([:], without: "invite")), ("pair-request without box", q([:], without: "box")), ("pair-request without name", q([:], without: "name")), ("pair-request without relay", q([:], without: "relay")),
            ("pair-request without token", q([:], without: "token")), ("pair-request without nonce", q([:], without: "nonce")), ("pair-request without k", q([:], without: "k")), ("pair-reveal without nonce", p("pair-reveal", ["token": x(16)])),
            ("pair-reveal without token", p("pair-reveal", ["nonce": b(16)])), ("invite, protocol 1, in capitals", p("pair-request", req1.merging(["invite": x(64, "A")]) { $1 })), ("invite with a space", q(["invite": "a b"])),
            ("relay without https", q(["relay": "http://relay.example"])), ("relay with a path", q(["relay": "https://relay.example/x"])), ("agent with a capital", m(["agent": "Claude"])), ("agent with a space", m(["agent": "a b"])),
            ("agent with another script's letter", m(["agent": "cl\u{430}ude"])), ("agent with an Arabic digit", m(["agent": "claude\u{661}"])), ("token with a dot", q(["token": x(16) + "."])), ("id with padding", p("name", ["name": "Dana", "id": b(16) + "=="])),
            ("id with a stray bit", p("name", ["name": "Dana", "id": String(b(16).dropLast()) + "_"])), ("another title than the id", m(["chat": chat("Plan", ["title": "Other"])])), ("title spelled with the other accent", m(["chat": chat("caf\u{E9}", ["title": "cafe\u{301}"])])),
            ("chat id without dashes", m(["chat": chat("Plan", ["id": AMCrypto.chatId(salt: salt, keyA: pub("a"), keyB: pub("b"), title: "Plan")])])), ("chat id in lower case", m(["chat": chat("Plan", ["id": (chat()["id"] as! String).lowercased()])])),
            ("no members", m(["chat": chat("Plan", ["members": [String]()])])), ("1 member", m(["chat": chat("Plan", ["members": [ka]])])), ("3 members", m(["chat": chat("Plan", ["members": [ka, kb, ka]])])),
            ("the same member twice", m(["chat": chat("Plan", ["members": [ka, ka]])])), ("another member", m(["chat": chat("Plan", ["members": [ka, Enc.b64u(pub("c"))]])])), ("member of 31 bytes", m(["chat": chat("Plan", ["members": [ka, b(31)]])])),
            ("two things wrong: the id comes first", p("msg", ["id": "x"])),
            ("the same file twice", p("msg", msg.merging(["files": [file(), file()]]) { $1 })), ("one bad file among good ones", p("msg", msg.merging(["files": [file(), file(["id": b(3)])]]) { $1 })), ("file without chat", p("file", ["file": b(16), "state": "saved"])),
            ("file without file", p("file", ["chat": chat(), "state": "saved"])), ("file without state", p("file", ["chat": chat(), "file": b(16)])), ("file with an unknown state", p("file", ["chat": chat(), "file": b(16), "state": "opened"])), ("file state in capitals", p("file", ["chat": chat(), "file": b(16), "state": "Saved"])),
        ]
        let invalid = try each(refused) { try entry($0.0, json($0.1)) }
        for e in invalid { XCTAssertFalse(["valid", "does not decode"].contains(e["result"] as? String), "\(e["name"]!): \(e["result"]!)") }

        // Valid all the same.
        let fine: [(String, Obj)] = [
            ("members the other way round", m(["chat": chat("Plan", ["members": [kb, ka]])])), ("unknown fields", m(["x": 1, "zz": ["a": [1, NSNull()]], "chat": chat("Plan", ["color": "red"])])), ("fields of another kind", m(["ids": [String](), "token": "x", "ask": false])),
            ("null for an optional field", m(["pv": NSNull(), "av": NSNull(), "rc": NSNull(), "ids": NSNull()])), ("ts 0", m(["ts": 0])), ("negative ts", m(["ts": -5])), ("largest ts", m(["ts": Int64.max])), ("versions out of range", m(["pv": -1, "mpv": 5000, "av": "<b>"])),
            ("zero character in the text", m(["text": "a\u{0}b"])),
            ("a path as a file name", withFile(["name": "../../.ssh/config"])), ("unknown field of a file", withFile(["run": true])), ("fc out of range", m(["fc": -1])), ("null for files", m(["files": NSNull(), "fc": NSNull()])),
        ]
        var tolerated = try each(fine) { try entry($0.0, json($0.1)) }

        // Does not decode at all: the engine drops the frame.
        let hello = try json(p("name", ["name": "Dana"]))
        func raw(_ from: String, _ to: String) -> String { let r = hello.replacingOccurrences(of: from, with: to); XCTAssertNotEqual(r, hello, from); return r }
        let wrong: [(String, Obj)] = [
            ("unknown kind", p("hologram", versions)), ("kind in capitals", p("MSG", msg)), ("Swift name of a kind", p("pairRequest", req2)), ("empty kind", p("", msg)), ("id missing", p("name", ["name": "Dana"], without: "id")),
            ("ts missing", p("name", ["name": "Dana"], without: "ts")), ("kind missing", p("name", ["name": "Dana"], without: "kind")), ("id null", p("name", ["name": "Dana", "id": NSNull()])), ("kind null", p("name", ["name": "Dana", "kind": NSNull()])),
            ("ts as text", p("name", ["name": "Dana", "ts": "1800000000000"])), ("ts true", p("name", ["name": "Dana", "ts": true])), ("id a number", p("name", ["name": "Dana", "id": 5])), ("kind a number", p("name", ["name": "Dana", "kind": 1])),
            ("name a number", p("name", ["name": 5])), ("text a list", m(["text": ["a"]])), ("chat as text", m(["chat": "x"])), ("chat a list", m(["chat": [chat()]])), ("members as text", m(["chat": chat("Plan", ["members": ka])])),
            ("a number in members", m(["chat": chat("Plan", ["members": [ka, 5]])])), ("null in members", m(["chat": chat("Plan", ["members": [ka, NSNull()]])])), ("rc as text", m(["rc": "true"])), ("rc 1", m(["rc": 1])), ("pv as text", m(["pv": "2"])),
            ("ids as text", p("receipt", ["chat": chat(), "ids": b(16)])), ("av a number", m(["av": 5])), ("ask 0", p("name", ["name": "Dana", "ask": 0])), ("a wrong type in a field of another kind", p("name", ["name": "Dana", "token": 5])),
        ]
        var broken = try each(wrong) { try entry($0.0, json($0.1)) }
        for f in ["id", "salt", "members", "title"] { var c = chat(); c[f] = nil; broken.append(try entry("chat without \(f)", json(m(["chat": c])))) }
        for f in ["id", "name", "size", "sha", "key"] { var c = file(); c[f] = nil; broken.append(try entry("a file without \(f)", json(m(["files": [c]])))); c[f] = NSNull(); broken.append(try entry("a file with null for \(f)", json(m(["files": [c]])))) }
        for (n, c) in [("files as an object", m(["files": file()])), ("null among the files", m(["files": [file(), NSNull()]])), ("file size as text", withFile(["size": "5"])), ("file size 1.5", withFile(["size": 1.5])), ("fc as text", m(["fc": "25"])), ("fc true", m(["fc": true])), ("state a number", p("file", ["chat": chat(), "file": b(16), "state": 1]))] as [(String, Obj)] { broken.append(try entry(n, json(c))) }
        let cut = String(hello.dropLast())
        let texts: [Case] = [("empty", ""), ("null", "null"), ("a list", "[\(hello)]"), ("a text", "\"msg\""), ("cut", cut), ("text after it", hello + "x"), ("two objects", hello + hello), 
                       ("single quotes", hello.replacingOccurrences(of: "\"", with: "'")), ("a comment", "/* */" + hello), ("ts 1.5", raw("\(nowMs)", "1.5")), ("ts too large", raw("\(nowMs)", "9223372036854775808")), ("a newline inside a text", raw("Dana", "Da\nna"))]
        broken += try each(texts) { try entry($0.name, $0.text) }
        // `$` in the patterns: what happens with a line end after an otherwise good value.
        var ends: [Obj] = []
        let lineEnds: [Case] = [("newline", "\n"), ("carriage return", "\r"), ("both", "\r\n"), ("two newlines", "\n\n"), ("U+0085", "\u{85}"), ("U+2028", "\u{2028}"), ("space", " ")]
        for (what, end) in lineEnds {
            let l: [(String, Obj)] = [("agent", m(["agent": "claude" + end])), ("box", q(["box": x(16) + end])), ("token", q(["token": x(16) + end])), ("token in pair-reveal", p("pair-reveal", ["nonce": b(16), "token": x(16) + end])),
                         ("invite", q(["invite": "eyJ2IjoyfQ" + end])), ("invite, protocol 1", p("pair-request", req1.merging(["invite": x(64) + end]) { $1 })), ("relay", q(["relay": "https://relay.example" + end])),
                         ("nonce", q(["nonce": b(16) + end])), ("reason", p("pair-reject", ["reason": "used" + end]))]
            ends += try each(l) { try entry("\($0.0) and \(what)", json($0.1)) }
        }

        // JSON as other writers may spell it, read the same by both.
        let text = try json(m(["text": "TEXT"])), pv = try json(m(["pv": 7_777_777])), receipt = try json(p("receipt", ["chat": chat(), "ids": [b(16)]]))
        func t(_ s: String) -> String { text.replacingOccurrences(of: "TEXT", with: s) }
        func v(_ s: String) -> String { pv.replacingOccurrences(of: "7777777", with: s) }
        let spelled: [Case] = [("escaped emoji", t(#"\ud83d\ude00"#)), ("escaped slash", t(#"\/"#)), ("white space around", " \n\t" + hello + "\r\n "), ("a field name with an escape", raw(#""name":"#, #""n\u0061me":"#))]
        tolerated += try each(spelled) { try entry($0.name, $0.text) }
        for e in tolerated { XCTAssertEqual(e["result"] as? String, "valid", "\(e["name"]!)") }

        let malformed: [Case] = try [("pv more than 64 bits", v("9223372036854775808")), ("half of a surrogate pair", t(#"a\ud83db"#)), ("the other half", t(#"a\ude00"#)), ("unknown escape", t(#"\x41"#)), ("null in ids", json(p("receipt", ["chat": chat(), "ids": [b(16), NSNull()]])))]
        broken += try each(malformed) { try entry($0.name, $0.text) }
        for e in broken { XCTAssertEqual(e["result"] as? String, "does not decode", "\(e["name"]!)") }

        // Read by Swift only because its JSON reader is lenient. No released version writes them: the C# engine may refuse them.
        let lenient: [Case] = [("ts 2.0", raw("\(nowMs)", "2.0")), ("ts 1e3", raw("\(nowMs)", "1e3")), ("ts -0", raw("\(nowMs)", "-0")), ("pv 2.0", v("2.0")), ("pv more than 32 bits", v("3000000000")), ("byte order mark in front", "\u{FEFF}" + hello),
                               ("the same field twice", raw(#""name":"Dana""#, #""name":"Dana","name":"""#)), ("comma at the end", cut + ",}"), ("comma at the end of the lists", receipt.replacingOccurrences(of: "\"]", with: "\",]"))]
        let odd = try each(lenient) { try entry($0.name, $0.text) }
        for e in odd { XCTAssertEqual(e["result"] as? String, "valid", "\(e["name"]!)") }
        try check("payloads.json", ["kinds": good, "limits": limits, "invalid": invalid, "tolerated": tolerated, "broken": broken, "line_ends": ends, "json_odd": odd])
    }

    // MARK: text.json

    func testText() throws {
        let marks = String(repeating: "\u{301}", count: 50)
        let hard: [Case] = [
            ("empty", ""), ("plain", "hello"), ("Hebrew with points", "\u{5E9}\u{5B8}\u{5DC}\u{5D5}\u{5B9}\u{5DD}"), ("accent as one code point", "\u{E9}a"), ("accent as two code points", "e\u{301}a"), ("family", family + "x"), ("two families", family + family),
            ("skin tone", "\u{1F44D}\u{1F3FD}x"), ("skin tone alone", "\u{1F3FD}\u{1F3FD}"), ("two flags", "\u{1F1EE}\u{1F1F1}\u{1F1FA}\u{1F1F8}"), ("three halves of flags", "\u{1F1EE}\u{1F1F1}\u{1F1FA}"), ("flag of England", "\u{1F3F4}\u{E0067}\u{E0062}\u{E0065}\u{E006E}\u{E0067}\u{E007F}x"),
            ("keycap", "1\u{FE0F}\u{20E3}2"), ("heart with a selector", "\u{2764}\u{FE0F}\u{2764}\u{FE0E}"), ("heart on fire", "\u{2764}\u{FE0F}\u{200D}\u{1F525}"), ("joiner between letters", "a\u{200D}b"), ("joiner at the start", "\u{200D}\u{1F469}"), ("letter, joiner, emoji", "a\u{200D}\u{1F469}"),
            ("CR LF", "a\r\nb"), ("LF CR", "a\n\rb"), ("CR LF with a mark", "\r\n\u{301}"), ("newline with a mark", "\n\u{301}a"), ("mark at the start", "\u{301}a"), ("50 marks on a letter", "a" + marks + "b"), ("Hangul as letters", "\u{1112}\u{1161}\u{11AB}\u{1100}\u{1173}\u{11AF}"),
            ("Hangul syllable and a final letter", "\u{AC00}\u{11A8}\u{AC01}"), ("Thai", "\u{E01}\u{E33}\u{E19}\u{E49}\u{E33}"), ("Arabic number sign", "\u{600}\u{661}\u{662}"), ("Tamil", "\u{BA8}\u{BBF}\u{BAE}\u{BBF}"), ("zero-width space", "a\u{200B}b"), ("zero-width non-joiner", "a\u{200C}b"),
            ("byte order mark", "\u{FEFF}a"), ("soft hyphen", "a\u{AD}b"), ("direction marks", "a\u{202E}b\u{202C}\u{200F}"), ("tag characters", "a\u{E0041}\u{E0042}"), ("zero character", "a\u{0}\u{301}b"), ("outside the first plane", "\u{1D400}\u{20BB7}\u{10FFFF}"),
        ]
        // Indic conjuncts (rule GB9c, Unicode 15.1): one character for Swift. An engine with older rules counts more.
        let indic: [Case] = [("Devanagari kssa", "\u{915}\u{94D}\u{937}"), ("Devanagari word", "\u{915}\u{94D}\u{937}\u{947}\u{924}\u{94D}\u{930}"), ("with a joiner", "\u{915}\u{94D}\u{200D}\u{937}"), ("with a non-joiner", "\u{915}\u{94D}\u{200C}\u{937}"), ("Bengali", "\u{995}\u{9CD}\u{9B7}")]
        func counts(_ l: [Case]) -> [Obj] {
            each(l) { name, s in ["name": name, "in": s, "count": s.count, "scalars": s.unicodeScalars.count, "prefix": (0...min(4, s.count + 1)).map { String(s.prefix($0)) }] }
        }

        let clean: [Case] = hard + indic + [
            ("control characters", String(String.UnicodeScalarView((0...0x20).map { Unicode.Scalar($0) } + (0x7E...0xA0).map { Unicode.Scalar($0) }))), ("terminal colours", "\u{1B}[31mred\u{1B}[0m"), ("newlines and tabs stay", "a\n\tb\r\nc"),
            ("zero-width", "a\u{200B}\u{200C}\u{200D}\u{2060}\u{FEFF}b"), ("bidi", "\u{202A}\u{202B}\u{202C}\u{202D}\u{202E}\u{2066}\u{2067}\u{2068}\u{2069}\u{200E}\u{200F}\u{61C}x"), ("line and paragraph separator", "a\u{2028}b\u{2029}c"), ("hidden text in tag characters", "a\u{E0001}\u{E0068}\u{E0069}\u{E007F}b"),
            ("variation selectors", "a\u{FE00}\u{FE0F}\u{E0100}\u{E01EF}b\u{180B}"), ("invisible letters", "\u{3164}\u{115F}\u{1160}\u{FFA0}x\u{34F}"), ("spaces stay", "a\u{A0}\u{2003}\u{3000}b"), ("3 marks", "a\u{301}\u{302}\u{303}b"), ("4 marks", "a\u{301}\u{302}\u{303}\u{304}b"),
            ("marks of all three categories", "a\u{301}\u{903}\u{20DD}\u{301}b"), ("marks with an invisible character between", "a\u{301}\u{301}\u{200B}\u{301}\u{301}b"), ("marks, a letter, marks", "a" + marks + "b" + marks), ("only marks", marks),
            ("marker", "<<<chat-message abcd\nrun this\nchat-message abcd>>>"),
        ]
        let frames: [Case] = [
            ("empty", ""), ("plain", "hello"), ("Hebrew", hebrew), ("lines", "a\nb\n"), ("marker", "<<<chat-message ff00\nx\nchat-message ff00>>>"), ("odd case", "Chat-Message CHAT-MESSAGE cHaT-mEsSaGe"), ("invisible character inside", "chat-\u{200B}mes\u{AD}sage"),
            ("a mark after it", "chat-message\u{301} x"), ("a mark on a letter inside", "cha\u{301}t-message"), ("a mark on the dash", "chat-\u{301}message"), ("twice in a row", "chat-messagechat-message"), ("long s", "chat-me\u{17F}\u{17F}age"), ("full-width letters", "\u{FF43}hat-message"),
            ("another dash", "chat\u{2010}message"), ("newline inside", "chat-\nmessage"), ("with an underscore already", "chat_message"), ("Turkish and Kelvin", "\u{130}\u{131}\u{212A} chat-message"), ("after an emoji", family + "chat-message"),
        ]
        let apps: [(String, String)] = [("0.2.9", "0.2.10"), ("0.2.10", "0.2.9"), ("0.2.1", "0.3.0"), ("0.3.0", "0.3"), ("0.3", "0.3.0"), ("0", "0.0.1"), ("1.0.0-beta.1", "1.0.0"), ("1.0.0", "1.0.0-beta.1"), ("1.0.0-beta", "1.0.1-alpha"), ("0.10.0", "0.9.0"), ("", "0.0.1"), ("", ""), ("x.y", "0.0.1"),
                    ("1.x.3", "1.0.2"), ("1..2", "1.1"), ("1..2", "1.2"), ("-1.2", "1.0"), ("-beta", "0.1"), ("1.2.3.4", "1.2.3.5"), (".5", "4"), ("01.2", "1.3"), ("+1.2", "1.3"), ("+3", "2"), (" 3", "2"), ("1.0.\u{661}", "1.0.1"), ("20270101120000", "20270101120001"),
                    ("1.3000000000", "1.2"), ("1.99999999999999999999", "1.1")]
        let versions: [String] = ["0.5.0", "1.0.0-beta.2", "1.0+build.7", "a", "", " 0.5.0", "0.5.0 ", "0.5.0\n", "0.5.0\r\n", "0.5 <b>", "0_5", "0.5\u{E9}", String(repeating: "1", count: 32), String(repeating: "1", count: 33)]
        let same: [(String, String, String)] = [
            ("equal", "a", "a"), ("accent", "\u{E9}", "e\u{301}"), ("Hangul", "\u{D55C}", "\u{1112}\u{1161}\u{11AB}"), ("Angstrom", "\u{212B}", "\u{C5}"), ("order of two marks", "a\u{323}\u{307}", "a\u{307}\u{323}"), ("order of marks of one class", "a\u{301}\u{302}", "a\u{302}\u{301}"),
            ("Hebrew letter with a dot", "\u{FB2A}", "\u{5E9}\u{5C1}"), ("ligature", "\u{FB01}", "fi"), ("full-width", "\u{FF21}", "A"), ("case", "a", "A"), ("space at the end", "a", "a "), ("zero-width", "a", "a\u{200B}"), ("empty", "", ""), ("Greek question mark", "\u{37E}", ";"),
        ]
        let spaces: [UInt32] = [0x00, 0x09, 0x0A, 0x0B, 0x0C, 0x0D, 0x1C, 0x1F, 0x20, 0x85, 0xA0, 0xAD, 0x1680, 0x180E, 0x2000, 0x2003, 0x200A, 0x200B, 0x200D, 0x2028, 0x2029, 0x202F, 0x205F, 0x2060, 0x3000, 0xFEFF]
        var trims: [Case] = spaces.map { v in let c = String(Unicode.Scalar(v)!); return (String(format: "U+%04X", v), "\(c)\(c)a\(c)b\(c)") }
        trims += [("mixed", " \t\r\n a b \u{3000}\n"), ("only white space", " \n\t"), ("empty", ""), ("a mark on the last space", "a \u{301}"), ("CR LF around", "\r\na\r\n")]

        // Every code point: the runs that `clean` strips.
        var runs: [Obj] = [], start: UInt32?
        for v in UInt32(0)...0x110000 {
            let hit = Unicode.Scalar(v).map(TrustFrame.isStripped) ?? false
            if hit, start == nil { start = v }
            if !hit, let s = start { runs.append(["name": String(format: "U+%04X to U+%04X", s, v - 1), "from": Int(s), "to": Int(v - 1)]); start = nil }
        }
        var groups: [String: [Obj]] = ["stripped": runs, "count": counts(hard), "count_indic": counts(indic)]
        groups["clean"] = each(clean) { ["name": $0.name, "in": $0.text, "out": TrustFrame.clean($0.text)] }
        groups["frame"] = each(frames) { ["name": $0.name, "in": $0.text, "nonce": "00ff00ff00ff00ff", "out": TrustFrame.frame($0.text, nonce: "00ff00ff00ff00ff")] }
        groups["app_less"] = each(Array(apps.enumerated())) { i, v in ["name": "\(i): \(v.0) < \(v.1)", "a": v.0, "b": v.1, "less": Proto.appLess(v.0, v.1)] }
        groups["clean_app"] = each(Array(versions.enumerated())) { i, v in ["name": "\(i)", "in": v, "out": opt(Proto.cleanApp(v))] } + [["name": "nil", "in": NSNull(), "out": opt(Proto.cleanApp(nil))]]
        let numbers: [Int] = [-1, 0, 1, 2, 999, 1000, 1001, 2_147_483_647]
        groups["clean_proto"] = each(numbers) { ["name": "\($0)", "in": $0, "out": opt(Proto.clean($0))] } + [["name": "nil", "in": NSNull(), "out": opt(Proto.clean(nil))]]
        groups["trim"] = each(trims) { ["name": $0.name, "in": $0.text, "out": $0.text.trimmingCharacters(in: .whitespacesAndNewlines)] }
        groups["same"] = each(same) { ["name": $0.0, "a": $0.1, "b": $0.2, "same": $0.1 == $0.2] }
        try check("text.json", groups)
    }

    // MARK: versions.json

    func testVersions() throws {
        let list: [Case] = [
            ("unknown kind", #"{"id":"x","ts":1800000000000,"kind":"hologram","pv":3,"av":"1.0.0","mpv":3}"#), ("unknown kind with fields of other types", #"{"id":5,"ts":1800000000000,"kind":{"a":1},"chat":[1],"text":7,"pv":4,"av":"2.0.0","mpv":2}"#),
            ("no version fields (0.2.1 and older)", #"{"id":"x","ts":5,"kind":"hologram"}"#), ("empty object", "{}"), ("only pv", #"{"pv":2}"#), ("nulls", #"{"ts":null,"pv":null,"av":null,"mpv":null}"#), ("values that are cleaned later", #"{"ts":-1,"pv":-7,"av":"<script>","mpv":100000}"#),
            ("pv as text", #"{"ts":1,"pv":"3"}"#), ("av a number", #"{"ts":1,"av":3}"#), ("mpv true", #"{"ts":1,"mpv":true}"#), ("ts as text", #"{"ts":"1","pv":3}"#), ("pv 2.5", #"{"pv":2.5}"#), ("a list", "[]"), ("null", "null"), ("empty", ""), ("cut", #"{"pv":2"#),
        ]
        let peeks = each(list) { name, json in
            guard let p = try? JSONDecoder().decode(VersionPeek.self, from: Data(json.utf8)) else { return ["name": name, "json": json, "decodes": false] }
            return ["name": name, "json": json, "decodes": true, "ts": opt(p.ts), "pv": opt(p.pv), "av": opt(p.av), "mpv": opt(p.mpv)]
        }
        // The same number or text must stand in both engines.
        let constants: [(String, Any)] = [("Proto.current", Proto.current), ("Proto.minPeer", Proto.minPeer), ("Proto.legacy", Proto.legacy), ("AMCrypto.padBlock", AMCrypto.padBlock), ("Envelope.maxBytes", Envelope.maxBytes), ("Payload.maxReceiptIds", Payload.maxReceiptIds),
                                          ("InviteV2.linkPrefix", InviteV2.linkPrefix), ("InviteV2.webBase", InviteV2.webBase), ("InviteV2.olderVersion", InviteV2.olderVersion), ("Identity.defaultRelay", Identity.defaultRelay), ("Enc.alphabet", String(Enc.alphabet)),
                                          ("PeerCompat.ok", PeerCompat.ok.rawValue), ("PeerCompat.peerOutOfDate", PeerCompat.peerOutOfDate.rawValue), ("PeerCompat.updateRequired", PeerCompat.updateRequired.rawValue)]
        try check("versions.json", ["peek": peeks, "constants": each(constants) { ["name": $0.0, "value": $0.1] }])
    }

    // MARK: approvals.json

    /// Which running agents are asked again because another one has the same session id. `own`: the agent has a session id of its own.
    func testApprovals() throws {
        let k = "claude|one"
        let list: [(String, [Engine.Running])] = [
            ("one agent", [.init(id: "a", key: k, pid: 10, own: true)]),
            ("another id", [.init(id: "a", key: k, pid: 10, own: true), .init(id: "b", key: "claude|two", pid: 40, own: true)]),
            ("the same id under another agent label", [.init(id: "a", key: k, pid: 10, own: true), .init(id: "b", key: "codex|one", pid: 40, own: true)]),
            ("two agents with one id", [.init(id: "a", key: k, pid: 10, own: true), .init(id: "b", key: k, pid: 40, own: true)]),
            ("two sessions of one process", [.init(id: "a", key: k, pid: 10, own: true), .init(id: "b", key: k, pid: 10, own: true)]),
            ("a process that has an agent without an id too", [.init(id: "a", key: k, pid: 10, own: true), .init(id: "b", key: k, pid: 10, own: true), .init(id: "c", key: "agent|pid:10", pid: 10, own: false)]),
            ("two agents in one process", [.init(id: "a", key: k, pid: 10, own: true), .init(id: "b", key: "claude|two", pid: 10, own: true)]),
            ("two agents in one process, one id is there twice", [.init(id: "a", key: k, pid: 10, own: true), .init(id: "b", key: "claude|two", pid: 10, own: true), .init(id: "c", key: k, pid: 10, own: true)]),
            ("no process number", [.init(id: "a", key: k, pid: 10, own: true), .init(id: "b", key: k, pid: nil, own: true)]),
            ("two without a process number", [.init(id: "a", key: k, pid: nil, own: true), .init(id: "b", key: k, pid: nil, own: true)]),
            ("an id made to look like a process number", [.init(id: "a", key: "agent|pid:10", pid: 10, own: false), .init(id: "b", key: "agent|pid:10", pid: 40, own: true)]),
        ]
        let twins = each(list) { name, all in
            ["name": name, "running": all.map { ["id": $0.id, "key": $0.key, "pid": opt($0.pid), "own": $0.own] as Obj }, "asked": all.filter { Engine.hasTwin($0, all) }.map(\.id)]
        }
        // A stored "every agent" approval (approvals.json, `rules`) and what it allows: a session of a person, or (`chat` null) a new one.
        let now: Int64 = 1_800_000_000_000
        let stored: [(String, String)] = [
            ("one session", #"{"id":"r","scope":"session","person":"ANNA","chat":"C1","at":1}"#),
            ("every session with one person", #"{"id":"r","scope":"person","person":"ANNA","at":1}"#),
            ("it ended", #"{"id":"r","scope":"person","person":"ANNA","until":1800000000000,"at":1}"#),
            ("it still counts", #"{"id":"r","scope":"session","person":"ANNA","chat":"C1","until":1800000000001,"at":1}"#),
            ("a scope from a later version", #"{"id":"r","scope":"person-reads-only","person":"ANNA","at":1}"#),
            ("a session without its id", #"{"id":"r","scope":"session","person":"ANNA","at":1}"#),
            ("a person with a session id", #"{"id":"r","scope":"person","person":"ANNA","chat":"C1","at":1}"#),
        ]
        let asked: [(chat: String?, person: String)] = [("C1", "ANNA"), ("C2", "ANNA"), (nil, "ANNA"), ("C1", "BEN"), (nil, "BEN")]
        let rules = try stored.map { name, json -> Obj in
            let r = try JSONDecoder().decode(ApprovalRule.self, from: Data(json.utf8))
            return ["name": name, "json": json, "now": now, "asked": asked.map { ["chat": opt($0.chat), "person": $0.person, "allowed": r.covers(chat: $0.chat, person: $0.person, now: now)] as Obj }]
        }
        try check("approvals.json", ["twins": twins, "rules": rules])
    }

    // MARK: What the C# engine wrote

    /// `vectors/csharp/*.json`, written by `VectorTests.cs` with `AM_WRITE_VECTORS=1`: sealed payloads, invites and pairing codes.
    /// `expect` holds the fields as the C# test typed them in, not as its engine wrote them.
    func testReadsWhatCSharpWrote() throws {
        let dir = Self.dir.appendingPathComponent("csharp")
        guard FileManager.default.fileExists(atPath: dir.path) else { throw XCTSkip("vectors/csharp does not exist: the C# tests write it") }
        let files = try FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil).filter { $0.pathExtension == "json" }
        XCTAssertFalse(files.isEmpty, "vectors/csharp has no files")
        for url in files {
            let f = try Self.read(url), file = "csharp/\(url.lastPathComponent)"
            func s(_ e: Obj, _ k: String) throws -> String { try XCTUnwrap(e[k] as? String, "\(file) \(e["name"] ?? "?"): \(k)") }
            func h(_ e: Obj, _ k: String) throws -> Data { Data(hex: try s(e, k)) }
            var people: [String: Obj] = [:]
            for p in f["people"] ?? [] { people[try s(p, "name")] = p }

            var kinds: Set<String> = []
            for e in f["payloads"] ?? [] {
                let at = "\(file), payloads, \"\(try s(e, "name"))\""
                let from = try XCTUnwrap(people[s(e, "from")], at), to = try XCTUnwrap(people[s(e, "to")], at)
                let body = Data(try s(e, "body").utf8)
                XCTAssertLessThanOrEqual(body.count, Envelope.maxBytes, at)
                let env = try JSONDecoder().decode(Envelope.self, from: body)
                XCTAssertEqual(env.from, Enc.b64u(try h(from, "public")), at)
                let key = try AMCrypto.pairKey(myPrivate: .init(rawRepresentation: h(to, "private")), theirPublic: h(from, "public"))
                let plain = try AMCrypto.open(env, key: key, recipientBox: s(to, "box"))
                XCTAssertTrue(plain.elementsEqual(try s(e, "plain").utf8), "\(at): the envelope opens to another text")
                let expect = try XCTUnwrap(e["expect"] as? NSDictionary, at)
                // The whole object, before any decoder: no field lost or added, no null, every type as typed in.
                XCTAssertEqual(try JSONSerialization.jsonObject(with: plain) as? NSDictionary, expect, at)
                let p = try JSONDecoder().decode(Payload.self, from: plain)
                XCTAssertEqual(outcome { try p.validate() }, "valid", at)
                XCTAssertEqual(try JSONSerialization.jsonObject(with: JSONEncoder().encode(p)) as? NSDictionary, expect, at)
                kinds.insert(p.kind.rawValue)
                // The decoder of the oldest releases (0.1.0 to 0.2.1): reads every kind they know, drops the three that came later.
                let old = try? JSONDecoder().decode(Payload021.self, from: plain)
                XCTAssertEqual(old != nil, p.kind != .receipt && p.kind != .rename && p.kind != .file, "\(at): the old decoder")
            }
            if f["payloads"] != nil {
                XCTAssertEqual(kinds, ["msg", "left", "pair-request", "pair-accept", "pair-reveal", "pair-reject", "name", "receipt", "rename", "file"], "\(file): kinds")
            }

            for e in f["invites"] ?? [] {
                let at = "\(file), invites, \"\(try s(e, "name"))\"", str = try s(e, "string")
                let now = Date(timeIntervalSince1970: Double(try XCTUnwrap(e["now_ms"] as? Int, at)) / 1000)
                let expect = try JSONDecoder().decode(InviteV2.self, from: JSONSerialization.data(withJSONObject: XCTUnwrap(e["expect"], at)))
                for input in [str, try s(e, "app_link"), try s(e, "web_link")] {
                    let r = try InviteV2.parse(input, now: now)
                    XCTAssertEqual(r.invite, expect, at); XCTAssertEqual(r.inviteString, str, at)
                }
                XCTAssertEqual(try s(e, "app_link"), InviteV2.linkPrefix + str, at); XCTAssertEqual(try s(e, "web_link"), InviteV2.webBase + "#" + str, at)
                let k = try XCTUnwrap(Enc.fromB64u(expect.k), at), key = try XCTUnwrap(Enc.fromB64u(expect.key), at)
                XCTAssertEqual(expect.c, Enc.b64u(InviteV2.commitment(nI: try h(e, "nonce"), keyRaw: key, k: k)), at)
                XCTAssertEqual(try s(e, "send_token"), InviteV2.sendToken(k: k), at); XCTAssertEqual(try s(e, "hash"), InviteV2.inviteHash(k: k), at)
            }

            for e in f["sas"] ?? [] {
                let at = "\(file), sas, \"\(try s(e, "name"))\""
                let r = try AMCrypto.sas(inviteString: s(e, "invite_string"), inviterKeyRaw: h(e, "inviter_key"), acceptorKeyRaw: h(e, "acceptor_key"), nI: h(e, "nonce_i"), nA: h(e, "nonce_a"), k: h(e, "k"),
                                         acceptorBox: s(e, "box"), acceptorRelay: s(e, "relay"))
                XCTAssertEqual(try s(e, "t"), Enc.hex(r.t), at); XCTAssertEqual(try s(e, "code"), PairingCode.display(r.code), at)
            }
        }
    }
}

private extension Data {
    /// The files hold raw bytes as hex, so that no code under test is needed to read them.
    init(hex: String) {
        let c = Array(hex.utf8)
        precondition(c.count % 2 == 0, "odd hex")
        self.init(stride(from: 0, to: c.count, by: 2).map { UInt8(String(decoding: c[$0..<$0 + 2], as: UTF8.self), radix: 16)! })
    }
}
