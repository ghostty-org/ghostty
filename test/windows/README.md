# Windows Tests

Run the [Win32 integration test](../../dist/windows/README.md#test) with
`zig build test-win32` on Windows. The following checks can be run manually.

## test_ghostty.cpp

Open Ghostty and run these commands from the repository root with MinGW
G++ on PATH.

```powershell
g++ -std=c++17 -finput-charset=UTF-8 -fexec-charset=UTF-8 test/windows/test_ghostty.cpp -o test/windows/test_ghostty.exe
.\test\windows\test_ghostty.exe
```

Check that the green greeting reads “Xin chào Việt Nam!” and enter
`12 30`. The result should read “Tổng = 42” in cyan. Run it again with
`abc` to check the red error message and exit code 1.

## test_dll_init.c

Regression test for the DLL CRT initialization fix. Loads
ghostty-internal.dll at runtime and calls ghostty_info + ghostty_init to
verify the MSVC C runtime is properly initialized.

### Build

First build ghostty-internal.dll, then compile the test:

```
zig build -Dapp-runtime=none -Demit-exe=false
zig cc test_dll_init.c -o test_dll_init.exe -target native-native-msvc
```

### Run

From this directory:

```
copy ..\..\zig-out\lib\ghostty-internal.dll . && test_dll_init.exe
```

Expected output (after the CRT fix):

```
ghostty_info: <version string>
```

The ghostty_info call verifies the DLL loads and the CRT is initialized.
Before the fix, loading the DLL would crash with "access violation writing
0x0000000000000024".
