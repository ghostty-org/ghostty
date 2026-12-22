#include "app.h"

bool set_font(App *app, int points, UINT dpi) {
    HFONT fonts[4] = {0};
    for (int i = 0; i < 4; i++) {
        fonts[i] = CreateFontW(-MulDiv(points, dpi, 72), 0, 0, 0,
            i & 1 ? FW_BOLD : FW_NORMAL, i & 2, FALSE, FALSE,
            DEFAULT_CHARSET, OUT_DEFAULT_PRECIS, CLIP_DEFAULT_PRECIS,
            CLEARTYPE_QUALITY, FIXED_PITCH | FF_MODERN, L"Consolas");
        if (!fonts[i]) {
            while (i) DeleteObject(fonts[--i]);
            return false;
        }
    }
    HDC dc = GetDC(app->window);
    HGDIOBJ old = SelectObject(dc, fonts[0]);
    TEXTMETRICW metrics;
    BOOL ok = GetTextMetricsW(dc, &metrics);
    SelectObject(dc, old);
    ReleaseDC(app->window, dc);
    if (!ok || !metrics.tmAveCharWidth || !metrics.tmHeight) {
        for (int i = 0; i < 4; i++) DeleteObject(fonts[i]);
        return false;
    }
    for (int i = 0; i < 4; i++) {
        if (app->fonts[i]) DeleteObject(app->fonts[i]);
        app->fonts[i] = fonts[i];
    }
    app->points = points;
    app->width = metrics.tmAveCharWidth;
    app->height = metrics.tmHeight;
    app->padding = MulDiv(8, dpi, 96);
    app->bitmap_size = (SIZE){0};
    return true;
}

static COLORREF rgb(GhosttyColorRgb color) {
    return RGB(color.r, color.g, color.b);
}

static void draw_cell(App *app, HDC dc, int x, int y,
                      const GhosttyRenderStateColors *colors) {
    GhosttyRenderStateRowCells cells = app->cells;
    GhosttyCell raw;
    GhosttyCellWide wide;
    ghostty_render_state_row_cells_get(cells, GHOSTTY_RENDER_STATE_ROW_CELLS_DATA_RAW, &raw);
    ghostty_cell_get(raw, GHOSTTY_CELL_DATA_WIDE, &wide);
    if (wide == GHOSTTY_CELL_WIDE_SPACER_TAIL) return;

    GhosttyStyle style = {0};
    GhosttyColorRgb fg, bg;
    bool selected = false;
    ghostty_render_state_row_cells_get(cells, GHOSTTY_RENDER_STATE_ROW_CELLS_DATA_STYLE, &style);
    ghostty_render_state_row_cells_get(cells, GHOSTTY_RENDER_STATE_ROW_CELLS_DATA_SELECTED, &selected);
    if (ghostty_render_state_row_cells_get(cells, GHOSTTY_RENDER_STATE_ROW_CELLS_DATA_FG_COLOR, &fg)
        != GHOSTTY_SUCCESS) fg = colors->foreground;
    if (ghostty_render_state_row_cells_get(cells, GHOSTTY_RENDER_STATE_ROW_CELLS_DATA_BG_COLOR, &bg)
        != GHOSTTY_SUCCESS) bg = colors->background;
    if (style.flags & GHOSTTY_STYLE_FLAG_INVERSE) {
        GhosttyColorRgb temp = fg;
        fg = bg;
        bg = temp;
    }
    if (style.flags & GHOSTTY_STYLE_FLAG_FAINT) {
        fg.r = (fg.r + bg.r) / 2;
        fg.g = (fg.g + bg.g) / 2;
        fg.b = (fg.b + bg.b) / 2;
    }
    if (selected) {
        fg = (GhosttyColorRgb){255, 255, 255};
        bg = (GhosttyColorRgb){55, 87, 137};
    }

    RECT cell = {x, y, x + app->width * (wide == GHOSTTY_CELL_WIDE_WIDE ? 2 : 1),
                 y + app->height};
    uint8_t utf8[256];
    WCHAR text[256];
    GhosttyBuffer bytes = {.ptr = utf8, .cap = sizeof utf8};
    int len = 0;
    if (!(style.flags & GHOSTTY_STYLE_FLAG_INVISIBLE) &&
        ghostty_render_state_row_cells_get(cells,
            GHOSTTY_RENDER_STATE_ROW_CELLS_DATA_GRAPHEMES_UTF8, &bytes) == GHOSTTY_SUCCESS &&
        bytes.len)
        len = MultiByteToWideChar(CP_UTF8, 0, (char *)utf8, (int)bytes.len, text, ARRAYSIZE(text));

    int font = (style.flags & GHOSTTY_STYLE_FLAG_BOLD ? 1 : 0) |
               (style.flags & GHOSTTY_STYLE_FLAG_ITALIC ? 2 : 0);
    SelectObject(dc, app->fonts[font]);
    SetTextColor(dc, rgb(fg));
    SetBkColor(dc, rgb(bg));
    ExtTextOutW(dc, x, y, ETO_OPAQUE | ETO_CLIPPED, &cell, text, len, NULL);
    if (style.flags & GHOSTTY_STYLE_FLAG_INVISIBLE) return;
    SetDCBrushColor(dc, rgb(fg));
    if (GHOSTTY_STYLE_UNDERLINE(style)) {
        RECT line = {x, cell.bottom - 2, cell.right, cell.bottom - 1};
        FillRect(dc, &line, GetStockObject(DC_BRUSH));
    }
    if (style.flags & GHOSTTY_STYLE_FLAG_STRIKETHROUGH) {
        RECT line = {x, y + app->height / 2, cell.right, y + app->height / 2 + 1};
        FillRect(dc, &line, GetStockObject(DC_BRUSH));
    }
}

static void draw_cursor(App *app, HDC dc) {
    GhosttyRenderStateCursor cursor = GHOSTTY_INIT_SIZED(GhosttyRenderStateCursor);
    ghostty_render_state_get(app->state, GHOSTTY_RENDER_STATE_DATA_CURSOR, &cursor);
    if (!cursor.visible || !cursor.viewport_has_value) return;
    int x = app->padding + cursor.viewport_x * app->width;
    int y = app->padding + cursor.viewport_y * app->height;
    RECT r = {x, y, x + app->width, y + app->height};
    if (GetFocus() != app->window || cursor.visual_style == GHOSTTY_CURSOR_STYLE_BLOCK_HOLLOW) {
        FrameRect(dc, &r, GetStockObject(LTGRAY_BRUSH));
        return;
    }
    if (cursor.visual_style == GHOSTTY_CURSOR_STYLE_BAR) r.right = x + 2;
    if (cursor.visual_style == GHOSTTY_CURSOR_STYLE_UNDERLINE) r.top = r.bottom - 2;
    InvertRect(dc, &r);
}

void paint(App *app, HDC target) {
    RECT rect;
    GetClientRect(app->window, &rect);
    if (!rect.right || !rect.bottom || !app->width) return;

    // The render state owns its snapshot. Unlock before calling GDI so a
    // slow frame never stalls the thread draining the pseudoconsole.
    EnterCriticalSection(&app->lock);
    GhosttyResult result = ghostty_render_state_update(app->state, app->terminal);
    LeaveCriticalSection(&app->lock);
    if (result != GHOSTTY_SUCCESS) return;

    GhosttyRenderStateDirty dirty;
    ghostty_render_state_get(app->state, GHOSTTY_RENDER_STATE_DATA_DIRTY, &dirty);
    bool full = dirty == GHOSTTY_RENDER_STATE_DIRTY_FULL;
    if (app->bitmap_size.cx != rect.right || app->bitmap_size.cy != rect.bottom) {
        HBITMAP bitmap = CreateCompatibleBitmap(target, rect.right, rect.bottom);
        if (!bitmap) return;
        if (app->bitmap) DeleteObject(app->bitmap);
        app->bitmap = bitmap;
        app->bitmap_size = (SIZE){rect.right, rect.bottom};
        full = true;
    }

    HDC dc = CreateCompatibleDC(target);
    HGDIOBJ previous = SelectObject(dc, app->bitmap);
    GhosttyRenderStateColors colors = GHOSTTY_INIT_SIZED(GhosttyRenderStateColors);
    ghostty_render_state_get(app->state, GHOSTTY_RENDER_STATE_DATA_COLORS, &colors);
    if (full) {
        SetDCBrushColor(dc, rgb(colors.background));
        FillRect(dc, &rect, GetStockObject(DC_BRUSH));
    }
    ghostty_render_state_get(app->state, GHOSTTY_RENDER_STATE_DATA_ROW_ITERATOR, &app->rows);
    uint16_t row = 0;
    while (full ? ghostty_render_state_row_iterator_next(app->rows)
                : ghostty_render_state_row_iterator_next_dirty(app->rows, &row)) {
        ghostty_render_state_row_get(app->rows, GHOSTTY_RENDER_STATE_ROW_DATA_CELLS, &app->cells);
        int x = app->padding;
        int y = app->padding + row * app->height;
        while (ghostty_render_state_row_cells_next(app->cells)) {
            draw_cell(app, dc, x, y, &colors);
            x += app->width;
        }
        if (full) row++;
    }
    ghostty_render_state_clean(app->state);
    BitBlt(target, 0, 0, rect.right, rect.bottom, dc, 0, 0, SRCCOPY);
    // The cursor is transient. Never bake it into the cached rows.
    draw_cursor(app, target);
    SelectObject(dc, previous);
    DeleteDC(dc);
}
