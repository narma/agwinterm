using System.Text;
using Agwinterm.Core;
using Agwinterm.Pty;
using static Agwinterm.Win32.Win32;

namespace Agwinterm.Win32;

internal partial class Program
{
    private static void ReportTerminalFocus(ISession? session, bool focused)
    {
        if (session is null || session.HasExited) return;
        try
        {
            // Owners inspect mode 1004 at consumption time, avoiding stale hosted frame modes.
            if (HasSemanticInput(session)) SubmitOwnerInput(session, new TerminalInput.Focus(focused));
            else if (session.Emulator.FocusReporting)
                SessionInput.TryWrite(session, focused ? "\x1b[I"u8 : "\x1b[O"u8);
        }
        catch (ObjectDisposedException) { } // A closing surface may already have released its owner.
    }
    private static bool HasSemanticInput(ISession session) => session.Presentation is not null || session is ServerSession { UsesPresentation: true };
    private static TerminalInputAcceptance SubmitOwnerInput(ISession session, TerminalInput input)
        => session is ServerSession { UsesPresentation: true } remote ? remote.SubmitInput(input,persistentUiThread:true)
            : session.Presentation is { } presentation ? presentation.Submit(input)
            : TerminalInputAcceptance.Closed;
    private static bool SendTerminalKey(Pane pane, TerminalInput.Key key)
    {
        var session = pane.S;
        if (!HasSemanticInput(session))
        {
            byte[] bytes;
            lock (session.SyncRoot)
                bytes = OwnerInputQueue.Encode((GhosttyTerminalCore)session.Emulator, key);
            return bytes.Length == 0 || SessionInput.TryWrite(session, bytes);
        }
        // Mark before submission so a very fast echo cannot beat its repaint hint.
        if (key.Action != 0) Interlocked.Exchange(ref pane.InputPaintDeadline, Environment.TickCount64 + 120);
        bool accepted = SubmitOwnerInput(session, key) == TerminalInputAcceptance.Accepted;
        if (!accepted) Interlocked.Exchange(ref pane.InputPaintDeadline, 0);
        return accepted;
    }

    private sealed record NativeKeyTarget(Pane Pane, TerminalInput.Key Press, bool AltGr);
    private readonly Dictionary<int, NativeKeyTarget[]> _ghosttyKeysDown = new();
    private int _ghosttyCharsToSkip;
    private char _ghosttyHighSurrogate;
    private bool _printScreenDownSeen;
    private NativeKeyText? _ghosttyKeyText;

    // Capture before TranslateMessage changes the Windows dead-key state.
    private static NativeKeyText ReadNativeKeyText(int vk, nint keyData = 0)
    {
        byte[] state = new byte[256]; GetKeyboardState(state);
        int physical = NativeKeyText.ResolveKey(vk, keyData);
        uint scan = (uint)((long)keyData >> 16) & 0xff;
        if (scan == 0) scan = MapVirtualKeyW((uint)physical, 0);
        return NativeKeyText.Translate(vk, state, scan, GetKeyboardLayout(0))
            with { Key = physical, ScanCode = scan, Extended = ((long)keyData & 0x01000000) != 0 };
    }

    private static uint KeyModifiers(bool ctrl, bool shift, bool alt) =>
        (shift ? 1u : 0) | (ctrl ? 2u : 0) | (alt ? 4u : 0)
        | (KeyDown(0x5B) || KeyDown(0x5C) ? 8u : 0)
        | ((GetKeyState(0x14) & 1) != 0 ? 16u : 0) | ((GetKeyState(0x90) & 1) != 0 ? 32u : 0)
        | (ctrl && KeyDown(0xA3) ? 1u << 7 : 0) | (alt && KeyDown(0xA5) ? 1u << 8 : 0);

    private void GhosttyCharacter(char character)
    {
        var surface = ActiveSurface();
        if (surface is null) return;
        if (char.IsHighSurrogate(character)) { _ghosttyHighSurrogate = character; return; }
        string text = char.IsLowSurrogate(character) && _ghosttyHighSurrogate != 0
            ? new string([_ghosttyHighSurrogate, character]) : character.ToString();
        _ghosttyHighSurrogate = '\0';
        if (!Rune.TryGetRuneAt(text, 0, out var rune)) return;
        List<Pane> targets;
        if (BroadcastActive)
        {
            lock (_workspaces) targets = _active!.Ws.Sessions.SelectMany(session => session.Panes).ToList();
        }
        else targets = [surface];
        var key = new TerminalInput.Key(0, 1, 0, text, (uint)rune.Value, 0, 0, 0, 0);
        foreach (var pane in targets)
        {
            if (pane.ReadOnly || pane.S.InputClosed || !SendTerminalKey(pane, key)) continue;
            pane.ScrollOffset = 0;
            pane.ClearSel();
        }
    }

    private bool TryGhosttyKeyDown(int vk, bool ctrl, bool alt, bool shift)
    {
        var keyText = _ghosttyKeyText is { } captured && captured.Vk == vk ? captured : ReadNativeKeyText(vk);
        vk = keyText.Key;
        var surface = ActiveSurface();
        _ghosttyKeysDown.TryGetValue(vk, out var held);
        if (held is null && surface is null) return false;
        List<Pane> targets;
        if (held is not null) targets = held.Select(target => target.Pane).ToList();
        else if (BroadcastActive)
        {
            lock (_workspaces) targets = _active!.Ws.Sessions.SelectMany(session => session.Panes).ToList();
        }
        else targets = [surface!];
        if (held is null && surface!.ReadOnly && !BroadcastActive) { ShowToast("pane is read-only"); return true; }
        _ghosttyKeyText = null;
        if (keyText.Chars < 0) return true; // Windows owns the pending dead-key composition
        // Windows synthesizes Ctrl+Alt for AltGr. These are layout modifiers,
        // not terminal Ctrl/Alt: Ghostty's legacy C0 encoder uses raw modifiers.
        if (keyText.AltGr) ctrl = alt = false;
        uint mods = KeyModifiers(ctrl, shift, alt);
        keyText = keyText.ForTerminal(mods);
        var key = new TerminalInput.Key((uint)vk, held is null ? 1u : 2u, mods, keyText.Text,
            keyText.Unshifted, keyText.Consumed, keyText.Unicode.Length == 1 ? keyText.Unicode[0] : 0,
            keyText.Extended ? 0x100u : 0, keyText.ScanCode, keyText.Unicode.Length > 1 ? keyText.Unicode : "");
        var sent = new List<NativeKeyTarget>();
        foreach (var pane in targets)
        {
            if (pane.ReadOnly || pane.S.InputClosed || !SendTerminalKey(pane, key)) continue;
            if (!Keymap.IsModifierKey(vk)) { pane.ScrollOffset = 0; pane.ClearSel(); }
            sent.Add(new(pane, key, keyText.AltGr));
        }
        if (held is null) _ghosttyKeysDown[vk] = sent.ToArray();
        _ghosttyCharsToSkip += Math.Max(0, keyText.Chars);
        return true;
    }

    private void ReleaseTerminalKeys()
    {
        foreach (int key in _ghosttyKeysDown.Keys.ToArray()) GhosttyKeyUp(key);
        _ghosttyCharsToSkip = 0;
        _ghosttyHighSurrogate = '\0';
    }

    private void GhosttyKeyUp(int vk)
    {
        if (!_ghosttyKeysDown.Remove(vk, out var targets)) return;
        bool ctrl = KeyDown(VK_CONTROL), shift = KeyDown(VK_SHIFT), alt = KeyDown(VK_MENU);
        foreach (var target in targets)
        {
            if (target.Pane.S.InputClosed) continue;
            try
            {
                uint mods = KeyModifiers(ctrl && !target.AltGr, shift, alt && !target.AltGr);
                SendTerminalKey(target.Pane, target.Press with { Action = 0, Modifiers = mods });
            }
            catch (ObjectDisposedException) { } // the originating pane closed while the key was held
        }
    }
}
