#Requires AutoHotkey v2.0
#SingleInstance Force

; F12 opens a which-key style menu: press a key to run its entry. Esc closes the menu; other keys are ignored.
; F12 again goes back up one level, so at the top level it closes the menu too.
; Self-contained: the menu engine and FocusOrRun are below, so this file runs on its own. 
; ---- The menu --------------------------------------------------------------------------------------------------

; Keys every menu handles itself; entries can't use them. The menu engine needs these before the menu is built.
copyKey := "y"
localAppData := EnvGet("LOCALAPPDATA")
reservedKeys := Map(
    copyKey, "copy links instead of opening them",
    "{Esc}", "close the menu",
    "{F12}", "back up one level",
)
menuHook := 0  ; the InputHook a menu is waiting on, or 0 when no menu is open

; An entry is key, [label, target]. A target is a function to run, a Link (a URL to open, or copy with y), or a
; MenuMap for a submenu. Several keys can share an entry: "0,9". Build menus with MenuMap, never Map(), so a key
; bound twice is an error when the script loads instead of one entry quietly replacing the other.
; Examples:
;     "t", ["Terminal", () => FocusOrRun("WindowsTerminal.exe", "wt.exe")],
;     "w", ["Wiki",     Link("https://wiki.epic.com/")],
launcherMenu := MenuMap(
    "e", ["Emacs", WslgApp("emacs --geometry=160x40", "emacs")],
)

; Entries for apps only some machines have, added only where they're installed. Checked once when the script loads,
; so reload it after installing one.
; New Outlook is a packaged app, so this is its app execution alias, which Run finds on PATH.
if FileExist(localAppData "\Microsoft\WindowsApps\olk.exe")
    AddEntry(launcherMenu, "m", ["Outlook", () => FocusOrRun("olk.exe")])
protonPass := localAppData "\ProtonPass\ProtonPass.exe"
if FileExist(protonPass)
    AddEntry(launcherMenu, "p", ["ProtonPass", () => Run('"' protonPass '"')])

F12::RunPrefixMenu(launcherMenu)

; ---- Focusing and launching apps -------------------------------------------------------------------------------

; The macOS Dock behavior: if the app is running, bring its windows forward instead of opening a new one; if it's
; already in front, cycle to its next window; only launch it if nothing is open.
; Windows on screen come first. Failing those, it focuses a cloaked one: GlazeWM cloaks the windows of workspaces
; that aren't shown, and focusing one makes GlazeWM switch to its workspace. That also catches windows on other
; virtual desktops, which is better than launching a duplicate.
; It matches windows by process name, so packaged (UWP) apps like Calculator won't match; they all run under
; ApplicationFrameHost.exe. WSLg apps all run under msrdc.exe, so those need titleHas too; see WslgApp.
; runTarget is what to Run when no window matches, or a function to call instead. titleHas, if given, keeps only the
; windows whose title contains it (ignoring case).
FocusOrRun(exe, runTarget := exe, titleHas := "") {
    SetWinDelay(0)
    wins := AppWindows(exe, titleHas)
    if !wins.Length {
        ; AutoHotkey counts cloaked windows as hidden, so neither WinGetList nor WinActivate sees them without this.
        ; Like every such setting it lasts only until this hotkey's thread ends.
        DetectHiddenWindows(true)
        cloaked := AppWindows(exe, titleHas, true)
        if cloaked.Length {
            WinActivate(cloaked[1])
            return
        }
        if HasMethod(runTarget)
            runTarget()
        else
            Run(runTarget)
        return
    }

    ; Already in front: bring its rearmost window forward, so repeated presses cycle through all of them.
    if ActiveIsAmong(wins) {
        if wins.Length > 1
            WinActivate(wins[wins.Length])
        return
    }

    shown := []
    for hwnd in wins
        if WinGetMinMax(hwnd) != -1
            shown.Push(hwnd)

    ; Everything minimized: restore just the most recent one, like macOS.
    if !shown.Length {
        WinActivate(wins[1])
        return
    }

    ; Raise back-to-front so the app's own stacking order survives, then focus the frontmost.
    loop shown.Length - 1
        WinMoveTop(shown[shown.Length - A_Index + 1])
    WinActivate(shown[1])
}

; A FocusOrRun entry for a Linux GUI app shown through WSLg, run by your login shell in the default distro.
; WSLg windows all belong to msrdc.exe, so they're told apart by title, which is whatever the app sets: Emacs's is
; emacs@<host> with one frame, but just the buffer name with several, unless frame-title-format says otherwise.
; --shell-type login runs your default shell as a login shell, so it reads your profile and the app gets its PATH,
; like ~/.local/bin. Without it the shell is a non-login one that skips the profile. wsl.exe stays running, hidden,
; until the app exits.
WslgApp(command, titleHas) => () => FocusOrRun("msrdc.exe"
    , () => Run("wsl.exe --cd ~ --shell-type login " command, , "Hide"), titleHas)

; The app's real top-level windows, front to back: roughly what Alt-Tab would show for it. titleHas, if given, keeps
; only those whose title contains it. Cloaked windows are left out, unless cloaked is true, which returns only them;
; that needs DetectHiddenWindows on, and truly hidden windows (not WS_VISIBLE) are still left out.
AppWindows(exe, titleHas := "", cloaked := false) {
    wins := []
    for hwnd in WinGetList("ahk_exe " exe) {
        if !DllCall("IsWindowVisible", "ptr", hwnd)
            continue
        title := WinGetTitle(hwnd)
        if title = "" || (titleHas != "" && !InStr(title, titleHas))
            continue
        exStyle := WinGetExStyle(hwnd)
        if exStyle & 0x80                                       ; WS_EX_TOOLWINDOW
            continue
        ; Owned windows are dialogs and popups, unless they claim a taskbar button with WS_EX_APPWINDOW. VB6 apps
        ; like EMC2 need that exception: their main window is owned by a hidden ThunderRT6Main window.
        if !(exStyle & 0x40000) && Owner(hwnd)
            continue
        if IsCloaked(hwnd) != cloaked
            continue
        wins.Push(hwnd)
    }
    return wins
}

; True when the active window is one of wins, or a dialog owned by one. Matching on the active window's process
; isn't enough: explorer.exe also owns the desktop and taskbar.
ActiveIsAmong(wins) {
    hwnd := WinExist("A")
    while hwnd {
        for w in wins
            if w = hwnd
                return true
        hwnd := Owner(hwnd)
    }
    return false
}

Owner(hwnd) => DllCall("GetWindow", "ptr", hwnd, "uint", 4, "ptr")  ; GW_OWNER

; Cloaked windows are "visible" but not on screen: hidden GlazeWM workspaces, other virtual desktops, suspended UWP
; apps.
IsCloaked(hwnd) {
    cloaked := 0
    DllCall("dwmapi\DwmGetWindowAttribute", "ptr", hwnd, "uint", 14, "uint*", &cloaked, "uint", 4)  ; DWMWA_CLOAKED
    return cloaked != 0
}

; ---- The menu engine -----------------------------------------------------------------------------------------
;
; RunPrefixMenu shows a menu and waits for a key that's in it, then runs that entry. Esc closes the menu; other
; keys are ignored. F12 goes back up one level, so at the top level it closes the menu too.
;
; A target that opens a URL should be a Link rather than a function: then y (copyKey) at that menu, or any menu
; above it, switches to copy mode, where picking it puts the URL on the clipboard instead. Copy mode shows only the
; entries that lead to a Link, carries down into submenus, and y again switches it back off. F12 back to a parent
; menu returns to whatever mode that menu was in.

; A menu target that opens a URL, or copies it in copy mode. url is the URL, or a function returning it, for one that
; has to be asked for (a record ID); that returns "" when the asking was cancelled.
class Link {
    __New(url) {
        this.url := url
    }

    Resolve() => IsObject(this.url) ? this.url.Call() : this.url
}

; While a menu is open, F12 stops its InputHook, which ReadKey reports as "{F12}". That needs a second thread of
; the F12 hotkey to interrupt the one waiting in ReadKey (the F12 hotkey near the top is the first); a separate #HotIf
; variant gets its own thread limit, so the default of one thread per hotkey doesn't drop the press.
#HotIf menuHook
F12::menuHook.Stop()
#HotIf

; Returns true when F12 backed out of the menu, so its parent shows itself again; false when the menu is done
; (a command ran, or Esc). copying starts the menu in copy mode.
RunPrefixMenu(menu, copying := false) {
    canCopy := HasLinks(menu)
    loop {
        shown := copying ? LinksOnly(menu) : menu
        byKey := EntriesByKey(shown)
        hint := ShowMenu(shown, copying, canCopy)
        loop
            key := ReadKey()
        until key = "" || key = "{F12}" || (canCopy && key == copyKey) || byKey.Has(key)
        hint.Destroy()

        if key = ""
            return false
        if key = "{F12}"
            return true
        if key == copyKey {
            copying := !copying
            continue
        }
        target := byKey[key][2]
        if target is Map {
            if !RunPrefixMenu(target, copying)
                return false
            continue
        }
        if target is Link
            FollowLink(target, copying)
        else
            target()
        return false
    }
}

; Opens the link's URL, or in copy mode puts it on the clipboard and says so.
FollowLink(target, copying) {
    url := target.Resolve()
    if url = ""
        return
    if !copying {
        Run(url)
        return
    }
    A_Clipboard := url
    ToolTip("Copied " url)
    SetTimer(() => ToolTip(), -2000)
}

; True when some entry of the menu, or of a submenu at any depth, is a Link.
HasLinks(menu) {
    for , item in menu
        if item[2] is Link || (item[2] is Map && HasLinks(item[2]))
            return true
    return false
}

; The menu's entries that lead to a Link: copy mode's view of it.
LinksOnly(menu) {
    links := Map()
    for keys, item in menu
        if item[2] is Link || (item[2] is Map && HasLinks(item[2]))
            AddEntry(links, keys, item)
    return links
}

; A menu from keys, item pairs, as Map() takes them, built with AddEntry so a key bound twice is an error.
MenuMap(pairs*) {
    if Mod(pairs.Length, 2)
        throw ValueError("MenuMap takes keys, item pairs, but got an odd number of arguments")
    menu := Map()
    loop pairs.Length // 2
        AddEntry(menu, pairs[2 * A_Index - 1], pairs[2 * A_Index])
    return menu
}

; Adds item to menu under keys, throwing if any one of its keys is already taken, even within a different
; comma-separated list ("9" against "0,9"), or is one of the reservedKeys every menu keeps for itself. Keys are
; case-sensitive, as the Map and the typed key are.
AddEntry(menu, keys, item) {
    if keys == ""  ; StrSplit gives no keys at all for this, so the loop below wouldn't catch it
        throw ValueError("Menu keys are empty")
    seen := Map()
    for key in StrSplit(keys, ",") {
        if key == ""
            throw ValueError(Format("Menu keys `"{}`" include an empty key (`",`" can't be a key)", keys))
        if reservedKeys.Has(key)
            throw ValueError(Format("Menu key `"{}`" in `"{}`" is reserved in every menu, to {}"
                , key, keys, reservedKeys[key]))
        if seen.Has(key)
            throw ValueError(Format("Menu key `"{}`" is listed twice in `"{}`"", key, keys))
        seen[key] := true
        for taken in menu
            for takenKey in StrSplit(taken, ",")
                if takenKey == key
                    throw ValueError(Format("Menu key `"{}`" is bound twice, in `"{}`" and `"{}`"", key, taken, keys))
    }
    menu[keys] := item
}

; Never takes focus (WS_EX_NOACTIVATE), so the window you were in stays put if you cancel.
; Centered on the monitor you're working on, not the primary one.
; In copy mode it says so at the top; when the menu has links, copyKey is listed last, to switch modes.
ShowMenu(menu, copying := false, canCopy := false) {
    g := Gui("+AlwaysOnTop -Caption +ToolWindow +Border -DPIScale +E0x08000000")
    g.SetFont("s11", "Consolas")
    keyWidth := StrLen(copyKey)
    for keys in menu
        keyWidth := Max(keyWidth, StrLen(KeysText(keys)))
    if copying
        g.Add("Text", , "Copy link:")
    for keys in KeysByLabel(menu) {
        item := menu[keys]
        g.Add("Text", , Format("{:-" keyWidth "}", KeysText(keys)) "   " ((item[2] is Map) ? "+" : " ") item[1])
    }
    if canCopy
        g.Add("Text", , Format("{:-" keyWidth "}", copyKey) "    " (copying ? "(open links instead)" : "(copy a link)"))
    g.Show("Hide AutoSize")
    g.GetPos(, , &w, &h)
    MonitorGetWorkArea(CurrentMonitor(), &left, &top, &right, &bottom)
    g.Show(Format("NA x{} y{}", left + (right - left - w) // 2, top + (bottom - top - h) // 2))
    return g
}

; An entry's keys as the menu shows them: Space and Enter by name.
KeysText(keys) => StrReplace(StrReplace(keys, "{Enter}", "Enter"), " ", "Space")

; Each single key the menu answers to, mapped to its entry: "0,9" yields both "0" and "9".
EntriesByKey(menu) {
    byKey := Map()
    for keys, item in menu
        for key in StrSplit(keys, ",")
            byKey[key] := item
    return byKey
}

; The menu's keys, ordered by their labels, ignoring case. A Map iterates in key order, which is no help for finding
; an entry by name. A label sorts ahead of longer labels it's a prefix of ("System Pulse" before "System Pulse
; Analytics"), and entries with the same label go in key order.
; An insertion sort over the keys themselves, not Sort on a joined-up string, so a label can hold any character, tabs
; and line breaks included; menus are far too short for the sort's speed to matter.
KeysByLabel(menu) {
    keys := []
    for key in menu {
        i := keys.Length + 1
        while i > 1 && LabelOrder(menu, keys[i - 1], key) > 0
            i--
        keys.InsertAt(i, key)
    }
    return keys
}

; Below zero when menu key a sorts ahead of key b, by label (ignoring case), then by key.
LabelOrder(menu, a, b) => StrCompare(menu[a][1], menu[b][1]) || StrCompare(a, b, true)

; The monitor holding the center of the active window, else the one under the mouse.
CurrentMonitor() {
    try {
        WinGetPos(&x, &y, &w, &h, "A")
        px := x + w // 2, py := y + h // 2
    } catch {
        CoordMode("Mouse", "Screen")
        MouseGetPos(&px, &py)
    }
    loop MonitorGetCount() {
        MonitorGet(A_Index, &l, &t, &r, &b)
        if (px >= l && px < r && py >= t && py < b)
            return A_Index
    }
    return MonitorGetPrimary()
}

; Swallows one keypress, Esc and Enter included, so nothing reaches the app underneath. Returns "" on Esc,
; "{Enter}" on either Enter key, and "{F12}" when the F12 hotkey stopped it.
ReadKey() {
    global menuHook
    ih := InputHook("L1")
    ih.VisibleNonText := false  ; also swallow arrows, F-keys, Delete, etc., which InputHook passes through by default
    ih.KeyOpt("{Esc}{Enter}{NumpadEnter}", "ES")
    menuHook := ih
    try {
        ih.Start()
        ih.Wait()
    } finally
        menuHook := 0
    if ih.EndReason = "Stopped"
        return "{F12}"
    if ih.EndReason = "EndKey" && InStr(ih.EndKey, "Enter")
        return "{Enter}"
    return ih.Input
}
