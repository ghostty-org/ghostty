# Release Notes {#release-notes}

The changes in each libghostty-vt release, newest first.

## 1.1.0 {#release-notes-1-1-0}

Released December 10, 2026.

### Highlights {#release-notes-1-1-0-highlights}

- **[win32-input-mode][win32-input-mode] key encoding.** The key encoder can
  now encode keys as Windows key records, for programs running under ConPTY.
  See @ref release-notes-1-1-0-api "API".
- **HTML output no longer links `javascript:` URIs.**
- **Fixed several crashes in resize, insert and delete lines and scrolling**
  when the screen holds a lot of graphemes or hyperlinks.

### API {#release-notes-1-1-0-api}

- New `GHOSTTY_KEY_ENCODER_OPT_WIN32_INPUT` encodes every key event as a
  Windows key record (`CSI Vk ; Sc ; Uc ; Kd ; Cs ; Rc _`), for
  [win32-input-mode][win32-input-mode]. Terminals now also
  track mode 9001 (`GHOSTTY_MODE_WIN32_INPUT`) for DECRQM and snapshots.
- New `ghostty_key_event_set_win32` and `ghostty_key_event_get_win32` pass the
  virtual key code, scan code and character Windows reported for a key
  (`GhosttyKeyEventWin32`). With them, win32-input-mode records match conhost
  on every keyboard layout. Without them, the encoder works these out itself
  and matches conhost for 98% of key and modifier combinations across the
  layouts that ship with Windows 11.
- New `GHOSTTY_TERMINAL_DATA_MOUSE_SHIFT_CAPTURE` reads whether the program
  wants mouse events with shift held, as set by XTSHIFTESCAPE (`CSI > Ps s`).
  It returns `GHOSTTY_NO_VALUE` until the program sets it, so you can apply
  your own default.
- New `GHOSTTY_TERMINAL_DATA_MODIFY_OTHER_KEYS_STATE_2` reads whether the
  program turned on xterm's modifyOtherKeys state 2 (`CSI > 4 ; 2 m`).
  `ghostty_key_encoder_set_from_terminal` already copies it into the encoder.

### Bug Fixes {#release-notes-1-1-0-fixes}

- The HTML formatter (`GHOSTTY_FORMATTER_FORMAT_HTML`) now only uses the URI of
  an OSC 8 hyperlink as the link target if it starts with `http://`,
  `https://`, `mailto:` or `file://`. Other links keep their text but point at
  `#`. Previously the URI was written as sent, so a program could print a
  `javascript:` link that ran script when clicked in the HTML output.
- Insert and delete lines (IL and DL) and some kinds of scrolling no longer
  crash under scenarios with a lot (thousands) of hyperlinks within one
  internal memory page.
- Resizing no longer crashes or hangs when rows hold a lot of graphemes or
  hyperlinks on artificially large terminals. Reflow could panic with
  "unexpected copy row failure" when a row
  didn't fit in a new page, such as when widening joins a wrapped line from
  two pages into one row. Narrowing could fail an assertion in Debug and
  ReleaseSafe builds when a cell had both a grapheme and a hyperlink. Widening
  without reflow, as on the alternate screen, could loop forever, allocating
  until the process was killed.
- With `redraw=last` (OSC 133), resizing the column count now clears every
  row of a wrapped command line, not just the cursor's row. Previously, with
  bash, narrowing left a stale copy of the command for each resize, and
  widening a long command could make bash redraw over the output above the
  prompt.
- Erase display (ED 2) no longer scrolls the screen into the scrollback while
  a command is running (after OSC 133;C). Previously ED 2 scrolled whenever
  the last non-blank row was a prompt, so macOS `clear`, which sends
  `CSI 3 J CSI H CSI 2 J`, pushed the screen into the scrollback it had just
  erased. Ctrl+L at a prompt still keeps the screen in the scrollback.
- Kitty graphics: chunked transmissions are now held to the image storage limit
  (`GHOSTTY_TERMINAL_OPT_KITTY_IMAGE_STORAGE_LIMIT`) as each chunk arrives,
  including animation frames. Previously the limit was only checked on the
  final chunk. The load is now dropped with an `ENOMEM` error once it would
  pass the limit.
- Restoring a crafted snapshot with a very long hyperlink URI no longer reads
  out of bounds (a panic in Debug and ReleaseSafe builds). Terminal input
  can't trigger this.
- A restored snapshot no longer loses grapheme clusters with more than four
  codepoints after the base, such as family emoji, when their page was full.
  The snapshot format is unchanged.
- A prompt (OSC 133;A) at column 0 now ends the soft wrap of the row above it,
  so widening the terminal no longer joins the prompt onto output that wrapped
  and ended in a carriage return, such as zsh's `PROMPT_SP` padding.
- Line selection in selection gestures (triple-click by default) now selects
  the whole line, leading and trailing whitespace included, so copied
  indentation is kept. Previously the line was trimmed of whitespace.
- Terminals now answer XTQMODKEYS queries for the modifyOtherKeys state, both
  `CSI ? 4 m` and the DECRQSS form (`DCS $ q > 4 m ST`). The reply is mode 2
  when state 2 is on and mode 1 otherwise. Previously these queries went
  unanswered.
- Device status reports (DSR) for the printer, user-defined keys, keyboard,
  locator, macro space (DECMSR), memory checksum (DECCKSR), data integrity and
  multiple sessions now get a reply instead of being ignored, so programs that
  wait for one no longer time out.
- HTML output now percent-encodes bytes outside printable ASCII in OSC 8
  hyperlink URIs. Previously each byte became its own character reference, so
  a link to `über` pointed at `Ã¼ber`.

### Packaging {#release-notes-1-1-0-packaging}

- The macOS deployment target is now 11.0, down from 13.0. macOS 11 to 13 are
  Tier 2 (built in CI but not tested) and Tier 1 is now macOS 14+.
- The CMake package now works when the static library isn't installed, as on
  distributions that split it into its own package or don't ship it.
- The shared library now links on musl ABIs other than plain `musl`, such as
  `arm-linux-musleabihf`.
- Shared library builds for `*-windows-msvc` targets now link the MSVC C
  runtime (`libvcruntime` and `libucrt` from the Windows SDK), which the DLL
  needs. The Windows SDK is only required when the DLL is built.

[win32-input-mode]: https://github.com/microsoft/terminal/blob/main/doc/specs/%234999%20-%20Improved%20keyboard%20handling%20in%20Conpty.md

## 1.0.2 {#release-notes-1-0-2}

Released November 24, 2026.

### Bug Fixes {#release-notes-1-0-2-fixes}

- The mouse encoder no longer forgets the last cell when calling
  `ghostty_mouse_encoder_set_from_terminal` and setting the size
  now only forget it when the value actually changes. Previously, with
  `GHOSTTY_MOUSE_ENCODER_OPT_TRACK_LAST_CELL` on, motion in the same cell was
  reported again, so a click could come out as a press, a motion and a release.
  This isn't incorrect VT sequencing, but it was wasteful and unnecessary.
- With grapheme clustering (mode 2027), a skin tone modifier now makes an emoji
  that is text by default 2 cells wide, the same as VS16. For example, U+261D
  U+1F3FB (index pointing up, light skin tone) was 1 cell and is now 2.
  `ghostty_unicode_grapheme_width` changes the same way.
- Terminals created with the C API now ignore the Kitty drag and drop protocol
  (OSC 72), including its queries. The C API can't deliver drops yet, so
  programs registered for drops that never came instead of falling back.
- Insert and delete lines (IL and DL) no longer break the soft wraps of rows
  that move together. Previously a wrapped line in the scroll region, such as a
  long URL, became two lines until the program redrew it.
- Insert and delete lines with left and right margins no longer drop the
  semantic prompt marks (OSC 133) of the rows they move, so scrolling by prompts
  no longer skips prompts.
- Kitty graphics: Unicode placeholders no longer disappear when insert or delete
  lines with left and right margins move their row.
- A restored snapshot now keeps a pending wrap at any column, for both the
  cursor and the saved cursor (DECSC). Previously it was kept only on the last
  column, so with a right margin (DECSLRM) the next character overwrote the
  cursor cell instead of wrapping. The snapshot format is unchanged.

### Performance {#release-notes-1-0-2-performance}

- Insert and delete lines with left and right margins now move styled rows with
  a single copy. This is how tmux scrolls a pane next to another pane, and how
  Neovim scrolls a vertical split. A stream that does this went from 1,716 to
  936 ms on x86_64 (1.8x) and from 1,100 to 695 ms on an M1 Pro (1.6x).
- Hyperlinks (OSC 8) are hashed in one pass instead of a byte at a time.
  `ls -laR --hyperlink=always` output is 1.3x faster.
- Carriage returns and absolute column moves (CHA, HPA) no longer look up the
  cursor's row again. Scrolling streams are up to 6% faster.
- Erasing cells skips rows that are already blank and releases styles a run at a
  time instead of a cell at a time. Erase-heavy streams are 3–6% faster.

## 1.0.1 {#release-notes-1-0-1}

Released November 11, 2026.

### Highlights {#release-notes-1-0-1-highlights}

- **Prebuilt Windows builds.** Releases now include zips for x86_64 and aarch64
  (Windows on Arm), each with the DLL, import and static libraries, headers,
  CMake and pkg-config files. See @ref installing-windows "Windows".
- **Faster memory operations on Linux.** Builds that dynamically link glibc now
  use its `memset`, `memcpy` and `memmove`, which pick the best CPU features at
  runtime and beat Zig's compiler_rt in every benchmark we have.
- **Fixed garbled input with an AVX-512 system simdutf.**

### Bug Fixes {#release-notes-1-0-1-fixes}

- Resizing the column count no longer leaves stale shell prompts behind when the
  shell redraws its prompt (OSC 133). This was most visible with full-line
  prompts like powerlevel10k.
- A resize that grows rows and shrinks columns at the same time now pulls
  scrollback down correctly, matching what you get from doing the two resizes
  one after the other.
- A failed render state update no longer marks unfinished rows as clean. Those
  rows stay dirty and are rebuilt on the next update, instead of being rendered
  from incomplete data (which could crash).
- Kitty graphics: during a chunked transmission that replaces an image, the old
  image now stays until the transmission ends, instead of disappearing on the
  first chunk.

### Performance {#release-notes-1-0-1-performance}

- Setting a scrollback line limit now performs the same as a byte limit. We
  previously decommitted memory only in the line-limit case, which caused storms
  of page faults. With a 1,000-line limit, ASCII throughput went from 298 to
  1,983 MB/s on Linux (6.7x) and from 2,214 to 4,093 MB/s on macOS (1.8x).
  Matches byte limit performance.
- A restored snapshot's last page now gets its full pooled capacity, so the
  first write after a restore doesn't immediately allocate.
- Linux builds that dynamically link glibc now use glibc's `memset`, `memcpy`
  and `memmove` (with runtime CPU feature detection) instead of Zig
  compiler_rt's. ASCII with no scrollback is 23% faster on arm64 and 10% faster
  on x86_64. Resizing is 4–10% faster.
- UTF-8 decoding after the first invalid sequence no longer decodes valid runs
  twice. Valid input is unchanged, and input with invalid sequences decodes
  6–10% faster.
- Faster CSI parameter parsing: 14 instructions and 2 branches per digit on
  x86-64, down from 23 and 5. Style-heavy streams are up to 5% faster.
- Less per-segment overhead in `RenderState.endUpdate`.
- Validating C enums no longer scans every field.

### Packaging {#release-notes-1-0-1-packaging}

- Releases now include prebuilt Windows zips for x86_64 and aarch64
  (`*-windows-gnu`).
- On Windows, pkg-config files are relocatable and `aarch64-windows-gnu` builds.
- Statically linked Darwin builds no longer pick up our `memset` over
  libSystem's.

## 1.0.0 {#release-notes-1-0-0}

Released November 6, 2026. The first stable release. The C ABI is stable from
this release on, see @ref stability.
