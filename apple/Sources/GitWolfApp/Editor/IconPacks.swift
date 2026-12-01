import GitWolfCore
import SwiftUI

struct PackIcon: View {
    let pack: IconPack
    let path: String
    let isFolder: Bool
    var size: CGFloat = 16
    var expanded = false
    var allowExtensionTheme = true

    private var name: String { ((path.hasSuffix("/") ? String(path.dropLast()) : path) as NSString).lastPathComponent }
    private var icon: FileIcon { isFolder ? FileIcons.folderIcon(named: name) : FileIcons.icon(forPath: path) }
    private var ext: String { (name as NSString).pathExtension.lowercased() }

    var body: some View {
        if allowExtensionTheme, let icon = ExtensionManager.shared.icon(themeID: EditorSettings.shared.iconThemeID, name: name, isFolder: isFolder, expanded: expanded) {
            ThemedIcon(icon: icon, size: size)
        } else {
            packBody
        }
    }

    @ViewBuilder private var packBody: some View {
        switch pack {
        case .colourful:
            FileIconView(icon: icon, size: size)
        case .tiles:
            tile
        case .outline:
            symbol(isFolder ? "folder" : outlineSymbol, .tint)
        case .monoLogos:
            monoLogo
        case .dots:
            if isFolder { symbol("folder", .secondary) } else {
                Circle().fill(Color(hex: icon.color)).frame(width: size * 0.42, height: size * 0.42).frame(width: size, height: size)
            }
        case .classic:
            symbol(isFolder ? "folder.fill" : "doc.fill", isFolder ? Color(hex: 0x4FA3F7) : Color.secondary)
        case .monochrome:
            symbol(isFolder ? "folder" : "doc.text", .secondary)
        case .minimal:
            if isFolder { symbol("folder", .secondary) }
        }
    }

    private func symbol<S: ShapeStyle>(_ name: String, _ style: S) -> some View {
        Image(systemName: name).font(.system(size: size * 0.82)).foregroundStyle(style).frame(width: size, height: size)
    }

    @ViewBuilder private var tile: some View {
        if isFolder {
            symbol("folder.fill", Color(hex: icon.color))
        } else {
            let label = ext.isEmpty ? String(name.prefix(1)).uppercased() : String(ext.prefix(3)).uppercased()
            RoundedRectangle(cornerRadius: size * 0.24, style: .continuous).fill(Color(hex: icon.color))
                .frame(width: size, height: size)
                .overlay(
                    Text(label).font(.system(size: size * (label.count > 2 ? 0.36 : 0.46), weight: .heavy, design: .rounded))
                        .foregroundStyle(icon.darkText ? Color.black.opacity(0.78) : .white).minimumScaleFactor(0.5).lineLimit(1))
        }
    }

    @ViewBuilder private var monoLogo: some View {
        if isFolder {
            symbol("folder", .secondary)
        } else if case .logo(let slug) = icon.glyph, let image = LanguageLogoImage.image(slug, hex: 0xA0A4AB) {
            Image(nsImage: image).resizable().scaledToFit().frame(width: size * 0.9, height: size * 0.9).frame(width: size, height: size)
        } else {
            symbol("doc.text", .secondary)
        }
    }

    private var outlineSymbol: String {
        switch ext {
        case "swift": "swift"
        case "json", "jsonc", "yml", "yaml", "toml", "ini", "plist": "curlybraces"
        case "md", "markdown", "txt", "rst": "text.alignleft"
        case "png", "jpg", "jpeg", "gif", "svg", "webp", "ico", "heic": "photo"
        case "html", "htm": "globe"
        case "css", "scss", "less": "paintbrush"
        case "sh", "bash", "zsh", "fish": "terminal"
        case "lock": "lock"
        case "pdf": "doc.richtext"
        case "zip", "gz", "tar", "tgz": "archivebox"
        case "js", "jsx", "ts", "tsx", "py", "rb", "go", "rs", "java", "kt", "c", "h", "cpp", "hpp", "cs", "php", "sql", "m", "mm": "chevron.left.forwardslash.chevron.right"
        default: "doc"
        }
    }
}
