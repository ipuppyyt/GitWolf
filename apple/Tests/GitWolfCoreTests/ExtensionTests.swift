import Compression
import Foundation
import Testing
@testable import GitWolfCore

@Suite struct ExtensionTests {
    private func makeVSIX(in dir: URL, files: [String: String]) throws -> URL {
        let fm = FileManager.default
        let staging = dir.appendingPathComponent("stage")
        for (path, text) in files {
            let url = staging.appendingPathComponent(path)
            try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try text.write(to: url, atomically: true, encoding: .utf8)
        }
        let out = dir.appendingPathComponent("test.vsix")
        let zip = Process()
        zip.executableURL = URL(fileURLWithPath: "/usr/bin/zip")
        zip.currentDirectoryURL = staging
        zip.arguments = ["-q", "-r", out.path, "."]
        try zip.run()
        zip.waitUntilExit()
        return out
    }

    private func temp() throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("gw-ext-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    @Test func parsesJSONWithCommentsAndTrailingCommas() {
        let text = """
        {
          // line comment
          "a": "http://x/*not a comment*/", /* block */
          "b": [1, 2,],
        }
        """
        let json = JSONC.parse(Data(text.utf8)) as? [String: Any]
        #expect(json?["a"] as? String == "http://x/*not a comment*/")
        #expect(json?["b"] as? [Int] == [1, 2])
    }

    @Test func installsVSIXAndReadsContributions() throws {
        let dir = try temp()
        defer { try? FileManager.default.removeItem(at: dir) }
        let manifest = """
        {"name":"cool","publisher":"acme","version":"1.2.0","displayName":"%name%","description":"A pack",
         "contributes":{"themes":[{"label":"Cool Night","uiTheme":"vs-dark","path":"./themes/night.json"}],
                        "languages":[{"id":"cool","aliases":["Cool"],"extensions":[".cool"],"configuration":"./lang.json"}],
                        "snippets":[{"language":"cool","path":"./snip.json"}],
                        "grammars":[{"language":"cool","scopeName":"source.cool","path":"./g.json"}]}}
        """
        let vsix = try makeVSIX(in: dir, files: [
            "extension/package.json": manifest,
            "extension/package.nls.json": #"{"name":"Cool Pack"}"#,
            "extension/themes/night.json": ##"{"colors":{"editor.background":"#101010"},"tokenColors":[]}"##,
            "extension.vsixmanifest": "<x/>",
        ])
        let store = ExtensionStore(root: dir.appendingPathComponent("store"))
        let item = try store.install(vsix: vsix)
        #expect(item.id == "acme.cool")
        #expect(item.displayName == "Cool Pack")
        #expect(item.themes == [ExtensionTheme(label: "Cool Night", dark: true, path: "./themes/night.json")])
        #expect(item.languages.first?.extensions == [".cool"])
        #expect(item.grammars.map(\.scopeName) == ["source.cool"] && !item.hasUnsupported && !item.runsCode)
        #expect(store.installed().map(\.id) == ["acme.cool"])

        let again = try store.install(vsix: vsix)
        #expect(store.installed().count == 1 && again.version == "1.2.0")

        store.setDisabled(["acme.cool"])
        #expect(store.disabled() == ["acme.cool"])
        store.uninstall(id: "acme.cool")
        #expect(store.installed().isEmpty && store.disabled().isEmpty)
    }

    @Test func rejectsFilesThatAreNotExtensions() throws {
        let dir = try temp()
        defer { try? FileManager.default.removeItem(at: dir) }
        let vsix = try makeVSIX(in: dir, files: ["hello.txt": "hi"])
        #expect(throws: ExtensionError.self) { try ExtensionStore(root: dir.appendingPathComponent("s")).install(vsix: vsix) }
    }

    @Test func convertsThemeWithInclude() throws {
        let dir = try temp()
        defer { try? FileManager.default.removeItem(at: dir) }
        try ##"{"colors":{"editor.background":"#1e1e1e","editor.foreground":"#ddd"},"tokenColors":[{"scope":"comment","settings":{"foreground":"#6A9955","fontStyle":"italic"}}]}"##
            .write(to: dir.appendingPathComponent("base.json"), atomically: true, encoding: .utf8)
        try """
        {"include":"./base.json","colors":{"editor.background":"#202020"},
         "tokenColors":[{"scope":["string","string.quoted"],"settings":{"foreground":"#CE9178"}},
                        {"scope":"constant.numeric, keyword.control","settings":{"foreground":"#B5CEA8"}}]}
        """.write(to: dir.appendingPathComponent("theme.json"), atomically: true, encoding: .utf8)
        let theme = try #require(VSCodeThemeConverter.convert(file: dir.appendingPathComponent("theme.json"), dark: true))
        #expect(theme.background == 0x202020)
        #expect(theme.foreground == 0xDDDDDD)
        #expect(theme.comment == 0x6A9955)
        #expect(theme.string == 0xCE9178)
        #expect(theme.number == 0xB5CEA8)
        #expect(theme.rules.contains { $0["token"] == "number" })
        #expect(theme.rules.first { $0["token"] == "comment" }?["fontStyle"] == "italic")
    }

    @Test func parsesSnippets() {
        let json = #"{"Log":{"prefix":["log","cl"],"body":["console.log($1);","$0"],"description":"Log it"},"Bad":{"prefix":"x"}}"#
        let snippets = ExtensionSnippets.parse(Data(json.utf8))
        #expect(snippets.count == 1)
        #expect(snippets[0].prefixes == ["log", "cl"])
        #expect(snippets[0].body == "console.log($1);\n$0")
    }

    @Test func parsesOpenVSXSearch() {
        let json = """
        {"extensions":[
          {"namespace":"dracula-theme","name":"theme-dracula","version":"2.24.3","displayName":"Dracula Official","description":"Dark theme","downloadCount":900,
           "files":{"download":"https://open-vsx.org/api/dracula-theme/theme-dracula/2.24.3/file/x.vsix"}},
          {"namespace":"evil","name":"http","version":"1","files":{"download":"http://example.com/x.vsix"}}
        ]}
        """
        let results = OpenVSX.parseSearch(Data(json.utf8))
        #expect(results.map(\.id) == ["dracula-theme.theme-dracula"])
        #expect(results[0].downloads == 900)
        #expect(OpenVSX.searchURL(query: "a b")?.absoluteString.contains("query=a%20b") == true)
    }
}

@Suite struct ExtensionDetailTests {
    @Test func parsesRegistryDetails() throws {
        let json = """
        {"namespace":"acme","name":"cool","version":"1.0.0","displayName":"Cool","description":"d","downloadCount":5,"averageRating":4.5,"reviewCount":2,
         "license":"MIT","repository":"https://github.com/acme/cool","homepage":"http://insecure.example","categories":["Themes"],"verified":true,
         "timestamp":"2024-09-06T03:29:53.212374Z",
         "files":{"icon":"https://open-vsx.org/i.png","readme":"https://open-vsx.org/r.md","manifest":"https://open-vsx.org/p.json","download":"https://open-vsx.org/x.vsix"}}
        """
        let d = try #require(OpenVSX.parseDetails(Data(json.utf8)))
        #expect(d.displayName == "Cool" && d.rating == 4.5 && d.verified)
        #expect(d.homepage == nil)
        #expect(d.repository != nil && d.readmeURL != nil && d.published != nil)
    }

    @Test func readsFeaturesFromManifest() throws {
        let json = #"{"main":"./out.js","contributes":{"themes":[{"label":"A"}],"languages":[{"id":"x","aliases":["X"]}],"grammars":[{}],"iconThemes":[{}],"commands":[{},{}]}}"#
        let f = try #require(ExtensionFeatures.parse(Data(json.utf8)))
        #expect(f.themes == ["A"] && f.languages == ["X"] && f.commands == 2 && f.supported)
        #expect(f.unsupportedParts.count == 1)
    }
}


@Suite struct GrammarAndIconTests {
    private func temp() throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("gw-g-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    @Test func convertsPlistGrammarToJSON() throws {
        let dir = try temp()
        defer { try? FileManager.default.removeItem(at: dir) }
        let plist = """
        <?xml version="1.0" encoding="UTF-8"?><plist version="1.0"><dict><key>scopeName</key><string>source.x</string>
        <key>patterns</key><array><dict><key>match</key><string>foo</string><key>name</key><string>keyword.x</string></dict></array></dict></plist>
        """
        try plist.write(to: dir.appendingPathComponent("x.tmLanguage"), atomically: true, encoding: .utf8)
        let json = try #require(GrammarLoader.json(from: dir.appendingPathComponent("x.tmLanguage")))
        let object = try #require(JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any])
        #expect(object["scopeName"] as? String == "source.x")
        #expect((object["patterns"] as? [[String: Any]])?.first?["name"] as? String == "keyword.x")
    }

    @Test func readsJSONCGrammar() throws {
        let dir = try temp()
        defer { try? FileManager.default.removeItem(at: dir) }
        try "{ // c\n \"scopeName\": \"source.y\", }".write(to: dir.appendingPathComponent("y.json"), atomically: true, encoding: .utf8)
        #expect(GrammarLoader.json(from: dir.appendingPathComponent("y.json"))?.contains("source.y") == true)
    }

    @Test func resolvesIcons() throws {
        let dir = try temp()
        defer { try? FileManager.default.removeItem(at: dir) }
        let theme = """
        {"iconDefinitions":{"f":{"iconPath":"./i/file.svg"},"d":{"iconPath":"./i/dir.svg"},"de":{"iconPath":"./i/dir-open.svg"},"sw":{"iconPath":"./i/swift.svg"},"rd":{"iconPath":"./i/readme.svg"},"gz":{"iconPath":"./i/tgz.svg"}},
         "file":"f","folder":"d","folderExpanded":"de","fileExtensions":{"swift":"sw","tar.gz":"gz"},"fileNames":{"README.md":"rd"}}
        """
        try theme.write(to: dir.appendingPathComponent("t.json"), atomically: true, encoding: .utf8)
        let index = try #require(IconThemeIndex(file: dir.appendingPathComponent("t.json")))
        func name(_ i: IconThemeIcon?) -> String? { if case .image(let u)? = i { u.lastPathComponent } else { nil } }
        #expect(name(index.icon(forName: "main.swift", isFolder: false)) == "swift.svg")
        #expect(name(index.icon(forName: "readme.md", isFolder: false)) == "readme.svg")
        #expect(name(index.icon(forName: "a.b.tar.gz", isFolder: false)) == "tgz.svg")
        #expect(name(index.icon(forName: "zzz.unknown", isFolder: false)) == "file.svg")
        #expect(name(index.icon(forName: "src", isFolder: true)) == "dir.svg")
        #expect(name(index.icon(forName: "src", isFolder: true, expanded: true)) == "dir-open.svg")
    }
}


@Suite struct IconFontTests {
    @Test func resolvesGlyphIcons() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("gw-f-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let theme = """
        {"fonts":[{"id":"seti","src":[{"path":"./seti.woff","format":"woff"}],"size":"150%"}],
         "iconDefinitions":{"_f":{"fontCharacter":"\\\\E001","fontColor":"#519aba"},"_s":{"fontCharacter":"\\\\E002","fontSize":"120%"}},
         "file":"_f","fileExtensions":{"swift":"_s"}}
        """
        try theme.write(to: dir.appendingPathComponent("t.json"), atomically: true, encoding: .utf8)
        let index = try #require(IconThemeIndex(file: dir.appendingPathComponent("t.json")))
        #expect(index.icon(forName: "a.swift", isFolder: false) == .glyph(font: dir.appendingPathComponent("seti.woff").standardizedFileURL, character: "\u{E002}", color: nil, scale: 1.2))
        if case .glyph(_, let ch, let color, _)? = index.icon(forName: "x.zzz", isFolder: false) { #expect(ch == "\u{E001}" && color == "#519aba") } else { Issue.record("no glyph") }
    }

    @Test func convertsWOFFToSFNT() throws {
        func be32(_ v: Int) -> [UInt8] { [UInt8((v >> 24) & 255), UInt8((v >> 16) & 255), UInt8((v >> 8) & 255), UInt8(v & 255)] }
        func be16(_ v: Int) -> [UInt8] { [UInt8((v >> 8) & 255), UInt8(v & 255)] }
        let original = Array("hello hello hello hello hello hello".utf8)
        var packed = [UInt8](repeating: 0, count: 200)
        let size = original.withUnsafeBufferPointer { src in packed.withUnsafeMutableBufferPointer { dst in
            compression_encode_buffer(dst.baseAddress!, 200, src.baseAddress!, original.count, nil, COMPRESSION_ZLIB)
        } }
        let zlib = [UInt8(0x78), 0x9C] + packed.prefix(size) + [0, 0, 0, 0]
        let header = be32(0x774F4646) + be32(0x00010000) + be32(0) + be16(1) + be16(0) + be32(0) + [UInt8](repeating: 0, count: 24)
        let entry = Array("test".utf8) + be32(44 + 20) + be32(zlib.count) + be32(original.count) + be32(1234)
        let woff = Data(header + entry + zlib)
        let sfnt = try #require(WOFFConverter.sfnt(from: woff))
        #expect(Array(sfnt.prefix(4)) == be32(0x00010000))
        #expect(Array(sfnt[12..<16]) == Array("test".utf8))
        #expect(Array(sfnt.suffix(original.count + (4 - original.count % 4) % 4).prefix(original.count)) == original)
    }
}
