"""Exercise a built Ghostty window and two real ConPTY shells without taking focus."""

import ctypes as c
from ctypes import wintypes as w
from pathlib import Path
import subprocess
import sys
import time

user = c.WinDLL("user32", use_last_error=True)
user.FindWindowExW.argtypes = (w.HWND, w.HWND, w.LPCWSTR, w.LPCWSTR)
user.FindWindowExW.restype = w.HWND
user.GetWindowThreadProcessId.argtypes = (w.HWND, c.POINTER(w.DWORD))
user.GetWindowTextW.argtypes = (w.HWND, w.LPWSTR, c.c_int)
user.PostMessageW.argtypes = (w.HWND, w.UINT, w.WPARAM, w.LPARAM)
user.MoveWindow.argtypes = (w.HWND, c.c_int, c.c_int, c.c_int, c.c_int, w.BOOL)


def find_window(pid):
    hwnd = None
    while hwnd := user.FindWindowExW(None, hwnd, "GhosttyWin32", None):
        owner = w.DWORD()
        user.GetWindowThreadProcessId(hwnd, c.byref(owner))
        if owner.value == pid:
            return hwnd


def wait_title(process, expected):
    text = c.create_unicode_buffer(1024)
    deadline = time.monotonic() + 15
    while time.monotonic() < deadline:
        if process.poll() is not None:
            raise RuntimeError(f"Ghostty exited early with {process.returncode}")
        hwnd = find_window(process.pid)
        if hwnd:
            user.GetWindowTextW(hwnd, text, len(text))
            if text.value == expected:
                return hwnd
        time.sleep(0.05)
    raise TimeoutError(f"Expected {expected!r}, got {text.value!r}")


def type_line(hwnd, line):
    for char in line + "\r":
        if not user.PostMessageW(hwnd, 0x0102, ord(char), 1):  # WM_CHAR
            raise c.WinError(c.get_last_error())


def exercise(exe, shell, command):
    startup = subprocess.STARTUPINFO()
    startup.dwFlags |= subprocess.STARTF_USESHOWWINDOW
    startup.wShowWindow = subprocess.SW_HIDE
    with subprocess.Popen([exe, "-e", *shell], startupinfo=startup) as process:
        try:
            hwnd = wait_title(process, "Ghostty-ready")
            if not user.MoveWindow(hwnd, 0, 0, 730, 410, True):
                raise c.WinError(c.get_last_error())
            # Exercise Ghostty's special-key encoder too. Backspace must
            # remove the extra character before the shell sees the line.
            user.PostMessageW(hwnd, 0x0102, ord("x"), 1)
            user.PostMessageW(hwnd, 0x0100, 0x08, 1)  # WM_KEYDOWN, VK_BACK
            type_line(hwnd, command)
            wait_title(process, "Ghostty-đã-chạy")
            if shell[0] == "cmd.exe":
                type_line(hwnd, "exit")
            else:
                user.PostMessageW(hwnd, 0x0010, 0, 0)  # Close a running shell.
            if process.wait(timeout=10):
                raise RuntimeError(f"Unexpected exit code {process.returncode}")
            print(f"{shell[0]} passed")
        finally:
            if process.poll() is None:
                hwnd = find_window(process.pid)
                if hwnd:
                    user.PostMessageW(hwnd, 0x0010, 0, 0)  # WM_CLOSE
                try:
                    process.wait(timeout=3)
                except subprocess.TimeoutExpired:
                    process.kill()


if __name__ == "__main__":
    exe = Path(sys.argv[1]).resolve()
    exercise(exe, ["cmd.exe", "/d", "/q", "/k", "title Ghostty-ready"],
             "title Ghostty-đã-chạy")
    exercise(exe, ["powershell.exe", "-NoProfile", "-NoLogo", "-NoExit",
                   "-Command", "$Host.UI.RawUI.WindowTitle = 'Ghostty-ready'"],
             "$Host.UI.RawUI.WindowTitle = 'Ghostty-đã-chạy'")
