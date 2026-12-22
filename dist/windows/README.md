# Ghostty for Windows

This fork has a single-window Win32 frontend for Windows 10 version 1809
and later, including Windows 11. It uses ConPTY to host console programs,
libghostty-vt for the terminal state and GDI for drawing.

## Build and run

Install Zig 0.17.x and run these commands from the repository root in
PowerShell. The first build downloads dependencies. Zig includes the GNU
toolchain for Windows, so Visual Studio is optional.

```powershell
zig build -Dtarget=x86_64-windows-gnu -Doptimize=ReleaseFast
.\zig-out\bin\ghostty.exe
```

The executable embeds the VT library, icon and DPI manifest. You can copy
`ghostty.exe` to a separate directory and run it there. It starts Windows
PowerShell in the inherited working directory. To start another program,
pass its command line after `-e`.

```powershell
.\zig-out\bin\ghostty.exe -e cmd.exe
.\zig-out\bin\ghostty.exe -e pwsh.exe -NoLogo
.\zig-out\bin\ghostty.exe -e wsl.exe
```

PowerShell 7 and WSL require separate installation. Enter `exit` to finish
the shell session. Closing the window closes its pseudoconsole.

## Controls

| Action | Shortcut |
| --- | --- |
| Select text | Drag with the left mouse button |
| Copy selection | Ctrl+Shift+C |
| Paste | Ctrl+Shift+V, Shift+Insert or right-click |
| Scroll through history | Mouse wheel or Shift+Page Up/Down |
| Increase or decrease font size | Ctrl+plus or Ctrl+minus |
| Restore the default font size | Ctrl+0 |

This frontend uses Consolas and a dark background. It does not yet load
Ghostty configuration files, themes or key bindings. Tabs, split panes,
GPU rendering, inline images and forwarding mouse events to terminal
applications are not implemented.

## Test

On Windows with Python 3.9 or later on PATH, run the integration test.
It launches hidden windows for CMD and Windows PowerShell, resizes them,
types a Unicode command, checks the resulting title and exits each shell.

```powershell
zig build test-win32 -Dtarget=x86_64-windows-gnu -Doptimize=ReleaseFast
```

Use `zig build test-lib-vt` for core tests. The existing `-Demit-lib-vt`
build still produces the library by itself.
