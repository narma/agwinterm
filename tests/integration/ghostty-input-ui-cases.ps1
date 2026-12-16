# Real keyboard input is permitted only on the owned guest desktop.
if (-not (($env:AGWINTERM_SANDBOX_UI -eq '1' -and $env:USERNAME -eq 'WDAGUtilityAccount') -or
    ($env:AGWINTERM_HYPERV_UI -eq '1' -and (& "$PSScriptRoot/hyperv-ui-context.ps1")))) {
    throw 'Ghostty input acceptance requires a verified isolated Windows guest.'
}
Add-Type @'
using System;
using System.Runtime.InteropServices;
public static class GhosttyInputFixture {
    [DllImport("user32.dll")] public static extern bool SetForegroundWindow(IntPtr h);
    [StructLayout(LayoutKind.Sequential)] struct Point { public int X,Y; }
    [DllImport("user32.dll")] static extern bool ClientToScreen(IntPtr h,ref Point point);
    public static IntPtr ScreenPoint(IntPtr h,int x,int y) {
        var p=new Point { X=x, Y=y };
        if(!ClientToScreen(h,ref p)) throw new InvalidOperationException("ClientToScreen failed");
        return (IntPtr)((p.Y<<16)|(p.X&65535));
    }
    [DllImport("user32.dll")] public static extern IntPtr GetForegroundWindow();
    [DllImport("user32.dll", CharSet=CharSet.Unicode)] public static extern IntPtr FindWindowExW(IntPtr parent,IntPtr after,string name,string text);
    public static IntPtr FindRename(IntPtr parent) => FindWindowExW(parent,IntPtr.Zero,"EDIT",null);
    [DllImport("user32.dll", CharSet=CharSet.Unicode)] public static extern IntPtr LoadKeyboardLayoutW(string name,uint flags);
    [DllImport("user32.dll")] public static extern IntPtr SendMessageW(IntPtr h,uint m,IntPtr w,IntPtr l);
    [DllImport("user32.dll")] static extern void keybd_event(byte key,byte scan,uint flags,UIntPtr extra);
    [DllImport("user32.dll")] static extern uint MapVirtualKeyW(uint key,uint kind);
    public static void Key(byte key,bool up) { keybd_event(key,(byte)MapVirtualKeyW(key,0),(up?2u:0u)|(key==0xA5||key==0xA3?1u:0u),UIntPtr.Zero); }
    public static void Tap(byte key) { Key(key,false); System.Threading.Thread.Sleep(30); Key(key,true); }
}
'@
$inputScript=Join-Path $artifact 'ghostty-input-sink.ps1'
$inputLog=Join-Path $artifact 'ghostty-input-bytes.txt'
@'
param([string]$Log)
Add-Type @"
using System;
using System.Runtime.InteropServices;
public static class NativeInputSink {
    [DllImport("kernel32.dll")] static extern IntPtr GetStdHandle(int n);
    [DllImport("kernel32.dll")] static extern bool SetConsoleMode(IntPtr h,uint mode);
    [DllImport("kernel32.dll", CharSet=CharSet.Unicode)] static extern bool ReadConsoleW(IntPtr h,[Out] char[] text,uint count,out uint read,IntPtr control);
    public static void Run(string log) {
        System.IO.File.WriteAllText(log+".environment", Environment.GetEnvironmentVariable("TERM")+"|"+Environment.GetEnvironmentVariable("TERM_PROGRAM")+"|"+Environment.GetEnvironmentVariable("COLORTERM"));
        Console.InputEncoding=System.Text.Encoding.UTF8;
        Console.OutputEncoding=new System.Text.UTF8Encoding(false);
        if(!SetConsoleMode(GetStdHandle(-10),0x200)||!SetConsoleMode(GetStdHandle(-11),7)) throw new Exception("VT console mode");
        Console.Write("\x1b[?9001lINPUT-SINK-READY\r\n");
        // Console input is UTF-16. Keep an encoder across reads: ConPTY may deliver
        // the two KEY_EVENT records of an astral character in separate reads.
        var buffer=new char[4096];
        var bytes=new byte[16384];
        var encoder=System.Text.Encoding.UTF8.GetEncoder();
        for(;;) {
            if(!ReadConsoleW(GetStdHandle(-10),buffer,(uint)buffer.Length,out uint read,IntPtr.Zero)) throw new Exception("ReadConsoleW");
            int count=encoder.GetBytes(buffer,0,(int)read,bytes,0,false);
            System.IO.File.AppendAllText(log,Convert.ToHexString(bytes,0,count));
        }
    }
}
"@
[NativeInputSink]::Run($Log)
'@ | Set-Content -LiteralPath $inputScript
function InputBytes([string]$path=$inputLog) {
    if(-not(Test-Path -LiteralPath $path)){return ''}
    $stream=[IO.File]::Open($path,[IO.FileMode]::Open,[IO.FileAccess]::Read,[IO.FileShare]::ReadWrite)
    $reader=[IO.StreamReader]::new($stream)
    try{return $reader.ReadToEnd()}finally{$reader.Dispose()}
}
function InputLayout([string]$name) {
    $layout=[GhosttyInputFixture]::LoadKeyboardLayoutW($name,0)
    if($layout-eq [IntPtr]::Zero){throw "Keyboard layout unavailable: $name"}
    [void][GhosttyInputFixture]::SendMessageW($hwnd,0x50,[IntPtr]::Zero,$layout)
}
function InputCheck([string]$name,[string]$expected,[scriptblock]$action) {
    $before=InputBytes
    & $action
    $hex=[Convert]::ToHexString([Text.Encoding]::UTF8.GetBytes($expected))
    for($i=0;$i-lt 50;$i++) { if((InputBytes).Length-ge ($before.Length+$hex.Length)){break};Start-Sleep -Milliseconds 50 }
    Start-Sleep -Milliseconds 100
    $actual=(InputBytes).Substring($before.Length)
    Check $name ($actual-ceq $hex) "expected=$hex actual=$actual"
}
$inputCommand='"'+(Join-Path $PSHOME 'pwsh.exe')+'" -NoProfile -NonInteractive -File "'+$inputScript+'" -Log "'+$inputLog+'"'
$inputSession=[string](Rpc 'session.new' @{name='ghostty-input';command=$inputCommand;'command-mode'='direct'})
try {
    $ready=$false
    for($i=0;$i-lt 100;$i++) {if(([string](Rpc 'session.text' @{} $inputSession)).Contains('INPUT-SINK-READY')){$ready=$true;break};Start-Sleep -Milliseconds 100}
    if(-not $ready){throw 'Input byte sink did not start'}
    Check 'Child receives portable TERM and Agwinterm truecolor identity' ((Get-Content -LiteralPath ($inputLog+'.environment') -Raw) -ceq 'xterm-256color|agwinterm|truecolor')
    . "$PSScriptRoot/ghostty-focus-ui-cases.ps1"
    InputCheck 'DA capabilities reach the child through the session owner' ($esc+'[?62;22c'+$esc+'[>1;0;0c') {
        $null=Rpc 'session.write' @{text=($esc+'[c'+$esc+'[>c')} $inputSession
    }
    InputCheck 'Unknown per-session TN remains silent' '' {
        $null=Rpc 'session.write' @{text=($esc+'P+q544E'+$esc+'\')} $inputSession
    }
    InputCheck 'Blink capability reaches the child' ($esc+'P1+r626C696E6B=1B5B356D'+$esc+'\') {
        $null=Rpc 'session.write' @{text=($esc+'P+q626C696E6B'+$esc+'\')} $inputSession
    }
    InputCheck 'Truecolor capability survives session transport' ($esc+'P1+r524742=38'+$esc+'\') {
        $null=Rpc 'session.write' @{text=($esc+'P+q524742'+$esc+'\')} $inputSession
    }
    InputCheck 'Colored underline and overline capabilities reach the child' ($esc+'P1+r5375'+$esc+'\'+$esc+'P1+r536D6F6C=1B5B35336D'+$esc+'\') {
        $null=Rpc 'session.write' @{text=($esc+'P+q5375;536D6F6C'+$esc+'\')} $inputSession
    }
    $null=Rpc 'session.write' @{text=($esc+'[?9001l')} $inputSession
    . "$PSScriptRoot/ghostty-clipboard-ui-cases.ps1"
    [void][GhosttyInputFixture]::SetForegroundWindow($hwnd)
    Start-Sleep -Milliseconds 150
    if([GhosttyInputFixture]::GetForegroundWindow()-ne $hwnd){throw 'Input fixture does not own foreground'}
    InputLayout '00000409'
    InputCheck 'F2 reaches the terminal application' ($esc+'OQ') { [GhosttyInputFixture]::Tap(0x71) }
    $null=Rpc 'session.write' @{text=($esc+'[H'+$esc+'[?1002h'+$esc+'[?1006h')} $inputSession
    try {
        Start-Sleep -Milliseconds 350
        $geometry=Rpc 'session.metrics' @{} $inputSession
        $origin=[HudOwnedJob]::CaretRect($hwnd)
        $dpiScale=[GhosttySelectionWindow]::GetDpiForWindow($hwnd)/96.0
        $mouseX=[int]($origin.left+2.5*$geometry.widthPx/$geometry.cols/$dpiScale)
        $mouseY=[int]($origin.top+2.5*$geometry.heightPx/$geometry.rows/$dpiScale)
        $point=($mouseY -shl 16) -bor $mouseX
        InputCheck 'SGR drag within one cell sends only press and release' ($esc+'[<0;3;3M'+$esc+'[<0;3;3m') {
            [void][HudOwnedJob]::SendMessageW($hwnd,0x201,[IntPtr]1,[IntPtr]$point)
            [void][HudOwnedJob]::SendMessageW($hwnd,0x200,[IntPtr]1,[IntPtr]($point+1))
            [void][HudOwnedJob]::SendMessageW($hwnd,0x202,[IntPtr]::Zero,[IntPtr]($point+1))
        }

        InputCheck 'Capture loss releases the drag once at the last reported cell' ($esc+'[<0;3;3M'+$esc+'[<32;4;3M'+$esc+'[<0;4;3m') {
            $next=$point+[int]($geometry.widthPx/$geometry.cols/$dpiScale)
            [void][HudOwnedJob]::SendMessageW($hwnd,0x201,[IntPtr]1,[IntPtr]$point)
            [void][HudOwnedJob]::SendMessageW($hwnd,0x200,[IntPtr]1,[IntPtr]$next)
            # WM_CANCELMODE makes DefWindowProc release capture. A late button-up must be ignored.
            [void][HudOwnedJob]::SendMessageW($hwnd,0x1F,[IntPtr]::Zero,[IntPtr]::Zero)
            [void][HudOwnedJob]::SendMessageW($hwnd,0x202,[IntPtr]::Zero,[IntPtr]$point)
        }
        $screenPoint=[GhosttyInputFixture]::ScreenPoint($hwnd,$mouseX,$mouseY)
        $shiftClick = {
            [void][HudOwnedJob]::SendMessageW($hwnd,0x201,[IntPtr]5,[IntPtr]$point)
            [void][HudOwnedJob]::SendMessageW($hwnd,0x202,[IntPtr]4,[IntPtr]$point)
        }
        $shiftWheel = {
            [void][HudOwnedJob]::SendMessageW($hwnd,0x20A,[IntPtr]((120 -shl 16) -bor 4),$screenPoint)
        }
        [GhosttyInputFixture]::Key(0xA0,$false)
        try {
            Start-Sleep -Milliseconds 100
            InputCheck 'Shift click defaults to local selection' '' $shiftClick
            $null=Rpc 'session.write' @{text=($esc+'[>1s')} $inputSession
            Start-Sleep -Milliseconds 350
            InputCheck 'XTSHIFTESCAPE forwards a Shift click' ($esc+'[<4;3;3M'+$esc+'[<4;3;3m') $shiftClick
            InputCheck 'Captured Shift wheel retains its modifier' ($esc+'[<68;3;3M') $shiftWheel
            InputCheck 'Shift drag stays with the application if the mode changes before release' ($esc+'[<4;3;3M'+$esc+'[<36;4;3M'+$esc+'[<4;4;3m') {
                $next=$point+[int]($geometry.widthPx/$geometry.cols/$dpiScale)
                [void][HudOwnedJob]::SendMessageW($hwnd,0x201,[IntPtr]5,[IntPtr]$point)
                $null=Rpc 'session.write' @{text=($esc+'[>0s')} $inputSession
                Start-Sleep -Milliseconds 350
                [void][HudOwnedJob]::SendMessageW($hwnd,0x200,[IntPtr]5,[IntPtr]$next)
                [void][HudOwnedJob]::SendMessageW($hwnd,0x202,[IntPtr]4,[IntPtr]$next)
            }
            InputCheck 'Explicit Shift bypass suppresses click and wheel' '' { & $shiftClick; & $shiftWheel }
        } finally { [GhosttyInputFixture]::Key(0xA0,$true) }
    } finally {
        $null=Rpc 'session.write' @{text=($esc+'[?1002l'+$esc+'[?1006l')} $inputSession
    }
    [GhosttyInputFixture]::Tap(0x75)
    [GhosttyInputFixture]::Tap(0x71)
    Start-Sleep -Milliseconds 150
    $renameEdit=[GhosttyInputFixture]::FindRename($hwnd)
    Check 'F2 in sidebar opens session rename' ($renameEdit-ne [IntPtr]::Zero)
    [GhosttyInputFixture]::Tap(0x1B)
    [GhosttyInputFixture]::Tap(0x1B)
    InputCheck 'Ghostty real US key arrives once' 'a' { [GhosttyInputFixture]::Tap(0x41) }
    InputCheck 'Ghostty real shifted key arrives once' 'A' {
        try{[GhosttyInputFixture]::Key(0xA0,$false);[GhosttyInputFixture]::Tap(0x41)}finally{[GhosttyInputFixture]::Key(0xA0,$true)}
    }
    $null=Rpc 'session.write' @{text=($esc+'[=3u')} $inputSession
    InputCheck 'Kitty flags 3 Shift punctuation reaches child as text with release event' (':'+$esc+'[59;2:3u') {
        try{[GhosttyInputFixture]::Key(0xA0,$false);[GhosttyInputFixture]::Tap(0xBA)}finally{[GhosttyInputFixture]::Key(0xA0,$true)}
    }
    InputCheck 'Kitty flags 3 uppercase reaches child as text with release event' ('A'+$esc+'[97;2:3u') {
        try{[GhosttyInputFixture]::Key(0xA0,$false);[GhosttyInputFixture]::Tap(0x41)}finally{[GhosttyInputFixture]::Key(0xA0,$true)}
    }
    $null=Rpc 'session.write' @{text=($esc+'[=11u')} $inputSession
    InputCheck 'Kitty report-all distinguishes right Shift' ($esc+'[57447;2u'+$esc+'[57447;1:3u') { [GhosttyInputFixture]::Tap(0xA1) }
    InputCheck 'Kitty report-all distinguishes right Control' ($esc+'[57448;5u'+$esc+'[57448;1:3u') { [GhosttyInputFixture]::Tap(0xA3) }
    InputCheck 'Kitty retires both Shift keys when Windows coalesces their release' ($esc+'[57441;2u'+$esc+'[57447;2u'+$esc+'[57441;1:3u'+$esc+'[57447;1:3u') {
        try {
            [GhosttyInputFixture]::Key(0xA0,$false);[GhosttyInputFixture]::Key(0xA1,$false)
            [GhosttyInputFixture]::Key(0xA1,$true)
        } finally { [GhosttyInputFixture]::Key(0xA0,$true) }
    }
    InputCheck 'Kitty right Shift after a two-Shift chord is a fresh press' ($esc+'[57447;2u'+$esc+'[57447;1:3u') { [GhosttyInputFixture]::Tap(0xA1) }
    InputCheck 'Kitty report-all Enter has paired press and release' ($esc+'[13u'+$esc+'[13;1:3u') { [GhosttyInputFixture]::Tap(0x0D) }
    InputCheck 'Kitty Print Screen key-up-only message produces one press and release' ($esc+'[57361u'+$esc+'[57361;1:3u') {
        [void][GhosttyInputFixture]::SendMessageW($hwnd,0x101,[IntPtr]0x2c,[IntPtr]0xC1370001L)
    }
    InputCheck 'Kitty Print Screen press is released on focus loss' ($esc+'[57361u'+$esc+'[57361;1:3u') {
        [void][GhosttyInputFixture]::SendMessageW($hwnd,0x100,[IntPtr]0x2c,[IntPtr]0x01370001L)
        [void][GhosttyInputFixture]::SendMessageW($hwnd,8,[IntPtr]::Zero,[IntPtr]::Zero)
    }
    InputCheck 'Kitty Print Screen key-up-only works after focus returns' ($esc+'[57361u'+$esc+'[57361;1:3u') {
        [void][GhosttyInputFixture]::SendMessageW($hwnd,7,[IntPtr]::Zero,[IntPtr]::Zero)
        [void][GhosttyInputFixture]::SendMessageW($hwnd,0x101,[IntPtr]0x2c,[IntPtr]0xC1370001L)
    }
    $null=Rpc 'session.write' @{text=($esc+'[=4u')} $inputSession
    InputCheck 'Kitty alternate-only mode preserves legacy Ctrl+A' ([string][char]1) {
        try{[GhosttyInputFixture]::Key(0xA2,$false);[GhosttyInputFixture]::Tap(0x41)}finally{[GhosttyInputFixture]::Key(0xA2,$true)}
    }
    $null=Rpc 'session.write' @{text=($esc+'[=0u')} $inputSession
    InputLayout '00000419'
    InputCheck 'Ghostty real Russian layout reaches child' 'ф' { [GhosttyInputFixture]::Tap(0x41) }
    InputLayout '00000407'
    InputCheck 'Ghostty real AltGr emits layout text without Ctrl-Alt prefix' '@' {
        try{[GhosttyInputFixture]::Key(0xA5,$false);[GhosttyInputFixture]::Tap(0x51)}finally{[GhosttyInputFixture]::Key(0xA5,$true)}
    }
    try {
        [GhosttyInputFixture]::Key(0xA5,$false)
        $null=Rpc 'session.write' @{text=($esc+'[=11u')} $inputSession
        InputCheck 'Kitty report-all AltGr preserves the logical character' ($esc+'[64u'+$esc+'[64;1:3u') { [GhosttyInputFixture]::Tap(0x51) }
    } finally {
        $null=Rpc 'session.write' @{text=($esc+'[=0u')} $inputSession
        [GhosttyInputFixture]::Key(0xA5,$true)
    }
    InputLayout '00020409'
    InputCheck 'Ghostty dead-key composition reaches child once' 'é' {
        [GhosttyInputFixture]::Tap(0xDE);[GhosttyInputFixture]::Tap(0x45)
    }
    InputLayout '00000409'
    InputCheck 'Ghostty committed UTF-16 text preserves surrogate pair' '😀' {
        foreach($c in '😀'.ToCharArray()){[void][GhosttyInputFixture]::SendMessageW($hwnd,0x102,[IntPtr][int]$c,[IntPtr]1)}
    }
    $null=Rpc 'session.write' @{text=($esc+'[?9001h')} $inputSession
    InputCheck 'Ghostty committed text also reaches Win32-input session' '漢' {
        [void][GhosttyInputFixture]::SendMessageW($hwnd,0x102,[IntPtr][int][char]'漢',[IntPtr]1)
    }
    InputCheck 'Ghostty Win32-input key is not duplicated by WM_CHAR' 'a' { [GhosttyInputFixture]::Tap(0x41) }
    $ctrlEnter = {
        try { [GhosttyInputFixture]::Key(0xA2,$false); [GhosttyInputFixture]::Tap(0x0D) }
        finally { [GhosttyInputFixture]::Key(0xA2,$true) }
    }
    $null=Rpc 'session.write' @{text=($esc+'[>4;2m')} $inputSession
    try {
        InputCheck 'modifyOtherKeys level 2 takes precedence over ConPTY mode 9001' ($esc+'[27;5;13~') $ctrlEnter
    } finally {
        $null=Rpc 'session.write' @{text=($esc+'[>4;0m')} $inputSession
    }
    InputCheck 'Disabling modifyOtherKeys restores Win32 Ctrl+Enter' "`n" $ctrlEnter
    InputLayout '00000419'
    InputCheck 'Win32 records preserve the Russian layout' 'ф' { [GhosttyInputFixture]::Tap(0x41) }
    InputLayout '00000407'
    InputCheck 'Win32 records preserve AltGr text exactly once' '@' {
        try{[GhosttyInputFixture]::Key(0xA5,$false);[GhosttyInputFixture]::Tap(0x51)}finally{[GhosttyInputFixture]::Key(0xA5,$true)}
    }
    InputLayout '00020409'
    InputCheck 'Ghostty Win32-input dead-key composition arrives once' 'é' {
        [GhosttyInputFixture]::Tap(0xDE);[GhosttyInputFixture]::Tap(0x45)
    }
    InputCheck 'Ghostty Win32-input preserves both characters of an uncombined dead key' "'x" {
        [GhosttyInputFixture]::Tap(0xDE);[GhosttyInputFixture]::Tap(0x58)
    }
    InputLayout '00000409'
    $null=Rpc 'session.write' @{text=($esc+'[?9001l')} $inputSession
    InputCheck 'Sidebar focus does not leak printable text into terminal' '' {
        [GhosttyInputFixture]::Tap(0x75);[GhosttyInputFixture]::Tap(0x41);[GhosttyInputFixture]::Tap(0x1B)
    }
    InputCheck 'Held function key repeats stay with original session after selection changes' ($esc+'OR'+$esc+'OR') {
        try {
            [GhosttyInputFixture]::Key(0x72,$false)
            Start-Sleep -Milliseconds 60
            $null=Rpc 'session.select' @{} $session
            [GhosttyInputFixture]::Key(0x72,$false)
            Start-Sleep -Milliseconds 60
        } finally {
            [GhosttyInputFixture]::Key(0x72,$true)
            $null=Rpc 'session.select' @{} $inputSession
        }
    }
    $secondLog=Join-Path $artifact 'ghostty-input-second.txt'
    $secondCommand=$inputCommand.Replace($inputLog,$secondLog)
    $secondSession=[string](Rpc 'session.new' @{name='ghostty-input-second';command=$secondCommand;'command-mode'='direct'})
    try {
        $secondReady=$false
        for($i=0;$i-lt 100;$i++) {if(([string](Rpc 'session.text' @{} $secondSession)).Contains('INPUT-SINK-READY')){$secondReady=$true;break};Start-Sleep -Milliseconds 100}
        if(-not $secondReady){throw 'Second input sink did not start'}
        $null=Rpc 'session.write' @{text=($esc+'[?9001l'+$esc+'[?1h')} $secondSession
        $null=Rpc 'session.write' @{text=($esc+'[?1l')} $inputSession
        $null=Rpc 'session.select' @{} $inputSession
        $null=Rpc 'broadcast' @{op='on'}
        InputCheck 'Broadcast encodes normal cursor mode for first recipient' ($esc+'[A') { [GhosttyInputFixture]::Tap(0x26) }
        Check 'Broadcast encodes application cursor mode for second recipient' ((InputBytes $secondLog)-ceq '1B4F41')
        InputCheck 'Broadcast preserves committed Unicode for first recipient' '😀' {
            foreach($c in '😀'.ToCharArray()){[void][GhosttyInputFixture]::SendMessageW($hwnd,0x102,[IntPtr][int]$c,[IntPtr]1)}
        }
        Check 'Broadcast preserves committed Unicode for second recipient' ((InputBytes $secondLog)-ceq '1B4F41F09F9880')
        $null=Rpc 'session.readonly' @{op='on'} $secondSession
        InputCheck 'Broadcast still reaches writable recipient' 'a' { [GhosttyInputFixture]::Tap(0x41) }
        Check 'Broadcast skips read-only recipient' ((InputBytes $secondLog)-ceq '1B4F41F09F9880')
    } finally {
        $null=Rpc 'broadcast' @{op='off'}
        $null=Rpc 'session.close' @{} $secondSession
        $null=Rpc 'session.select' @{} $inputSession
    }
    foreach($legacyCore in @('managed','rust')) {
        $legacyLog=Join-Path $artifact ("ghostty-input-"+$legacyCore+'.txt')
        $null=Rpc 'config.set' @{key='emulator-core';value=$legacyCore}
        Check "Old $legacyCore setting resolves to Ghostty" ((Rpc 'config.get' @{key='emulator-core'}) -eq 'ghostty')
        $legacySession=$null
        try {
            $legacySession=[string](Rpc 'session.new' @{name=('input-'+$legacyCore);command=$inputCommand.Replace($inputLog,$legacyLog);'command-mode'='direct'})
            $legacyReady=$false
            for($i=0;$i-lt 100;$i++) {if(([string](Rpc 'session.text' @{} $legacySession)).Contains('INPUT-SINK-READY')){$legacyReady=$true;break};Start-Sleep -Milliseconds 100}
            if(-not $legacyReady){throw "Legacy input sink did not start: $legacyCore"}
            $null=Rpc 'session.write' @{text=($esc+'[?9001h')} $legacySession
            $null=Rpc 'session.write' @{text=($esc+'[?9001h')} $inputSession
            $null=Rpc 'session.select' @{} $inputSession
            $null=Rpc 'broadcast' @{op='on'}
            InputCheck "Broadcast after $legacyCore migration sends the key once to the original recipient" 'a' { [GhosttyInputFixture]::Tap(0x41) }
            Check "Broadcast after $legacyCore migration sends the key once to the new recipient" ((InputBytes $legacyLog)-ceq '61')
            InputCheck "Broadcast after $legacyCore migration keeps committed text" '漢' {
                [void][GhosttyInputFixture]::SendMessageW($hwnd,0x102,[IntPtr][int][char]'漢',[IntPtr]1)
            }
            Check "Broadcast after $legacyCore migration delivers committed text to the new recipient" ((InputBytes $legacyLog)-ceq '61E6BCA2')
        } finally {
            $null=Rpc 'broadcast' @{op='off'}
            $null=Rpc 'config.set' @{key='emulator-core';value='ghostty'}
            if($legacySession){$null=Rpc 'session.close' @{} $legacySession}
            $null=Rpc 'session.select' @{} $inputSession
        }
    }
} finally {
    foreach($key in @(0xA0,0xA1,0xA2,0xA3,0xA4,0xA5)){[GhosttyInputFixture]::Key($key,$true)}
    InputLayout '00000409'
    $null=Rpc 'session.close' @{} $inputSession
    $null=Rpc 'session.select' @{} $session
}
