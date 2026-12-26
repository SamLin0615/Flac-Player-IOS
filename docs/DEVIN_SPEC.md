# FLAC Player v2: native Mac app, UI overhaul, bit-perfect output

Spec for Devin. Written 2026-12-09 from a design discussion with Sam (repo owner). Everything below has been agreed with Sam; ask before deviating.

## 0. Ground rules

**Branches.**

| Branch | What it is |
|---|---|
| `main` (e5aa5b7) | Last commit Sam made. |
| `devin/1794380068-listener-overhaul` (PR #1) | Your earlier overhaul: engine fixes, tab bar, ReplayGain, sleep timer, session restore, smart lists, EQ presets. Never compiled. |
| `local/music-folders` (8f41a36) | Work done after PR #1, based on `main`: linked music folders (bookmarks, play in place), multi-format scanning, stable IDs, incremental rescans, Mac Catalyst prep, `docs/SETUP.md`, `scripts/make-ipa.sh`. |

Start from PR #1. Merge `local/music-folders` into it, resolving conflicts as this spec says. Work on a new branch `devin/v2-mac-redesign` with one draft PR.

**Building.** Your environment can't compile Swift for Apple platforms; Sam builds in Xcode on his Mac. So work in the phases in §6. At the end of each phase:
1. Both targets (iOS and macOS) should compile.
2. Push, update the draft PR, and write a short "What Sam should test" list in the PR description.
3. Stop and wait for Sam's build/test report before starting the next phase. Fix reported errors first.

**Scope.** Keep every existing feature (list below). Don't add features this spec doesn't list.

Features to keep: library (songs, albums, artists, sorting), linked music folders, copy-into-app import, playlists (create, rename, reorder, delete, add songs), smart lists (Recently Added, Recently Played, Most Played), queue (Play Next, Add to Queue, reorder, shuffle with restore, repeat off/all/one), search, 10-band parametric EQ (presets, preamp, auto headroom, true bypass), ReplayGain (default Off), sleep timer, session restore, embedded lyrics, waveform scrubber, Now Playing and remote commands, AirPlay route picker (iOS), play counts.

## 1. Library and sources

**1.1 Metadata.** Organize from the tags in the files only, the way VOX does. Sam does not want to import any other app's database.
- Albums grouped by (album artist, falling back to artist; album). Respect the compilation flag.
- Track order: disc, then track, then title.
- Honor sort tags (ALBUMARTISTSORT, ARTISTSORT, ALBUMSORT, TITLESORT). Otherwise sort with localized standard comparison; much of the library is Japanese.
- Artwork: embedded PICTURE block (prefer front cover). Fallback: `cover.jpg/png`, `folder.jpg/png` or `front.jpg/png` in the track's folder.
- Readers: the native FLAC reader from PR #1; AVFoundation/CoreAudio fallback for ALAC/M4A, WAV, AIFF, MP3 (from `local/music-folders`).

**1.2 Song identity.** Replace both existing schemes (PR #1's Documents-relative path and the local branch's `UUID(stableKey:)`) with one String ID:
`<sourceID>/<path relative to the source root>`, where sourceID is `documents` for the app's Documents folder (iOS) or the linked folder's persistent UUID.
- Migrate stored IDs once (playlists, play stats, waveform cache, saved queue): PR #1 IDs get the `documents/` prefix; local-branch UUID IDs are mapped by recomputing `UUID(stableKey: idPrefix + relative)` for every scanned song. Drop entries that don't map.

**1.3 iOS sources.** The app's Documents folder, scanned recursively (subfolders included), plus linked folders. Keep `UIFileSharingEnabled` and `LSSupportsOpeningDocumentsInPlace`, so the folder shows in Files (On My iPhone › flac player) and in Finder's file-sharing tab. Sam will move his music there from VOX using Finder, because iOS doesn't let other apps read VOX's storage. Keep copy-into-app import.

**1.4 macOS sources.** Linked folders, picked with NSOpenPanel and stored as security-scoped bookmarks. The main case is a music folder on an external SSD (exFAT volume, also used by a Windows laptop).
- Read-only: never write anything into a source folder. All caches go in Application Support.
- Skip hidden files and AppleDouble `._*` files (exFAT has them).
- Offline handling: when the volume isn't mounted, keep its songs in the library, shown dimmed and not playable, with a short message. Playlists keep them. Never delete index entries because a source is offline.
- Observe `NSWorkspace` didMount/didUnmount, and willUnmount: on willUnmount, stop playback from that volume and close file handles so Finder's Eject succeeds.
- Rescan incrementally on mount (size + mtime, as in `local/music-folders`). Refresh stale bookmarks.

**1.5 Persisted index.** Launch shows the library from the cached index (metadata + thumbnail artwork) without waiting for a rescan; rescan in the background.

## 2. Audio output: "play the files as they are"

Goal: lossless files reach the DAC unchanged whenever no DSP is active, and the app says honestly when that isn't the case.

**2.1 Shared rules.** Decode to Float32 non-interleaved at the file's rate (as in PR #1; Float32 holds 16- and 24-bit samples exactly). With EQ bypassed or flat, ReplayGain off, no fade and no app volume, the render path must not touch samples: no resampling, dither, limiter or gain multiply. Add a unit test proving the render path is bit-exact against the decoded input for 16-bit and 24-bit material.

**2.2 SignalPath.** The engine publishes a `SignalPath` value:
- source: codec, bit depth, sample rate, channels
- output: device name, the device rate actually in effect (read back from the hardware/session, not the requested value), exclusive yes/no
- alterations: EQ, ReplayGain, headphone loudness trim, resampling (from → to), Bluetooth (lossy re-encode), AirPlay, volume (where detectable)

The player shows a compact badge: "Bit-perfect", or "Altered" with the reasons (e.g. "EQ · 96→48 kHz"). Tapping or clicking it opens the full detail.

**2.3 iOS backend.** Keep RemoteIO + AVAudioSession from PR #1. Per track, `setPreferredSampleRate(fileRate)`, then read back `session.sampleRate` and report a mismatch as resampling. Report the route's port type (Bluetooth A2DP/LE, AirPlay, USB audio, wired headphones, built-in speaker). Sam uses a USB-C DAC (Tanchjim Stargate II) on an iPhone 15 Pro.

**2.4 macOS backend (new).** AUHAL output bound to a specific device.
- Device selection: An in-app picker choice wins while available and is remembered across disconnects. Automatic picks the most recent still-connected eligible output from this session, counting insertion of the built-in headphone jack (including when the headphone device appears without a jack property) as a connection event. If none remain, it picks connected built-in headphones, then eligible external outputs present at launch (highest AudioDeviceID first), then built-in speakers. Only USB, Bluetooth/BLE, Thunderbolt, and FireWire qualify as Automatic externals. Display audio (including DisplayPort and HDMI), AirPlay, virtual, aggregate, unknown, and other built-in outputs are picker-only; bit-perfect and exclusive mode need a physical device. The picker lives in the play bar.
- Sample rate per track: if the file's rate is in `kAudioDevicePropertyAvailableNominalSampleRates`, set `kAudioDevicePropertyNominalSampleRate` to it and wait for the change notification before rendering. Otherwise pick the highest available rate that is an integer multiple of the file's rate, else the highest available rate, and report the resampling.
- Exclusive mode (setting, default ON): take hog mode (`kAudioDevicePropertyHogMode`) only on external USB, Thunderbolt, and FireWire outputs. The built-in headphone jack and speakers, Bluetooth/BLE, and all other outputs always play shared. Setting "Release device when paused" (default ON) so other apps can make sound while paused. Always release on quit, device switch and system sleep; verify hog mode is released if the app crashes. If hog mode can't be taken (another app holds it), play shared and report it.
- Mute other outputs while exclusive (setting, default ON): after playback starts on a hogged USB, Thunderbolt, or FireWire output, mute other outputs that support hardware mute, including Automatic fallbacks. Shared playback never applies these mutes and restores app-owned mutes. Record and restore app-owned mutes by device UID, restore the new target once before binding, and recover outstanding mutes at launch. Use "Restore All Outputs" to pause, release hog, and restore the recorded mutes.
- Physical format: if the device offers a physical format matching the file's bit depth (`kAudioStreamPropertyAvailablePhysicalFormats`), select it; otherwise leave it.
- Volume: no digital volume in the app on Mac. The volume control drives the device's hardware volume (`kAudioDevicePropertyVolumeScalar`) when the device has one; hide it otherwise.
- Device removed (headphones/DAC unplugged): silence and flush the old output, release hog, and resume at the same position on the next Automatic output.
- Now Playing and media keys through MPNowPlayingInfoCenter and MPRemoteCommandCenter.

Sam's Mac output is mostly the built-in headphone jack, sometimes a USB DAC.

**2.5 Gapless (phase 5, only if it stays stable).** For consecutive tracks with identical format, the reader opens the next file at EOF and keeps filling the same ring buffer; a frame marker switches the current track in the UI. A format change uses today's teardown path (a short gap is expected, especially when the Mac device has to change rate). If it isn't stable, leave it out and document why.

## 3. EQ (applies only to this player's audio)

**3.1** Keep the PR #1 EQ engine and UI on both platforms.

**3.2 macOS: read Sam's headphone-eq presets.** Read OnlyEQ's `presets.json`, `headphones.json`, `profiles.json`, and `working-presets.json` from its data folder. Headphone folders and working EQs are keyed by device UID in those files. Never modify them.
- The EQ popover also reads a **Preset Library Folder**, defaulting to `~/coding projects/headphone-eq/presets` on Mac. Use one headphone subfolder per model, with Equalizer APO `.txt` files inside. Presets are grouped by the headphone name before ` · `. When a preset exists in both sources, use OnlyEQ's version; Library-only presets use their written preamp without a loudness trim. Edits in either source reload automatically.
- On iPhone, copy the headphone folders (or the enclosing `presets` folder) into the app's **EQ Presets** folder in Files or Finder. The EQ popover remembers the chosen preset per output port UID/type. A/B compares the selected EQ with bypass on both platforms.
- Let Sam pick the data folder once (store the path; the Mac target isn't sandboxed), defaulting to `~/Library/Application Support/OnlyEQ/`.
- Auto-switch: map the current output device (CoreAudio device UID, falling back to name) to its headphone-eq device folder, and select the headphone and EQ last used on that device. Switch automatically when the output device changes. A manual choice in the EQ panel is remembered per device.
- Limitation to show in the UI: an analog headphone jack can't tell which headphone is plugged in. When a device folder has several headphones, use the last-used one and offer a quick picker in the play bar.
- Apply headphone-eq's loudness trim as part of the preamp, and list it in SignalPath alterations.
- Support every filter type and band count headphone-eq uses. If that's more than the fixed 10 bands, make the engine N-band.
- Warn about possible double EQ if an OnlyEQ output is visible, or if OnlyEQ is running while the player applies EQ on a shared output. OnlyEQ uses a private process tap, so seeing the app running does not prove its EQ is active.

**3.3 iOS.** In-app presets as in PR #1. Remembering a preset per output route (USB DAC vs Bluetooth vs wired) is optional, only if trivial.

## 4. UI

Principles: minimal and artwork-first, like VOX; every action has a visible control; only standard platform gestures.

**4.1 Look to restore from `main`.** PR #1 replaced these; bring them back:
- Full player: black background with blurred, darkened artwork filling the screen.
- Large artwork, full width while playing; shrinks with rounder corners and a lighter shadow when paused (spring animation).
- Title, artist and format left-aligned under the art.
- Waveform scrubber with white bars (played) and translucent bars (unplayed), max-pooled as in PR #1, with elapsed and −remaining times.
- "Next: <title>" line.
- Mini player: floating rounded material capsule with artwork thumbnail, title/artist, play/pause, and a 2 pt progress line on top. Use `tabViewBottomAccessory` on iOS.

**4.2 iOS structure.**
- TabView: Home, Library, Search.
- Library: segmented Albums (grid, default) / Artists / Songs, with a sort menu.
- Album detail: large artwork header, Play and Shuffle buttons, tracks grouped by disc.
- Full player as a full-screen cover with interactive swipe-down dismiss (not a card sheet). Top to bottom: dismiss chevron; artwork; title / artist / album; format + SignalPath badge; scrubber; transport row (shuffle, previous, play/pause, next, repeat); volume slider + AirPlay; bottom row: lyrics, queue, EQ, ••• (add to playlist, sleep timer, ReplayGain, go to album, go to artist); up-next line.
- Gestures (Apple Music / Spotify conventions): tap mini player to open; swipe down to dismiss; swipe horizontally on the full-player artwork or the mini player for next/previous; long-press a song/album/playlist for its context menu; swipe a song row (leading: Play Next, trailing: Add to Queue); in the queue, drag to reorder and swipe to remove; tap the waveform to seek, drag to scrub.
- Remove: tap-anywhere-to-pause and swipe-up-for-queue.

**4.3 macOS structure.**
- NavigationSplitView. Sidebar: Library (Albums, Artists, Songs, Recently Added, Recently Played, Most Played), Playlists (with New Playlist), Sources (each linked folder with online/offline status).
- Content: album grid, or a sortable Table (#, Title, Artist, Album, Time, Format, Plays) with multi-select. Album detail with large artwork.
- Persistent bottom play bar: artwork thumbnail (click opens Now Playing), title/artist, transport, waveform scrubber with times, SignalPath badge, output device picker, EQ button showing the active headphone/preset, volume, queue toggle.
- Now Playing view: blurred-artwork backdrop, large artwork, lyrics. Queue in a right-hand inspector.
- Interactions: click selects; double-click or Return plays; Space plays/pauses only when no text field is focused; ⌘→ / ⌘← next/previous; ⌘F search; ⌥⌘E EQ; media keys; right-click context menus with the same actions as iOS; drag songs/albums onto sidebar playlists. A Controls menu in the menu bar lists these commands. Remember window size and sidebar selection.

**4.4** Keep the accessibility labels from PR #1; support Dynamic Type on iOS.

### Phase 3 decisions

- Use Apple Music on macOS and iOS 26 as the visual reference.
- Keep the Mac floating Liquid Glass play bar inside the detail pane, clear of the sidebar divider. Use a solid background when Reduce Transparency is enabled.
- Use one track interaction model on Mac: click selects; double-click or Return plays.
- Keep native `List(selection:)` for the Mac sidebar. Revert `2f70806`: plain buttons and a custom gray highlight lost system selection styling, arrow-key navigation, and VoiceOver list semantics. Keep the Songs table mounted as in `832d0a8`; the native retest at `e5fe075` recorded no sidebar stalls over 100 ms and no `NSTableView` reentrancy warnings without the custom sidebar.
- Open Mac EQ in a utility window.
- Handle Space for playback only when no text field is focused.
- Use `tabViewBottomAccessory` for the iOS mini player and Home, Library, and Search for the tabs.
- Keep iOS Now Playing fixed and non-scrolling. Show lyrics and Up Next in place.
- Isolate playback time in `PlaybackClock`: no list, card, or Now Playing view may observe playback time.

## 5. Project and build

- One Xcode project, two app targets: the existing iOS target and a new native macOS target. Not Mac Catalyst: remove the Catalyst-specific code from `local/music-folders`.
- Shared code (member of both targets): models, library/scanning, engine core (reader, ring buffer, EQ, queue, ReplayGain, SignalPath), view models. Platform-specific: output backend (behind a protocol), audio session / device manager, folder picking, image types (no UIImage in shared models; use CGImage plus small platform helpers).
- Deployment targets: iOS 26.4 (unchanged), macOS 26.0.
- Mac signing: Sign to Run Locally. App Sandbox with User Selected File: Read Only and bookmarks. If the sandbox blocks hog mode or rate changes, turn the sandbox off for this personal build and say so in the PR.
- Add a shared unit-test target: metadata parser, ID scheme and migrations, queue logic, EQ coefficients, render-path bit-exactness.
- Update `README.md` and `docs/SETUP.md`: remove the Catalyst steps; add the Mac target, linking the SSD folder, and moving music from VOX to the app via Finder.

## 6. Phases

Each phase: commits, draft PR update with a "What Sam should test" list, then wait for Sam.

1. **Merge and foundation.** Merge `local/music-folders` into the PR #1 code; ID scheme and migrations; shared/platform split; macOS target that shows the library and plays through AUHAL (shared mode is fine here); persisted index; offline sources.
   Sam tests: iOS builds and plays; playlists survive relaunch; Mac builds, links the SSD folder, plays; unplugging the SSD dims its songs and Eject works.
2. **Mac audio and SignalPath.** Device picker, per-track rate switching, exclusive mode, device-removal handling, SignalPath and badge on both platforms, bit-exact unit test.
   Sam tests: Audio MIDI Setup shows the device rate following 44.1/48/96 kHz files; exclusive mode takes and releases the selected output; other apps are silent while playing in exclusive mode and audible when paused; unplugging headphones/DAC switches outputs without pausing; badge is correct with EQ on/off, and on iPhone with the USB DAC vs Bluetooth.
3. **UI.** iOS look restored, new structure and gestures; Mac split view, play bar, Now Playing, menus and shortcuts.
4. **EQ.** headphone-eq preset reading, per-device auto-switching, N-band engine if needed.
5. **Gapless** (if stable), then final docs.

## 7. Sam's environment

- M4 MacBook Air, latest macOS 26, Xcode 26.
- iPhone 15 Pro (iOS 26), Tanchjim Stargate II USB-C DAC.
- Music: mostly FLAC. On the Mac, in a folder on an external SSD (exFAT, shared with a Windows laptop; the app only reads it). On the iPhone, in this app's Documents folder.
