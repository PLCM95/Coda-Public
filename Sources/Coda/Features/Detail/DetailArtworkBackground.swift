// SPDX-License-Identifier: GPL-3.0-only
// Adapted from MeloX ArtworkAccentColorProvider.swift and PlaylistDetailContent.swift
// at 9c2f87b57b54ddbab76a4a53736f4840719a0947 (GPL-3.0-only).
// Copyright MeloX contributors. See ThirdPartyNotices/MeloX.md.
import SwiftUI
import CoreImage
import CoreImage.CIFilterBuiltins

// Keep async results reference-backed and scalar-aligned. SIMD3<Double> in
// the SwiftUI task result triggers a task-allocation abort on device runtimes.
final class DetailArtworkAssets: @unchecked Sendable {
    let red: Double
    let green: Double
    let blue: Double
    let darkRed: Double
    let darkGreen: Double
    let darkBlue: Double
    let isDark: Bool
    let blurredImage: CGImage?

    init(red: Double, green: Double, blue: Double,
         darkRed: Double, darkGreen: Double, darkBlue: Double,
         isDark: Bool, blurredImage: CGImage?) {
        self.red = red
        self.green = green
        self.blue = blue
        self.darkRed = darkRed
        self.darkGreen = darkGreen
        self.darkBlue = darkBlue
        self.isDark = isDark
        self.blurredImage = blurredImage
    }

    static func fallback(dark: Bool) -> DetailArtworkAssets {
        let value = dark ? 0.11 : 0.88
        return DetailArtworkAssets(red: value, green: value, blue: value,
                                   darkRed: 0.11, darkGreen: 0.11, darkBlue: 0.11,
                                   isDark: dark, blurredImage: nil)
    }

    func effectiveDark(for systemScheme: ColorScheme) -> Bool {
        systemScheme == .dark || isDark
    }

    func background(for systemScheme: ColorScheme) -> Color {
        if systemScheme == .dark && !isDark {
            return Color(.sRGB, red: darkRed, green: darkGreen, blue: darkBlue, opacity: 1)
        }
        return Color(.sRGB, red: red, green: green, blue: blue, opacity: 1)
    }
}

actor DetailArtworkProvider {
    static let shared = DetailArtworkProvider()
    private let context = CIContext(options: [.cacheIntermediates: false])
    private let colorSpace = CGColorSpace(name: CGColorSpace.sRGB)!
    private final class Box: NSObject {
        let assets: DetailArtworkAssets
        init(_ assets: DetailArtworkAssets) { self.assets = assets }
    }
    private final class BlurBox: NSObject {
        let image: CGImage
        init(_ image: CGImage) { self.image = image }
    }
    private nonisolated(unsafe) let cache: NSCache<NSURL, Box> = {
        let cache = NSCache<NSURL, Box>()
        cache.countLimit = 80
        cache.totalCostLimit = 12 * 1_024 * 1_024
        return cache
    }()
    private nonisolated(unsafe) let blurCache: NSCache<NSString, BlurBox> = {
        let cache = NSCache<NSString, BlurBox>()
        cache.countLimit = 60
        cache.totalCostLimit = 16 * 1_024 * 1_024
        return cache
    }()

    private var inflight: [URL: Task<DetailArtworkAssets?, Never>] = [:]

    nonisolated func cachedAssets(for url: URL) -> DetailArtworkAssets? {
        cache.object(forKey: url as NSURL)?.assets
    }

    private nonisolated static func blurCacheKey(url: URL, pixelLimit: Int, radius: Float) -> NSString {
        "\(url.absoluteString)#blur=\(pixelLimit):\(Int((radius * 10).rounded()))" as NSString
    }

    nonisolated func cachedBlurredArtwork(for url: URL, pixelLimit: Int = 256, radius: Float = 16) -> CGImage? {
        blurCache.object(forKey: Self.blurCacheKey(url: url, pixelLimit: pixelLimit, radius: radius))?.image
    }

    private func loadCIImage(for url: URL, pixelLimit: Int) async throws -> CIImage? {
        let resizedURL = url.absoluteString.resizedImageURL(pixelLimit) ?? url
        if let cachedPlatformImage = await ImageCache.shared.image(for: resizedURL),
           let cgImage = cachedPlatformImage.cgImageRef {
            return CIImage(cgImage: cgImage)
        }
        let (data, _) = try await URLSession.shared.data(from: resizedURL.imageSourceURL)
        try Task.checkCancellation()
        return CIImage(data: data, options: [.applyOrientationProperty: true])
    }

    func blurredArtwork(for url: URL, pixelLimit: Int = 256, radius: Float = 16) async -> CGImage? {
        let key = Self.blurCacheKey(url: url, pixelLimit: pixelLimit, radius: radius)
        if let cached = blurCache.object(forKey: key) { return cached.image }
        do {
            guard var image = try await loadCIImage(for: url, pixelLimit: pixelLimit) else { return nil }
            try Task.checkCancellation()
            let limit = CGFloat(pixelLimit)
            let dimension = max(image.extent.width, image.extent.height)
            if dimension > limit {
                let scale = CIFilter.lanczosScaleTransform()
                scale.inputImage = image
                scale.scale = Float(limit / dimension)
                scale.aspectRatio = 1
                image = scale.outputImage ?? image
            }
            let extent = image.extent.integral
            guard extent.width > 0, extent.height > 0 else { return nil }
            let blur = CIFilter.gaussianBlur()
            blur.inputImage = image.clampedToExtent()
            blur.radius = radius
            guard let output = blur.outputImage?.cropped(to: extent),
                  let cgImage = context.createCGImage(output, from: extent, format: .RGBA8, colorSpace: colorSpace)
            else { return nil }
            blurCache.setObject(BlurBox(cgImage), forKey: key, cost: cgImage.width * cgImage.height * 4)
            return cgImage
        } catch {
            return nil
        }
    }

    func assets(for url: URL) async -> DetailArtworkAssets? {
        if let cached = cache.object(forKey: url as NSURL) { return cached.assets }
        if let existing = inflight[url] { return await existing.value }
        let task = Task<DetailArtworkAssets?, Never> {
            await computeAssets(for: url)
        }
        inflight[url] = task
        let result = await task.value
        inflight[url] = nil
        return result
    }

    private func computeAssets(for url: URL) async -> DetailArtworkAssets? {
        let requestURL = url.absoluteString.resizedImageURL(160) ?? url
        guard let platformImage = await ImageCache.shared.image(for: requestURL),
              !Task.isCancelled,
              let cgImage = platformImage.cgImageRef else {
            return nil
        }
        var image = CIImage(cgImage: cgImage)
        let dimension = max(image.extent.width, image.extent.height)
        if dimension > 160 {
            let scale = CIFilter.lanczosScaleTransform()
            scale.inputImage = image
            scale.scale = Float(160 / dimension)
            scale.aspectRatio = 1
            image = scale.outputImage ?? image
        }
        let average = CIFilter.areaAverage()
        average.inputImage = image
        average.extent = image.extent
        var pixel = [UInt8](repeating: 0, count: 4)
        guard let averageImage = average.outputImage else { return nil }
        context.render(averageImage, toBitmap: &pixel, rowBytes: 4,
                       bounds: CGRect(x: 0, y: 0, width: 1, height: 1),
                       format: .RGBA8, colorSpace: colorSpace)
        let red = Double(pixel[0]) / 255
        let green = Double(pixel[1]) / 255
        let blue = Double(pixel[2]) / 255
        let luminance = red * 0.2126 + green * 0.7152 + blue * 0.0722
        let isDark = luminance < 0.52
        let sourceWeight = isDark ? 0.38 : 0.30
        let neutral = isDark ? 0.055 * 0.62 : 0.94 * 0.70
        let darkScale = luminance > 0.32 ? (0.32 / luminance) : 1.0
        let darkNeutral = 0.055 * 0.62
        let darkRed = red * darkScale * 0.38 + darkNeutral
        let darkGreen = green * darkScale * 0.38 + darkNeutral
        let darkBlue = blue * darkScale * 0.38 + darkNeutral
        let blur = CIFilter.gaussianBlur()
        blur.inputImage = image.clampedToExtent()
        blur.radius = 18
        let blurred = blur.outputImage.flatMap {
            context.createCGImage($0.cropped(to: image.extent.integral), from: image.extent.integral,
                                  format: .RGBA8, colorSpace: colorSpace)
        }
        let assets = DetailArtworkAssets(red: red * sourceWeight + neutral,
                                         green: green * sourceWeight + neutral,
                                         blue: blue * sourceWeight + neutral,
                                         darkRed: darkRed,
                                         darkGreen: darkGreen,
                                         darkBlue: darkBlue,
                                         isDark: isDark, blurredImage: blurred)
        cache.setObject(Box(assets), forKey: url as NSURL,
                        cost: blurred.map { $0.width * $0.height * 4 } ?? 0)
        return assets
    }
}

struct DetailArtworkBackground: ViewModifier {
    let artworkURL: String?
    var enabled = true
    @Environment(\.colorScheme) private var systemScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var assets: DetailArtworkAssets?
    @State private var backgroundID = 0
    @State private var foregroundScheme: ColorScheme?

    private var palette: DetailArtworkAssets {
        if let assets { return assets }
        if let url = artworkURL.flatMap(URL.init(string:)),
           let cached = DetailArtworkProvider.shared.cachedAssets(for: url) {
            return cached
        }
        return .fallback(dark: systemScheme == .dark)
    }

    var phoneLayout = PhonePageLayout()
    private var usesArtworkBackground: Bool {
        enabled && phoneLayout.isEnabled
    }

    private var resolvedForegroundScheme: ColorScheme {
        if systemScheme == .dark { return .dark }
        return foregroundScheme ?? systemScheme
    }

    func body(content: Content) -> some View {
        content
            .background {
                if usesArtworkBackground {
                    GeometryReader { geometry in
                        ZStack {
                            // Keep the base opaque while complete background layers dissolve.
                            DetailArtworkAssets.fallback(dark: systemScheme == .dark).background(for: systemScheme)
                            artworkLayer(palette, size: geometry.size)
                                .id(backgroundID)
                                // Keep outgoing layers opaque until the incoming layer
                                // covers them, avoiding a gray dip halfway through a dissolve.
                                .transition(reduceMotion ? .identity : .asymmetric(
                                    insertion: .opacity,
                                    removal: .opacity.animation(.linear(duration: 0.001).delay(0.55))))
                                .zIndex(Double(backgroundID))
                        }
                        .frame(width: geometry.size.width, height: geometry.size.height)
                        .clipped()
                    }
                    .ignoresSafeArea().accessibilityHidden(true)
                } else {
                    Theme.LikedMusic.background(systemScheme)
                        .ignoresSafeArea()
                }
            }
            .preference(key: AppPageBackgroundKey.self,
                        value: usesArtworkBackground ? palette.background(for: systemScheme) : nil)
            .environment(\.colorScheme, usesArtworkBackground ? resolvedForegroundScheme : systemScheme)
            #if os(iOS)
            .modifier(LegacyBarColorScheme(scheme: usesArtworkBackground ? resolvedForegroundScheme : systemScheme))
            #endif
            .task(id: "\(artworkURL ?? ""):\(usesArtworkBackground)") {
                guard usesArtworkBackground,
                      let url = artworkURL.flatMap(URL.init(string:)) else { return }
                let provider = DetailArtworkProvider.shared
                let cached = provider.cachedAssets(for: url)
                let loaded: DetailArtworkAssets?
                if let cached { loaded = cached }
                else { loaded = await provider.assets(for: url) }
                guard !Task.isCancelled, let loaded else { return }
                // A cache hit on first presentation needs no delayed reveal.
                let duration = assets == nil ? 0.4 : 0.55
                let animation: Animation? = reduceMotion || (assets == nil && cached != nil)
                    // Gentle onset followed by a longer settling phase, without
                    // the pronounced middle acceleration of the standard easeInOut.
                    ? nil : .timingCurve(0.25, 0, 0.2, 1, duration: duration)
                withAnimation(animation) {
                    assets = loaded
                    backgroundID += 1
                }
                var transaction = Transaction(animation: nil)
                transaction.disablesAnimations = true
                withTransaction(transaction) {
                    foregroundScheme = loaded.isDark ? .dark : .light
                }
            }
    }

    private func artworkLayer(_ palette: DetailArtworkAssets, size: CGSize) -> some View {
        let isDark = palette.effectiveDark(for: systemScheme)
        let isDimmedLightCover = systemScheme == .dark && !palette.isDark
        return ZStack {
            palette.background(for: systemScheme)
            if let image = palette.blurredImage {
                Image(decorative: image, scale: 1)
                    .resizable().scaledToFill()
                    .frame(width: size.width, height: size.height)
                    .opacity(isDimmedLightCover ? 0.08 : 0.22)
            }
            LinearGradient(colors: isDimmedLightCover
                ? [.black.opacity(0.22), .black.opacity(0.42), .black.opacity(0.58)]
                : (isDark
                    ? [.black.opacity(0.08), .black.opacity(0.24), .black.opacity(0.40)]
                    : [.white.opacity(0.06), .white.opacity(0.16), .white.opacity(0.30)]),
                startPoint: .top, endPoint: .bottom)
        }
        .frame(width: size.width, height: size.height)
        .clipped()
    }
}

/// Renders a downscaled, once-baked CoreImage Gaussian blur so hero mirrors and
/// full-screen backdrops never pay a live multi-pass GPU blur on every scroll frame.
struct PreblurredArtworkView: View {
    let artworkURL: String?
    var pixelLimit: Int
    var radius: Float
    @State private var loaded: (key: String, image: CGImage)?

    init(artworkURL: String?, pixelLimit: Int = 256, radius: Float = 16) {
        self.artworkURL = artworkURL
        self.pixelLimit = pixelLimit
        self.radius = radius
    }

    private var url: URL? {
        artworkURL.flatMap { $0.isEmpty ? nil : URL(string: $0) }
    }

    private var requestKey: String {
        "\(artworkURL ?? "")|\(pixelLimit)|\(radius)"
    }

    private var currentImage: CGImage? {
        if let loaded, loaded.key == requestKey { return loaded.image }
        guard let url else { return nil }
        return DetailArtworkProvider.shared.cachedBlurredArtwork(for: url, pixelLimit: pixelLimit, radius: radius)
    }

    var body: some View {
        Group {
            if let cgImage = currentImage {
                Image(decorative: cgImage, scale: 1)
                    .resizable()
            } else {
                Color.clear
            }
        }
        .task(id: requestKey) {
            guard let url else {
                loaded = nil
                return
            }
            let key = requestKey
            if let cached = DetailArtworkProvider.shared.cachedBlurredArtwork(for: url, pixelLimit: pixelLimit, radius: radius) {
                loaded = (key, cached)
                return
            }
            guard let image = await DetailArtworkProvider.shared.blurredArtwork(for: url, pixelLimit: pixelLimit, radius: radius),
                  !Task.isCancelled else { return }
            loaded = (key, image)
        }
    }
}

#if os(iOS)
/// Before iOS 26 the bars follow the artwork's light/dark verdict. From iOS 26
/// on they are Liquid Glass, which picks light or dark from what is actually
/// beneath it; a fixed scheme stops that, and leaves the tab bar at odds with
/// the mini player above it.
private struct LegacyBarColorScheme: ViewModifier {
    let scheme: ColorScheme

    @ViewBuilder
    func body(content: Content) -> some View {
        if #available(iOS 26.0, *) {
            content
        } else {
            content.toolbarColorScheme(scheme, for: .navigationBar, .tabBar)
        }
    }
}
#endif
