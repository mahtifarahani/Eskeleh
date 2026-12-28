import Foundation

/// Finds a project's own icon (favicon, app icon or logo) among the usual places.
enum ProjectIcon {
    /// Folders inside a package, most likely first. "" is the package itself.
    private static let folders = [
        "public", "static", "app", "src/app", "assets", "assets/images", "media",
        "public/icons", "public/pwa", "public/static", "public/assets", "src/public", "src/assets",
        "src-tauri/icons", "Resources", ".wordpress-org", "",
    ]
    private static let extensions: Set<String> = ["png", "svg", "ico", "icns", "jpg", "jpeg", "webp"]
    /// Icons that come with a starter template and say nothing about the project.
    private static let templateNames: Set<String> = ["vite.svg", "next.svg", "vercel.svg", "react.svg", "svelte.svg"]

    /// `packages` in the order to try. The first one that has any icon wins.
    static func find(in packages: [URL]) -> String? {
        for package in packages {
            var best: (rank: Int, path: String)?
            for (index, folder) in folders.enumerated() {
                let url = folder.isEmpty ? package : package.appendingPathComponent(folder)
                guard let names = try? FileManager.default.contentsOfDirectory(atPath: url.path) else { continue }
                for name in names {
                    guard let score = score(name) else { continue }
                    let rank = score * 100 + index
                    if best == nil || rank < best!.rank || (rank == best!.rank && name < (best!.path as NSString).lastPathComponent) {
                        best = (rank, url.appendingPathComponent(name).path)
                    }
                }
            }
            if let best { return best.path }
        }
        return nil
    }

    /// Lower is better. nil means the file is not an icon, or is too small to look good.
    static func score(_ fileName: String) -> Int? {
        let name = fileName.lowercased()
        guard !templateNames.contains(name) else { return nil }
        let ext = (name as NSString).pathExtension
        guard extensions.contains(ext) else { return nil }
        let stem = (name as NSString).deletingPathExtension
        let size = pixelSize(stem)
        if let size, size < 48 { return nil }

        if stem.hasPrefix("apple-touch-icon") { return 0 }
        if stem.hasPrefix("appicon") { return size.map { $0 >= 128 } == false ? 4 : 0 }
        if stem.hasPrefix("icon-") || stem.hasPrefix("pwa-") || stem.hasPrefix("android-chrome-") {
            guard let size else { return nil }
            return size >= 128 ? 1 : 5
        }
        switch stem {
        case "icon": return ext == "ico" ? 6 : 2
        case "favicon": return ext == "svg" ? 3 : ext == "ico" ? 7 : 6
        // Often a wide wordmark, so only when nothing better exists.
        case "logo": return 8
        default: return nil
        }
    }

    /// "icon-192x192" → 192, "favicon-16x16" → 16, "icon" → nil.
    private static func pixelSize(_ stem: String) -> Int? {
        stem.split(whereSeparator: { "-_@x".contains($0) }).compactMap { Int($0) }.first
    }
}
