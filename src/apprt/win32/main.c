#include "app.h"
#include <stdio.h>

#define WM_TITLE_CHANGED (WM_APP + 1)

static void reply(GhosttyTerminal terminal, void *context, const uint8_t *data, size_t len) {
    (void)terminal;
    App *app = context;
    pty_write(&app->pty, data, len);
}

static void title_changed(GhosttyTerminal terminal, void *context) {
    (void)terminal;
    App *app = context;
    PostMessageW(app->window, WM_TITLE_CHANGED, 0, 0);
}

static void update_title(App *app) {
    WCHAR title[1024];
    GhosttyString value;
    int n = 0;
    EnterCriticalSection(&app->lock);
    if (ghostty_terminal_get(app->terminal, GHOSTTY_TERMINAL_DATA_TITLE, &value)
        == GHOSTTY_SUCCESS && value.len)
        n = MultiByteToWideChar(CP_UTF8, 0, (const char *)value.ptr,
            (int)min(value.len, 1000), title, ARRAYSIZE(title) - 1);
    LeaveCriticalSection(&app->lock);
    title[n] = 0;
    SetWindowTextW(app->window, n ? title : L"Ghostty");
}

void resize_grid(App *app) {
    RECT r;
    if (!app->width || IsIconic(app->window) || !GetClientRect(app->window, &r)) return;
    COORD size = {
        (SHORT)max(2, (r.right - 2 * app->padding) / app->width),
        (SHORT)max(1, (r.bottom - 2 * app->padding) / app->height),
    };
    bool changed = size.X != app->grid.X || size.Y != app->grid.Y;
    EnterCriticalSection(&app->lock);
    GhosttyResult result = ghostty_terminal_resize(app->terminal, size.X, size.Y,
                                                   app->width, app->height);
    LeaveCriticalSection(&app->lock);
    if (result != GHOSTTY_SUCCESS) return;
    app->grid = size;
    if (changed && app->pty.console) ResizePseudoConsole(app->pty.console, size);
    InvalidateRect(app->window, NULL, FALSE);
}

static LRESULT CALLBACK window_proc(HWND window, UINT msg, WPARAM wp, LPARAM lp) {
    App *app = (App *)GetWindowLongPtrW(window, GWLP_USERDATA);
    if (msg == WM_NCCREATE) {
        app = ((CREATESTRUCTW *)lp)->lpCreateParams;
        app->window = window;
        SetWindowLongPtrW(window, GWLP_USERDATA, (LONG_PTR)app);
    }
    if (!app) return DefWindowProcW(window, msg, wp, lp);
    switch (msg) {
    case WM_GETMINMAXINFO:
        ((MINMAXINFO *)lp)->ptMinTrackSize = (POINT){240, 130};
        return 0;
    case WM_SIZE:
        if (wp != SIZE_MINIMIZED) resize_grid(app);
        return 0;
    case WM_DPICHANGED: {
        RECT *r = (RECT *)lp;
        set_font(app, app->points, HIWORD(wp));
        SetWindowPos(window, NULL, r->left, r->top, r->right - r->left,
                     r->bottom - r->top, SWP_NOACTIVATE | SWP_NOZORDER);
        resize_grid(app);
        return 0;
    }
    case WM_ERASEBKGND:
        return 1;
    case WM_PAINT: {
        PAINTSTRUCT ps;
        HDC dc = BeginPaint(window, &ps);
        paint(app, dc);
        EndPaint(window, &ps);
        return 0;
    }
    case WM_PRINTCLIENT:
        paint(app, (HDC)wp);
        return 0;
    case WM_TITLE_CHANGED:
        update_title(app);
        return 0;
    case WM_SETFOCUS:
    case WM_KILLFOCUS:
        InvalidateRect(window, NULL, FALSE);
        return 0;
    case WM_CHAR:
    case WM_SYSCHAR:
        for (int i = 0; i < max(1, LOWORD(lp)); i++)
            type_char(app, (WCHAR)wp, msg == WM_SYSCHAR);
        return 0;
    case WM_LBUTTONDOWN:
        SetCapture(window);
        select_text(app, msg, lp);
        return 0;
    case WM_MOUSEMOVE:
        if (GetCapture() == window && (wp & MK_LBUTTON)) select_text(app, msg, lp);
        return 0;
    case WM_LBUTTONUP:
        select_text(app, msg, lp);
        ReleaseCapture();
        return 0;
    case WM_RBUTTONUP:
        paste(app);
        return 0;
    case WM_MOUSEWHEEL:
        app->wheel += GET_WHEEL_DELTA_WPARAM(wp);
        scroll(app, -3 * (app->wheel / WHEEL_DELTA));
        app->wheel %= WHEEL_DELTA;
        return 0;
    case WM_TIMER:
        if (WaitForSingleObject(app->pty.process, 0) == WAIT_OBJECT_0)
            DestroyWindow(window);
        return 0;
    case WM_DESTROY:
        KillTimer(window, 1);
        PostQuitMessage(0);
        return 0;
    }
    return DefWindowProcW(window, msg, wp, lp);
}

static bool init_terminal(App *app) {
    if (ghostty_terminal_new(NULL, &app->terminal, 100, 30) ||
        ghostty_render_state_new(NULL, &app->state) ||
        ghostty_render_state_row_iterator_new(NULL, &app->rows) ||
        ghostty_render_state_row_cells_new(NULL, &app->cells) ||
        ghostty_key_encoder_new(NULL, &app->encoder) ||
        ghostty_key_event_new(NULL, &app->key) ||
        ghostty_selection_gesture_new(NULL, &app->gesture)) return false;

    GhosttyColorRgb fg = {224, 228, 236}, bg = {24, 26, 33};
    size_t history = 10000000;
    // ConPTY owns the active buffer and cannot pull rows back from history.
    bool pull = false;
    ghostty_terminal_set(app->terminal, GHOSTTY_TERMINAL_OPT_RESIZE_PULL_SCROLLBACK, &pull);
    ghostty_terminal_set(app->terminal, GHOSTTY_TERMINAL_OPT_SCROLLBACK_MAX_BYTES, &history);
    ghostty_terminal_set(app->terminal, GHOSTTY_TERMINAL_OPT_COLOR_FOREGROUND, &fg);
    ghostty_terminal_set(app->terminal, GHOSTTY_TERMINAL_OPT_COLOR_BACKGROUND, &bg);
    ghostty_terminal_set(app->terminal, GHOSTTY_TERMINAL_OPT_USERDATA, app);
    ghostty_terminal_set(app->terminal, GHOSTTY_TERMINAL_OPT_WRITE_PTY, (const void *)reply);
    ghostty_terminal_set(app->terminal, GHOSTTY_TERMINAL_OPT_TITLE_CHANGED, (const void *)title_changed);
    return true;
}

// Preserve Windows quoting for -e by passing the original command tail to
// CreateProcessW. Use an absolute path for the default shell.
static WCHAR *shell_command(WCHAR *path) {
    WCHAR *p = GetCommandLineW();
    bool quoted = false;
    while (*p && (quoted || (*p != L' ' && *p != L'\t'))) {
        if (*p == L'"') quoted = !quoted;
        p++;
    }
    p += wcsspn(p, L" \t");
    if (*p) {
        if (wcsncmp(p, L"-e", 2) || !p[2] || !wcschr(L" \t", p[2])) return NULL;
        p += 2;
        p += wcsspn(p, L" \t");
        return *p ? p : NULL;
    }
    WCHAR system[MAX_PATH];
    UINT len = GetSystemDirectoryW(system, ARRAYSIZE(system));
    if (!len || len >= ARRAYSIZE(system)) return NULL;
    swprintf(path, MAX_PATH + 80, L"\"%ls\\WindowsPowerShell\\v1.0\\powershell.exe\" -NoLogo", system);
    return path;
}

int WINAPI WinMain(HINSTANCE instance, HINSTANCE previous, LPSTR args, int show) {
    (void)previous;
    (void)args;
    WCHAR path[MAX_PATH + 80];
    WCHAR *command = shell_command(path);
    if (!command) {
        MessageBoxW(NULL, L"Usage: ghostty.exe [-e command [arguments...]]", L"Ghostty", MB_OK);
        return 2;
    }

    App app = {0};
    InitializeCriticalSection(&app.lock);
    int status = 1;
    HRESULT error = E_FAIL;
    WNDCLASSW wc = {
        .lpfnWndProc = window_proc, .hInstance = instance,
        .hCursor = LoadCursorW(NULL, IDC_IBEAM),
        .hIcon = LoadIconW(instance, MAKEINTRESOURCEW(1)),
        .lpszClassName = L"GhosttyWin32",
    };
    if (!init_terminal(&app) || !RegisterClassW(&wc)) goto cleanup;
    UINT dpi = GetDpiForSystem();
    if (!CreateWindowExW(0, wc.lpszClassName, L"Ghostty", WS_OVERLAPPEDWINDOW,
            CW_USEDEFAULT, CW_USEDEFAULT, MulDiv(920, dpi, 96), MulDiv(610, dpi, 96),
            NULL, NULL, instance, &app)) goto cleanup;
    if (!set_font(&app, 12, GetDpiForWindow(app.window))) goto cleanup;
    resize_grid(&app);
    if (!SetTimer(app.window, 1, 100, NULL)) goto cleanup;
    error = pty_start(&app, command);
    if (FAILED(error)) goto cleanup;
    ShowWindow(app.window, show);
    MSG msg;
    while (GetMessageW(&msg, NULL, 0, 0) > 0) {
        // Handle shortcuts before TranslateMessage can enqueue a second
        // WM_CHAR (especially Ctrl+Shift+C, which would interrupt the child).
        if ((msg.message == WM_KEYDOWN || msg.message == WM_SYSKEYDOWN) &&
            key_down(&app, msg.wParam)) continue;
        TranslateMessage(&msg);
        DispatchMessageW(&msg);
    }
    status = 0;

cleanup:
    pty_stop(&app.pty);
    if (status) {
        WCHAR text[512], detail[320] = {0};
        FormatMessageW(FORMAT_MESSAGE_FROM_SYSTEM | FORMAT_MESSAGE_IGNORE_INSERTS,
                       NULL, error, 0, detail, ARRAYSIZE(detail), NULL);
        swprintf(text, ARRAYSIZE(text), L"Could not start Ghostty (0x%08lX).\n%ls",
                 (unsigned long)error, detail);
        MessageBoxW(NULL, text, L"Ghostty", MB_ICONERROR);
    }
    if (app.bitmap) DeleteObject(app.bitmap);
    for (int i = 0; i < 4; i++) if (app.fonts[i]) DeleteObject(app.fonts[i]);
    if (app.gesture) ghostty_selection_gesture_free(app.gesture, app.terminal);
    ghostty_key_event_free(app.key);
    ghostty_key_encoder_free(app.encoder);
    ghostty_render_state_row_cells_free(app.cells);
    ghostty_render_state_row_iterator_free(app.rows);
    ghostty_render_state_free(app.state);
    ghostty_terminal_free(app.terminal);
    DeleteCriticalSection(&app.lock);
    return status;
}
