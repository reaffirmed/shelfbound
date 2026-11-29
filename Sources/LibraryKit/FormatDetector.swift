import Foundation
import ShelfCore

/// Guesses how an image work is meant to be read from its tags, for sources that list
/// webtoons alongside manga.
public enum FormatDetector {
    static let stripTerms = ["webtoon", "long strip", "longstrip", "long-strip", "vertical scroll", "full color", "full colour"]
    static let stripOnlyTerms = ["webtoon", "long strip", "longstrip", "long-strip", "vertical scroll"]

    /// The reading mode the tags call for, or nil when they don't say. A "Webtoon" or
    /// "Long Strip" tag reads top to bottom; "Manhwa" or "Manhua" does too unless the work
    /// is also tagged as manga-style pages.
    public static func readingMode(tags: [String], format: WorkFormat) -> ReadingMode? {
        guard !format.isText else { return nil }
        let lowered = tags.map { $0.lowercased() }
        func has(_ term: String) -> Bool { lowered.contains { $0 == term || $0.contains(term) } }
        if stripOnlyTerms.contains(where: has) { return .vertical }
        if format == .manga || format == .comic, has("manhwa") || has("manhua") {
            return has("4-koma") || has("yonkoma") ? nil : .vertical
        }
        return nil
    }
}
