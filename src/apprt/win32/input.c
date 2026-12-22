#include "app.h"

void scroll(App *app, int delta) {
    GhosttyTerminalScrollViewport view = {
        .tag = GHOSTTY_TERMINAL_SCROLL_VIEWPORT_DELTA,
        .value.delta = delta,
    };
    EnterCriticalSection(&app->lock);
    ghostty_terminal_scroll_viewport(app->terminal, view);
    LeaveCriticalSection(&app->lock);
    InvalidateRect(app->window, NULL, FALSE);
}

static void send_input(App *app, const void *data, size_t len) {
    if (!len) return;
    GhosttyTerminalScrollViewport bottom = {.tag = GHOSTTY_TERMINAL_SCROLL_VIEWPORT_BOTTOM};
    EnterCriticalSection(&app->lock);
    ghostty_terminal_set(app->terminal, GHOSTTY_TERMINAL_OPT_SELECTION, NULL);
    ghostty_terminal_scroll_viewport(app->terminal, bottom);
    LeaveCriticalSection(&app->lock);
    if (!pty_write(&app->pty, data, len)) MessageBeep(MB_ICONWARNING);
    InvalidateRect(app->window, NULL, FALSE);
}

void type_char(App *app, WCHAR unit, bool alt) {
    if (IS_HIGH_SURROGATE(unit)) {
        app->surrogate = unit;
        return;
    }
    WCHAR pair[] = {app->surrogate, unit};
    int count = app->surrogate && IS_LOW_SURROGATE(unit) ? 2 : 1;
    app->surrogate = 0;
    char utf8[8] = {'\x1b'};
    int len = WideCharToMultiByte(CP_UTF8, 0, pair + 2 - count, count,
                                  utf8 + alt, sizeof utf8 - alt, NULL, NULL);
    if (len) send_input(app, utf8, len + alt);
}

void select_text(App *app, UINT message, LPARAM position) {
    int x = GET_X_LPARAM(position), y = GET_Y_LPARAM(position);
    GhosttyPoint point = {.tag = GHOSTTY_POINT_TAG_VIEWPORT};
    point.value.coordinate.x = min(app->grid.X - 1, max(0, (x - app->padding) / app->width));
    point.value.coordinate.y = min(app->grid.Y - 1, max(0, (y - app->padding) / app->height));
    GhosttySelectionGestureEventType type = message == WM_LBUTTONDOWN ?
        GHOSTTY_SELECTION_GESTURE_EVENT_TYPE_PRESS : message == WM_LBUTTONUP ?
        GHOSTTY_SELECTION_GESTURE_EVENT_TYPE_RELEASE : GHOSTTY_SELECTION_GESTURE_EVENT_TYPE_DRAG;
    GhosttySelectionGestureEvent event;
    if (ghostty_selection_gesture_event_new(NULL, &event, type)) return;
    GhosttySurfacePosition pos = {.x = max(0, x), .y = max(0, y)};
    GhosttySelectionGestureGeometry geometry = {
        .columns = app->grid.X, .cell_width = app->width, .padding_left = app->padding,
        .screen_height = app->grid.Y * app->height + 2 * app->padding,
    };
    EnterCriticalSection(&app->lock);
    if (message == WM_LBUTTONDOWN)
        ghostty_terminal_set(app->terminal, GHOSTTY_TERMINAL_OPT_SELECTION, NULL);
    GhosttyGridRef ref;
    if (!ghostty_terminal_grid_ref(app->terminal, point, &ref)) {
        ghostty_selection_gesture_event_set(event, GHOSTTY_SELECTION_GESTURE_EVENT_OPT_REF, &ref);
        ghostty_selection_gesture_event_set(event, GHOSTTY_SELECTION_GESTURE_EVENT_OPT_POSITION, &pos);
        ghostty_selection_gesture_event_set(event, GHOSTTY_SELECTION_GESTURE_EVENT_OPT_GEOMETRY, &geometry);
        GhosttySelection selection;
        if (!ghostty_selection_gesture_event(app->gesture, app->terminal, event, &selection))
            ghostty_terminal_set(app->terminal, GHOSTTY_TERMINAL_OPT_SELECTION, &selection);
    }
    LeaveCriticalSection(&app->lock);
    ghostty_selection_gesture_event_free(event);
    InvalidateRect(app->window, NULL, FALSE);
}

static void copy_selection(App *app) {
    GhosttySelection selection;
    GhosttyFormatter formatter;
    uint8_t *bytes = NULL;
    size_t len = 0;
    EnterCriticalSection(&app->lock);
    if (!ghostty_terminal_get(app->terminal, GHOSTTY_TERMINAL_DATA_SELECTION, &selection) &&
        !ghostty_formatter_terminal_new(NULL, &formatter, app->terminal)) {
        bool trim = true;
        GhosttyFormatterFormat format = GHOSTTY_FORMATTER_FORMAT_PLAIN;
        ghostty_formatter_set(formatter, GHOSTTY_FORMATTER_OPT_EMIT, &format);
        ghostty_formatter_set(formatter, GHOSTTY_FORMATTER_OPT_TRIM, &trim);
        if (!ghostty_formatter_set(formatter, GHOSTTY_FORMATTER_OPT_SELECTION, &selection))
            ghostty_formatter_format_alloc(formatter, NULL, &bytes, &len);
        ghostty_formatter_free(formatter);
    }
    LeaveCriticalSection(&app->lock);
    if (!bytes) return;
    int n = MultiByteToWideChar(CP_UTF8, 0, (char *)bytes, (int)len, NULL, 0);
    HGLOBAL memory = GlobalAlloc(GMEM_MOVEABLE, (n + 1) * sizeof(WCHAR));
    WCHAR *text = memory ? GlobalLock(memory) : NULL;
    if (text) {
        MultiByteToWideChar(CP_UTF8, 0, (char *)bytes, (int)len, text, n);
        text[n] = 0;
        GlobalUnlock(memory);
        if (OpenClipboard(app->window)) {
            if (EmptyClipboard() && SetClipboardData(CF_UNICODETEXT, memory)) memory = NULL;
            CloseClipboard();
        }
    }
    if (memory) GlobalFree(memory);
    ghostty_free(NULL, bytes, len);
}

void paste(App *app) {
    if (!OpenClipboard(app->window)) return;
    HANDLE memory = GetClipboardData(CF_UNICODETEXT);
    const WCHAR *text = memory ? GlobalLock(memory) : NULL;
    char *bytes = NULL;
    int len = 0;
    if (text) {
        size_t units = wcsnlen(text, GlobalSize(memory) / sizeof(WCHAR));
        if (units && units <= 16 * 1024 * 1024) {
            len = WideCharToMultiByte(CP_UTF8, 0, text, (int)units, NULL, 0, NULL, NULL);
            if (len) bytes = malloc(len);
            if (bytes) WideCharToMultiByte(CP_UTF8, 0, text, (int)units, bytes, len, NULL, NULL);
        }
        GlobalUnlock(memory);
    }
    CloseClipboard();
    if (!bytes) return;
    if (!ghostty_paste_is_safe(bytes, len) &&
        MessageBoxW(app->window, L"This paste may execute commands. Paste anyway?",
                    L"Ghostty", MB_YESNO | MB_DEFBUTTON2 | MB_ICONWARNING) != IDYES) {
        free(bytes);
        return;
    }
    GhosttyTerminalModeConfig mode = {.mode = GHOSTTY_MODE_BRACKETED_PASTE};
    EnterCriticalSection(&app->lock);
    ghostty_terminal_get(app->terminal, GHOSTTY_TERMINAL_DATA_MODE, &mode);
    LeaveCriticalSection(&app->lock);
    size_t written = 0, capacity = (size_t)len + 12;
    uint8_t *encoded = malloc(capacity);
    if (encoded && !ghostty_paste_encode(bytes, len, mode.value, encoded, capacity, &written))
        send_input(app, encoded, written);
    free(encoded);
    free(bytes);
}

static GhosttyKey special_key(WPARAM vk) {
    switch (vk) {
    case VK_UP: return GHOSTTY_KEY_ARROW_UP;
    case VK_DOWN: return GHOSTTY_KEY_ARROW_DOWN;
    case VK_LEFT: return GHOSTTY_KEY_ARROW_LEFT;
    case VK_RIGHT: return GHOSTTY_KEY_ARROW_RIGHT;
    case VK_HOME: return GHOSTTY_KEY_HOME;
    case VK_END: return GHOSTTY_KEY_END;
    case VK_PRIOR: return GHOSTTY_KEY_PAGE_UP;
    case VK_NEXT: return GHOSTTY_KEY_PAGE_DOWN;
    case VK_INSERT: return GHOSTTY_KEY_INSERT;
    case VK_DELETE: return GHOSTTY_KEY_DELETE;
    case VK_BACK: return GHOSTTY_KEY_BACKSPACE;
    case VK_TAB: return GHOSTTY_KEY_TAB;
    case VK_ESCAPE: return GHOSTTY_KEY_ESCAPE;
    default:
        if (vk >= VK_F1 && vk <= VK_F24) return GHOSTTY_KEY_F1 + vk - VK_F1;
        return GHOSTTY_KEY_UNIDENTIFIED;
    }
}

bool key_down(App *app, WPARAM vk) {
    bool ctrl = GetKeyState(VK_CONTROL) < 0;
    bool shift = GetKeyState(VK_SHIFT) < 0;
    bool alt = GetKeyState(VK_MENU) < 0;
    if (alt && (vk == VK_F4 || vk == VK_SPACE)) return false;
    if (ctrl && shift && !alt && vk == 'C') {
        copy_selection(app);
        return true;
    }
    if (shift && !alt && ((ctrl && vk == 'V') || vk == VK_INSERT)) {
        paste(app);
        return true;
    }
    if (ctrl && !alt && (vk == VK_OEM_PLUS || vk == VK_OEM_MINUS || vk == '0')) {
        int points = vk == '0' ? 12 : app->points + (vk == VK_OEM_PLUS ? 1 : -1);
        if (set_font(app, min(48, max(6, points)), GetDpiForWindow(app->window)))
            resize_grid(app);
        return true;
    }
    if (shift && (vk == VK_PRIOR || vk == VK_NEXT)) {
        scroll(app, (vk == VK_PRIOR ? -1 : 1) * app->grid.Y);
        return true;
    }
    GhosttyKey key = special_key(vk);
    if (key == GHOSTTY_KEY_UNIDENTIFIED) return false; // TranslateMessage handles layout and IME.
    GhosttyMods mods = (shift ? GHOSTTY_MODS_SHIFT : 0) |
                       (ctrl ? GHOSTTY_MODS_CTRL : 0) | (alt ? GHOSTTY_MODS_ALT : 0);
    ghostty_key_event_set_action(app->key, GHOSTTY_KEY_ACTION_PRESS);
    ghostty_key_event_set_key(app->key, key);
    ghostty_key_event_set_mods(app->key, mods);
    EnterCriticalSection(&app->lock);
    ghostty_key_encoder_set_from_terminal(app->encoder, app->terminal);
    LeaveCriticalSection(&app->lock);
    uint8_t buffer[128];
    size_t len;
    if (!ghostty_key_encoder_encode(app->encoder, app->key, buffer, sizeof buffer, &len))
        send_input(app, buffer, len);
    return true;
}
