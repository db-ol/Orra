import AppKit
import SwiftUI

/// The floating panel at the bottom of the screen with the pointer. It never becomes key
/// or main and lets clicks through, so the app the user is in keeps the focus and gets
/// the paste. AppKit, because a SwiftUI window would take the focus.
///
/// While it shows the idle bar, it watches where the pointer moves, since a panel that
/// lets clicks through gets no mouse events, and tells the feedback when the pointer is
/// over the bar. Moving the pointer is all it watches, never a click or a key.
final class RecordingIndicatorPanel {
    /// The feedback whose display the panel shows. RecordingFeedback.live sets it.
    weak var feedback: RecordingFeedback?
    private var panel: NSPanel?
    private var pointerMonitors: [Any] = []
    private var screenObserver: (any NSObjectProtocol)?

    /// Builds the panel without showing it, at launch, so the first hold does not wait for
    /// a window to be made.
    func prepare() {
        if panel == nil {
            _ = makePanel()
        }
    }

    func present(_ display: RecordingFeedback.Display?) {
        guard display != nil else {
            watchPointer(false)
            panel?.orderOut(nil)
            return
        }
        guard let panel = panel ?? makePanel() else { return }
        // The idle bar sits just below the Dock, so a Dock that hides and shows covers it,
        // while the indicator stays above everything.
        panel.level = display == .idle ? Self.idleLevel : .statusBar
        place(panel)
        panel.orderFrontRegardless()
        watchPointer(display == .idle)
    }

    /// Just below the Dock, and above every app window, also in full screen.
    static let idleLevel = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.dockWindow)) - 1)

    /// Where the pointer counts as over the idle bar, in screen coordinates: the bar with
    /// a margin, so it is easy to find.
    static func idleBarArea(inPanelAt frame: NSRect) -> NSRect {
        let bar = RecordingIndicatorView.idleBarSize
        return NSRect(
            x: frame.midX - bar.width / 2 - 12,
            y: frame.minY + RecordingIndicatorView.bottomPadding - 10,
            width: bar.width + 24,
            height: bar.height + 20
        )
    }

    private func watchPointer(_ on: Bool) {
        guard on else {
            for monitor in pointerMonitors {
                NSEvent.removeMonitor(monitor)
            }
            pointerMonitors = []
            if feedback?.pointerIsOverIdleBar == true {
                feedback?.pointerIsOverIdleBar = false
            }
            return
        }
        let moved: () -> Void = { [weak self] in
            guard let self, let panel = self.panel else { return }
            let pointer = NSEvent.mouseLocation
            // The bar follows the pointer to another display.
            if !NSMouseInRect(pointer, panel.screen?.frame ?? .zero, false),
               NSScreen.screens.contains(where: { NSMouseInRect(pointer, $0.frame, false) }) {
                self.place(panel)
            }
            let over = Self.idleBarArea(inPanelAt: panel.frame).contains(pointer)
            if self.feedback?.pointerIsOverIdleBar != over {
                self.feedback?.pointerIsOverIdleBar = over
            }
        }
        // The pointer may rest on the bar already, as after a dictation.
        moved()
        guard pointerMonitors.isEmpty else { return }
        // Another app's windows get the moves, and Orra's own windows, such as Settings.
        if let global = NSEvent.addGlobalMonitorForEvents(matching: .mouseMoved, handler: { _ in moved() }) {
            pointerMonitors.append(global)
        }
        if let local = NSEvent.addLocalMonitorForEvents(matching: .mouseMoved, handler: { event in
            moved()
            return event
        }) {
            pointerMonitors.append(local)
        }
    }

    /// Internal so tests can check the panel without showing it.
    func makePanel() -> NSPanel? {
        guard let feedback else { return nil }
        let panel = NonactivatingPanel(overlaySize: RecordingIndicatorView.panelSize)
        panel.level = .statusBar
        // On every Space, over full screen apps too, and never in the window cycle.
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        panel.hasShadow = false
        panel.ignoresMouseEvents = true
        panel.contentView = NSHostingView(rootView: RecordingIndicatorView(feedback: feedback))
        self.panel = panel
        // A display added or removed, or the Dock moved: the bar stays at the bottom.
        screenObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, let panel = self.panel, panel.isVisible else { return }
                self.place(panel)
            }
        }
        return panel
    }

    /// Bottom center of the screen with the pointer, above the Dock.
    private func place(_ panel: NSPanel) {
        panel.placeAtBottomCenter(raisedBy: 8)
    }
}

/// A panel that never becomes key or main, so showing it leaves the focus where it is.
final class NonactivatingPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

extension NSPanel {
    /// A borderless panel that floats over other apps without activating Orra: clear around
    /// its content, still shown while Orra is not active, and kept when closed. The caller
    /// sets its level, Spaces, shadow and focus.
    convenience init(overlaySize size: NSSize) {
        self.init(contentRect: NSRect(origin: .zero, size: size), styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: true)
        isFloatingPanel = true
        backgroundColor = .clear
        isOpaque = false
        hidesOnDeactivate = false
        isReleasedWhenClosed = false
    }

    /// Moves the panel to the bottom center of the screen with the pointer, `offset` points
    /// above the bottom of that screen's visible frame.
    func placeAtBottomCenter(raisedBy offset: CGFloat) {
        let pointer = NSEvent.mouseLocation
        let screen = NSScreen.screens.first { NSMouseInRect(pointer, $0.frame, false) } ?? NSScreen.main
        guard let visible = screen?.visibleFrame else { return }
        setFrameOrigin(NSPoint(x: visible.midX - frame.size.width / 2, y: visible.minY + offset))
    }
}

/// The indicator, drawn at the bottom of a clear panel: a small dark capsule with white
/// bars that move with the voice while Orra listens, with how to finish in white text
/// during a hands free dictation, and that settle into a slow wave while it transcribes,
/// or a message. In the last seconds before the recording limit, the seconds left follow
/// the bars. No microphone and no color, since macOS already shows its orange
/// microphone indicator in the menu bar while Orra records. While Show text while you
/// speak is on, the speech model's text shows in a dark box above the bars, see
/// LiveTextBox.
struct RecordingIndicatorView: View {
    static let panelSize = CGSize(width: 520, height: 150)
    static let idleBarSize = CGSize(width: 40, height: 6)
    /// Room for the shadow below the indicator, and where the idle bar sits.
    static let bottomPadding: CGFloat = 16
    /// Between the text of a dictation and the bars below it.
    static let liveTextSpacing: CGFloat = 8
    let feedback: RecordingFeedback

    var body: some View {
        VStack(spacing: Self.liveTextSpacing) {
            Spacer(minLength: 0)
            if let text = liveText {
                LiveTextBox(text: text)
            }
            content
                .padding(.bottom, Self.bottomPadding)
        }
        .frame(width: Self.panelSize.width, height: Self.panelSize.height)
        .environment(\.colorScheme, .dark)
    }

    /// The text of the dictation, only while the bars show, so a message never has it
    /// above it.
    private var liveText: LiveText? {
        switch feedback.presented {
        case .listening, .handsFree, .transcribing: feedback.liveText
        case .message, .idle, nil: nil
        }
    }

    /// What VoiceOver reads for the indicator: what it shows, that the dictation will be
    /// translated when the badge shows, and the seconds left when they show.
    static func accessibilityLabel(_ shown: String, translation: TranslationCue?, countdown: String? = nil) -> String {
        [shown, translation?.badgeDescription(), countdown].compactMap(\.self).joined(separator: " ")
    }

    @ViewBuilder private var content: some View {
        switch feedback.presented {
        case .listening:
            HStack(spacing: 8) {
                LevelBars(feedback: feedback)
                badge
                countdown
            }
            .barCapsuleStyle()
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(Text(verbatim: Self.accessibilityLabel(String(localized: "Listening"), translation: feedback.translation, countdown: feedback.countdownText)))
        case .handsFree(let hint):
            HStack(spacing: 10) {
                LevelBars(feedback: feedback)
                badge
                // Already in the user's language, so shown as it is.
                Text(verbatim: hint)
                    .font(.callout)
                    .foregroundStyle(.white)
                countdown
            }
            .barCapsuleStyle()
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(Text(verbatim: Self.accessibilityLabel(hint, translation: feedback.translation, countdown: feedback.countdownText)))
        case .transcribing:
            HStack(spacing: 8) {
                TranscribingBars()
                badge
            }
            .barCapsuleStyle()
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(Text(verbatim: Self.accessibilityLabel(String(localized: "Transcribing…"), translation: feedback.translation)))
        case .message(let text):
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Image(systemName: "exclamationmark.circle")
                    .foregroundStyle(.white.opacity(0.75))
                    .accessibilityHidden(true)
                // Already in the user's language, so shown as it is.
                Text(verbatim: text)
                    .foregroundStyle(.white)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .frame(maxWidth: 440)
            .messageStyle()
            .accessibilityElement(children: .combine)
        case .idle:
            VStack(spacing: 10) {
                if feedback.pointerIsOverIdleBar {
                    // Already in the user's language.
                    Text(verbatim: feedback.holdHint())
                        .foregroundStyle(.white)
                        .messageStyle()
                        .transition(.opacity)
                }
                IdleBar()
            }
            .animation(.easeOut(duration: 0.15), value: feedback.pointerIsOverIdleBar)
        case nil:
            EmptyView()
        }
    }
}

extension RecordingIndicatorView {
    /// The badge of a dictation that will be translated, or nothing.
    @ViewBuilder fileprivate var badge: some View {
        if let translation = feedback.translation {
            TranslationBadge(cue: translation)
        }
    }

    /// The seconds left before the recording limit, or nothing. It keeps the width of the
    /// first count, which has the most digits, so the capsule does not shift as the count
    /// drops below 10.
    @ViewBuilder fileprivate var countdown: some View {
        if let text = feedback.countdownText {
            ZStack(alignment: .leading) {
                Text(verbatim: RecordingFeedback.countdownText(seconds: Int((RecordingLimits.countdown / .seconds(1)).rounded(.up))))
                    .hidden()
                Text(verbatim: text)
                    .foregroundStyle(.white)
            }
            .font(.callout)
            .monospacedDigit()
        }
    }
}

/// The small badge next to the bars of a dictation of the translation key: dark text on a
/// white rounded square, the color of the bars, so it reads on the dark capsule. It never
/// moves, so it needs nothing for Reduce Motion, and VoiceOver reads it with the
/// indicator's label.
struct TranslationBadge: View {
    let cue: TranslationCue

    var body: some View {
        Text(verbatim: cue.badge)
            .font(.system(size: 11, weight: .bold, design: .rounded))
            .foregroundStyle(.black)
            .padding(.horizontal, 4)
            .frame(minWidth: 18, minHeight: 16)
            .background(RoundedRectangle(cornerRadius: 4, style: .continuous).fill(.white))
            .accessibilityHidden(true)
    }
}

/// The speech model's text of a dictation while the user speaks, see LiveDictation, in the
/// dark box of the indicator's messages, above the bars. At most three lines: a longer
/// text shows its last lines, so the latest words are always in view. The text of the
/// sentence still being heard is dimmer, and as bright as the rest with Increase
/// Contrast. Nothing in it moves, so it needs nothing for Reduce Motion. Hidden from
/// VoiceOver, which would read out every change, and it takes no clicks, as the whole
/// panel takes none.
struct LiveTextBox: View {
    let text: LiveText
    @Environment(\.colorSchemeContrast) private var contrast

    /// The widest the box gets within the panel's 520 points, its padding included.
    static let maximumWidth: CGFloat = 480
    static let horizontalPadding: CGFloat = 14
    static let verticalPadding: CGFloat = 8
    /// The most characters laid out, more than three lines of English hold.
    static let characterLimit = 300
    /// How many lines show.
    static let lines = 3

    var body: some View {
        let shown = text.tail(Self.characterLimit)
        LastLines(maximumWidth: Self.maximumWidth - 2 * Self.horizontalPadding, maximumHeight: Self.maximumTextHeight(for: shown)) {
            Text(attributed(shown))
                .font(.body)
                .fixedSize(horizontal: false, vertical: true)
        }
        .clipped()
        .padding(.horizontal, Self.horizontalPadding)
        .padding(.vertical, Self.verticalPadding)
        .background(IndicatorBackground(shape: RoundedRectangle(cornerRadius: 14, style: .continuous)))
        .accessibilityHidden(true)
    }

    private func attributed(_ text: LiveText) -> AttributedString {
        var finished = AttributedString(text.finished)
        finished.foregroundColor = .white
        var interim = AttributedString(text.interimAfterFinished)
        interim.foregroundColor = .white.opacity(contrast == .increased ? 1 : 0.6)
        return finished + interim
    }

    /// Three lines of the body font. A line with Chinese or Japanese characters is a little
    /// taller than one of Latin letters only, so a text with such characters gets their
    /// height, and a cut line never peeks out at the top.
    static func maximumTextHeight(for text: LiveText) -> CGFloat {
        let wide = (text.finished + (text.interim ?? "")).unicodeScalars.contains { ChineseText.isHan($0) || (0x3000...0x30FF).contains($0.value) || (0xFF00...0xFFEF).contains($0.value) }
        return CGFloat(lines) * (wide ? wideLineHeight : latinLineHeight)
    }

    /// The height of a line of the body font, as AppKit lays it out, for Latin letters and
    /// for Chinese characters, which come from another font.
    static let latinLineHeight = lineHeight("Orra")
    static let wideLineHeight = max(lineHeight("中文"), latinLineHeight)

    private static func lineHeight(_ sample: String) -> CGFloat {
        let font = NSFont.preferredFont(forTextStyle: .body)
        let bounds = NSAttributedString(string: sample, attributes: [.font: font]).boundingRect(with: NSSize(width: 1_000, height: 1_000), options: [.usesLineFragmentOrigin, .usesFontLeading])
        return ceil(bounds.height)
    }
}

/// Lays out one text at most `maximumWidth` wide and at its own height up to
/// `maximumHeight`, with its last lines in view when it is taller, for LiveTextBox, which
/// clips what lies above them.
private struct LastLines: Layout {
    let maximumWidth: CGFloat
    let maximumHeight: CGFloat

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        guard let text = subviews.first else { return .zero }
        let width = min(proposal.width ?? maximumWidth, maximumWidth)
        let size = text.sizeThatFits(ProposedViewSize(width: width, height: nil))
        return CGSize(width: min(size.width, width), height: min(size.height, maximumHeight))
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        guard let text = subviews.first else { return }
        let size = text.sizeThatFits(ProposedViewSize(width: bounds.width, height: nil))
        text.place(at: CGPoint(x: bounds.minX, y: bounds.maxY), anchor: .bottomLeading, proposal: ProposedViewSize(width: bounds.width, height: size.height))
    }
}

/// The small bar that shows Orra is ready: dark with a light edge, so it shows on light
/// and dark backgrounds alike.
private struct IdleBar: View {
    var body: some View {
        Capsule()
            .fill(.black.opacity(0.45))
            .overlay(Capsule().strokeBorder(.white.opacity(0.55), lineWidth: 0.5))
            .frame(width: RecordingIndicatorView.idleBarSize.width, height: RecordingIndicatorView.idleBarSize.height)
            .accessibilityElement()
            .accessibilityLabel("Orra is ready")
    }
}

/// White bars, highest in the middle, as tall as `heights` says.
struct IndicatorBars: View {
    let heights: [CGFloat]
    /// White on the indicator's dark capsule. The voice sample sheet passes its own.
    var color: Color = .white

    nonisolated static let count = 7
    nonisolated static let barWidth: CGFloat = 3
    nonisolated static let spacing: CGFloat = 3
    nonisolated static let minimumHeight: CGFloat = 4
    nonisolated static let maximumHeight: CGFloat = 18
    /// How much of the level each bar shows, so the middle moves most.
    nonisolated private static let weights = [0.45, 0.7, 0.9, 1.0, 0.9, 0.7, 0.45]
    /// How far the bars rise in the wave while Orra transcribes, well below a voice.
    nonisolated static let waveHeight: CGFloat = 4

    var body: some View {
        HStack(spacing: Self.spacing) {
            ForEach(heights.indices, id: \.self) { index in
                Capsule()
                    .fill(color)
                    .frame(width: Self.barWidth, height: heights[index])
            }
        }
        .frame(height: Self.maximumHeight)
    }

    /// The bar heights for a level from 0 to 1: all at the minimum in silence, and the
    /// middle bar at the maximum at full level.
    nonisolated static func heights(level: Double) -> [CGFloat] {
        let level = min(max(level, 0), 1)
        return weights.map { minimumHeight + (maximumHeight - minimumHeight) * CGFloat(level * $0) }
    }

    /// The bar heights while Orra transcribes: a low wave that runs from left to right
    /// once per period. `phase` is the time in periods, so only its fraction matters.
    nonisolated static func waveHeights(phase: Double) -> [CGFloat] {
        (0..<count).map { index in
            let angle = 2 * Double.pi * (phase - Double(index) / Double(count))
            return minimumHeight + waveHeight * CGFloat(0.5 + 0.5 * sin(angle))
        }
    }

    /// The bar heights while Orra transcribes with Reduce Motion on: one still frame of the
    /// wave, so the bars do not move but still look different from listening in silence,
    /// where every bar sits at the minimum.
    nonisolated static var restingWaveHeights: [CGFloat] {
        waveHeights(phase: 0.25)
    }
}

/// The bars that move with the voice while Orra listens. A view of its own, so only it
/// reads the level, which changes about 30 times a second, and the rest of the indicator
/// is not drawn again each time.
private struct LevelBars: View {
    let feedback: RecordingFeedback

    var body: some View {
        IndicatorBars(heights: IndicatorBars.heights(level: feedback.level))
            .animation(.linear(duration: 0.08), value: feedback.level)
    }
}

/// The bars while Orra transcribes. With Reduce Motion on they hold one still frame of
/// the wave.
private struct TranscribingBars: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    private static let period = 1.2

    var body: some View {
        if reduceMotion {
            IndicatorBars(heights: IndicatorBars.restingWaveHeights)
        } else {
            TimelineView(.animation(minimumInterval: 1.0 / 30)) { context in
                let phase = context.date.timeIntervalSinceReferenceDate / Self.period
                IndicatorBars(heights: IndicatorBars.waveHeights(phase: phase))
            }
        }
    }
}

/// The dark capsule and the dark rounded box of the recording indicator: nearly black with
/// a light edge, so it shows on light and dark backgrounds alike.
private struct IndicatorBackground<S: InsettableShape>: View {
    let shape: S

    var body: some View {
        shape
            .fill(.black.opacity(0.85))
            .overlay(shape.strokeBorder(.white.opacity(0.25), lineWidth: 0.5))
            .shadow(color: .black.opacity(0.25), radius: 6, y: 2)
    }
}

extension View {
    /// The compact capsule around the bars.
    fileprivate func barCapsuleStyle() -> some View {
        padding(.horizontal, 12)
            .padding(.vertical, 7)
            .background(IndicatorBackground(shape: Capsule()))
    }

    /// The dark box around a message, which may take two lines.
    fileprivate func messageStyle() -> some View {
        font(.callout)
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
            .background(IndicatorBackground(shape: RoundedRectangle(cornerRadius: 14, style: .continuous)))
    }
}

/// The dark, blurred background of a heads up display, as NSVisualEffectView draws it.
struct HUDBackground: NSViewRepresentable {
    func makeNSView(context: Context) -> NSVisualEffectView {
        let view = NSVisualEffectView()
        view.material = .hudWindow
        view.blendingMode = .behindWindow
        view.state = .active
        return view
    }

    func updateNSView(_ view: NSVisualEffectView, context: Context) {}
}

extension View {
    func indicatorStyle() -> some View {
        let shape = RoundedRectangle(cornerRadius: 18, style: .continuous)
        return font(.callout)
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
            .background(
                HUDBackground()
                    .clipShape(shape)
                    .shadow(color: .black.opacity(0.25), radius: 8, y: 2)
            )
    }
}
