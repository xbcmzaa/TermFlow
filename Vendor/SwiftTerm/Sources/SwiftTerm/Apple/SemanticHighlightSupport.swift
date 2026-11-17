//
//  SemanticHighlightSupport.swift
//  SwiftTerm (TermFlow fork)
//
//  Host-provided semantic highlighting: the app turns a line of plain text
//  into ranges plus an sRGB color, and the render layers recolor only cells
//  whose own attribute is still the default foreground. ANSI-styled text is
//  never touched, the terminal buffer is never modified, and SSH data is never
//  scanned here.
//

import Foundation

/// One semantic range inside a line of text, plus the color to draw it with.
/// `range` is in UTF-16 units of the line text the host was handed.
public struct TerminalSemanticSpan: Sendable, Equatable {
    public let range: NSRange
    public let red: UInt8
    public let green: UInt8
    public let blue: UInt8
    /// Draw an underline under this range (used for URLs).
    public let underline: Bool
    /// Optional background fill (TermFlow Phase 13: highlight rule background).
    /// Applied only when the cell's own background is the terminal default.
    public let backgroundRed: UInt8?
    public let backgroundGreen: UInt8?
    public let backgroundBlue: UInt8?
    /// Optional font emphasis for highlight rules.
    public let bold: Bool
    public let italic: Bool

    public init(range: NSRange, red: UInt8, green: UInt8, blue: UInt8, underline: Bool = false,
                backgroundRed: UInt8? = nil, backgroundGreen: UInt8? = nil, backgroundBlue: UInt8? = nil,
                bold: Bool = false, italic: Bool = false) {
        self.range = range
        self.red = red
        self.green = green
        self.blue = blue
        self.underline = underline
        self.backgroundRed = backgroundRed
        self.backgroundGreen = backgroundGreen
        self.backgroundBlue = backgroundBlue
        self.bold = bold
        self.italic = italic
    }

    var plainColor: UInt32 {
        // PlainColor.rgb packs red in the low byte, then green, then blue.
        UInt32(red) | UInt32(green) << 8 | UInt32(blue) << 16
    }

    /// nil when the span carries no background color.
    var plainBackgroundColor: UInt32? {
        guard let r = backgroundRed, let g = backgroundGreen, let b = backgroundBlue else {
            return nil
        }
        return UInt32(r) | UInt32(g) << 8 | UInt32(b) << 16
    }
}

/// The host side of semantic highlighting. Implementations are called from
/// render preparation, potentially off the main thread, so they must be
/// thread-safe and must not retain the terminal buffer. Same-text lines may be
/// asked repeatedly; caching by line text is recommended.
public protocol TerminalSemanticHighlightProvider: AnyObject, Sendable {
    func semanticSpans(forLine text: String, absoluteRow: Int) -> [TerminalSemanticSpan]
}

/// One row's spans, pre-sorted for binary search on the render path.
struct SemanticRowSpans {
    private let spans: [TerminalSemanticSpan]

    init(text: String, absoluteRow: Int, provider: (any TerminalSemanticHighlightProvider)?) {
        guard let provider, !text.isEmpty else {
            spans = []
            return
        }
        let provided = provider.semanticSpans(forLine: text, absoluteRow: absoluteRow)
        spans = provided.sorted { $0.range.location < $1.range.location }
    }

    var isEmpty: Bool { spans.isEmpty }

    /// True when no span intersects the UTF-16 range at all (fast bail-out).
    func intersects(_ range: NSRange) -> Bool {
        guard !spans.isEmpty else { return false }
        var lo = 0, hi = spans.count - 1
        while lo <= hi {
            let mid = (lo + hi) / 2
            let span = spans[mid]
            if NSMaxRange(span.range) <= range.location {
                lo = mid + 1
            } else if span.range.location >= NSMaxRange(range) {
                hi = mid - 1
            } else {
                return true
            }
        }
        return false
    }

    /// The span covering the UTF-16 index, if any.
    func span(containingUTF16 index: Int) -> TerminalSemanticSpan? {
        var lo = 0, hi = spans.count - 1
        while lo <= hi {
            let mid = (lo + hi) / 2
            let span = spans[mid]
            if index < span.range.location {
                hi = mid - 1
            } else if index >= NSMaxRange(span.range) {
                lo = mid + 1
            } else {
                return span
            }
        }
        return nil
    }
}
