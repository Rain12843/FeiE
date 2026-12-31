# FeiE

FeiE is an **EPUB and TXT reader for iOS and macOS**. Import books from your device, customize the reading view, and pick up where you left off. With Azure Speech enabled, FeiE can read aloud from your current position and highlight each paragraph as you listen.

## Reading and listening

| Feature | What you can do |
| --- | --- |
| Local library | Import books and resume reading from your saved position. |
| EPUB | Navigate by chapter, follow internal links, and view images in the publisher's layout. |
| TXT | Open files in common text encodings with automatic encoding detection. Adjust the font size and theme. |
| Read aloud | Preview voices and change the playback speed. FeiE prefetches and caches audio locally to reduce delays. |
| iOS playback controls | Control playback from the Lock Screen, Control Center, and Live Activities. |
| macOS full-text search | Search EPUB and TXT books, preview matching paragraphs, and jump to a result. Double-click a paragraph to start listening from its first line. |

## Build and run

FeiE uses Swift, SwiftUI, WebKit, and native text components. The development environment is Xcode 26.3 on macOS.

1. From the repository root, run `open Reader.xcodeproj`.
2. Wait for Swift Package Manager to resolve [ZIPFoundation](https://github.com/weichsel/ZIPFoundation) (0.9.20) and the [Microsoft Speech SDK](https://github.com/microsoft/speech-sdk-spm) (1.53.0).
3. Choose a scheme and destination below, then press **⌘R**. For a first run, use **My Mac** or an iOS 18.5 or later simulator.
4. Import an EPUB or TXT file into the library. You can read local books without configuring Azure.

| Scheme | Destination | Minimum OS versions |
| --- | --- | --- |
| `Reader` | iPhone or iPad | iOS 17.6 for the app, iOS 18.5 for the Live Activity extension |
| `ReaderMac` | My Mac | macOS 15.0 for the app, macOS 15.5 for the test targets |

### Signing for a physical device

In **Signing & Capabilities**, select your development team and assign unique bundle identifiers to the app and extension. Use the same App Group for the iOS app and its extension. Update `appGroupIdentifier` in [ReaderLiveActivityCoverStore.swift](Reader/ReaderLiveActivityCoverStore.swift) to match.

## Set up Azure Speech

Open the app's Azure settings and enter the key and region for your Azure Speech resource. Select a voice and play a preview. If the preview fails, check that the key and region belong to the same resource, then check your network connection.

**Privacy and costs** — FeiE stores your key in the device's Keychain. When you use online narration, FeiE sends text to Microsoft Azure for speech synthesis. Prefetching may send upcoming paragraphs before you hear them. Consider the sensitivity of the text and any Azure usage charges before enabling narration.

## Run tests

Select the appropriate scheme in Xcode and press **⌘U**. Tests cover EPUB parsing and navigation, text encoding, speech caching, and playback continuity.

The public repository excludes personal books and recorded speech samples. Tests that depend on missing samples are skipped.

- **EPUB tests** — Set `READER_EPUB_FIXTURES` to the directory containing your sample books. See the individual tests for the expected filenames.
- **Audio replay tests** — Place `AzureContinuitySample.cache` and `WiFi48kReplay.plist` in `ReaderTests/Fixtures/`.

## Project structure

| Directory | Contents |
| --- | --- |
| [Reader](Reader) | iOS app |
| [ReaderLiveActivityWidget](ReaderLiveActivityWidget) | iOS Live Activity extension |
| [ReaderMac](ReaderMac) | macOS library, reading view, search, and narration |
| [ReaderTests](ReaderTests) and [ReaderMacTests](ReaderMacTests) | Unit and integration tests |
| [ReaderUITests](ReaderUITests) and [ReaderMacUITests](ReaderMacUITests) | UI tests |
