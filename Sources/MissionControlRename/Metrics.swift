import CoreGraphics
import Foundation

/// Geometry and timing of Mission Control's Spaces bar labels on macOS 27, measured
/// pixel-for-pixel against the native rendering.
enum Metrics {
    // MARK: Label typography

    /// Native labels are SF Pro (system font), regular, white.
    static let fontSize: CGFloat = 12
    /// The collapsed bar draws the same 12 pt label scaled up by 8/7.
    static let collapsedScale: CGFloat = 8.0 / 7.0
    /// Collapsed label baseline, measured up from the bottom of the collapsed bar (72 pt tall).
    static let collapsedBaselineAboveBarBottom: CGFloat = 14.0
    /// Collapsed label horizontal correction relative to the AX anchor.
    static let collapsedCenterOffset: CGFloat = -0.25
    /// Expanded label baseline, measured up from the bottom of the desktop's tile window.
    static let tileBaselineAboveTileBottom: CGFloat = 7.1
    static let tileCenterOffset: CGFloat = 0
    /// Gap kept between a long custom name and its neighbours in the collapsed bar.
    static let collapsedMinimumGap: CGFloat = 14
    /// Horizontal room a name may use inside an expanded tile.
    static let tileTextInset: CGFloat = 4

    // MARK: Current-desktop pill (collapsed bar only)

    static let pillHeight: CGFloat = 24
    /// Pill top, measured up from the bottom of the collapsed bar.
    static let pillTopAboveBarBottom: CGFloat = 32
    /// Pill padding on each side of the label's typographic width.
    static let pillHorizontalPadding: CGFloat = 11
    static let pillCornerRadius: CGFloat = 4.5
    static let pillCenterOffset: CGFloat = -0.5
    /// The pill brightens what is behind it by a constant (+35/255 per channel).
    static let pillAdditiveLevel: CGFloat = 35.0 / 255.0

    // MARK: Animation (fixed-curve transitions, measured at 120 Hz)

    /// The collapsed bar slides down with an exponential ease-out. Offsets are relative to
    /// the moment WindowManager publishes its accessibility tree.
    static let openReferenceDelay: Double = 0.076
    static let openReferenceOffset: CGFloat = -40
    static let openTimeConstant: Double = 0.054
    /// Average latency between Mission Control appearing and our idle poll noticing it.
    static let detectionLatency: Double = 1.0 / 120.0
    /// Extra time between the display link's target timestamp and our layers appearing on
    /// screen (measured against the native labels at 120 Hz).
    static let presentationLatency: Double = 0.009
    /// Collapsed → expanded crossfade length.
    static let expandCrossfade: Double = 0.09

    // Stepping aside while the Spaces bar animates (see RenameController.concealed).
    /// The bar expands once the pointer is this close to the top of the display.
    static let expandTriggerHeight: CGFloat = 72
    /// How long nothing may move before labels come back.
    static let settleTime: Double = 0.08
    /// Per-sample tile movement (points) that counts as a transition rather than jitter.
    static let largeMotion: CGFloat = 3
    /// Hidden at least this long, so a transition has time to show up in the samples.
    static let minimumConcealTime: Double = 0.3
    static let revealFade: Double = 0.18
    /// Height of the band recorded at the top of a display while the bar is expanded.
    static let captureHeight: CGFloat = 240

    // MARK: Patches

    /// Margin around the native glyphs that the in-painting patch covers.
    static let patchMarginX: CGFloat = 3
    static let patchMarginY: CGFloat = 3
    /// Above an expanded label the thumbnail's selection outline can be only ~3 pt away.
    static let patchMarginTopExpanded: CGFloat = 1.5
    /// Extra vertical margin while the collapsed bar is animating (absorbs timing error).
    static let patchMotionMarginY: CGFloat = 3
}
