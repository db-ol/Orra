import AppKit
import SwiftUI

/// Where a new user stands with the three things Orra needs before the first dictation:
/// the speech model, microphone access and Accessibility access.
nonisolated struct SetupChecklist: Equatable, Sendable {
    nonisolated enum Status: Equatable, Sendable {
        case todo
        case inProgress
        case done
    }

    /// Done once the model is loaded. An installed model that is still loading is in
    /// progress.
    var model: Status
    var microphone: Status
    var accessibility: Status
    /// Whether the model is installed and has not failed to load. It may still be loading.
    var modelInPlace: Bool

    init(installer: ModelInstaller.State, modelState: PushToTalkController.ModelState, microphone: MicrophoneAccess, hotkeyActive: Bool) {
        switch installer {
        case .installed:
            switch modelState {
            case .ready:
                model = .done
                modelInPlace = true
            case .notLoaded, .loading:
                model = .inProgress
                modelInPlace = true
            case .unavailable:
                model = .todo
                modelInPlace = false
            }
        case .checking, .downloading, .verifying:
            model = .inProgress
            modelInPlace = false
        case .missing, .failed:
            model = .todo
            modelInPlace = false
        }
        self.microphone = microphone == .authorized ? .done : .todo
        accessibility = hotkeyActive ? .done : .todo
    }

    @MainActor
    init(_ pushToTalk: PushToTalkController, _ models: ModelInstaller) {
        self.init(installer: models.state, modelState: pushToTalk.modelState, microphone: pushToTalk.microphoneAccess, hotkeyActive: pushToTalk.isHotkeyActive)
    }

    /// Every step is done and the model is loaded, so the next hold dictates.
    var isComplete: Bool {
        model == .done && microphone == .done && accessibility == .done
    }

    /// Whether the user still has something to do. An installed model that is still
    /// loading needs nothing from the user, so launch does not open the welcome window for
    /// it.
    var needsUser: Bool {
        !modelInPlace || microphone != .done || accessibility != .done
    }

    /// The title of the menu item that opens the welcome window, in the language of
    /// `locale`. Getting Started once setup is complete, when the window shows Orra is
    /// ready and Try next. Setup Guide until then, also while the model loads.
    func menuTitle(locale: Locale = .interface) -> String {
        if isComplete {
            String(localized: LocalizedStringResource("Getting Started…", locale: locale))
        } else {
            String(localized: LocalizedStringResource("Setup Guide…", locale: locale))
        }
    }
}

/// The welcome window. AppDelegate shows it at launch until Orra has its model and both
/// permissions, and the menu's Setup Guide, or Getting Started once setup is complete, shows
/// it again. AppKit, because an accessory app cannot open a SwiftUI window at launch.
///
/// The window switches to a language picked in it at once. The menu, Settings and the
/// indicator show the language macOS loaded at launch, so Orra restarts when the window
/// closes with setup complete after a language was picked in it, see `restartsOnClose`.
final class WelcomeWindow {
    private let pushToTalk: PushToTalkController
    private let setup: SetupDownload
    /// The Projects switch, for its row in Try next.
    private let projects: ProjectsSwitch
    /// Called before the window shows, see DockIcon.willShowWindow().
    private let willShow: () -> Void
    private var window: NSWindow?
    private var refresh: Task<Void, Never>?
    private var closeObserver: (any NSObjectProtocol)?
    /// The language last picked in this window, nil until the user picks one here.
    private var pickedHere: AppLanguage?
    /// The card beside System Settings after a button here opened it. Closed with the
    /// window.
    private let settingsGuide = SettingsGuidePanel()
    /// What the try box shows. Emptied when the window closes.
    let tryBox = WelcomeTryBox()
    /// Whether the window came to the front on its own since it was opened, see
    /// `setupCompleted()`. It does so once.
    private var cameForward = false
    /// Whether the try box takes a dictation made with System Settings in front, see
    /// `setupCompleted()`.
    private(set) var takesFromSettings = false
    /// What is in front, read from AppKit. Tests pass their own.
    private let readSurroundings: (@MainActor () -> Surroundings)?
    /// Brings the window to the front. Tests pass their own.
    private let comeForward: (@MainActor () -> Void)?
    /// Called after the window closed.
    var onClose: () -> Void = {}

    /// Whether the window is on screen.
    var isVisible: Bool {
        window?.isVisible ?? false
    }

    /// What the window's decisions about the try box depend on.
    nonisolated struct Surroundings: Equatable, Sendable {
        /// Orra is the active app.
        var appIsActive: Bool
        /// The welcome window is Orra's key window.
        var windowIsKey: Bool
        /// The welcome window is on screen.
        var windowIsVisible: Bool
        /// System Settings is the app in front.
        var settingsInFront: Bool
        var setupComplete: Bool
    }

    init(pushToTalk: PushToTalkController, setup: SetupDownload, projects: ProjectsSwitch, surroundings: (@MainActor () -> Surroundings)? = nil, comeForward: (@MainActor () -> Void)? = nil, willShow: @escaping () -> Void) {
        self.pushToTalk = pushToTalk
        self.setup = setup
        self.projects = projects
        readSurroundings = surroundings
        self.comeForward = comeForward
        self.willShow = willShow
    }

    private var surroundings: Surroundings {
        if let readSurroundings {
            return readSurroundings()
        }
        return Surroundings(
            appIsActive: NSApplication.shared.isActive,
            windowIsKey: window?.isKeyWindow == true,
            windowIsVisible: isVisible,
            settingsInFront: NSWorkspace.shared.frontmostApplication?.bundleIdentifier == SettingsGuidePanel.settingsBundleID,
            setupComplete: SetupChecklist(pushToTalk, setup.speech).isComplete
        )
    }

    /// Brings the window to the front, from behind the app the user is in too.
    func show() {
        let window = self.window ?? makeWindow()
        self.window = window
        willShow()
        window.bringToFront()
        watchMicrophoneAccess()
    }

    /// Shows the text of a dictation in the try box, while Orra is in front, this window is
    /// its key window and setup is complete, so the box is there, and returns whether it
    /// took the text. AppDelegate asks this before it pastes a dictation, after the
    /// Projects window, so the first sentence a user says with the welcome window in front
    /// shows right there, with no clipboard and no Command V. In any other case the
    /// dictation is pasted into the app in front as always, but for the first try with
    /// System Settings in front, see `setupCompleted()`.
    func takeDictation(_ text: String) -> Bool {
        let around = surroundings
        return Self.takeDictation(text, into: tryBox, appIsActive: around.appIsActive, windowIsKey: around.windowIsKey, setupComplete: around.setupComplete, firstTryInSettings: firstTryInSettings(around))
    }

    /// The decision of `takeDictation(_:)`, apart from AppKit for tests.
    static func takeDictation(_ text: String, into tryBox: WelcomeTryBox, appIsActive: Bool, windowIsKey: Bool, setupComplete: Bool, firstTryInSettings: Bool = false) -> Bool {
        guard takesDictations(appIsActive: appIsActive, windowIsKey: windowIsKey, setupComplete: setupComplete, firstTryInSettings: firstTryInSettings), !text.isEmpty else { return false }
        tryBox.take(text)
        return true
    }

    /// `firstTryInSettings` is whether setup turned complete in this open window with
    /// System Settings in front, and System Settings has been in front for every
    /// dictation since.
    nonisolated static func takesDictations(appIsActive: Bool, windowIsKey: Bool, setupComplete: Bool, firstTryInSettings: Bool = false) -> Bool {
        setupComplete && (appIsActive && windowIsKey || firstTryInSettings)
    }

    /// Has the try box follow a cue of the controller, see WelcomeTryBox.handle(_:takes:).
    func handle(_ cue: DictationCue) {
        let around = surroundings
        tryBox.handle(cue, takes: Self.takesDictations(appIsActive: around.appIsActive, windowIsKey: around.windowIsKey, setupComplete: around.setupComplete, firstTryInSettings: firstTryInSettings(around)))
    }

    /// The view calls this when setup turns complete while it shows, not when the window
    /// opens with setup already complete. A new user's last step is most often
    /// Accessibility, so System Settings is the app in front at that moment, and the
    /// first press of the talk key would paste there and leave the try box empty. So the
    /// window comes to the front as the key window of the active app, once per opening,
    /// and only when it is on screen and System Settings is in front: the user is there
    /// because this window sent them, and is never interrupted in any other app.
    ///
    /// macOS may decline the activation. The window is then in front without being the
    /// key window, so until the user dictates anywhere but in System Settings, or closes
    /// the window, the try box also takes a dictation made with System Settings in front.
    func setupCompleted() {
        let around = surroundings
        guard Self.comesForward(cameForward: cameForward, windowIsVisible: around.windowIsVisible, settingsInFront: around.settingsInFront) else { return }
        cameForward = true
        takesFromSettings = true
        if let comeForward {
            comeForward()
        } else {
            window?.bringToFront()
        }
    }

    /// The decision of `setupCompleted()`, apart from AppKit for tests.
    nonisolated static func comesForward(cameForward: Bool, windowIsVisible: Bool, settingsInFront: Bool) -> Bool {
        !cameForward && windowIsVisible && settingsInFront
    }

    /// Whether this dictation is a first try with System Settings in front. A dictation
    /// with anything else in front ends that for good, so a later one in System Settings
    /// is pasted there as always.
    private func firstTryInSettings(_ around: Surroundings) -> Bool {
        if !(around.windowIsVisible && around.settingsInFront) {
            takesFromSettings = false
        }
        return takesFromSettings
    }

    /// What the close of the window does, before `onClose`. The try box keeps nothing once
    /// the window is closed: the box is emptied, and the controller forgets the text it
    /// took, so Copy Last Dictation and Paste Original Text do not offer it afterwards.
    func windowClosed() {
        refresh?.cancel()
        refresh = nil
        settingsGuide.dismiss()
        cameForward = false
        takesFromSettings = false
        if let text = tryBox.clear() {
            pushToTalk.forgetLastDictation(text)
        }
        restartForLanguage()
    }

    private func makeWindow() -> NSWindow {
        let language = AppLanguage.load()
        let view = WelcomeView(pushToTalk: pushToTalk, setup: setup, tryBox: tryBox, language: language, projects: projects) { [weak self] in
            self?.window?.close()
        } localizationChanged: { [weak self] localization in
            self?.window?.title = Self.title(in: localization)
        } languagePicked: { [weak self] language in
            self?.pickedHere = language
        } guideSettings: { [weak self] kind in
            self?.guideSettings(kind)
        } setupCompleted: { [weak self] in
            self?.setupCompleted()
        }
        let window = NSWindow.fitting(hosting: view, title: Self.title(in: language.localization()))
        closeObserver = NotificationCenter.default.addObserver(forName: NSWindow.willCloseNotification, object: window, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.windowClosed()
                // After the close has finished, so the window no longer counts as visible.
                DispatchQueue.main.async {
                    self?.onClose()
                }
            }
        }
        return window
    }

    /// Shows the card beside System Settings, in the window's language, until the
    /// permission is given. Microphone access is read every second while the window is
    /// open, and the controller follows Accessibility, see `watchMicrophoneAccess()`.
    private func guideSettings(_ kind: PermissionDemo.Kind) {
        settingsGuide.show(kind, localization: AppLanguage.load().localization()) { [pushToTalk] in
            switch kind {
            case .microphone: pushToTalk.microphoneAccess == .authorized
            case .accessibility: pushToTalk.isHotkeyActive
            }
        }
    }

    static func title(in localization: String) -> String {
        String(localized: LocalizedStringResource("Welcome to Orra", locale: Locale(identifier: localization)))
    }

    /// Restarts Orra after the window closes when a language picked in it differs from the
    /// one Orra started with, so the menu and Settings show it too.
    private func restartForLanguage() {
        let saved = AppLanguage.load()
        // Settings and Report a Problem are titled windows that may hold a choice or text
        // the user has not finished with. The indicator and the notices are untitled panels.
        let otherWindowOpen = NSApplication.shared.windows.contains {
            $0 !== window && $0.isVisible && $0.styleMask.contains(.titled)
        }
        let restarts = Self.restartsOnClose(
            setupComplete: SetupChecklist(pushToTalk, setup.speech).isComplete,
            dictating: pushToTalk.state != .idle,
            downloading: setup.speech.state.isBusy || setup.cleanup.models.state.isBusy,
            pickedHere: pickedHere == saved,
            otherWindowOpen: otherWindowOpen,
            picked: saved.localization(),
            launched: AppLanguage.launchLocalization
        )
        guard restarts else { return }
        // After the close has finished.
        DispatchQueue.main.async {
            AppLanguage.restart()
        }
    }

    /// Whether closing the window restarts Orra. Only with setup complete, when a restart
    /// interrupts nothing: the speech model is installed, the cleanup model is not
    /// downloading, and the talk key and the language are saved the moment they are chosen. The window does not come
    /// back at the next launch then. With steps left, as after Not Now, Orra goes on, a
    /// download included, and shows the picked language at its next launch. Never during a
    /// dictation, and only for a language picked in this window, so a choice made in
    /// Settings waits for its own Restart Orra button. Never while another window is open,
    /// such as Settings or an unsent problem report, since quitting would close it.
    nonisolated static func restartsOnClose(setupComplete: Bool, dictating: Bool, downloading: Bool, pickedHere: Bool, otherWindowOpen: Bool, picked: String, launched: String) -> Bool {
        setupComplete && !dictating && !downloading && pickedHere && !otherWindowOpen && picked != launched
    }

    /// While the window is open, microphone access is read every second, so a change in
    /// System Settings shows without a relaunch. Reading never shows a prompt.
    /// Accessibility is not read here: the controller watches it, see
    /// PushToTalkController.watchAccess().
    private func watchMicrophoneAccess() {
        guard refresh == nil else { return }
        refresh = Task { [pushToTalk] in
            while !Task.isCancelled {
                pushToTalk.refreshMicrophoneAccess()
                try? await Task.sleep(for: .seconds(1))
            }
        }
    }
}

extension NSWindow {
    /// A titled window that closes but does not resize, sized by its SwiftUI content as
    /// that grows, such as a step that shows the download's progress, kept when closed and
    /// centered. The welcome window and Report a Problem.
    static func fitting(hosting content: some View, title: String) -> NSWindow {
        let controller = NSHostingController(rootView: content)
        controller.sizingOptions = [.preferredContentSize]
        let window = NSWindow(contentViewController: controller)
        window.title = title
        window.styleMask = [.titled, .closable]
        window.isReleasedWhenClosed = false
        window.center()
        return window
    }

    /// Brings the window to the front, from behind the app the user is in too. macOS may
    /// decline the activation, for example at login, and the window still comes to the
    /// front.
    func bringToFront() {
        NSApplication.shared.activate()
        makeKeyAndOrderFront(nil)
        orderFrontRegardless()
    }
}
