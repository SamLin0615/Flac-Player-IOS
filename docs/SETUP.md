# FLAC Player: setup on iPhone and Mac

## What changed in the code

- **Music Folders.** Library → **Add → Music Folders…** links a folder you pick in
  the Files browser (for example On My iPhone › VOX, iCloud Drive, or any Mac folder).
  Songs play from that folder in place; nothing is copied. The link survives
  relaunches (it is stored as a bookmark in Application Support/musicFolders.json).
  **Add → Copy Files into App…** is the old import, which copies files into the app.
- **More formats in linked folders:** FLAC, ALAC/M4A, WAV, AIFF, MP3, CAF.
- **Stable song IDs.** Songs used to get a new random ID on every launch, so
  playlists lost their songs after a restart. IDs now come from where the file
  lives, so playlists keep working. Playlists made before this change can't be
  recovered, because their saved IDs never matched anything after a relaunch.
- **Faster rescans.** A file that hasn't changed since the last scan isn't re-read,
  and each album's cover is decoded once rather than once per track.
- **Waveforms.** These are still pre-computed for files copied into the app. For
  linked folders they are drawn when a song plays, so linking a large library doesn't
  decode every file in the background.
- **Mac-ready.** The code builds for Mac Catalyst: no haptics or iPhone volume slider
  on the Mac, and the player sizes itself to the window instead of the screen.

## 1. Run it on your iPhone (as before)

1. Open `flac player.xcodeproj` in Xcode.
2. Plug in the iPhone, pick it as the run destination, and press Run (⌘R).

## 2. Stop re-installing every week

The 7-day limit comes from Apple's free "Personal Team" signing, not from the app.
No code change can remove it. Pick one of these:

**A. Apple Developer Program ($99/year). This is the simplest option.**
Development profiles then last about a year.
1. Enroll at developer.apple.com/programs.
2. In Xcode › Settings › Accounts, remove your Apple ID and add it back, so the
   paid team appears.
3. In the target's Signing & Capabilities tab, choose the paid team as Team, then
   Run once on the phone. Re-run roughly once a year.

**B. Free: let a tool refresh it automatically.**
These tools still use 7-day signing, but they re-sign the app in the background
before it expires. Free accounts are limited to 3 sideloaded apps at a time.
1. Build an unsigned IPA on the Mac: `./scripts/make-ipa.sh`. This writes
   `build/ipa/FLACPlayer.ipa`.
2. Install that IPA with **Sideloadly** (keep auto-refresh on, and keep the Mac on
   the same Wi-Fi as the phone), or with **AltStore** (AltServer on the Mac, and
   Background Refresh on in AltStore). **SideStore** can refresh with no computer
   at all, but its setup is more involved.
3. Run `make-ipa.sh` again only when you change the code.

## 3. Use your VOX folder instead of a second copy

1. On the iPhone, open **Files › Browse › On My iPhone**.
   - **If there is a VOX folder there:** in FLAC Player tap
     **Add › Music Folders… › Add Folder…**, go to On My iPhone › VOX, and tap
     **Open**. The song count appears under the folder.
   - **If there is no VOX folder:** VOX keeps its files inside its own app, and iOS
     doesn't let other apps read them. Music in VOX's cloud is also out of reach.
     Instead, put the files in a normal folder (for example On My iPhone ›
     FLAC Player, or a folder in iCloud Drive that is downloaded to the phone) and
     link that folder here.
2. Once the linked folder shows its songs, delete the duplicate copies you imported
   earlier. They live in On My iPhone › flac player. Playlists that point at those
   copies will drop them.

## 4. Run it on the Mac (same app, no expiry)

1. Select the **flac player** target › **General › Supported Destinations › + › Mac
   (Mac Catalyst)**.
2. Open **Signing & Capabilities** and look at the macOS row/slice. Set
   **Signing Certificate** to **Sign to Run Locally**. A Mac app signed this way
   doesn't carry a 7-day profile.
3. If an **App Sandbox** capability appears for macOS, set
   **File Access › User Selected File** to **Read Only**. Otherwise the folder picker
   can't open your music. You can also delete the App Sandbox for a personal build.
4. Choose **My Mac** as the destination and Run. Then go to **Add › Music
   Folders…** and pick the Mac folder that holds your music.
5. To keep it as a normal app, use **Product › Show Build Folder in Finder** and
   drag the app from `Products/Debug-maccatalyst` into Applications. You can also
   use Product › Archive › Distribute App › Copy App.

The Mac version is the iPad layout in a window. It needs macOS 26.4 or later,
because the project targets iOS 26.4.
