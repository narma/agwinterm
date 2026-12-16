# libghostty-vt 1.1.0 integration audit

Checked 2026-12-17 against [the release notes](https://lib.ghostty.org/vt/release-notes.html)
and the [public headers from vt-1.0.0 through vt-1.1.0](https://github.com/ghostty-org/ghostty/compare/vt-1.0.0...vt-1.1.0).
The latest published VT tag was `vt-1.1.0` (58deb5fb92503433c9da25047f9e7932b0ef1a2c).
See [keyboard input](libghostty-vt-1.1-input.md) for the existing Win32 integration.

## Integration

The first three changes are in [the native adapter](../native/ghostty-vt/agwvt.c).
Shift routing also uses the frame protocol and GUI. The comparison below
uses the same 1.1.0 upstream DLL before and after the adapter changes.

### 1. Honor an explicit modifyOtherKeys level 2 request under ConPTY

ConPTY sets mode 9001 at startup. An application can subsequently enable
`modifyOtherKeys` level 2. Ghostty then answers `CSI ? 4 m` with `CSI > 4 ; 2 m`.
Forcing a Windows record for every physical key when Kitty is off would
defeat the requested distinction for Ctrl+Enter.

In a child of the bundled ConPTY, enable VT input (0x200) and VT output (7),
write `CSI > 4 ; 2 m` and read with `ReadConsoleW`. Feed the actual ConPTY
output into the core. Send left Ctrl down, Enter down and up, then Ctrl up
through `OwnerInputQueue.Encode`. Enter has VK 13, scan code 28, Unicode 10
and control state 8. The following values are what the child read.

| State at the owner | Before | After |
| --- | --- | --- |
| 9001 and level 2 | LF (0A) | `CSI 27;5;13~` |
| Also enable Kitty flags 3 at the owner | `CSI 13;5u` | `CSI 13;5u` |
| Disable level 2 at the owner with `CSI > 4 ; 0 m`, Kitty off | LF (0A) | LF (0A) |

For a physical key eligible for Win32 encoding, read
[`GHOSTTY_TERMINAL_DATA_MODIFY_OTHER_KEYS_STATE_2`](https://github.com/ghostty-org/ghostty/blob/vt-1.1.0/include/ghostty/vt/terminal.h#L3103-L3124)
in `agwvt_key`. Leave `WIN32_INPUT` off while level 2 is active.
`ghostty_key_encoder_set_from_terminal` already copies the state. Preserve
effective Kitty precedence and the existing alternates-only exception.
This needs no second parser, key formatter or GUI flag. Mode 9001 alone
does not reveal a console application's input settings.

`PresentationInputCodecTests` checks mode priority, repeat, release and
reset. The GUI fixture sends a physical Ctrl+Enter through the bundled
ConPTY before and after disabling level 2.

### 2. Use native mouse motion filtering

Set [`GHOSTTY_MOUSE_ENCODER_OPT_TRACK_LAST_CELL`](https://github.com/ghostty-org/ghostty/blob/vt-1.1.0/include/ghostty/vt/mouse/encoder.h#L139-L174)
once at mouse encoder creation. This existing option defaults to false.
Since 1.0.2, setting the same terminal modes and cell size before each
event preserves the previous cell, which matches `agwvt_mouse`.

With 8 by 18 pixel cells and modes 1003 and 1006, a press at (16,36),
drag to (17,36) and release produced three reports. The experiment kept
the press and release and skipped the redundant motion. Moving to a new
cell still emitted a report. Mode 1016 retained both pixel positions.
Empty input batches already skip the PTY write. Filtering happens at the
owner, so this saves PTY traffic only after any GUI-to-host transport.

### 3. Preserve indentation for direct line selection

The 1.1.0 gesture fix applies to `ghostty_selection_gesture_event`.
The [local triple-click path](../src/Agwinterm.Win32/Program.Input.cs)
can also call `SelectBounds(1, ...)` directly. The same API serves explicit
line queries at the owner. Its [default trim set](https://github.com/ghostty-org/ghostty/blob/vt-1.1.0/include/ghostty/vt/selection.h#L210-L237)
still discards indentation.

For a line containing four spaces, `abc` and two spaces, direct selection
started at column 4 and copied `abc`. An explicit non-null whitespace array
of length zero moved the start to column 0 and copied `    abc`, matching
the gesture's indentation. Plain text formatting still trimmed trailing
spaces. The native harness covers blank, indented and wrapped lines.

### 4. Route Shift mouse events per pane

[`GHOSTTY_TERMINAL_DATA_MOUSE_SHIFT_CAPTURE`](https://github.com/ghostty-org/ghostty/blob/vt-1.1.0/include/ghostty/vt/terminal.h#L3092-L3102)
is read by the core. The [window procedure](../src/Agwinterm.Win32/Program.WndProc.cs)
decides whether to select locally before submitting mouse input to the owner.

| Preference while mouse reporting is active | Shift + left button | Other Shift mouse events |
| --- | --- | --- |
| Unset, including after RIS | Local selection | Normal reporting |
| `CSI > 1 s` | Report to the application | Normal reporting |
| `CSI > 0 s` | Local selection | Bypass reporting, including wheel |

Alt+Shift+drag keeps rectangular selection available. Ctrl+click on a link,
Ctrl+wheel zoom and configured right-click paste retain priority. A forwarded
button's drag and release stay with the original pane if the preference
changes mid-gesture. A local press cannot produce a stray application release.

Hosted frame revision 5 reserves bits 10 and 11 for capture and bypass.
An unset preference clears both bits. The decoder rejects a contradictory
pair. Update GUI and host together because revision 4 rejects these bits.

## Benefits from the version bump alone

- **Rendering and history** — fixes for resize and reflow with dense hyperlinks
  or graphemes, retrying incomplete render updates, wrapped OSC 133 prompts,
  ED 2 during command execution and soft wraps across inserted or deleted lines.
- **Unicode and snapshots** — verified that U+261D U+1F3FB occupies two cells
  in mode 2027. Restores also retain long clusters and pending wraps at margins.
- **Protocol replies** — the existing write callback handles new replies. The
  DLL answered both XTQMODKEYS forms and the printer DSR probe. No extra parser.
- **HTML and graphics** — hyperlink schemes are restricted and non-ASCII URI
  bytes are percent-encoded in HTML export. Chunked Kitty uploads now respect
  the configured 64 MiB image budget during receipt. OSC 72 is ignored by the
  C API. It still cannot deliver Kitty drops.
- **Performance** — upstream optimized scrolling with margins, hyperlink hashing
  and memory operations. No Agwinterm performance measurements were taken.

Keep the Windows GNU source build. The Windows archives introduced in 1.0.1
lack our history import and Unicode search extensions. The new MSVC packaging
fix does not affect this target.
