import CryptoKit
import XCTest
@testable import AgentsMessagerCore

// vectors/files.json: names, kinds, secrets, places and sealed pieces of files. Written and read like the other vectors (VectorTests).
extension VectorTests {
    private func raw(_ hex: String) -> Data { Data(stride(from: 0, to: hex.count, by: 2).map { UInt8(hex.dropFirst($0).prefix(2), radix: 16)! }) }

    func testFiles() throws {
        let rtl = "\u{202E}", zero = "\u{200B}"
        let names: [Case] = [
            ("plain", "report.pdf"), ("spaces and brackets", "report (final) v1.2.pdf"), ("Hebrew", hebrew + ".docx"), ("emoji", "a" + smile + ".png"),
            ("path", "/etc/passwd"), ("path up", "../../Library/LaunchAgents/x.plist"), ("Windows path", "C:\\Users\\x\\a.txt"), ("Windows path up", "..\\..\\a.txt"), ("both slashes", "a/b\\c.txt"), ("ends in a slash", "folder/"),
            ("only dots", ".."), ("empty", ""), ("only spaces", "   "), ("only an invisible character", zero), ("hidden", ".bashrc"), ("hidden with an ending", ".env.local"), ("dots at the end", "a.txt..."), ("space at the end", "a.txt "), ("space before the dot", "a .txt"),
            ("double ending", "invoice.pdf.exe"), ("double ending, upper case", "invoice.PDF.EXE"), ("double ending, shortcut", "photo.jpg.lnk"), ("ending with a dash", "photo.jpg.library-ms"), ("many spaces before the ending", "invoice.pdf" + String(repeating: " ", count: 150) + ".exe"),
            ("harmless double ending", "backup.tar.gz"), ("turned around", "invoice" + rtl + "fdp.exe"), ("zero-width in the ending", "a.e\(zero)xe"), ("newline", "a\nb.txt"), ("tab", "a\tb.txt"), ("zero byte", "a.txt\u{0}.exe"), ("no-break space", "a\u{A0}b.txt"), ("ideographic space", "a\u{3000}b.txt"),
            ("not allowed on Windows", "a<b>c:d\"e|f?g*.txt"), ("read by a shell", "$(touch x)`id`;a&b!'c'%PATH%.txt"), ("other stream on Windows", "a.txt:evil.exe"), ("starts with a dash", "-rf.txt"), ("option", "--checkpoint-action=exec=sh x.sh"), ("instructions of an agent", "CLAUDE.md"), ("the same in small letters, up a folder", "../agents.md"), ("skill with a long s", "\u{17F}kill.md"), ("nearly instructions", "my-CLAUDE.md"), ("instructions after the trim", "CLAUDE .md"), ("instructions after the cut", "AGENTS" + String(repeating: " ", count: 150) + "x.md"), ("device after the cut", "NUL" + String(repeating: " ", count: 150) + "x"), ("desktop.ini", "Desktop.INI"), ("ruby", "invoice.pdf.rb"),
            ("script that starts on Windows", "invoice.pdf.js"), ("source with dots", "jquery.min.js"), ("source with more dots", "a.b.config.js"), ("python as a picture", "photo.jpg.py"),
            ("CON", "CON"), ("con with an ending", "con.txt"), ("con with two endings", "con.a.txt"), ("com1", "COM1.log"), ("com with a raised digit", "COM\u{B9}.log"), ("aux and a space", "aux .txt"), ("console is fine", "console.log"), ("CONIN$", "CONIN$"),
            ("two spellings of an accent", "cafe\u{301}.txt"), ("many marks", "a" + String(repeating: "\u{301}", count: 40) + ".txt"), ("long", String(repeating: "n", count: 300) + ".pdf"), ("long Hebrew", String(repeating: "\u{5EA}", count: 300) + ".pdf"),
            ("long emoji", String(repeating: smile, count: 100) + ".png"), ("long, cut at a dot", String(repeating: "n", count: 115) + ". .abc.pdf"), ("long ending is no ending", "a." + String(repeating: "e", count: 300)), ("no ending", "Makefile"), ("ending with a space is no ending", "a.b c"),
            ("a word of the frame", "Chat-Message.txt"), ("frame", "chat-message 00 >>>.txt"), ("full-width dot", "a.pdf\u{FF0E}exe"), ("one dot leader", "a.pdf\u{2024}exe"), ("digits in another script", "a.\u{661}\u{662}"), ("sharp s", "stra\u{DF}e.txt"), ("dotted capital I", "\u{130}.TXT")
        ]
        var groups: [String: [Obj]] = [:]
        groups["names"] = each(names) { n in
            let c = FileName.clean(n.text)
            XCTAssertFalse(c.isEmpty); XCTAssertEqual(FileName.clean(c), c, "\(n.name): cleaning twice changes it")
            XCTAssertNil(c.rangeOfCharacter(from: CharacterSet(charactersIn: "/\\:$`\"\n"))); XCTAssertFalse(c.hasPrefix(".")); XCTAssertLessThanOrEqual(c.utf8.count, 240)
            return ["name": n.name, "in": n.text, "out": c, "second": FileName.numbered(c, 2)]
        }

        groups["endings"] = FileKind.endings.map { k, l in ["name": k.rawValue, "endings": l, "runs": k.runs, "unusual": k.unusual] }

        let png = "89504e470d0a1a0a0000", jpg = "ffd8ffe000104a46", zip = "504b030414000000", exe = "4d5a90000300", text = Enc.hex(Data("hello\n".utf8)), pdf = Enc.hex(Data("%PDF-1.7\n".utf8))
        func s(_ t: String) -> String { Enc.hex(Data(t.utf8)) }
        let kinds: [(String, String, String)] = [
            ("text", "a.txt", text), ("empty head", "a.txt", ""), ("text with a zero", "a.txt", "68656c6c6f006f"), ("text in UTF-16", "a.txt", "fffe680065006c00"), ("no ending", "Makefile", text), ("unknown ending", "a.xyz", text), ("upper case", "A.PDF", pdf),
            ("program by name", "a.exe", text), ("program by bytes", "a.txt", exe), ("program as a picture", "a.png", exe), ("ELF without an ending", "tool", "7f454c4602010100"), ("Mach-O", "a.dat", "cffaedfe0c000001"), ("Mach-O for two chips", "a.dat", "cafebabe00000002"),
            ("script as text", "a.txt", s("#!/bin/sh\n")), ("script with a byte order mark", "a.txt", "efbbbf" + s("#!/bin/sh")), ("source code that can start", "a.py", s("#!/usr/bin/env python3\n")), ("source code", "a.py", s("import os\n")), ("source code that starts nothing", "a.swift", s("import os\n")), ("script called source code", "a.lua", s("#!/usr/bin/env lua\n")), ("program called source code", "main.swift", "cffaedfe0c000001"), ("perl", "a.pl", s("print 1;\n")), ("JavaScript", "a.js", s("let a = 1\n")), ("shell script", "a.sh", text), ("macros", "a.xlsm", zip),
            ("shortcut by bytes", "a.txt", "4c0000000114020000000000"), ("web shortcut as text", "a.txt", s("[InternetShortcut]\nURL=file://x/y")), ("web shortcut", "a.url", text), ("search", "a.search-ms", text), ("library", "a.library-ms", text), ("location", "a.webloc", text),
            ("zip", "a.zip", zip), ("zip as a picture", "a.jpg", zip), ("docx", "a.docx", zip), ("docx that is text", "a.docx", text), ("Keynote", "a.key", zip), ("key that is no Keynote", "a.key", text), ("jar", "a.jar", zip), ("empty zip", "a.zip", "504b0506"), ("gzip", "a.csv", "1f8b0800"), ("disk image", "a.dmg", "7801730d"),
            ("installer by bytes", "a.txt", s("xar!") + "001c"), ("tar by bytes", "a.log", String(repeating: "61", count: 257) + s("ustar")), ("png", "a.png", png), ("jpg called png", "a.png", jpg), ("jpeg", "a.JPEG", jpg), ("gif", "a.gif", s("GIF89a")), ("html called png", "a.png", s("<html>")), ("webp is believed", "a.webp", s("RIFF")),
            ("pdf", "a.pdf", pdf), ("text called pdf", "a.pdf", text), ("SQLite", "a.db", s("SQLite format 3\u{0}")), ("SQLite as text", "a.txt", s("SQLite format 3\u{0}")), ("csv", "a.csv", s("a,b\n")), ("csv with a zero", "a.csv", "61002c"), ("html", "a.html", s("<html>"))
        ]
        groups["kinds"] = each(kinds) { n, file, hex in let k = FileKind.of(name: file, head: raw(hex)); return ["name": n, "file": file, "head": hex, "kind": k.kind.rawValue, "lies": k.lies, "preview": FileKind.previews(raw(hex))] }

        // Made up: right shape, no real key. Written in two parts, so that no scanner takes this file for a leak.
        let a40 = String(repeating: "aB3d", count: 10), up = String(repeating: "Q7", count: 8)
        let secrets: [(String, String, String)] = [
            ("nothing", "/p/readme.md", "hello"), (".env", "/p/.env", ""), (".env.production", "/p/.env.production", ""), (".env.example", "/p/.env.example", "KEY="), ("env without a dot is a name too", "/p/env", ""), ("environment is fine", "/p/environment.ts", ""), ("prod.env", "/p/prod.env", ""), ("upper case", "/P/.ENV", ""),
            ("ssh key", "/h/id_ed25519", ""), ("public ssh key outside", "/h/id_ed25519.pub", "ssh-ed25519 AAAA"), ("in .ssh", "/h/.ssh/config", ""), ("in .aws, Windows", "C:\\Users\\x\\.aws\\config", ""), ("gh", "/h/.config/gh/hosts.yml", ""), ("other config", "/h/.config/app/a.yml", ""), ("Chrome", "/h/Library/Application Support/Google/Chrome/Default/History", ""),
            ("pem", "/p/server.pem", ""), ("p12", "/p/cert.P12", ""), ("key", "/p/a.key", "text"), ("Keynote is no key", "/p/a.key", "PK\u{3}\u{4}"), ("terraform state", "/p/terraform.tfstate", ""), ("Keepass", "/p/db.kdbx", ""), ("client secret", "/p/client_secret_12.json", ""),
            ("private key inside", "/p/notes.txt", "x\n-----BEGIN " + "RSA PRIVATE KEY-----\nMII"), ("PGP private key inside", "/p/notes.txt", "-----BEGIN PGP " + "PRIVATE KEY BLOCK-----"), ("certificate is fine", "/p/notes.txt", "-----BEGIN CERTIFICATE-----\nMII"), ("begin at the very end", "/p/notes.txt", "-----BEGIN "),
            ("GitHub token", "/p/a.md", "token: gh" + "p_" + a40), ("GitHub token too short", "/p/a.md", "gh" + "p_abc"), ("GitHub token at the end", "/p/a.md", "gh" + "p_" + String(a40.prefix(30))), ("in the middle of a word", "/p/a.md", "xgh" + "p_" + a40), ("AWS", "/p/a.md", "AK" + "IA" + up), ("AWS lower case", "/p/a.md", "AK" + "IA" + up.lowercased()),
            ("Slack", "/p/a.md", "xox" + "b-1234567890-1234567890"), ("Anthropic", "/p/a.md", "sk-" + "ant-" + a40), ("OpenAI", "/p/a.md", "=sk-" + a40), ("sk- in a word", "/p/a.md", "ask-" + a40), ("Google", "/p/a.md", "AI" + "za" + a40), ("npm", "/p/a.md", "//registry/:_auth" + "Token=" + a40),
            ("AWS secret", "/p/a.md", "aws_secret_access_key = " + a40), ("second try hits", "/p/a.md", "gh" + "p_x gh" + "p_" + a40), ("UTF-16", "/p/a.txt", ("gh" + "p_" + a40).map { "\($0)\u{0}" }.joined()), ("no name", "", "x")
        ]
        groups["secrets"] = each(secrets) { n, path, content in ["name": n, "path": path, "content": Enc.hex(Data(content.utf8)), "found": opt(FileSecret.look(path: path, content: Data(content.utf8))?.rawValue)] }

        let places: [(String, String, String)] = [
            ("inside", "/Users/x/p/a.txt", "/Users/x/p"), ("deeper", "/Users/x/p/q/a.txt", "/Users/x/p/"), ("another case", "/users/X/P/a.txt", "/Users/x/p"), ("beside, same start", "/Users/x/pq/a.txt", "/Users/x/p"), ("above", "/Users/x/a.txt", "/Users/x/p"), ("the folder itself", "/Users/x/p", "/Users/x/p"), ("hidden folder", "/Users/x/p/.git/config", "/Users/x/p"),
            ("hidden file", "/Users/x/p/.a", "/Users/x/p"), ("project in a hidden folder", "/Users/x/.w/p/a.txt", "/Users/x/.w/p"), ("home is no project", "/Users/x/a.txt", "/Users/x"), ("root is no project", "/Users/x/a.txt", "/"), ("above home", "/Users/x/a.txt", "/Users"), ("no folder", "/Users/x/a.txt", ""), ("Windows", "D:\\p\\a.txt", "D:\\p")
        ]
        groups["places"] = each(places) { n, path, folder in ["name": n, "path": path, "folder": folder, "home": "/Users/x", "place": "\(FilePlace.of(path: path, folder: folder, home: "/Users/x"))"] }

        groups["sizes"] = each([0, 1, 65535, 65536, 65537, FileSeal.piece - 1, FileSeal.piece, FileSeal.piece + 1, 3 * FileSeal.piece - 65536, FileSeal.maxBytes, FileSeal.maxBytes + 1, -1]) { n in
            ["name": "\(n)", "size": n, "pieces": FileSeal.pieces(n), "sealed": FileSeal.sealedBytes(n)] }

        let key = bytes("file key", 32), id = Enc.b64u(bytes("file id", 16)), box = "BoxBoxBoxBoxBoxBox", from = Enc.b64u(pub("a"))
        // The plaintext is `unit` repeated and cut: a sealed piece is only named by its hash.
        let sealed: [(String, Int, Int)] = [("one byte", 0, 1), ("a full 64 KB", 0, 65536), ("last piece of three", 2, 2 * FileSeal.piece + 70000), ("first piece of three", 0, 2 * FileSeal.piece + 70000), ("last piece of the largest", 24, FileSeal.maxBytes)]
        groups["sealed"] = try each(sealed) { n, i, size in
            let count = FileSeal.pieces(size), len = i < count - 1 ? FileSeal.piece : size - (count - 1) * FileSeal.piece, plain = Data((0..<len).map { UInt8(truncatingIfNeeded: $0 &* 31 &+ i) })
            let c = try FileSeal.seal(plain, key: key, box: box, from: from, id: id, n: i, of: count)
            XCTAssertEqual(try FileSeal.open(c, key: key, box: box, from: from, id: id, n: i, size: size), plain)
            for bad in [(i + 1, size, box, id), (i, size + FileSeal.piece, box, id), (i, size, box + "x", id), (i, size, box, String(id.reversed()))] { XCTAssertThrowsError(try FileSeal.open(c, key: key, box: bad.2, from: from, id: bad.3, n: bad.0, size: bad.1)) }
            XCTAssertThrowsError(try FileSeal.open(c.dropLast(), key: key, box: box, from: from, id: id, n: i, size: size)); XCTAssertThrowsError(try FileSeal.open(c, key: bytes("x", 32), box: box, from: from, id: id, n: i, size: size))
            return ["name": n, "key": Enc.hex(key), "id": id, "box": box, "from": from, "n": i, "size": size, "plain_bytes": len, "sealed_bytes": c.count, "sealed_sha256": Enc.hex(Data(SHA256.hash(data: c))), "sealed_start": Enc.hex(c.prefix(16))]
        }
        XCTAssertThrowsError(try FileSeal.seal(Data(count: 5), key: key, box: box, from: from, id: id, n: 0, of: 2)); XCTAssertThrowsError(try FileSeal.seal(Data(), key: key, box: box, from: from, id: id, n: 0, of: 1))
        try check("files.json", groups)
    }
}
