import EskelehModels
import ImageIO
import SwiftUI

struct ProjectLogo: Sendable {
    let image: CGImage
    let plate: Double?
    let muted: CGImage
    let paused: CGImage

    static func decode(_ url: URL) -> ProjectLogo? {
        var image: CGImage
        if url.pathExtension.lowercased() == "svg" {
            guard let svg = NSImage(contentsOf: url), svg.size.width > 0, svg.size.height > 0 else { return nil }
            let ratio = 64 / max(svg.size.width, svg.size.height)
            let rect = CGRect(
                x: 0, y: 0, width: round(svg.size.width * ratio), height: round(svg.size.height * ratio))
            guard let ctx = context(Int(rect.width), Int(rect.height)) else { return nil }
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = NSGraphicsContext(cgContext: ctx, flipped: false)
            svg.draw(in: rect)
            NSGraphicsContext.restoreGraphicsState()
            guard let result = ctx.makeImage() else { return nil }
            image = result
        } else {
            guard let src = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
            let options: [CFString: Any] = [
                kCGImageSourceThumbnailMaxPixelSize: 64, kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true, kCGImageSourceShouldCacheImmediately: true,
            ]
            guard let result = CGImageSourceCreateThumbnailAtIndex(src, 0, options as CFDictionary) else {
                return nil
            }
            image = result
        }
        // App icons with their own rounded square fill the tile; loose marks get a plate behind them.
        let badge = trimmed(image).flatMap { isRoundedSquare($0) ? $0 : nil }
        if let badge { image = badge }
        guard let ctx = context(16, 16), let bytes = ctx.data?.assumingMemoryBound(to: UInt8.self) else {
            return nil
        }
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: 16, height: 16))
        var alpha = 0
        var light = 0
        for i in stride(from: 0, to: 1024, by: 4) {
            alpha += Int(bytes[i + 3])
            light += Int(bytes[i]) + Int(bytes[i + 1]) + Int(bytes[i + 2])
        }
        guard alpha > 0 else { return nil }
        let full = badge != nil
        // Keep alpha intact, including anti-aliased edges of transparent marks.
        guard let surface = context(image.width, image.height),
            let rgba = surface.data?.assumingMemoryBound(to: UInt8.self)
        else { return nil }
        surface.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        func desaturate(_ percent: Int) -> CGImage {
            for i in stride(from: 0, to: image.width * image.height * 4, by: 4) {
                let luma = (Int(rgba[i]) * 54 + Int(rgba[i + 1]) * 183 + Int(rgba[i + 2]) * 19) / 256
                for c in i...i + 2 {
                    rgba[c] = UInt8((Int(rgba[c]) * percent + luma * (100 - percent)) / 100)
                }
            }
            return surface.makeImage() ?? image
        }
        let paused = desaturate(40)
        return ProjectLogo(
            image: image, plate: full ? nil : (light > alpha * 3 / 2 ? 0.16 : 0.96), muted: desaturate(0),
            paused: paused)
    }
    /// The image without its transparent margins.
    private static func trimmed(_ image: CGImage) -> CGImage? {
        let (w, h) = (image.width, image.height)
        guard let ctx = context(w, h), let bytes = ctx.data?.assumingMemoryBound(to: UInt8.self) else { return nil }
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        var (left, top, right, bottom) = (w, h, -1, -1)
        for y in 0..<h {
            for x in 0..<w where bytes[(y * w + x) * 4 + 3] > 127 {
                left = min(left, x); right = max(right, x); top = min(top, y); bottom = max(bottom, y)
            }
        }
        guard right >= left, bottom >= top else { return nil }
        return image.cropping(to: CGRect(x: left, y: top, width: right - left + 1, height: bottom - top + 1))
    }
    /// Opaque close to all four corners, which a circle or a free-form mark is not.
    private static func isRoundedSquare(_ image: CGImage) -> Bool {
        let (w, h) = (Double(image.width), Double(image.height))
        guard abs(w - h) <= max(w, h) * 0.06, let ctx = context(16, 16),
            let bytes = ctx.data?.assumingMemoryBound(to: UInt8.self)
        else { return false }
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: 16, height: 16))
        let corners = [(1, 1), (14, 1), (1, 14), (14, 14)].allSatisfy { bytes[($0.1 * 16 + $0.0) * 4 + 3] > 170 }
        let covered = (0..<256).filter { bytes[$0 * 4 + 3] > 170 }.count
        return corners && covered > 225
    }
    private static func context(_ width: Int, _ height: Int) -> CGContext? {
        guard width > 0, height > 0 else { return nil }
        return CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
    }
}

actor LogoStore {
    static let shared = LogoStore()
    private var cache: [String: (Date, ProjectLogo?)] = [:]
    func load(_ paths: [String]) -> [String: ProjectLogo] {
        var result = [String: ProjectLogo]()
        let wanted = Set(paths)
        cache = cache.filter { wanted.contains($0.key) }
        for path in wanted {
            let url = URL(fileURLWithPath: path)
            guard
                let date = try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
            else { continue }
            if cache[path]?.0 != date { cache[path] = (date, autoreleasepool { ProjectLogo.decode(url) }) }
            result[path] = cache[path]?.1
        }
        return result
    }
}

extension Tech {
    var tint: Color {
        switch self {
        case .next, .bun: .primary
        case .docker: Color(red: 0.06, green: 0.51, blue: 0.96)
        case .vite, .php: Color(red: 0.47, green: 0.29, blue: 0.91)
        case .go, .reactRouter, .flutter, .tauri: Color(red: 0, green: 0.56, blue: 0.69)
        case .node: Color(red: 0.15, green: 0.55, blue: 0.27)
        case .python: Color(red: 0.18, green: 0.43, blue: 0.65)
        case .swift, .rust: Color(red: 0.91, green: 0.33, blue: 0.13)
        case .nest, .turbo: .pink
        default: .indigo
        }
    }
}
struct ProjectTile: View {
    let row: Entry
    let logo: ProjectLogo?
    @Environment(\.colorScheme) var scheme
    var tech: Tech { row.p?.tech ?? (row.s?.docker == true ? .docker : .unknown) }
    var state: RunState? { row.s?.state }
    var body: some View {
        ZStack {
            if let logo {
                if let tone = logo.plate { Color(white: tone) }
                Image(
                    decorative: state == nil ? logo.muted : state == .running ? logo.image : logo.paused, scale: 2
                ).resizable().scaledToFit().padding(logo.plate == nil ? 0 : 4)
            } else {
                if state != nil {
                    tech.tint
                    if state != .running { Color(white: 0.42).opacity(0.6) }
                } else {
                    Color.primary.opacity(0.055)
                }
                glyph(row.p == nil && tech == .unknown ? "device-desktop" : tech.icon, 20)
                    .foregroundStyle(
                        state == nil
                            ? Color.secondary
                            : ((tech == .next || tech == .bun) && scheme == .dark ? .black : .white))
            }
        }.frame(width: 30, height: 30).compositingGroup().clipShape(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
        )

        .opacity(state == nil && logo != nil ? (logo?.plate == nil ? 0.49 : 0.34) : 1)
        .overlay(alignment: .bottomTrailing) {
            if state == .paused || state == .failed {
                glyph(state == .paused ? "player-pause" : "x", 10).foregroundStyle(.white)
                    .frame(width: 14, height: 14).background(
                        state == .paused ? Color(white: 0.26) : .red, in: Circle()
                    )
                    .overlay(Circle().stroke(Color(nsColor: .windowBackgroundColor), lineWidth: 1.5)).offset(
                        x: 3, y: 2)
            }
        }.accessibilityHidden(true)
    }
}
