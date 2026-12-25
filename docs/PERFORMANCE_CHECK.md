# Playback UI performance check

On a Mac, profile the **Flac Player Mac** scheme with Instruments’ **SwiftUI**
template. Compare the baseline (`d2d47f3`) and the current branch with the
same library, track, window size, output, and build configuration. Use a Debug
build for the `sam.flac-player / Playback UI` signposts; add the Points of
Interest instrument to see them.

Record each of these for 30 seconds: idle playback on Songs, scrolling Songs,
scrolling Albums, changing sidebar pages, and continuous window resize.
Include Albums → Songs → Recently Played → Most Played → Artists → Albums
in the sidebar run. Repeat from an open album to check that switching sections
clears the detail path. On Songs, confirm sorting, multi-selection, and
Command-L still work. Check the console for the NSTableView reentrancy warning
at setup and during these switches.
For each run, record:

- SwiftUI body count for the song table, rows, album cards, Now Playing and
  scrubber; compare with the **Playback UI tick** intervals.
- Number and longest duration of hangs, including any action taking over
  100 ms. Check **MacSongTable build rows** for sorting or reload spikes.
- Timestamp of any `_NSGlassEffectWindow … canBecomeKeyWindow NO` burst.
  If it coincides with a stall, repeat separately with the pointer off the
  window, hovering a control without clicking, and opening each menu or
  popover. Compare the timestamps and main-thread stacks before attributing
  the stall to the warning.

During idle playback without a track or stats change, no song table, album
card, or Now Playing body should rerun from the clock alone. The scrubber
and time labels should advance, and the iPhone mini player’s progress
indicator (where present) should advance without rebuilding its controls.
