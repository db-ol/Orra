# Orra engineering guide

Orra is an open source voice input app for macOS. Transcription runs on the user's Mac.
Projects, an optional module for mail and project folders, ships as a preview.
Projects code must keep it off by default, read mail only through the Mail app and files
only in the folders the user adds, and use no language model on them but the local cleanup model.
This file is the guide for anyone, human or agent, who changes this repository.

## Platform
- macOS 15.6 or later. Apple Silicon first.
- Swift 6 with strict concurrency. The project sets default actor isolation to MainActor.
- SwiftUI by default. AppKit only where SwiftUI cannot do the job (menu bar, window control, events).
- SwiftPM for approved dependencies only. docs/dependencies.md lists them. speech-swift
  (product Qwen3ASR, pinned commit) is approved for Qwen3-ASR 1.7B.
- Distributed outside the Mac App Store. App Sandbox is off because Orra will use Accessibility APIs.
- Signed by team X77KW5VYFJ. Releases use its Developer ID and are notarized. The hardened
  runtime is on with two exceptions: the audio input entitlement, which the microphone
  needs, and the Apple Events entitlement, which Projects needs to read mail in the Mail
  app, approved by the maintainer on 2026-10-18.

## Intended flow
Hotkey -> Audio Capture -> TranscriptionEngine -> optional RewriteEngine -> Text Injection
Show text while you speak (off until the user turns it on): the recording in progress -> pieces at pauses (CaptionSegmenter) -> speech model -> the recording indicator, never pasted
Live Captions (off at every launch): what the Mac plays (SystemAudioTap), or the microphone when the user chooses it (CaptionMicrophone) -> CaptionSegmenter -> speech model -> optional translation -> caption window -> the clipboard or a file the user saves, on the user's click
Projects (optional, a preview): Mail app (Apple Events) and project folders -> local index -> cleanup model -> Projects window -> Mail's reply window and the clipboard, on the user's click
Transcribe File: the one file the user drops or picks -> FileAudioSource (16 kHz mono, streamed) -> segments at pauses -> speech model, after dictation -> Transcribe File window -> the clipboard or a file the user saves, on the user's click
Import Words: the text the user pastes into its sheet, or the one text file the user picks -> rules and ScreenNames, no model -> a checklist -> the words the user ticks -> the vocabulary

Keep it simple. Do not add a protocol, layer, or abstraction without a concrete need in the code today.

## Out of scope
No backend, no Orra accounts, no analytics, no cloud transcription, and no platforms other
than macOS. No database, except the Projects index (SQLite from macOS, in Application
Support), which Projects code may create and use only while Projects is on. No cloud LLM,
neither for rewriting nor for Projects. Optional rewriting on this Mac with a local model, with the dictated
text always recoverable, is allowed. It is off by default, except that on a Mac with 16 GB
of memory or more, a new user's Download Models in the welcome window also downloads the
cleanup model and turns cleanup on. The button shows the total size of both models, and
the user can turn cleanup off in Settings. A saved choice is never changed. The
maintainer approved this on 2026-10-15. Polish, which rewrites a dictation of the talk
key as clear, concise written text with the same model, is off by default for everyone,
also on a Mac with 16 GB, and the welcome window never turns it on.

## Build discipline
Build (run in the repository root):

    xcodebuild -project Orra.xcodeproj -scheme Orra -destination 'platform=macOS,arch=arm64' -derivedDataPath build/DerivedData build

Test: the same command with `-testLanguage en -testRegion US test` in place of `build`. The
tests compare English text, so they run in English whatever the Mac's language. Product >
Test in Xcode uses the Mac's language instead, unless the scheme's Test options set App
Language to English.

The build needs Xcode's Metal Toolchain component and the CudaBuild plugin of mlx-swift
trusted once in Xcode. docs/dependencies.md has the details.

- Build and test after every meaningful change. Read every warning instead of counting them.
- Never silence Swift concurrency warnings to get a green build. Fix the isolation instead.
- Never claim behavior works unless a build or a test verified it. Say what was verified and what was not.
- Orra/ and OrraTests/ are synchronized folder groups. New .swift files placed there are picked up
  automatically. Do not edit project.pbxproj by hand.

## Localization
- The interface is in English, Simplified Chinese (zh-Hans), Japanese (ja) and Spanish
  (es-419). Orra/Localizable.xcstrings holds the strings, and Orra/InfoPlist.xcstrings the
  microphone, system audio and Mail automation prompts. Spanish is Latin American Spanish,
  which a Mac in any Spanish falls back to, and it matches the menu items SwiftUI adds.
- SwiftUI text literals are localized on their own. Text built in code uses
  `String(localized:)`, and SwiftUI shows text that is already localized with
  `Text(verbatim:)`.
- Every new or changed string needs all three translations in the catalog, marked
  translated. Each names menu items, settings panes and keys as macOS does in that
  language.
  - Chinese: full width punctuation (，。：？！（）“”) and a space between Chinese and a
    Latin word or a number.
  - Japanese: です and ます in sentences, the plain form on buttons and menu items. 、 and
    。, full width parentheses, a half width ? and :, and “ ” around the names of buttons
    and settings and around quoted words, as macOS writes them, not 「」. No space between
    Japanese and a Latin word, a number or an argument, as in Orraを終了 and %lld秒.
    Dictation is 音声入力.
  - Spanish: tú, sentence case, ¿? and ¡!, “ ” around quoted words but no quotes around
    the names of buttons and settings. Latin American words, as macOS uses them in es-419:
    Configuración, la Mac, presionar, agregar.
- Keep the keys in the order Xcode writes them, sorted with `localizedStandardCompare`, and
  remove a string the code no longer uses, which Xcode marks stale. LocalizationTests
  checks the strings in the catalog and their order. Xcode adds new strings to the catalog
  when it builds, a command line build does not. This lists every string the code uses, in
  build/Localizations:

      xcodebuild -exportLocalizations -project Orra.xcodeproj -scheme Orra -derivedDataPath build/DerivedData -localizationPath build/Localizations -exportLanguage zh-Hans -exportLanguage ja -exportLanguage es-419 ARCHS=arm64

## Runtime rules
- The keyboard tap runs on the main thread, so every key press on the Mac waits for it. Never
  block the main thread, and keep audio and transcription work off the main actor.
- Quit Orra before turning off or removing its Accessibility access. Revoking access while the
  tap is installed can freeze keyboard and mouse input (Apple Developer Forums thread 844416).
- Orra reads another app's text only for two features, both off until the user turns them on,
  never from a password field or an app holding secure input. Learning from corrections reads the
  field it pasted into, for 3 minutes and only while that field has the focus. It stores the word
  pairs only, never the text, and never logs either. Use names on screen reads up to 1,000
  characters before the cursor in the focused field and the title of its window at the press that
  starts a dictation, and never reads a password manager. In an app that cannot give part of a
  field, it reads the whole field when it holds 20,000 characters or fewer and keeps only the last
  1,000 characters before the cursor. A field that does not say where its cursor is gives only the
  window title. It keeps what it read in memory for that dictation only, gives the speech model
  only the names and rare words taken from it, and never logs or saves the text or the names.
- Projects code must read mail only through the Mail app's scripting, only from the mailboxes
  the user chose and only while Mail runs. It must read files only in the folders the user
  added to any project, and nothing at all while Projects is off. An explanation may use
  passages of other projects' folders, labeled with their project. A draft's text never
  carries another project's passages or facts unless the user chose that file for the email.
  A file the user chooses for an email comes from the index of those folders only. Projects
  code never reads, opens or looks up a file the user drops or names outside them. It only
  offers to add the file's folder to a project, which the user picks in an open panel and
  which then counts for all the project's mail. Words the user types or says into the change
  box never choose, open or look up a file.
  Orra opens Mail only when the user clicks Open Mail, through MailApp.open() in
  Orra/MailApp.swift, which code in Orra/Projects gets as a closure. Nothing else launches
  Mail. Projects code must never read ~/Library/Mail or ask for Full Disk Access. It must
  never log mail or file text, subjects, addresses, names or file names, only counts,
  timings and error codes.
- Projects code recognizes text in images and scanned pages only with Vision on this Mac,
  which is no language model, sends nothing, downloads nothing and runs only between
  dictations. It reads the bytes of a file in a project folder only through the checked read
  of Index/FileText.swift, never by a URL or a path, so no link is followed and no file that
  is not on this Mac is downloaded, and it never resolves an XML entity.
- The Projects model must have no tools. Projects code must treat the model's output as data
  and show it in the Projects window as plain text only. Code in Orra/Projects must never call
  TextInserter, post keyboard events, perform Accessibility actions, open URLs or run
  processes. The Mail bridge must send only its fixed read requests and `reply` with
  `opening window`, with every value passed as an Apple Event parameter, never inside script
  text. Tools/ci/check_rules.py checks these rules.
- Dictation goes first. Projects code must have the model read a long prompt in slices, and
  must start no model call from the press of the talk key or the translation key until the
  dictation is pasted or cancelled, as captions do, see EngineTurns. Every call of a language
  model in Projects must go through ModelGate. Text recognition is no language model and keeps
  out of dictation's way by its own pauses: the folder index recognizes text in images and PDF
  pages one page at a time, only while no sweep waits, and before every page it waits while a
  dictation is under way, while Live Captions run and while a Projects request of the user
  runs, and stops while memory pressure is not normal, in Low Power Mode and while the Mac's
  thermal state is serious or critical. The press of either key and the start of a request
  stop the page under way at once, any other pause within 0.1 s, and that page is recognized
  again later. A page that is being drawn stops once its drawing ends, which cannot be
  stopped, and a page whose drawing alone takes the 20 s a page may take counts as timed out
  and is not drawn again. No model whose trace calls another compiled function, such as a
  mixture of experts model, may join the shared group of ModelGate, see docs/dependencies.md.
  Projects code must load the cleanup model only while the Projects window is open or a
  Projects request runs.
- Show text while you speak, off until the user turns it on, shows the speech model's text of
  a dictation above the bars of the recording indicator while the user speaks. The paste
  still comes from the pass over the whole recording after the release. Its passes are the
  dictation's own calls on the speech model: one at a time, without the vocabulary, the
  names or a language, shared at ModelGate within the dictation's reservation and never
  through EngineTurns, and none while the cleanup model loads. The release and a cancel stop
  the pass under way at its next check. The transcription after the release starts once it
  stopped. A cancel does not wait for it, so that pass may hold the gate shared a little
  past the reservation, and it never waits for a voice request. The text stays in memory
  for that dictation only, in LiveDictation and RecordingFeedback, and is never pasted, kept
  for Copy Last Dictation, logged or saved. It never shows while On screen hint hides the
  indicator, in Low Power Mode, while the Mac's thermal state is serious or critical, or
  while the app in front holds secure input.
- The try box of the welcome window takes the text of a dictation in place of the paste
  only while Orra is the active app, the welcome window is its key window and setup is
  complete, see WelcomeWindow.takeDictation(_:). In any other case the dictation is
  pasted as always, with one exception. When setup turns complete while the window is on
  screen and System Settings is the app in front, as after the last permission, the
  window comes to the front as the key window once, see WelcomeWindow.setupCompleted(),
  and until a dictation with anything else in front or the close of the window, the box
  also takes a dictation made with System Settings in front, since macOS may decline
  the activation. The window never comes forward on its own in any other case. The
  dictation itself is the real one, with the talk key, the
  microphone, the speech model and the rules. The text stays in memory in WelcomeTryBox
  until the window closes. The box is emptied then, and the controller forgets the text
  for Copy Last Dictation and Paste Original Text. It is never logged or saved. The
  sentences the box offers to read are constants in TryExample that the rule steps leave
  as they are.
- Transcribe File reads only the one file the user drops on its window or picks in its open
  panel, through AVFoundation, which may follow no reference to another file or a URL, and
  it refuses a file that is not on this Mac yet instead of having macOS download it. It
  writes no audio to disk: FileAudioSource decodes the file and streams it as 16 kHz mono,
  segment by segment, and caches nothing. The text stays in memory, in FileTranscription,
  until the window closes or another file starts, and the only file it writes is the one
  the user saves from the window. Copy puts the text on this Mac's clipboard through
  ConcealedClipboard. It never logs text or file names, only durations, counts, timings
  and error codes, and it goes online for nothing. Dictation goes first: each segment's
  call takes its turn through EngineTurns, as caption calls do, so a press of the talk key
  or the translation key gets the speech model before the next segment, and the file waits
  while Live Captions run. It uses no language model but the speech model.
- Import Words in Settings, Vocabulary reads only the text the user pastes into its sheet
  or the one text file the user picks in its open panel, of at most 1 MB, and it refuses a
  file that is not on this Mac yet instead of having macOS download it. Nothing is read
  before that paste or that pick, and it never reads the clipboard itself or Contacts. It
  finds names and terms with its own rules and those of ScreenNames, with no language
  model. The text stays in memory, in VocabularyImportModel, until the sheet closes, and
  Orra keeps only the words the user ticks, in the vocabulary. A document comes with no
  word ticked. It never logs the text, a word or the file name, only counts, the mode and
  timings, and it goes online for nothing.
- Orra never writes audio to disk or to the log. The one exception, approved by the maintainer
  on 2026-10-15, is Remember my voice in Settings, off until the user turns it on. It keeps
  the voice sample's audio, never what is said in it, in
  ~/Library/Application Support/io.github.db-ol.Orra/Voice (folder 0700, file 0600, left out
  of backups) until the user removes the sample or turns the switch off. VoiceSampleFile is
  the only code that writes it.
- Live Captions listen to what the Mac plays, or to the microphone only when the user
  chooses it, approved by the maintainer on 2026-11-01. One source at a time, and every
  launch starts with what the Mac plays. Captions ask for microphone access only when the
  user chooses the microphone or clicks the button in the caption window, never when they
  start. They record through their own unit in CaptionMicrophone, never through
  AudioRecorder, and keep nothing of it set up after they stop. While they listen to the
  microphone the caption window says so, and turning captions off, closing the window or
  choosing what the Mac plays lets go of it at once. So do a lock of the screen and a switch
  away from the user's session, approved by the maintainer on 2026-11-02, and captions
  start it again once the screen unlocks or the session is back, if they are still on and
  still listen to it. That start does not count toward the limit of starts again. Any
  process can post the note of an unlock, so captions take one only while the window
  server's session agrees, and they look at the session every 2 s while the screen is
  locked and while they listen to the microphone, since a note may come late or not at
  all. A lock counts from its note, or from a read of the session that says locked at a
  wake, at that look while captions listen to the microphone and right before every start
  of the microphone, approved by the maintainer on 2026-11-05. A sleep of the Mac lets go
  of the microphone too, and the wake starts it again unless the screen is locked then.
  Nothing said meanwhile is captioned, and captions of what the Mac plays go on while the
  screen is locked. From the press of the talk key or the translation key,
  in any mode, until the dictation is pasted or cancelled, while a voice sample records
  and while Orra speaks a translation, microphone captions drop what the microphone hears
  before it reaches the captions, and they go on afterwards. Their unit keeps running
  meanwhile, so the window still says that the microphone is on. A start of their unit
  waits until the pause is over, and only a start already under way at the press
  completes. Their model calls go through EngineTurns as all caption calls do, so a
  dictation waits at most for the end of one caption call already running at the press,
  and usually not at all. They keep only what captions of the Mac keep: the text in memory
  until Orra quits or the user saves it, no audio, and nothing in the log but counts,
  timings and states.
- Live Captions write no file on their own, for either source. The only file they write is
  the one the user picks in the save panel after choosing Save Captions… in the caption
  window or in Orra's menu, approved by the maintainer on 2026-12-10. It holds the final
  sentences in memory at that moment, as plain text with times or as SubRip subtitles, each
  translation next to its original. Nothing is saved automatically. A save while captions
  run gets what there is at that moment, and nothing is added to the file afterwards. The
  text stays in memory as before, and the log gets the number of sentences, the format and
  whether translations went in, never the text or the file name.
  CaptionRecord builds and writes the contents, and only CaptionWindow calls its write,
  with the file the user picked.
- While Live Captions are on and start or listen, their window can be seen (ordered in, not
  minimized or hidden, not covered whole, on displays that are awake), the screen is not
  locked and they heard sound in the last 5 minutes, Orra keeps the display on through one
  process activity with idleDisplaySleepDisabled, the way a video player does, for both
  sources, approved by the maintainer on 2026-11-02, with the 5 minutes on 2026-11-05.
  Sound is what the caption segmenter takes for speech, so the steady noise of a quiet
  room counts as none. AppDelegate holds it while MeetingCaptions.keepsDisplayOn is
  true and ends it as soon as it is not, and macOS drops it when Orra quits. The activity
  never keeps the Mac awake with its displays off, and never holds back a lock the user
  asks for, Sleep or a closed lid.
- MacMemory is the one place that reads the Mac's memory for a decision, and its test
  value, the preference debugMemoryGigabytes, only lowers it. On a Mac with 16 GB of
  memory or less, Orra lowers MLX's buffer cache limit to 512 MB before a model loads and
  clears the cache after each spoken translation, inside the voice's hold of the model
  gate, see MemoryBudget. The limit is one for the process, so code that sets
  `Memory.cacheLimit` must keep the smaller value. A Mac with more than 16 GB behaves as
  before, and a change to that needs the maintainer's approval.
- Orra goes online only for the speech model download the user starts from the menu or the
  welcome window, the cleanup model download the user agrees to in Settings, for Clean Up
  Text, Polish, Translation or Projects, or starts in the welcome window (with the speech model
  through Download Models, or alone while cleanup is on), and for
  update checks through Sparkle that the user allowed or started.
  Launching must never touch the network before the user allowed update checks. Any other
  network use needs the maintainer's approval. docs/model-download.md describes the
  download, and docs/releasing.md the update feed. Projects code must never connect to a
  mail server. It must read mail only through the Mail app, which syncs on its own, and
  must never render email HTML or load remote content. Reading mail over IMAP or a provider
  API needs the maintainer's approval first.

## Needs maintainer approval
Do not change signing, the Development Team, the Bundle ID, entitlements, App Sandbox, or the
deployment target, and do not add a dependency or a new download server, without the
maintainer's approval. If a task needs one of these, write docs/BLOCKED.md with the question
and the options, commit it, and stop.

## Continuous integration
.github/workflows/ci.yml runs two jobs on every pull request and every push to main.
.github/workflows/pages.yml deploys the website in site/ to GitHub Pages when a push to main
changes site/. Keep the site in line with README.md, the user guide in docs/user-guide.md and
docs/privacy.md, as docs/website.md describes.

- Rules check, on Linux: `python3 Tools/ci/check_rules.py`. It fails when one of the values it
  lists at the top differs: the team, bundle IDs, deployment target, App Sandbox, hardened
  runtime, entitlements and signing settings in project.pbxproj, the package references and
  linked products, and the packages and revisions in Package.resolved. It also fails on an
  .xcconfig file and when docs/dependencies.md does not name a pinned package. It covers the
  settings it lists, not every way to change signing, so review signing changes by hand too.
  It also checks the Projects source rules of Runtime rules: the names code in Orra/Projects
  must not use, readers there that open a file by a URL or a path or resolve XML entities
  among them, where NSAttributedString may appear, that Orra/Projects holds Swift files
  only, Apple Events built or sent in Orra outside the files it allows or sent from tests,
  the three events the Mail bridge may build and the window each reply opens,
  script text in any file under Orra, OrraTests or Tools, apps opened outside
  Orra/MailApp.swift and Mail opened from tests, and where SQLite, removing files and
  UserDefaults may appear. It reads names in code, not every way around them, so review
  Projects changes by hand too. The same job runs the tests of the rules check in Tools/ci
  and of the speech evaluation scorer in Tools/speech-eval.
- Build and test, on the xcode-27 runner, a GitHub hosted Mac with Xcode 27.0. It runs the test
  command above with code signing off and plugin validation skipped, downloads the Metal Toolchain
  when the runner lacks it, and skips RealModelTests, which need the model. The wired input test
  in InputUnitTests skips itself without microphone access.
- Never run the tests from an unsigned build on a Mac where a person is logged in without that
  skip in place. Setting up an audio unit asks for microphone access, and answering the prompt
  rewrites Orra's microphone permission for the unsigned build.
- MeetingCaptions gets the microphone and the screen lock as closures,
  MicrophoneCaptionSource and ScreenLockSource, as it gets SystemAudioSource, and tests pass
  fakes. No test starts CaptionMicrophone, sets up its unit, asks for microphone access,
  watches the real screen lock or keeps the display on.
- Tests never send Apple Events. Projects code must keep the Mail bridge behind closures, and
  tests pass fakes, as they do for the models.

Changing one of the checked values still needs the maintainer's approval first. The commit that
makes the approved change also updates the expected values in Tools/ci/check_rules.py, or the
rules check fails.

## Git
- Focused commits with clear messages. One concern per commit.
- No force push, no history rewriting, and no push unless the maintainer asks for it.
- No Xcode user state (xcuserdata) and no build output in commits. Shared schemes under
  xcshareddata are fine to track.
- No secrets, tokens, or personal data in the repository.
