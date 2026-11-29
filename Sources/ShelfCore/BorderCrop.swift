import Foundation

/// Finds the art inside a page's plain white or black margins, so the reader can trim them
/// and let the art fill the screen.
public enum BorderCrop {
    /// How much to take off each side, as fractions of the page's width and height.
    public struct Insets: Sendable, Hashable {
        public var top: Double
        public var left: Double
        public var bottom: Double
        public var right: Double

        public init(top: Double = 0, left: Double = 0, bottom: Double = 0, right: Double = 0) {
            self.top = top
            self.left = left
            self.bottom = bottom
            self.right = right
        }

        public var isEmpty: Bool { top <= 0 && left <= 0 && bottom <= 0 && right <= 0 }
    }

    /// Margins of a small grayscale copy of the page (`width` × `height`, rows top to
    /// bottom). `sidesOnly` leaves the top and bottom alone, for webtoon strips, where blank
    /// space between panels is part of the pacing. Nil when the page has no plain margin
    /// worth trimming.
    ///
    /// - `threshold`: how far from the margin colour a pixel must be to count as art.
    /// - `noise`: a row or column counts as art only when more than this share of it is,
    ///   so a speck of dust or a page number in the margin doesn't stop the trim.
    /// - `maxCrop`: never takes more than this share off one side, so a mostly empty
    ///   page isn't cut down to a sliver.
    public static func insets(
        gray: [UInt8], width: Int, height: Int, sidesOnly: Bool = false,
        threshold: Int = 40, noise: Double = 0.012, maxCrop: Double = 0.3
    ) -> Insets? {
        guard width >= 8, height >= 8, gray.count >= width * height else { return nil }
        guard let background = marginColour(gray, width: width, height: height) else { return nil }
        func isArt(_ value: UInt8) -> Bool { abs(Int(value) - Int(background)) > threshold }

        func rowIsArt(_ y: Int) -> Bool {
            let limit = max(1, Int(Double(width) * noise))
            var count = 0
            let base = y * width
            for x in 0..<width where isArt(gray[base + x]) {
                count += 1
                if count > limit { return true }
            }
            return false
        }
        func columnIsArt(_ x: Int) -> Bool {
            let limit = max(1, Int(Double(height) * noise))
            var count = 0
            for y in 0..<height where isArt(gray[y * width + x]) {
                count += 1
                if count > limit { return true }
            }
            return false
        }

        let maxX = Int(Double(width) * maxCrop)
        let maxY = Int(Double(height) * maxCrop)
        var left = 0
        while left < maxX, !columnIsArt(left) { left += 1 }
        var right = 0
        while right < maxX, !columnIsArt(width - 1 - right) { right += 1 }
        var top = 0
        var bottom = 0
        if !sidesOnly {
            while top < maxY, !rowIsArt(top) { top += 1 }
            while bottom < maxY, !rowIsArt(height - 1 - bottom) { bottom += 1 }
        }
        // A page that's blank all the way in (nothing found within the limit on two
        // opposite sides) is left alone: it's a blank or nearly blank page.
        if left >= maxX && right >= maxX { left = 0; right = 0 }
        if top >= maxY && bottom >= maxY { top = 0; bottom = 0 }

        // Keep a sliver of margin so lines at the edge of the art aren't cut.
        let keep = 1
        let result = Insets(
            top: Double(max(0, top - keep)) / Double(height),
            left: Double(max(0, left - keep)) / Double(width),
            bottom: Double(max(0, bottom - keep)) / Double(height),
            right: Double(max(0, right - keep)) / Double(width))
        // Under 1% all round isn't worth a second picture.
        let total = result.top + result.left + result.bottom + result.right
        return total < 0.01 ? nil : result
    }

    /// The colour of the page's outer edge, when it is near white or near black. A page
    /// whose edge is mid-grey or busy has no plain margin.
    static func marginColour(_ gray: [UInt8], width: Int, height: Int) -> UInt8? {
        var samples: [UInt8] = []
        samples.reserveCapacity(2 * (width + height))
        for x in 0..<width {
            samples.append(gray[x])
            samples.append(gray[(height - 1) * width + x])
        }
        for y in 0..<height {
            samples.append(gray[y * width])
            samples.append(gray[y * width + width - 1])
        }
        samples.sort()
        let median = samples[samples.count / 2]
        guard median >= 200 || median <= 55 else { return nil }
        // Most of the edge has to agree, or the margin isn't plain.
        let close = samples.filter { abs(Int($0) - Int(median)) <= 30 }.count
        return Double(close) / Double(samples.count) >= 0.6 ? median : nil
    }
}
