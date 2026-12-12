import AppKit
import os
import SwiftUI
import UniformTypeIdentifiers

/// The floating caption window: always on top, on every Space and over full screen apps,
/// translucent, and moved by dragging anywhere on it. Closing it turns captions off.
/// macOS remembers where it was and its size. It tells the captions whether it can be
/// seen, so they keep the display on only then, see MeetingCaptions.keepsDisplayOn.
///
/// Fill Screen makes it cover the screen it is on, with the menu bar and the Dock still
/// there, until the user clicks it again, presses Esc or captions turn off. It is not the
/// full screen of macOS, which would take the window to a Space of its own, away from the
/// call. Save Captions… writes the final sentences to the file the user picks, the only
/// file captions write, see CaptionRecord.
final class CaptionWindow: NSObject, NSWindowDelegate {
    static let defaultSize = CGSize(width: 520, height: 260)
    static let minimumSize = CGSize(width: 300, height: 140)
    static let frameName = "MeetingCaptions"

    private let captions: MeetingCaptions
    private let pushToTalk: PushToTalkController
    private let cleanup: TextCleanup
    private let turns: EngineTurns
    private var panel: NSPanel?
    /// Fill Screen, and whether the window fills its screen, for the window's buttons.
    let fill: CaptionFill
    /// The save panel while it is open, and what set it up and keeps its Format menu.
    private var saving: (save: CaptionSavePanel, panel: NSSavePanel)?
    /// True from the note that the displays went to sleep until the note that they woke,
    /// or until the window shows or can be seen again.
    private var displaysAsleep = false
    /// The displays' sleep and wake, and Orra hidden and shown again.
    private var observers: [any NSObjectProtocol] = []

    init(captions: MeetingCaptions, pushToTalk: PushToTalkController, cleanup: TextCleanup, turns: EngineTurns) {
        self.captions = captions
        self.pushToTalk = pushToTalk
        self.cleanup = cleanup
        self.turns = turns
        fill = CaptionFill(frameName: Self.frameName)
        super.init()
        fill.toggle = { [weak self] in
            self?.toggleFill()
        }
        let workspace = NSWorkspace.shared.notificationCenter
        let app = NotificationCenter.default
        observers = [
            workspace.addObserver(forName: NSWorkspace.screensDidSleepNotification, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.displaysSlept(true)
                }
            },
            workspace.addObserver(forName: NSWorkspace.screensDidWakeNotification, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.displaysSlept(false)
                }
            },
            app.addObserver(forName: NSApplication.didHideNotification, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.noteVisibility()
                }
            },
            app.addObserver(forName: NSApplication.didUnhideNotification, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.noteVisibility()
                }
            },
        ]
    }

    func show() {
        let panel = panel ?? makePanel()
        self.panel = panel
        // Without taking the focus from the call.
        panel.orderFrontRegardless()
        // Captions are turned on while the displays are awake.
        displaysAsleep = false
        noteVisibility()
    }

    func close() {
        if let panel {
            fill.end(panel)
        }
        panel?.orderOut(nil)
        noteVisibility()
    }

    // MARK: Fill Screen

    /// Fill Screen and Exit Fill Screen, into the screen the window is on.
    private func toggleFill() {
        guard let panel else { return }
        if fill.isOn {
            fill.end(panel)
        } else if let visible = (panel.screen ?? NSScreen.main)?.visibleFrame {
            fill.fill(panel, into: visible)
        }
    }

    // MARK: Save Captions

    /// Save Captions…: brings Orra forward, since the caption window never takes the
    /// focus, and shows the save panel on its own, not on the caption window. The file
    /// gets the meeting the user chose Save Captions… for, with the final sentences it has
    /// when the user clicks Save, also when captions started again meanwhile.
    func saveCaptions() {
        if let saving {
            NSApplication.shared.activate()
            saving.panel.makeKeyAndOrderFront(nil)
            return
        }
        let store = captions.store
        let asked = store.meeting
        guard let first = asked.transcript.sentences.first else { return }
        let panel = NSSavePanel()
        let save = CaptionSavePanel(panel: panel, format: CaptionRecord.loadFormat(), start: first.heardAt ?? .now)
        saving = (save, panel)
        NSApplication.shared.activate()
        panel.begin { [weak self] response in
            guard let self else { return }
            self.saving = nil
            guard response == .OK, let url = panel.url else { return }
            CaptionRecord.saveFormat(save.format)
            let meeting = store.meeting(since: asked)
            self.write(meeting.transcript, droppedBeyond: meeting.droppedBeyond, as: save.format, to: url)
        }
    }

    /// Builds the contents and writes them away from the main actor, since a long meeting
    /// takes a moment to lay out. Logs the count, the format and whether translations went
    /// in, never the text or the file's name. A file written shows as a check mark on the
    /// window's Copy button and is announced to VoiceOver.
    private func write(_ transcript: CaptionTranscript, droppedBeyond limit: Int?, as kind: FileTranscript.Kind, to url: URL) {
        let count = transcript.sentences.count
        let translated = transcript.sentences.contains { $0.translatedText != nil }
        Task {
            do {
                try await Task.detached(priority: .userInitiated) {
                    try CaptionRecord.write(transcript, droppedBeyond: limit, as: kind, to: url)
                }.value
                Logger.captions.notice("Captions saved, \(count, privacy: .public) sentences as \(kind.pathExtension, privacy: .public), \(translated ? "with" : "without", privacy: .public) translations")
                captions.noteSaved()
                AccessibilityNotification.Announcement(String(localized: "Saved")).post()
            } catch {
                Logger.captions.error("Saving the captions failed: \((error as NSError).domain, privacy: .public) \((error as NSError).code, privacy: .public)")
                NSApplication.shared.activate()
                NSAlert(error: error).runModal()
            }
        }
    }

    /// Whether the window can be seen: ordered in and not hidden with Orra, not minimized,
    /// not covered whole by other windows, and on displays that are awake. A window that is
    /// covered in part counts as seen. Internal for tests.
    nonisolated static func canBeSeen(onScreen: Bool, miniaturized: Bool, occlusion: NSWindow.OcclusionState, displaysAsleep: Bool) -> Bool {
        onScreen && !miniaturized && occlusion.contains(.visible) && !displaysAsleep
    }

    /// Tells the captions whether the window can be seen now.
    private func noteVisibility() {
        guard let panel else {
            captions.setWindowVisible(false)
            return
        }
        captions.setWindowVisible(Self.canBeSeen(onScreen: panel.isVisible, miniaturized: panel.isMiniaturized, occlusion: panel.occlusionState, displaysAsleep: displaysAsleep))
    }

    private func displaysSlept(_ asleep: Bool) {
        displaysAsleep = asleep
        noteVisibility()
    }

    /// Internal so tests can check the panel without showing it.
    func makePanel() -> NSPanel {
        let panel = NSPanel(
            contentRect: NSRect(origin: .zero, size: Self.defaultSize),
            styleMask: [.titled, .closable, .resizable, .fullSizeContentView, .nonactivatingPanel, .utilityWindow],
            backing: .buffered,
            defer: true
        )
        panel.title = String(localized: "Live Captions")
        panel.titlebarAppearsTransparent = true
        panel.isFloatingPanel = true
        panel.level = .floating
        // On every Space, over full screen apps too.
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.hidesOnDeactivate = false
        panel.isMovableByWindowBackground = true
        panel.isReleasedWhenClosed = false
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.minSize = Self.minimumSize
        panel.delegate = self
        let background = NSVisualEffectView()
        background.material = .hudWindow
        background.blendingMode = .behindWindow
        background.state = .active
        let content = NSHostingView(rootView: CaptionView(captions: captions, pushToTalk: pushToTalk, cleanup: cleanup, turns: turns, fill: fill))
        content.translatesAutoresizingMaskIntoConstraints = false
        // Only the minimum size. With the default, the scroll view's growing content sets
        // the window's height, and the user could not make it shorter.
        content.sizingOptions = [.minSize]
        background.addSubview(content)
        NSLayoutConstraint.activate([
            content.leadingAnchor.constraint(equalTo: background.leadingAnchor),
            content.trailingAnchor.constraint(equalTo: background.trailingAnchor),
            content.topAnchor.constraint(equalTo: background.topAnchor),
            content.bottomAnchor.constraint(equalTo: background.bottomAnchor),
        ])
        panel.contentView = background
        if !panel.setFrameUsingName(Self.frameName) {
            place(panel)
        }
        panel.setFrameAutosaveName(Self.frameName)
        return panel
    }

    /// The first time: bottom center of the main screen, above where the recording
    /// indicator shows.
    private func place(_ panel: NSPanel) {
        guard let visible = NSScreen.main?.visibleFrame else { return }
        panel.setFrameOrigin(NSPoint(x: visible.midX - Self.defaultSize.width / 2, y: visible.minY + 140))
    }

    func windowWillClose(_ notification: Notification) {
        if let panel {
            fill.end(panel)
        }
        captions.setOn(false)
    }

    /// Covered, or seen again. A window that can be seen means that the displays are
    /// awake, so a note of their wake that never came does not let the display sleep while
    /// captions show.
    func windowDidChangeOcclusionState(_ notification: Notification) {
        if panel?.occlusionState.contains(.visible) == true {
            displaysAsleep = false
        }
        noteVisibility()
    }

    /// The panel cannot be minimized today, so these only keep the visibility right if it
    /// ever can.
    func windowDidMiniaturize(_ notification: Notification) {
        noteVisibility()
    }

    func windowDidDeminiaturize(_ notification: Notification) {
        noteVisibility()
    }

    /// A click in the window shows that the screen is unlocked, see
    /// MeetingCaptions.userIsAtTheScreen().
    func windowDidBecomeKey(_ notification: Notification) {
        captions.userIsAtTheScreen()
    }
}

/// Fill Screen: whether the caption window fills its screen, the action of its buttons,
/// which CaptionWindow sets, and the frames. The frame is not kept under the frame name
/// while the window fills the screen, so it opens at its own size the next time. Nothing
/// of it is saved.
@Observable
final class CaptionFill {
    private(set) var isOn = false
    @ObservationIgnored var toggle: () -> Void = {}
    /// The name macOS keeps the window's frame under.
    @ObservationIgnored private let frameName: String
    /// The window's frame before it filled the screen, nil while it does not.
    @ObservationIgnored private var frameBefore: NSRect?

    init(frameName: String) {
        self.frameName = frameName
    }

    /// Makes the window cover `visibleFrame`, the part of its screen without the menu bar
    /// and the Dock.
    func fill(_ window: NSWindow, into visibleFrame: NSRect) {
        guard frameBefore == nil else { return }
        frameBefore = window.frame
        window.setFrameAutosaveName("")
        window.setFrame(visibleFrame, display: true)
        isOn = true
    }

    /// Puts the window back where it was before it filled the screen, and keeps its frame
    /// under the frame name again. Nothing happens while it does not fill the screen.
    func end(_ window: NSWindow) {
        guard let frame = frameBefore else { return }
        frameBefore = nil
        let current = (window.screen ?? NSScreen.main)?.visibleFrame
        window.setFrame(Self.frameToRestore(frame, visibleFrames: NSScreen.screens.map(\.visibleFrame), current: current), display: true)
        window.setFrameAutosaveName(frameName)
        isOn = false
    }

    /// The frame to go back to: the one from before, unless no screen shows any of it
    /// anymore, as after its display was disconnected while the window filled another.
    /// Then that size, within `current`, centered on it, so the window is never put back
    /// out of sight and kept there under the frame name.
    nonisolated static func frameToRestore(_ frame: NSRect, visibleFrames: [NSRect], current: NSRect?) -> NSRect {
        guard let current, !visibleFrames.contains(where: { $0.intersects(frame) }) else { return frame }
        let width = min(frame.width, current.width)
        let height = min(frame.height, current.height)
        return NSRect(x: current.midX - width / 2, y: current.midY - height / 2, width: width, height: height)
    }

    /// The room at each side of the sentences beyond the window's own margin: 5% of the
    /// width while the window fills the screen, so a line is not too long to follow to the
    /// next, and none otherwise.
    nonisolated static func extraMargin(width: Double, filling: Bool) -> Double {
        filling ? (width * 0.05).rounded() : 0
    }
}

/// What CaptionSavePanel sets and reads on the save panel. NSSavePanel has all of it.
/// Tests give a stand in, since a real panel needs the save panel service of macOS, and a
/// busy CI runner may not answer it in time. Then the panel keeps none of what is set on it.
protocol CaptionSavePanelFields: AnyObject {
    var nameFieldStringValue: String { get set }
    var allowedContentTypes: [UTType] { get set }
    var canCreateDirectories: Bool { get set }
    var isExtensionHidden: Bool { get set }
    var level: NSWindow.Level { get set }
    var message: String! { get set }
    var accessoryView: NSView? { get set }
}

extension NSSavePanel: CaptionSavePanelFields {}

/// Sets up the save panel of Save Captions…: a Format menu under it for plain text or
/// subtitles, which changes the file's type and the extension of its name, and a line that
/// asks the user to get the consent of the others. It starts in the folder macOS remembers.
/// The caller shows the panel and keeps this while it is open, since the Format menu calls
/// it. Internal so tests can check it with a stand in for the panel.
final class CaptionSavePanel: NSObject {
    private let panel: any CaptionSavePanelFields
    private(set) var format: FileTranscript.Kind
    private let popup = NSPopUpButton(frame: .zero, pullsDown: false)
    private static let formats: [FileTranscript.Kind] = [.text, .subtitles]
    /// The name offered, which a format chosen while the name field is empty goes back to.
    private let suggestedName: String

    init(panel: any CaptionSavePanelFields, format: FileTranscript.Kind, start: Date, timeZone: TimeZone = .current) {
        self.panel = panel
        self.format = format
        suggestedName = CaptionRecord.suggestedName(start: start, as: format, timeZone: timeZone)
        super.init()
        panel.nameFieldStringValue = suggestedName
        panel.canCreateDirectories = true
        panel.isExtensionHidden = false
        // Above the caption window, which floats over other windows and may fill the
        // screen, so it never covers the panel.
        panel.level = .modalPanel
        panel.message = String(localized: "The file keeps what was said, including other people's words. Ask them before you keep a record.")
        for kind in Self.formats {
            let ext = "." + kind.pathExtension
            popup.addItem(withTitle: kind == .text ? String(localized: "Plain Text (\(ext))") : String(localized: "Subtitles (\(ext))"))
        }
        popup.target = self
        popup.action = #selector(formatChosen(_:))
        let label = NSTextField(labelWithString: String(localized: "Format:"))
        // VoiceOver names the menu by the label in front of it.
        popup.setAccessibilityTitleUIElement(label)
        let row = NSStackView(views: [label, popup])
        row.orientation = .horizontal
        row.spacing = 8
        row.edgeInsets = NSEdgeInsets(top: 8, left: 16, bottom: 8, right: 16)
        panel.accessoryView = row
        choose(format)
    }

    @objc private func formatChosen(_ sender: NSPopUpButton) {
        let index = sender.indexOfSelectedItem
        guard Self.formats.indices.contains(index) else { return }
        choose(Self.formats[index])
    }

    /// Chooses a format, as the Format menu does: the file's type, and the extension of
    /// the name typed so far.
    func choose(_ kind: FileTranscript.Kind) {
        format = kind
        popup.selectItem(at: Self.formats.firstIndex(of: kind) ?? 0)
        // A subtitle file is text that macOS has no type of its own for.
        panel.allowedContentTypes = [UTType(filenameExtension: kind.pathExtension, conformingTo: .plainText) ?? .plainText]
        // Read as a String, which is empty when the panel has no name, as after its
        // connection to the save panel service of macOS timed out. Read straight as an
        // NSString, a missing name stopped Orra. An empty name gets the one offered.
        let typed: String = panel.nameFieldStringValue
        let name = (typed.trimmingCharacters(in: .whitespaces).isEmpty ? suggestedName : typed) as NSString
        let stem = Self.formats.map(\.pathExtension).contains(name.pathExtension.lowercased()) ? name.deletingPathExtension : name as String
        panel.nameFieldStringValue = stem + "." + kind.pathExtension
    }

    /// The titles of the Format menu, for tests.
    var formatTitles: [String] {
        popup.itemTitles
    }
}

/// The captions, newest at the bottom, with what is in the way above them, and what
/// captions listen to, the display mode, the caption target, Copy, the text size and look
/// and Fill Screen at the top. While captions listen to the microphone, a line under the
/// top row says so. High contrast draws it all on black, with controls for a dark window.
struct CaptionView: View {
    @Bindable var captions: MeetingCaptions
    let pushToTalk: PushToTalkController
    @Bindable var cleanup: TextCleanup
    /// Whether a dictation holds the captions, see EngineTurns.
    let turns: EngineTurns
    let fill: CaptionFill

    /// What onScrollGeometryChange reports to CaptionFollow.
    private struct ScrollGeometry: Equatable {
        let offset: Double
        let contentHeight: Double
        let viewportHeight: Double
    }

    /// Where the list is scrolled to, so the follow logic can move it to the bottom.
    @State private var position = ScrollPosition(edge: .bottom)
    /// True while the scroll view reports the user scrolling.
    @State private var userScrolls = false
    /// The width of the list, for the room at its sides while the window fills the screen.
    @State private var width = 0.0

    private var highContrast: Bool {
        captions.look.style == .highContrast
    }

    var body: some View {
        let look = captions.look
        VStack(alignment: .leading, spacing: 8) {
            // What captions listen to by name and three segments while they fit. In a
            // narrower window the modes become a menu first, since the source is the
            // choice that says whether the microphone is used, then the source shows as
            // its icon, and last the caption target as its icon.
            ViewThatFits(in: .horizontal) {
                topRow(sourceTitle: true, segmented: true, targetTitle: true)
                topRow(sourceTitle: true, segmented: false, targetTitle: true)
                topRow(sourceTitle: false, segmented: false, targetTitle: true)
                topRow(sourceTitle: false, segmented: false, targetTitle: false, fillButton: fill.isOn)
            }
            // Also while a dictation pauses the captions, since the microphone stays on.
            if let input = captions.microphoneInUse {
                MicrophoneSign(input: input, look: look)
            }
            CaptionNotes(captions: captions, pushToTalk: pushToTalk, cleanup: cleanup, turns: turns, look: look)
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 10) {
                    // Says where captions come from, since a test with one's own voice
                    // gives none of what the Mac plays. The note that nothing plays says
                    // the same, so the placeholder hides while that note shows.
                    if captions.store.sentences.isEmpty, captions.silence != .noAudio {
                        Group {
                            if captions.source == .microphone {
                                Text("Captions of what you say into the microphone appear here.")
                            } else {
                                Text("Captions of what the Mac plays, such as a call or a video, appear here. To caption what you say, choose Microphone in the menu at the top left of the window.")
                            }
                        }
                        .font(look.textSize.noteFont)
                        .foregroundStyle(highContrast ? AnyShapeStyle(Color.white) : AnyShapeStyle(.secondary))
                    }
                    ForEach(captions.store.shown) { sentence in
                        CaptionSentenceView(sentence: sentence, lines: captions.displayMode.lines(for: sentence), look: look)
                            .id(sentence.id)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, CaptionFill.extraMargin(width: width, filling: fill.isOn))
                .textSelection(.enabled)
            }
            .onGeometryChange(for: Double.self) { geometry in
                geometry.size.width
            } action: { newWidth in
                width = newWidth
            }
            .scrollPosition($position)
            .onScrollPhaseChange { _, phase in
                userScrolls = phase == .interacting || phase == .decelerating
            }
            // Every change of the content or the window comes through here, after layout,
            // so the move down sees the new height. Moving down from onChange of the
            // sentences ran before layout and stopped at the old bottom.
            .onScrollGeometryChange(for: ScrollGeometry.self) { geometry in
                ScrollGeometry(offset: geometry.contentOffset.y, contentHeight: geometry.contentSize.height, viewportHeight: geometry.containerSize.height)
            } action: { _, geometry in
                if captions.follow.update(offset: geometry.offset, contentHeight: geometry.contentHeight, viewportHeight: geometry.viewportHeight, userScrolls: userScrolls) {
                    position.scrollTo(edge: .bottom)
                }
            }
            .overlay(alignment: .bottomTrailing) {
                if !captions.follow.isFollowing, !captions.store.sentences.isEmpty {
                    Button("Jump to Latest") {
                        captions.follow.jumpToLatest()
                        position.scrollTo(edge: .bottom)
                    }
                    .controlSize(.small)
                    .padding(6)
                }
            }
        }
        .padding(.horizontal, 14)
        .padding(.top, 30)
        .padding(.bottom, 12)
        .frame(minWidth: CaptionWindow.minimumSize.width, minHeight: CaptionWindow.minimumSize.height)
        .background {
            if highContrast {
                Color.black
                    .ignoresSafeArea()
            }
        }
        .environment(\.colorScheme, highContrast ? .dark : colorScheme)
        .modelDownloadAlert("Download the model for translation?", isPresented: $cleanup.isConfirmingCaptionDownload, models: cleanup.models) {
            cleanup.confirmCaptionDownload()
        }
    }

    /// The scheme of the system, which high contrast replaces with dark.
    @Environment(\.colorScheme) private var colorScheme

    /// The top row: what captions listen to and what they show at the left, the caption
    /// target, Copy, the text size and look and Fill Screen at the right. The narrowest
    /// row leaves out the button of Fill Screen, which the menu of the text size and look
    /// also has, unless the window fills the screen, so the way back is always in view.
    private func topRow(sourceTitle: Bool, segmented: Bool, targetTitle: Bool, fillButton: Bool = true) -> some View {
        HStack(spacing: 8) {
            CaptionSourceMenu(captions: captions, showsTitle: sourceTitle)
            if segmented {
                CaptionModePicker(captions: captions)
                    .pickerStyle(.segmented)
            } else {
                CaptionModePicker(captions: captions)
                    .pickerStyle(.menu)
            }
            Spacer(minLength: 0)
            CaptionTargetMenu(captions: captions, cleanup: cleanup, showsTitle: targetTitle)
            CaptionCopyButton(captions: captions)
            CaptionLookMenu(captions: captions, fill: fill)
            if fillButton {
                CaptionFillButton(fill: fill)
            }
        }
    }
}

/// The text size, high contrast, the times and Fill Screen, as an icon at the top right.
/// Settings has the first three too.
private struct CaptionLookMenu: View {
    let captions: MeetingCaptions
    let fill: CaptionFill

    var body: some View {
        Menu {
            Picker("Caption text size", selection: Binding(get: { captions.look.textSize }, set: { captions.setTextSize($0) })) {
                ForEach(CaptionTextSize.allCases, id: \.self) { size in
                    Text(size.title).tag(size)
                }
            }
            .pickerStyle(.inline)
            .labelsHidden()
            Divider()
            Toggle("High Contrast", isOn: Binding(get: { captions.look.style == .highContrast }, set: { captions.setStyle($0 ? .highContrast : .standard) }))
            Toggle("Show Times", isOn: Binding(get: { captions.look.showsTimes }, set: { captions.setShowsTimes($0) }))
            Divider()
            if fill.isOn {
                Button("Exit Fill Screen") {
                    fill.toggle()
                }
            } else {
                Button("Fill Screen") {
                    fill.toggle()
                }
            }
        } label: {
            Label("Text Size and Look", systemImage: "textformat.size")
                .labelStyle(.iconOnly)
        }
        .menuStyle(.button)
        .buttonStyle(.borderless)
        .menuIndicator(.visible)
        .fixedSize()
        .help(Text("Text Size and Look"))
    }
}

/// Fill Screen at the far right, and Exit Fill Screen while the window fills its screen,
/// which Esc presses too while the window has the focus.
private struct CaptionFillButton: View {
    let fill: CaptionFill

    var body: some View {
        Button {
            fill.toggle()
        } label: {
            if fill.isOn {
                Label("Exit Fill Screen", systemImage: "arrow.down.right.and.arrow.up.left")
                    .labelStyle(.iconOnly)
            } else {
                Label("Fill Screen", systemImage: "arrow.up.left.and.arrow.down.right")
                    .labelStyle(.iconOnly)
            }
        }
        .buttonStyle(.borderless)
        .fixedSize()
        .help(fill.isOn ? Text("Exit Fill Screen") : Text("Fill Screen"))
        .keyboardShortcut(fill.isOn ? .cancelAction : nil)
    }
}

/// What captions listen to: what the Mac plays or the microphone, as in Settings. The
/// choice's name shows beside its icon where the row has room, and the icon alone
/// otherwise.
private struct CaptionSourceMenu: View {
    let captions: MeetingCaptions
    let showsTitle: Bool

    var body: some View {
        Menu {
            Picker("Captions listen to", selection: Binding(get: { captions.source }, set: { captions.setSource($0) })) {
                ForEach(CaptionSource.allCases, id: \.self) { source in
                    Label(source.title, systemImage: source.systemImage)
                        .tag(source)
                }
            }
            .pickerStyle(.inline)
            .labelsHidden()
        } label: {
            let label = Label {
                Text(verbatim: captions.source.title)
            } icon: {
                Image(systemName: captions.source.systemImage)
            }
            if showsTitle {
                label.labelStyle(.titleAndIcon)
            } else {
                label.labelStyle(.iconOnly)
            }
        }
        .menuStyle(.button)
        .buttonStyle(.borderless)
        .menuIndicator(.visible)
        .fixedSize()
        .help(Text("Captions listen to"))
        .accessibilityLabel(Text("Captions listen to"))
        .accessibilityValue(Text(verbatim: captions.source.title))
    }
}

/// The sign that captions listen to the microphone, with its name, under the top row. Plain
/// text, so VoiceOver reads it, next to the orange dot macOS shows in the menu bar.
private struct MicrophoneSign: View {
    let input: AudioInput
    let look: CaptionLook

    var body: some View {
        Label {
            Text("Microphone on: \(input.name)")
        } icon: {
            Image(systemName: "mic.fill")
                .foregroundStyle(.orange)
        }
        .font(look.textSize.noteFont)
        .foregroundStyle(look.style == .highContrast ? AnyShapeStyle(Color.white) : AnyShapeStyle(.primary))
        .accessibilityElement(children: .combine)
    }
}

/// What the window shows of each sentence: Original, Translated or Both, as in Settings.
private struct CaptionModePicker: View {
    let captions: MeetingCaptions

    var body: some View {
        Picker("Show", selection: Binding(get: { captions.displayMode }, set: { captions.setDisplayMode($0) })) {
            ForEach(CaptionDisplayMode.allCases, id: \.self) { mode in
                CaptionModeChoice(mode: mode)
                    .tag(mode)
            }
        }
        .labelsHidden()
        .fixedSize()
    }
}

/// The language captions translate into, as on the Meeting Interpretation page, with the
/// choice checked. Off in Original, which does not translate. Its name shows beside its
/// icon unless the window is narrow.
private struct CaptionTargetMenu: View {
    let captions: MeetingCaptions
    let cleanup: TextCleanup
    let showsTitle: Bool

    var body: some View {
        // A target saved for another dictation language shows as the one it acts as.
        let target = cleanup.effectiveCaptionTarget
        Menu {
            Picker("Translate captions into", selection: Binding(get: { target }, set: { cleanup.pickCaptionTarget($0) })) {
                ForEach(CaptionTarget.choices(for: cleanup.dictationLanguage), id: \.self) { choice in
                    Text(choice.title).tag(choice)
                }
            }
            .pickerStyle(.inline)
            .labelsHidden()
        } label: {
            let label = Label {
                Text(target.title)
            } icon: {
                Image(systemName: "translate")
            }
            if showsTitle {
                label.labelStyle(.titleAndIcon)
            } else {
                label.labelStyle(.iconOnly)
            }
        }
        .menuStyle(.button)
        .buttonStyle(.borderless)
        .menuIndicator(.visible)
        .fixedSize()
        .help(Text("Translate captions into"))
        .accessibilityLabel(Text("Translate captions into"))
        .accessibilityValue(Text(target.title))
        .disabled(!captions.displayMode.translates)
    }
}

/// Copy at the top right. A click copies every final sentence the way the window shows
/// it, and the arrow opens a menu for the originals, the translations or both. After a
/// copy the icon shows a checkmark for a moment and VoiceOver hears "Copied".
private struct CaptionCopyButton: View {
    let captions: MeetingCaptions

    /// True for a moment after a copy or a save, for the check mark.
    @State private var done = false
    @State private var reset: Task<Void, Never>?

    var body: some View {
        Menu {
            Button("Copy Original Text") {
                copy(.original)
            }
            Button("Copy Translation") {
                copy(.translation)
            }
            .disabled(!captions.store.hasTranslation)
            Button("Copy Original and Translation") {
                copy(.originalAndTranslation)
            }
            Divider()
            Button("Save Captions…") {
                captions.saveCaptions()
            }
            if captions.store.droppedOldest {
                Divider()
                Text("Orra keeps the last \(captions.store.limit) sentences.")
            }
        } label: {
            Label("Copy All Captions", systemImage: done ? "checkmark" : "doc.on.doc")
                .labelStyle(.iconOnly)
        } primaryAction: {
            copy(nil)
        }
        .menuStyle(.button)
        .buttonStyle(.borderless)
        .menuIndicator(.visible)
        .fixedSize()
        .help("Copy All Captions")
        .disabled(!captions.store.hasFinalSentences)
        // A save ends after its panel closes, also one chosen in Orra's menu.
        .onChange(of: captions.savedFiles) {
            showCheckMark()
        }
    }

    /// Nil copies the way the window shows the sentences.
    private func copy(_ content: CaptionTranscript.Content?) {
        guard captions.copy(captions.store.transcript, as: content) else { return }
        showCheckMark()
        AccessibilityNotification.Announcement(String(localized: "Copied")).post()
    }

    /// The check mark in place of the icon for a moment.
    private func showCheckMark() {
        done = true
        reset?.cancel()
        reset = Task {
            try? await Task.sleep(for: .seconds(1.5))
            if !Task.isCancelled {
                done = false
            }
        }
    }
}

/// One sentence: the main line large, the original small above it, in the size and the
/// style the user chose, with the time it was heard in front of it while Show Times is on.
/// VoiceOver reads the time and the sentence together.
private struct CaptionSentenceView: View {
    let sentence: CaptionSentence
    let lines: [CaptionDisplayMode.Line]
    let look: CaptionLook

    @Environment(\.colorSchemeContrast) private var contrast

    var body: some View {
        if look.showsTimes, let heardAt = sentence.heardAt {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(heardAt, format: .dateTime.hour().minute().second())
                    .font(look.textSize.noteFont)
                    .monospacedDigit()
                    .foregroundStyle(secondaryStyle(waiting: false))
                sentenceLines
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .accessibilityElement(children: .combine)
        } else {
            sentenceLines
        }
    }

    private var sentenceLines: some View {
        // A line still being heard, or waiting for its translation, is lighter in high
        // contrast than the original above a translation.
        let waiting = sentence.isInterim || sentence.translation == .pending
        return VStack(alignment: .leading, spacing: 2) {
            ForEach(Array(lines.enumerated()), id: \.offset) { _, line in
                switch line.style {
                case .main:
                    Text(verbatim: line.text)
                        .font(look.textSize.mainFont)
                        .foregroundStyle(look.style == .highContrast ? AnyShapeStyle(CaptionStyle.highContrastYellow) : AnyShapeStyle(.primary))
                case .secondary:
                    Text(verbatim: line.text)
                        .font(look.textSize.secondaryFont)
                        .foregroundStyle(secondaryStyle(waiting: waiting))
                }
            }
        }
        .lineSpacing(look.textSize.lineSpacing)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    /// White in high contrast, a little dimmer for a line that waits. In the standard
    /// style, grey, or the primary color while Increase Contrast is on.
    private func secondaryStyle(waiting: Bool) -> AnyShapeStyle {
        switch look.style {
        case .highContrast: AnyShapeStyle(waiting ? CaptionStyle.highContrastWaiting : Color.white)
        case .standard: contrast == .increased ? AnyShapeStyle(.primary) : AnyShapeStyle(.secondary)
        }
    }
}

/// Why captions are not complete yet: the capture, the speech model, a dictation, the
/// local model. Internal for tests.
struct CaptionNotes: View {
    let captions: MeetingCaptions
    let pushToTalk: PushToTalkController
    let cleanup: TextCleanup
    let turns: EngineTurns
    /// The size and the style of the notes, see CaptionLook.
    var look = CaptionLook()

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            ForEach(Self.lines(captions: captions, speechReady: pushToTalk.modelState == .ready, turns: turns), id: \.self) { line in
                plainNote(line)
            }
            // The prompt while access is not decided, and the microphone pane of System
            // Settings while it is off, as in the welcome window.
            if case .microphoneUnavailable(.access(let access)) = captions.capture {
                switch access {
                case .notDetermined:
                    Button("Allow Microphone Access…") {
                        pushToTalk.requestMicrophoneAccess()
                    }
                    .controlSize(.small)
                case .denied:
                    Button("Open Microphone Settings…") {
                        pushToTalk.requestMicrophoneAccess()
                    }
                    .controlSize(.small)
                case .authorized, .notConfigured:
                    EmptyView()
                }
            }
            // No translation notes or download until the capture runs. While it starts,
            // captions do not need the model yet, and a download agreed to then would be
            // ignored. None in Original only, which does not translate.
            if captions.capture == .listening, captions.displayMode.translates {
                translationNote
            }
        }
    }

    /// The notes above those of the local model, in order: the capture, the speech model,
    /// and a dictation that holds the captions.
    static func lines(captions: MeetingCaptions, speechReady: Bool, turns: EngineTurns) -> [String] {
        var lines: [String] = []
        switch captions.capture {
        case .unavailable(.notConfigured):
            lines.append(String(localized: "This build of Orra cannot capture the sound the Mac plays yet."))
        case .unavailable(.failed):
            lines.append(String(localized: "Orra could not capture the sound the Mac plays. Turn Live Captions off and on again to try again."))
        case .microphoneUnavailable(.access(.notDetermined)):
            lines.append(String(localized: "The microphone needs permission"))
        case .microphoneUnavailable(.access(.denied)):
            lines.append(String(localized: "Microphone access is off. Turn on Orra under Microphone in System Settings."))
        case .microphoneUnavailable(.access(.notConfigured)):
            lines.append(String(localized: "This build has no microphone usage description"))
        case .microphoneUnavailable(.noInput):
            lines.append(String(localized: "No microphone is connected. Captions start once you connect one."))
        case .microphoneUnavailable(.access(.authorized)), .microphoneUnavailable(.failed):
            lines.append(String(localized: "Orra could not start the microphone. Turn Live Captions off and on again to try again."))
        case .off, .starting, .listening, .pausedWhileLocked:
            switch captions.silence {
            case .noAudio:
                lines.append(String(localized: "Nothing is playing on the Mac. Captions show what the Mac plays, such as a call or a video. To caption what you say, choose Microphone in the menu at the top left of the window."))
            case .noSound:
                lines.append(String(localized: "No sound from the Mac yet. If something is playing, allow Orra under Screen & System Audio Recording in Privacy & Security settings."))
            case .microphoneSilent(let situation):
                lines.append(Silence.advice(for: situation))
            case nil:
                break
            }
        }
        if !speechReady || captions.speechModelMissing {
            lines.append(String(localized: "The speech model is not ready. Captions start once it is loaded."))
        }
        // From the press of a key until the paste, captions start no model call, see
        // EngineTurns. Said once the dictation has gone on for a moment, so a tap of the
        // talk key does not flash it. Not for a capture that failed, which has nothing to
        // catch up on. What the Mac plays waits and catches up, and what the microphone
        // hears meanwhile is left out, see MeetingCaptions.MicrophonePause.
        if turns.dictationNoteDue, captions.capture == .starting || captions.capture == .listening {
            if captions.source == .microphone {
                lines.append(String(localized: "Captions pause while you dictate and go on when you finish."))
            } else {
                lines.append(String(localized: "Captions wait while you dictate and catch up when you finish."))
            }
        }
        return lines
    }

    @ViewBuilder
    private var translationNote: some View {
        let total = cleanup.models.manifest.totalBytes
        switch cleanup.models.state {
        case .installed:
            switch cleanup.engineState {
            case .loading:
                plainNote(CleanupLabels.loading(.translation))
            case .failed:
                plainNote(CleanupLabels.failedToLoad(.translation))
            case .unloaded, .ready, .unloadedWhileIdle:
                EmptyView()
            }
        case .missing:
            plainNote(String(localized: "The local model is not on this Mac yet. Until it is, captions show what was said without translation."))
            Button(CleanupLabels.downloadButton(cleanup.models.state, total: total)) {
                cleanup.isConfirmingCaptionDownload = true
            }
            .controlSize(.small)
        case .downloading(let bytes, _):
            plainNote(CleanupLabels.progress(bytes: bytes, total: total, use: .translation))
        case .failed:
            ForEach(cleanup.models.state.menuLines(total: total), id: \.self) { line in
                plainNote(line)
            }
            Button(CleanupLabels.downloadButton(cleanup.models.state, total: total)) {
                cleanup.confirmCaptionDownload()
            }
            .controlSize(.small)
        case .checking, .verifying:
            EmptyView()
        }
    }

    private func plainNote(_ text: String) -> some View {
        Text(verbatim: text)
            .font(look.textSize.noteFont)
            .foregroundStyle(look.style == .highContrast ? AnyShapeStyle(Color.white) : AnyShapeStyle(.secondary))
            .fixedSize(horizontal: false, vertical: true)
    }
}

extension CaptionSource {
    /// The name of the choice, the same in the window and in Settings, where the row's
    /// label "Captions listen to" supplies the verb.
    var title: String {
        switch self {
        case .systemAudio: String(localized: "What the Mac Plays")
        case .microphone: String(localized: "Microphone")
        }
    }

    var systemImage: String {
        switch self {
        case .systemAudio: "speaker.wave.2"
        case .microphone: "mic.fill"
        }
    }
}

extension CaptionDisplayMode {
    /// The name in the picker, the same in the window and in Settings, where the row's
    /// label "Captions show" supplies the verb.
    var title: LocalizedStringKey {
        switch self {
        case .originalOnly: "Original"
        case .translationOnly: "Translated"
        case .originalAndTranslation: "Both"
        }
    }

    /// The help of the choice. Original only says that it does not translate.
    var help: LocalizedStringKey? {
        switch self {
        case .originalOnly: "Shows what was said, without translating it."
        case .translationOnly, .originalAndTranslation: nil
        }
    }
}

/// One choice of a display mode picker, with its help when it has one. In the window and
/// in Settings.
struct CaptionModeChoice: View {
    let mode: CaptionDisplayMode

    var body: some View {
        if let help = mode.help {
            Text(mode.title)
                .help(Text(help))
        } else {
            Text(mode.title)
        }
    }
}
