import SwiftUI

/// The few values the whole notch is built from. Text sizes: 10 small, 11 body, 12 rows, 13 titles,
/// 15 card titles, 20 and 26 numbers (the weather temperature is larger). Nothing to read is below 10.
enum Style {
    // White on black: text
    static let strong = 0.8
    /// Secondary text; about 6:1 on black.
    static let dim = 0.55
    /// Only for things that can't be used right now or belong to another month.
    static let faint = 0.3

    // White on black: surfaces
    static let fill = 0.07
    /// Hovered or focused surfaces and small buttons.
    static let raised = 0.14
    /// The chosen tab. Solid white is reserved for main actions and the selected day.
    static let selected = 0.22

    static let radiusS: CGFloat = 5
    static let radiusM: CGFloat = 8
    static let radiusL: CGFloat = 12
}
