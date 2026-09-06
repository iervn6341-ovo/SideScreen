import Foundation

/// Chooses one encode size for the whole capture -> encoder -> decoder path.
/// The source is always rendered by macOS at its physical pixel size; profiles
/// decide how much of that detail is worth carrying to the client's renderer.
struct StreamResolutionPolicy {
    struct Size: Equatable {
        let width: Int
        let height: Int
    }

    static func resolve(
        logical: Size,
        physical: Size,
        clientRender: Size?,
        hiDPI: Bool,
        refreshRate: Int,
        bitrateMbps: Int,
        quality: String,
        gamingBoost: Bool,
        codec: StreamCodec
    ) -> Size {
        let source = hiDPI ? physical : logical
        let client = clientRender.map { orient($0, like: source) }

        let requested: Size
        if quality == "lossless", !gamingBoost {
            // Firepower mode: never discard Retina samples before encoding.
            // The client may downsample once at presentation time, but every
            // source pixel remains available to the codec.
            requested = source
        } else if quality == "high", !gamingBoost {
            // High targets the client's native renderer. Encoding beyond that
            // brings little visible benefit while reducing bits per pixel.
            requested = fit(source, within: client ?? source)
        } else {
            let maxScale: Double
            switch gamingBoost ? "ultralow" : quality {
            case "ultralow": maxScale = 1.0
            case "low": maxScale = 1.25
            default:
                maxScale = refreshRate >= 120 ? 1.35 : (refreshRate >= 90 ? 1.45 : 2.0)
            }

            let logicalPixels = max(Double(logical.width * logical.height), 1)
            let throughputPixels: Double
            if refreshRate >= 120 {
                throughputPixels = 4_200_000
            } else if refreshRate >= 90 {
                throughputPixels = 5_200_000
            } else {
                throughputPixels = 9_500_000
            }

            // Motion profiles retain enough bits per pixel to avoid trading
            // more samples for visibly worse quantization during scrolling.
            let minimumBitsPerPixel = quality == "low" || gamingBoost ? 0.10 : 0.08
            let linkPixels = Double(max(bitrateMbps, 5)) * 1_000_000 /
                (Double(max(refreshRate, 1)) * minimumBitsPerPixel)
            let budgetScale = sqrt(min(throughputPixels, linkPixels) / logicalPixels)
            let scale = min(
                hiDPI ? 2.0 : 1.0,
                max(1.0, min(maxScale, budgetScale))
            )
            let budgeted = evenSize(
                width: Double(logical.width) * scale,
                height: Double(logical.height) * scale
            )
            requested = fit(budgeted, within: client ?? budgeted)
        }

        let bounded = fit(requested, within: source)
        switch codec {
        case .hevc:
            return bounded
        case .h264:
            let avc = CodecLimits.clampForAvc(width: bounded.width, height: bounded.height)
            return Size(width: avc.width, height: avc.height)
        }
    }

    /// Surface dimensions can arrive before Android applies the host-requested
    /// orientation. Pick the orientation whose aspect ratio matches the source.
    private static func orient(_ candidate: Size, like source: Size) -> Size {
        guard candidate.width > 0, candidate.height > 0 else { return source }
        let sourceAspect = Double(source.width) / Double(source.height)
        let directError = abs(Double(candidate.width) / Double(candidate.height) - sourceAspect)
        let swappedError = abs(Double(candidate.height) / Double(candidate.width) - sourceAspect)
        return swappedError < directError
            ? Size(width: candidate.height, height: candidate.width)
            : candidate
    }

    private static func fit(_ size: Size, within bounds: Size) -> Size {
        guard size.width > 0, size.height > 0, bounds.width > 0, bounds.height > 0 else {
            return size
        }
        let scale = min(
            1.0,
            min(Double(bounds.width) / Double(size.width),
                Double(bounds.height) / Double(size.height))
        )
        return evenSize(
            width: Double(size.width) * scale,
            height: Double(size.height) * scale
        )
    }

    private static func evenSize(width: Double, height: Double) -> Size {
        Size(
            width: max(2, Int(width.rounded()) & ~1),
            height: max(2, Int(height.rounded()) & ~1)
        )
    }
}
