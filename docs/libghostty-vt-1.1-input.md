# Keyboard input with libghostty-vt 1.1.0

Agwinterm uses one libghostty encoder for legacy VT, Kitty and ConPTY key
records. The application still handles Windows messages, shortcuts, IME
composition, pane targeting and transport. The upgrade removes the C# record
formatter and the separate UI fallback encoders. Adapter ABI 12 carries
Windows key data. The existing presentation protocol already carries it.

## Choosing the protocol

The [1.1.0 API](https://lib.ghostty.org/vt/group__key.html) separates terminal
mode 9001 from the encoder option. Calling `ghostty_key_encoder_set_from_terminal`
resets the option on every invocation. The owner knows the state of each pane
when it dequeues a key. The UI can have a stale frame, especially when
broadcasting or reconnecting.

| Input at the owner | Output |
| --- | --- |
| Physical key, Kitty enabled | Kitty, even while ConPTY keeps 9001 set |
| Physical key, modifyOtherKeys level 2, no effective Kitty flags | Ghostty VT encoding, even with 9001 set |
| Physical key, 9001 set, Kitty and modifyOtherKeys level 2 inactive | [Windows key record](https://github.com/microsoft/terminal/blob/main/doc/specs/%234999%20-%20Improved%20keyboard%20handling%20in%20Conpty.md) |
| Physical key, no enhanced protocol requested | Ghostty legacy encoding with the current cursor and keyboard modes |
| Standalone WM_CHAR or committed IME text (VK 0) | Text path, without Win32 metadata |
| Paste, focus, mouse, raw control API bytes | Their own input paths |

For Shift+Enter, the 1.1.0 DLL produced `CSI 13;28;13;1;16;1_` in Win32 mode and
`CSI 13;2u` with Kitty flags 3. Popping Kitty restores modifyOtherKeys level 2
if requested. Otherwise, when 9001 is set, Windows records resume without
another DECSET. The existing exception for Kitty flag 4 alone remains
because reporting alternate keys alone does not request disambiguation.
Direct WSL PTYs and SSH sessions normally use legacy or Kitty input. No
protocol is forced based on the OS, profile, TERM or process name.

## Preserving what Windows reported

- `Program.GhosttyInput.cs` captures the scan code and extended bit before
  TranslateMessage. A missing scan code falls back to MapVirtualKeyW.
  The original target retains physical key identity through repeat, key-up,
  focus loss and quick-terminal dismissal.
- The [Win32 event fields](https://lib.ghostty.org/vt/structGhosttyKeyEventWin32.html)
  supply the layout's VK, scan and UTF-16 unit. The adapter passes the generic
  modifier VK that Console.ReadKey expects and the distinct physical key that
  Ghostty uses for left/right state. The extended bit distinguishes keypad
  Enter. Caps Lock and Num Lock come from the modifier snapshot. AltGr text
  keeps its translated character without a synthetic Ctrl+Alt shortcut.
- A zero Unicode unit is meaningful for Ctrl+Space. A failed dead-key
  combination can produce two characters. In a direct C API probe, passing
  the string `'x` as UTF-8 produced plain text. The adapter instead supplies
  one explicit unit per encode call in Win32 mode. This also preserves both
  halves of a surrogate pair. The owner writes the result as one input item.
- The owner keeps the bounded 9001 observer alongside authenticated OSC 777
  completion handling. In a probe with an unterminated OSC followed by
  `ESC [ ? 9001 h` before ST, Ghostty treated ESC as leaving the string.
  Agwinterm's existing input contract ignores mode-like bytes inside that
  payload. Native DECRQM can therefore disagree with routing after malformed
  output. Ordinary DECSET, DECRST, reset and snapshot restoration are tested.

## Verification

Run the [native harness](../native/ghostty-vt/README.md) and
`PresentationInputCodecTests` for exact output, layout translation, buffer
retries, mode changes and host framing. On Windows the worker-backed
`Ghostty` and `Clipboard` suites exercise actual keyboard messages, broadcast,
paste and reconnect. `PtyProcessContracts` checks Console.ReadKey through
bundled ConPTY, including Ctrl+Space and Shift+Enter.
