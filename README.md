# Voice Minutes

English | [中文文档](README.zh.md)

Voice Minutes (Chinese display name: 语音纪要) turns meeting recordings into
searchable transcripts and actionable minutes on macOS and iOS: record →
transcribe → mark key moments → AI minutes and key-point analysis, synced
across your devices through iCloud.

## Features

- **Recording** — Record locally and split audio at quiet points for cloud transcription. Files stay in the app
  sandbox.
- **iPhone Live Activities** show recording time and mark count on the Lock Screen and expanded Dynamic Island. Tap to return to the recording. Meeting titles and content stay private.
- **Transcription** — Apple on-device Speech (offline, timestamped) or your own
  cloud AI provider.
- **Key-moment marks** — one tap while recording; marks appear in the transcript
  and can be analyzed by the LLM automatically (customizable prompt, on by
  default).
- **Key-point blocks** — add manually (button / Cmd+Enter) or convert from a
  time mark; each block is independent and can be analyzed on its own; manual
  and generated content are visually distinguished.
- **Minutes** — generate and regenerate with a prompt library: multiple custom
  prompts, a global default, per-folder defaults, and AI-assisted prompt
  generation (title included).
- **Export** — Markdown, SRT subtitles, PDF, M4A audio.
- **iCloud sync** — folders, minutes, transcripts, and key points across
  devices; recordings download on demand when you press play.
- **Localized UI** — Simplified Chinese, English, Japanese; AI output follows
  the UI language.

## Sentence playback

Select a sentence to start continuous playback at its timestamp. With iCloud sync enabled, a missing recording downloads on demand. If you select another sentence during the download, playback starts at the last selection. Boundaries within a single timed passage are estimates.

New recordings and imports use M4A. Existing M4A audio is copied without re-encoding. Other imports are converted locally to AAC in M4A, leaving the external file untouched. Older recordings are converted on export if necessary. SQLite stores each sentence and its timing independently. Production uses `VoiceMinutes/` and development uses `VoiceMinutes/Development/`. Development and TestFlight use separate libraries and sync state. Older test libraries are not imported. See the [storage diagrams](CloudKit/Storage.html). Unfiled meetings use a virtual collection. Only the current transcript, minutes and annotation answers are retained. Summary retries reuse the saved transcript. Use the transcript context menu to rename a speaker. Turning off uploads leaves cloud recordings intact. See [sync and deployment notes](SYNC.md).

## Requirements

- macOS 26 / iOS 26 or later
- Xcode 27 to build from source

## Install

- **TestFlight** (recommended): install through the invite link provided by the
  developer, on macOS and iOS.
- **From source**: `open VoiceMinutes.xcodeproj`, then Cmd+R in Xcode.

## Getting Started

1. **Settings → Models**: choose transcription/summary providers and enter API
   keys (stored only in the local Keychain), or enable Apple on-device
   transcription.
2. **Settings → Analysis**: tune the key-point and mark-analysis prompts.
   **Settings → Prompts**: manage the minutes prompt library.
3. **Settings → General**: enable iCloud sync. All devices must sign in to the
   **same iCloud account**; TestFlight uses Production. Development builds sync separately.
4. After recording, open the meeting to review the transcript, marks, and
   key-point blocks, generate minutes, or export.

## Moving to another device and working offline

Before uninstalling, open **Settings → General**. Wait for sync to finish, check
that there are no pending changes or errors, and confirm your recordings have
uploaded. If you see an interrupted recording, open that meeting and retry or
back it up separately. iCloud can only restore data that reached it. Export a
spare copy of important recordings.

Use the same iCloud account and app environment on the new device. In an empty
library, choose **Sync and Restore from iCloud**. Recordings download on demand.
Before going offline, choose **Download and Keep Recording Offline** from the
meeting's context menu or its More menu. Each linked library stays with its
original iCloud account. Sign back in to that account to resume syncing it.

## Privacy

[Privacy policy](PRIVACY.md) · [Support](https://github.com/akioruri/voice-minutes/issues)

Use a direct HTTPS API URL. Redirects are blocked. Without a summary model, transcription finishes with a transcript alone. Live audio and recorded audio require separate permissions.

- Recordings and transcripts live in the app sandbox; with sync enabled they
  are stored in **your own iCloud private database** — the developer cannot
  access them.
- API keys stay in each device's Keychain and never sync.
- AI requests go only to the provider you configure. No analytics, no tracking.

## Development

Repository conventions, sync architecture, and the distribution flow are
documented in [AGENTS.md](AGENTS.md).

```bash
# Archive for TestFlight (then Organizer → Distribute App)
xcodebuild -project VoiceMinutes.xcodeproj -scheme VoiceMinutes \
  -configuration Release -destination 'generic/platform=macOS' \
  -archivePath ~/Library/Developer/Xcode/Archives/Mac.xcarchive \
  -allowProvisioningUpdates archive
```

- UI strings go through `InterfaceLanguage.text("key")`; add new keys to all
  three `Localizable.strings` files.
- Bump `CURRENT_PROJECT_VERSION` before every TestFlight upload.
- Sync diagnostics: the status detail line in Settings → General, or
  `/usr/bin/log show --predicate 'subsystem == "com.akioruri.voiceminutes"'`.
