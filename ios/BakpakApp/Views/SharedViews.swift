import SwiftUI
import ImageIO

/// Loads listing photos once, shrinks them off the main thread and keeps them in memory,
/// so scrolling back or opening a listing shows them right away.
actor ListingImageLoader {
    static let shared = ListingImageLoader()
    static let cardPixels = 700
    static let heroPixels = 1400
    static let zoomPixels = 3000

    private nonisolated(unsafe) static let memory: NSCache<NSString, UIImage> = {
        let cache = NSCache<NSString, UIImage>()
        cache.totalCostLimit = 150 * 1024 * 1024
        return cache
    }()

    private static let session: URLSession = {
        let config = URLSessionConfiguration.default
        config.urlCache = URLCache(memoryCapacity: 0, diskCapacity: 300 * 1024 * 1024, directory: nil)
        // Every upload gets its own file name, so a saved photo never goes stale.
        config.requestCachePolicy = .returnCacheDataElseLoad
        return URLSession(configuration: config)
    }()

    private var inFlight: [String: Task<UIImage?, Never>] = [:]

    private static func key(_ url: String, _ pixels: Int) -> String { "\(pixels)|\(url)" }

    /// The photo at this size, or the sharpest other size already in memory.
    nonisolated static func cached(_ url: String, pixels: Int) -> UIImage? {
        for size in [pixels, zoomPixels, heroPixels, cardPixels] {
            if let image = memory.object(forKey: key(url, size) as NSString) { return image }
        }
        return nil
    }

    func image(_ url: String, pixels: Int) async -> UIImage? {
        let key = Self.key(url, pixels)
        if let hit = Self.memory.object(forKey: key as NSString) { return hit }
        if let running = inFlight[key] { return await running.value }
        guard let remote = URL(string: url) else { return nil }
        let task = Task.detached(priority: .userInitiated) { () -> UIImage? in
            guard let (data, response) = try? await Self.session.data(from: remote),
                  (response as? HTTPURLResponse)?.statusCode == 200,
                  let image = Self.downsample(data, pixels: pixels) else { return nil }
            let cost = (image.cgImage?.bytesPerRow ?? 0) * (image.cgImage?.height ?? 0)
            Self.memory.setObject(image, forKey: key as NSString, cost: cost)
            return image
        }
        inFlight[key] = task
        let image = await task.value
        inFlight[key] = nil
        return image
    }

    private static func downsample(_ data: Data, pixels: Int) -> UIImage? {
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: pixels,
        ]
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else { return nil }
        return UIImage(cgImage: cgImage)
    }
}

/// Listing photo that fills its frame by default, backed by `ListingImageLoader`.
struct ListingImage<Placeholder: View>: View {
    let url: String?
    var pixels = ListingImageLoader.cardPixels
    var contentMode: ContentMode = .fill
    @ViewBuilder let placeholder: () -> Placeholder
    @State private var loaded: (url: String, image: UIImage)?

    private var current: UIImage? {
        guard let url else { return nil }
        if let loaded, loaded.url == url { return loaded.image }
        return ListingImageLoader.cached(url, pixels: pixels)
    }

    var body: some View {
        ZStack {
            if let current {
                Image(uiImage: current).resizable().aspectRatio(contentMode: contentMode)
            } else {
                placeholder()
            }
        }
        .task(id: url) {
            guard let url, !url.isEmpty,
                  let image = await ListingImageLoader.shared.image(url, pixels: pixels) else { return }
            loaded = (url, image)
        }
    }
}

/// Single continuous bubble path with a small bottom-corner tip (strokes cleanly).
struct ChatBubbleShape: Shape {
    var isFromMe: Bool
    var cornerRadius: CGFloat = 18

    func path(in rect: CGRect) -> Path {
        let w = rect.width
        let h = rect.height
        let tipH: CGFloat = 5.5
        let tipW: CGFloat = 7.5
        let bodyBottom = h - tipH
        let r = min(cornerRadius, min(w, bodyBottom) / 2)

        var path = Path()

        if isFromMe {
            path.move(to: CGPoint(x: r, y: 0))
            path.addLine(to: CGPoint(x: w - r, y: 0))
            path.addArc(
                center: CGPoint(x: w - r, y: r),
                radius: r,
                startAngle: .degrees(-90),
                endAngle: .degrees(0),
                clockwise: false
            )
            // Right edge all the way to the bottom corner (no skipped gap).
            path.addLine(to: CGPoint(x: w, y: bodyBottom))
            // Tip point, then rejoin bottom — straight segments stay solid.
            path.addLine(to: CGPoint(x: w - 0.8, y: h))
            path.addLine(to: CGPoint(x: w - tipW, y: bodyBottom))
            path.addLine(to: CGPoint(x: r, y: bodyBottom))
            path.addArc(
                center: CGPoint(x: r, y: bodyBottom - r),
                radius: r,
                startAngle: .degrees(90),
                endAngle: .degrees(180),
                clockwise: false
            )
            path.addLine(to: CGPoint(x: 0, y: r))
            path.addArc(
                center: CGPoint(x: r, y: r),
                radius: r,
                startAngle: .degrees(180),
                endAngle: .degrees(270),
                clockwise: false
            )
            path.closeSubpath()
        } else {
            path.move(to: CGPoint(x: r, y: 0))
            path.addLine(to: CGPoint(x: w - r, y: 0))
            path.addArc(
                center: CGPoint(x: w - r, y: r),
                radius: r,
                startAngle: .degrees(-90),
                endAngle: .degrees(0),
                clockwise: false
            )
            path.addLine(to: CGPoint(x: w, y: bodyBottom - r))
            path.addArc(
                center: CGPoint(x: w - r, y: bodyBottom - r),
                radius: r,
                startAngle: .degrees(0),
                endAngle: .degrees(90),
                clockwise: false
            )
            path.addLine(to: CGPoint(x: tipW, y: bodyBottom))
            path.addLine(to: CGPoint(x: 0.8, y: h))
            path.addLine(to: CGPoint(x: 0, y: bodyBottom))
            path.addLine(to: CGPoint(x: 0, y: r))
            path.addArc(
                center: CGPoint(x: r, y: r),
                radius: r,
                startAngle: .degrees(180),
                endAngle: .degrees(270),
                clockwise: false
            )
            path.closeSubpath()
        }

        return path
    }
}

struct ChatBubbleTail: View {
    let isFromMe: Bool
    let fill: Color
    let stroke: Color?

    var body: some View {
        ChatBubbleShape(isFromMe: isFromMe)
            .fill(fill)
            .overlay {
                if let stroke {
                    ChatBubbleShape(isFromMe: isFromMe)
                        .stroke(stroke, lineWidth: 1)
                }
            }
    }
}

struct ProductCardView: View {
    let product: Product
    @Environment(\.campusTheme) private var campusTheme

    var body: some View {
        HStack(spacing: 12) {
            ListingImage(url: product.images?.first?.url) {
                campusTheme.elevatedSurface
            }
            .frame(width: 72, height: 72)
            .clipShape(RoundedRectangle(cornerRadius: 10))

            VStack(alignment: .leading, spacing: 4) {
                Text(product.title)
                    .font(Theme.syne(15, weight: .bold))
                    .foregroundStyle(campusTheme.textPrimary)
                    .lineLimit(1)
                if product.isSold == true {
                    Text("SOLD")
                        .font(Theme.syne(14, weight: .bold))
                        .foregroundStyle(Color(hex: "#E11D48"))
                } else {
                    Text(MoneyAmount.label(product.price))
                        .font(.subheadline)
                        .foregroundStyle(campusTheme.tint)
                }
                Text(product.category ?? "")
                    .font(.caption)
                    .foregroundStyle(campusTheme.textMuted)
            }
            Spacer()
        }
    }
}

/// Shared shop/profile grid cell (active listings + greyscale SOLD).
struct ShopProductCell: View {
    let product: Product
    let itemSize: CGFloat
    let onTap: () -> Void
    @Environment(\.campusTheme) private var campusTheme

    private var primaryImage: ProductImage? {
        product.images?.first(where: { $0.isPrimary == true }) ?? product.images?.first
    }

    private var isSold: Bool { product.isSold == true }

    var body: some View {
        Button(action: onTap) {
            ZStack {
                ListingImage(url: primaryImage?.url) {
                    campusTheme.elevatedSurface
                }
                .frame(width: itemSize, height: itemSize * 1.33)
                .clipped()
                .grayscale(isSold ? 1 : 0)
                .opacity(isSold ? 0.55 : 1)

                if isSold {
                    Color.black.opacity(0.28)
                    Text("SOLD")
                        .font(Theme.syne(18, weight: .bold))
                        .foregroundStyle(.white)
                        .tracking(1.4)
                        .shadow(color: .black.opacity(0.35), radius: 6, y: 2)
                } else {
                    VStack {
                        Spacer()
                        LinearGradient(
                            colors: [.clear, Color.black.opacity(0.55)],
                            startPoint: .center,
                            endPoint: .bottom
                        )
                        .frame(height: 52)
                    }

                    Text(MoneyAmount.label(product.price))
                        .font(Theme.syne(13, weight: .bold))
                        .foregroundStyle(.white)
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomLeading)
                        .padding(.horizontal, 10)
                        .padding(.bottom, 10)
                }
            }
            .frame(width: itemSize, height: itemSize * 1.33)
            .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .stroke(campusTheme.border, lineWidth: 1)
            )
        }
        .buttonStyle(BouncyButtonStyle(pressedScale: 0.97))
    }
}

/// The one like control on a listing photo: a smoked-glass pill with the like count
/// that flips to white with a red heart once you've liked it.
struct ListingLikePill: View {
    let isLiked: Bool
    let count: Int
    let onLike: () -> Void
    @State private var busy = false
    @State private var pop = false

    static let likeRed = Color(hex: "#E11D48")

    var body: some View {
        Button {
            guard !busy else { return }
            busy = true
            Motion.haptic(isLiked ? .light : .medium)
            withAnimation(.spring(response: 0.2, dampingFraction: 0.5)) { pop = true }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.16) {
                withAnimation(.spring(response: 0.3, dampingFraction: 0.6)) { pop = false }
            }
            onLike()
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.45) { busy = false }
        } label: {
            HStack(spacing: 6) {
                Image(systemName: isLiked ? "heart.fill" : "heart")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(isLiked ? Self.likeRed : Color.white)
                    .scaleEffect(pop ? 1.3 : 1)
                if count > 0 {
                    Text("\(count)")
                        .font(Theme.syne(14, weight: .bold))
                        .monospacedDigit()
                        .foregroundStyle(isLiked ? Color.black : Color.white)
                        .contentTransition(.numericText())
                }
            }
            .padding(.leading, 12)
            .padding(.trailing, count > 0 ? 14 : 12)
            .frame(minWidth: 40, minHeight: 40)
            .background {
                if isLiked {
                    Capsule().fill(Color.white)
                } else {
                    ZStack {
                        Capsule().fill(.ultraThinMaterial)
                        Capsule().fill(Color.black.opacity(0.28))
                    }
                    .environment(\.colorScheme, .dark)
                }
            }
            .overlay(Capsule().stroke(Color.white.opacity(isLiked ? 0 : 0.28), lineWidth: 1))
            .shadow(color: Color.black.opacity(0.3), radius: 10, y: 5)
            .animation(.spring(response: 0.3, dampingFraction: 0.75), value: isLiked)
            .animation(.spring(response: 0.3, dampingFraction: 0.75), value: count)
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(isLiked ? "Unlike" : "Like")
        .accessibilityValue(count == 1 ? "1 like" : "\(count) likes")
    }
}

