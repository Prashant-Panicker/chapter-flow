# ChapterFlow

An Android reader for web novels in any source language supported by the
selected AI provider. Browse the site yourself in the in-app browser, open a
chapter in the reader, and ChapterFlow detects the language, translates the
chapter to English, and saves it for offline reading. Turn on continuous
translate and it keeps going chapter after chapter.

Translation uses either Moonshot (Kimi) or DeepSeek through their
OpenAI-compatible APIs, called directly from your device with your own API key.

## Requirements

- An Android device or emulator.
- An API key for a supported provider. It is stored only in secure on-device
  storage.

## Install

Download the APK from the latest **Build APK** workflow run (artifact
`chapterflow-release-apk`), or build it yourself:

```bash
flutter pub get
flutter run
```

There is no `ios/` folder. To try it on iOS, generate one first:

```bash
flutter create --org com.example --project-name chapterflow --platforms=ios .
```

## Getting started

1. Open the **Browser** tab and navigate to any supported web-novel site. Log
   in and solve any CAPTCHA yourself — the app never automates that.
2. In **Settings**, choose an AI provider and paste its API key.
3. Navigate to a chapter and tap **Enter Reader**.
4. Turn on **Continuous translate**. Once the current chapter is translated,
   the live reader fetches and translates one next chapter in a separate
   headless WebView while you read. Tap **Next** to open the prepared chapter
   or join its in-progress translation. If prefetch fails, normal navigation
   and translation still work. No further chapter is prefetched until you
   actually open the next one. Turning Auto off cancels prefetch; leaving the
   reader or backgrounding the app also stops it.

## Reading

The reader remembers how far into a chapter you got, so closing the app or
stepping back to an earlier chapter drops you where you stopped rather than at
the top. Position is stored as a proportion of the chapter, so it stays right
even if you change the text size afterwards.

Text size is a single setting shared by both readers — set it once.

Completed chunks are saved before translating the next chunk. Cancelled or
failed translations show **Resume translation**, and partial offline chapters
show **Resume in Browser** (open Reader there to continue). Checkpoints are
reused only when source text, translation style, and chunking version match.
Old unversioned checkpoints restart safely; older translations remain readable
offline, but Live Reader regenerates output whose style was not recorded.
Live Reader replaces a cached translation when its source or selected
full/gist style changes. The library keeps the most recently saved style per URL.

Glossary preparation has a 20-second deadline and falls back visibly to saved
terms on failure. Translation requests and chapters also have deadlines; use
Resume to continue from completed chunks. Disabling continuous translation
cancels next-chapter prefetch and prevents future automatic starts; use **Cancel**
to stop the active foreground translation.

## Audiobook mode (Android)

Tap Listen while a live chapter is translating or below a saved translation.
ChapterFlow uses installed English Android TTS voices that explicitly support
offline synthesis. Settings → Audiobook lets you choose and preview voices.

Completed translation checkpoints feed an ordered queue of temporary local WAV
segments. Playback starts after the first segment, while translation and
synthesis continue. The player waits for more audio at the end of the available
queue and resumes unless paused. No extra AI API request is made for narration.
Seek and 5/10/15-second jumps work across generated chapter audio; the duration
grows until the chapter is complete. Playback speed, sleep timer and saved
listening position are supported.

A user-visible Android data-sync foreground service and bounded partial wake
lock protect active translation, next-chapter prefetch and local synthesis
when the screen is locked or another app is open. A separate media playback
foreground service supplies chapter-wide play/pause, seek, rewind, fast-forward
and stop controls on the lock screen, notification and supported headsets.
If Android refuses or times out the processing service, completed checkpoints
remain saved. Android 15+ imposes foreground data-sync runtime limits; a
force-stop, task removal or process termination is not continuous playback.
Allow ChapterFlow notifications for the preparation notification.

Enable Auto next chapter in the audiobook player (on by default) and Auto
translation in the live reader to continue through successfully prefetched
chapters. Offline playback continues through fully saved chapters only. The
visible browser is synchronized when the app returns to the foreground.
Unavailable chapters, disabled auto mode and failed prefetch stop the chain
rather than skipping ahead. Stop preparation from the processing notification
or close the player to cancel synthesis and clean up temporary files. Leaving
the reader stops its session. The current implementation retains the reader
and Flutter engine while backgrounded; it does not relaunch a killed process.

## Library

The library holds one card per novel, showing the last chapter you actually
read. Previously saved chapters remain available offline. Storage cleanup is
manual in Settings: it keeps each novel's last-read chapter and its saved
previous/next neighbors. No automatic deletion is performed.

Opening a card gives you the same Prev / TOC / Next controls as the live reader.
A chapter that is still saved opens instantly with no connection; if it is not,
the app hands off to the Browser tab to fetch it.

Swipe a card or tap its delete icon to remove a novel and everything stored for
it.

## Consistent names across chapters

Translating one chapter at a time can make names and terminology drift.
ChapterFlow builds a glossary per novel and reuses it so recurring names, places,
organisations, techniques, items, ranks, and other important terms remain
consistent.

For personal names and unique proper nouns, the translator uses an established
English spelling where available, preserves Latin-script spelling, or applies a
standard readable romanisation to non-Latin scripts. Terms whose meaning matters
are translated into natural English when appropriate. Existing glossaries from
older ChapterFlow versions remain compatible.

A novel's glossary is kept even after its chapters are cleaned up, and is
deleted only when you delete the novel.

## Scope

A reading aid, nothing more. ChapterFlow does not automate logins or CAPTCHAs
and does not bulk-download or scrape sites — it translates the page you are on
and, with Auto enabled, at most its immediate next chapter.
Language coverage and translation quality depend on the selected model, and
machine-generated translations will not be perfect.
