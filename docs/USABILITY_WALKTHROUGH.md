# Usability walkthrough

Use two local albums (one with lyrics, one with multiple discs), a playlist, an EQ preset, and wired and wireless outputs. Run the matching Apple Music steps on the same OS and compare tap/click counts from the same starting screen. An extra two actions is acceptable; three or more is a bug. Record actual counts, failures, and screenshots against the build SHA. This is a verification checklist, not a record of device testing.

| Flow | iPhone (iOS 26) | Mac (macOS 26) |
| --- | --- | --- |
| New user: first launch | Start without files. Open Library and check that the empty state explains importing. | Start without files. Check the library empty state, sidebar, and Music Folders command. |
| Add music | Library → Folders → Add Folder, then select a local folder. Also check Import Music in the Library options menu. | Sidebar → Manage Folders → Add Folder, then select a local folder. |
| Browse → album → play | Home shelf or Library → Albums → album → Play. Tap the artist name to browse their releases. | Albums → album → Play. Check disc headings, single selection, and Return/double-click playback. |
| Queue | Long-press a song → Play Next or Add to Queue. Open Up Next and test reorder, duplicate tracks, and remove. Tap Clear → Cancel and check the queue is unchanged; repeat with Clear and check Up Next is empty. | Secondary-click a selected track or range → Play Next or Add to Queue. Open the inspector and check multi-select, Return, double-click, Delete, and canceling Clear. |
| Playlists | Library → Playlists → new playlist. Add songs from a song or album menu, or within the playlist. | Create a playlist in the sidebar. Drag a song or album onto it; reorder by dragging tracks, then remove a selection with Delete. |
| Search | Search for a shared term; results appear in Artists, Albums, Songs order. Type rapidly and scroll to the last result. | Search for the same term; open an artist, album, and song. Enter spaces in Search, EQ search, and the playlist-name dialog without toggling playback. |
| Now Playing | Tap or swipe up on the accessory; try skip, scrub, lyrics and Up Next, then dismiss. Scroll to the last row on each tab with the accessory both expanded and minimized. | Click the play-bar artwork to open or close Now Playing. Check Esc and Command-L, and confirm dragging artwork doesn't skip. |
| EQ while playing | Tap EQ, choose a preset, and compare with A/B. Switch routes and check recall. | Open EQ from the bar or Option-Command-E. Browse while the window is open, check the current headphone and All Headphones, compare A/B, and open Advanced EQ. |
| Unplug headphones | Unplug while playing, then reconnect and check the route, playback state, and EQ recall. | Unplug the saved device. Verify the picker reads “Automatic — <current device name>” and the menu still lists the unavailable saved device. Reconnect and check recall. |

Repeat the browsing, queue, search, Now Playing, and EQ steps with an established library and resumed playback. Folder linking and importing local files have no identical Apple Music flow; verify them separately rather than assigning a tap-count delta.

On iPhone, repeat with VoiceOver, the smallest supported screen, and the largest Dynamic Type setting. Check that controls are announced, interactive targets are at least 44 by 44 points, actions remain reachable and no content is clipped. On Mac, repeat the album grid, Songs table, and Now Playing in light and dark appearance and with Reduce Transparency. Capture screenshots of those three views plus any walkthrough failure. Device results, tap-count comparisons, and screenshots are pending.
