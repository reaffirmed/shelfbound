import Foundation

/// What a tap in an image reader does, from where it lands.
public enum TapAction: String, Sendable, Equatable {
    case next, previous, menu
}

/// Which parts of the screen turn pages. Each layout is drawn for reading left to right;
/// the paged reader mirrors it for right-to-left works, so "next" stays on the side the
/// pages go.
public enum TapLayout: String, Codable, Sendable, CaseIterable, Identifiable {
    /// Left third back, right third on, the middle shows the bars.
    case sides
    /// The top and left go back, the bottom and right go on, the middle shows the bars.
    case lShape
    /// The top shows the bars; below it, the left third goes back and the rest goes on.
    case kindle
    /// Both edges go on, the bottom of the middle goes back, the rest shows the bars.
    case edges
    /// Every tap shows the bars; pages turn by swiping.
    case off

    public var id: String { rawValue }

    public var label: String {
        switch self {
        case .sides: "Left and right"
        case .lShape: "L shape"
        case .kindle: "Kindle style"
        case .edges: "Edges"
        case .off: "Off"
        }
    }

    public var summary: String {
        switch self {
        case .sides: "The left third goes back, the right third goes on, the middle shows the controls."
        case .lShape: "The top and left go back, the bottom and right go on, the middle shows the controls."
        case .kindle: "The top shows the controls. Below it, the left third goes back and the rest goes on."
        case .edges: "Either edge goes on, the bottom middle goes back, the rest shows the controls."
        case .off: "Every tap shows the controls. Swipe or scroll to move."
        }
    }
}

/// Flips the tap areas, for people who hold the phone in the other hand.
public enum TapInvert: String, Codable, Sendable, CaseIterable, Identifiable {
    case none, horizontal, vertical, both

    public var id: String { rawValue }

    public var label: String {
        switch self {
        case .none: "Not flipped"
        case .horizontal: "Left and right swapped"
        case .vertical: "Top and bottom swapped"
        case .both: "Both swapped"
        }
    }
}

public enum TapZones {
    /// The action for a tap at `x`, `y` (0...1 across and down the screen). `mirrored`
    /// is for right-to-left reading, where going on is to the left.
    public static func action(x: Double, y: Double, layout: TapLayout, invert: TapInvert = .none, mirrored: Bool = false) -> TapAction {
        var x = min(1, max(0, x))
        var y = min(1, max(0, y))
        let flipX = (invert == .horizontal || invert == .both) != mirrored
        if flipX { x = 1 - x }
        if invert == .vertical || invert == .both { y = 1 - y }
        let third = 1.0 / 3
        switch layout {
        case .sides:
            if x < 0.3 { return .previous }
            if x > 0.7 { return .next }
            return .menu
        case .lShape:
            if x > third, x < 2 * third, y > third, y < 2 * third { return .menu }
            if y <= third { return .previous }
            if y >= 2 * third { return .next }
            return x <= third ? .previous : .next
        case .kindle:
            if y < third { return .menu }
            return x < third ? .previous : .next
        case .edges:
            if x < third || x > 2 * third { return .next }
            return y > 2 * third ? .previous : .menu
        case .off:
            return .menu
        }
    }

    /// The areas of a layout, as rectangles in 0...1 space, for the settings preview.
    /// Computed by sampling, so it always matches `action`.
    public static func grid(_ layout: TapLayout, invert: TapInvert = .none, mirrored: Bool = false, steps: Int = 12) -> [[TapAction]] {
        (0..<steps).map { row in
            (0..<steps).map { column in
                action(x: (Double(column) + 0.5) / Double(steps), y: (Double(row) + 0.5) / Double(steps),
                       layout: layout, invert: invert, mirrored: mirrored)
            }
        }
    }
}
