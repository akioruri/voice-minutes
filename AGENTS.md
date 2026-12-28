# Repository Guidelines

## Project Overview

`VoiceMinutes` (display name Voice Minutes / 语音纪要) is a SwiftUI meeting-minutes
app for macOS and iOS: record audio, transcribe (on-device Speech or a cloud AI
provider), mark key moments, and generate LLM minutes plus per-block key-point
analysis. The library syncs across devices through CloudKit. Distribution is
**TestFlight only** — there is no DMG packaging script and no CI.

## Project Structure & Module Organization

`VoiceMinutes.xcodeproj` is an Xcode 27 **JSON-shaped project**
(`project.xcproj`). The `VoiceMinutes` app embeds `RecordingActivityExtension`
on iOS only. `RecordingActivity/` contains WidgetKit views and `RecordingShared/`
contains the ActivityKit attributes shared by both targets. Keep their build and
marketing versions aligned. Never include meeting content in the Live Activity.
App sources live under `VoiceMinutes/` (Swift 5, no SwiftPM packages or test target):

- `App/` — `VoiceMinutesApp.swift`, `AppSettings`, `AIProvider`, `APIKeyStore`
  (Keychain), `InterfaceLanguage`, `UbiquitousSettingsMirror` (KVS settings
  mirror; inert without the ubiquity entitlement, degrades to local settings).
- `Models/` — `MeetingModels.swift` (status, folder, record, transcript types),
  `MinutesPrompt.swift` (prompt library model), `SRTBuilder.swift`.
- `Stores/` — `MeetingStore.swift`, the `@Observable` root store for library and
  pipeline state; owns the on-disk library (`recordings.sqlite`, `Meetings/`).
  `LibraryDatabase` owns 19 STRICT tables and one FTS5 virtual table. Each
  sentence belongs to a transcript revision. Marks and note blocks share
  annotations, and answers and minutes are versioned independently.
  `AudioFileStore` keeps one original file under `Meetings/<UUID>/audio.<ext>`.
  Load details before serializing a meeting. Never save placeholder child arrays.
- `Services/Audio/` — recorder (silence-aware chunking), player.
- `Services/Transcription/` — `LocalSpeechTranscriber`, `CloudAIService`,
  `CloudTranscriptionResponse` (including SRT parsing) and `ChunkTranscriber`
  (bounded uploads and recording-relative timestamps).
- `Services/Export/` — Markdown, SRT, PDF exporters.
- `Services/Sync/` — `CloudSyncController` (CKSyncEngine delegate),
  `CloudEntitlements` (container access), `LibrarySyncMapping` (record layout + zone), `LibraryMerge`.
- `Views/` — `Library/`, `Settings/` (General / Models / Analysis / Prompts),
  `Components/`. `Library/Detail/` groups the meeting detail screen, toolbar,
  notes editor, transcript and audio controls.
- `Assets.xcassets`, `VoiceMinutes.icon`, `Info.plist` (`.srt`/`.md` UTIs), and
  `en`/`ja`/`zh-Hans` `.lproj/` with `Localizable.strings` + `InfoPlist.strings`.

## Build, Run & Distribution Commands

```bash
open VoiceMinutes.xcodeproj                        # open in Xcode (Cmd+R to run)
xcodebuild -project VoiceMinutes.xcodeproj -scheme VoiceMinutes \
  -configuration Debug build                       # CLI build
xcodebuild -project VoiceMinutes.xcodeproj -scheme VoiceMinutes \
  -configuration Release -destination 'generic/platform=macOS' \
  -archivePath ~/Library/Developer/Xcode/Archives/Mac.xcarchive \
  -allowProvisioningUpdates archive
# same with -destination 'generic/platform=iOS' for the iOS archive
```

Upload archives via Xcode Organizer → Distribute App → TestFlight. Bump
`CURRENT_PROJECT_VERSION` for every upload (build numbers must be unique per
platform); `MARKETING_VERSION` is the user-visible version. Keep build
artifacts **outside the repository**: `.gitignore` is intentionally minimal
(`.DS_Store`, `xcuserdata`, `.build/`), so archives, logs, and staging
directories must never be written into the repo tree.

The app is sandboxed (bundle id `com.akioruri.voiceminutes`, team `727SCA59NY`).
Reset local state by deleting
`~/Library/Containers/com.akioruri.voiceminutes/Data/Library/Application Support/VoiceMinutes/Development/`
(includes `recordings.sqlite`, `recordings-sync.data`, and `Meetings/`).
On Mac the dev build and the TestFlight build **share this container** — never
run both at once. Each environment has its own library and sync state.

CloudKit environments: dev-signed builds talk to **Development**, TestFlight /
App Store builds to **Production**. The ten application record types in
`CloudKit/schema.ckdb` must be deployed to Production before TestFlight sync works.
Container: `iCloud.com.akioruri.voiceminutes.library`. See `CloudKit/README.md`.

## Testing & Verification

Run `bash Tests/run.sh` on macOS. The isolated checks use temporary SQLite
libraries, synthetic silent M4A audio, local CKAsset round trips and a simulated
download. They do not start the app, use a real account or call AI providers.

There is no test target. Keep the build warning-free and verify changes with a
manual pass in the app. Local Speech throws
`LocalSpeechError.simulatorUnsupported` in the simulator — exercise
transcription and CloudKit on a real device or Mac. Sync failures are
diagnosable in Settings → General (status detail line) and via
`/usr/bin/log show --predicate 'subsystem == "com.akioruri.voiceminutes"'`
(`log` is a zsh builtin; always use the full path).

## Coding Style & Naming Conventions

Four-space indentation, spaces only. Types PascalCase (`MeetingStore`), members
camelCase (`loadLibrary`), enum cases camelCase with lowercase `String` raw
values. Group members with `// MARK: - Section` and document public APIs with
`///`. Failures use `enum <Feature>Error: LocalizedError` with messages resolved
through `InterfaceLanguage.text(...)`.

Strings are **not** SwiftUI `LocalizedStringKey`s: add each key to all three
`Localizable.strings` files and read it with
`InterfaceLanguage.current.text("key")`. Keys use dot-separated domains such as
`audio.pause` and `sync.status.unavailable`.

## Localization & App Naming (do not "fix" these)

- `PRODUCT_NAME` is `Voice Minutes` (with a space) and **must stay equal to the
  base `CFBundleDisplayName`**: Finder only substitutes localized names when
  the bundle filename matches the base display name, otherwise it treats the
  name as a user rename and shows the filename verbatim.
- Per-language names come from `InfoPlist.strings` (zh-Hans = 语音纪要,
  en/ja = Voice Minutes); `LSHasLocalizedDisplayName` is true. Never hardcode
  Chinese into `PRODUCT_NAME` or the base Info.plist.
- `ITSAppUsesNonExemptEncryption` is false (HTTPS / OS crypto only) so uploads
  skip the export-compliance question.

## Sync Architecture Rules

- CKSyncEngine uses `VoiceMinutesAudio` for Audio and the custom zone `VoiceMinutesLibrary` for metadata
  (`LibrarySyncMapping.recordZoneID`). **Never save into `_defaultZone`**: the
  engine uploads there but never fetches it, which silently breaks downloads
  and reinstall restore.
- Accept only schema version 1 in the library zone. Start fresh without
  importing previous libraries or copying records between zones.
- `recordToSend` overlays local fields onto the cached server record to keep
  its change tag; `handleSent` re-queues `serverRecordChanged` failures.
  Preserve this conflict-recovery path.
- Keep `statusDetail` and `Logger` diagnostics on every failure path; they are
  the only window into device-only (TestFlight) sync problems.
- API keys never sync; the KVS settings mirror excludes device-local keys.

## Security & Configuration

API keys belong only in Keychain via `APIKeyStore` — never commit credentials
or `xcuserdata/`. The sandbox enables audio input, networking, user-selected
file access, and iCloud/CloudKit; new capabilities need the matching
`ENABLE_*` build setting / entitlement plus portal registration. The repo must
stay free of secrets and personal data: keys, certificates, provisioning
profiles, and user libraries live outside the tree.

## Commit & Pull Request Guidelines

Short imperative capitalized subjects, no trailing period
(`Add silence-aware audio chunking`). One purpose per PR; explain what changed
and why; flag new localization keys, Keychain/networking/sandbox changes;
attach screenshots for UI work. Branch from `main`; no CI — confirm the build
passes locally first.

## Agent-Specific Instructions

- Prefer the Xcode MCP tools; the workspace identifier changes between
  sessions, so call `XcodeListWorkspaces` first.
- MCP builds use Xcode's in-memory model while CLI `xcodebuild` reads disk;
  reopen the workspace after on-disk project edits.
- Add Swift files through Xcode's Add Files dialog or edit `project.xcproj`
  using its `target-membership` structure; use `AddInfoPlist` /
  `UpdateTargetBuildSetting` for plist keys and build settings.
- Quote paths containing spaces (`Voice Minutes.app`); signing, archiving, and
  keychain commands need escalated permissions.
