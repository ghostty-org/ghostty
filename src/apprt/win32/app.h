#pragma once

#define WIN32_LEAN_AND_MEAN
#define UNICODE
#define _UNICODE
#define _WIN32_WINNT 0x0A00
#include <windows.h>
#include <windowsx.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdlib.h>
#include <ghostty/vt.h>

typedef struct Packet Packet;
typedef struct {
    HPCON console;
    HANDLE process, input, output, reader, writer, wake;
    SRWLOCK lock;
    Packet *head, *tail;
    size_t queued;
    bool stopping;
} Pty;

typedef struct {
    HWND window;
    Pty pty;
    // Only the reader and UI threads access the terminal. Never wait for
    // ConPTY or perform synchronous window operations while holding this.
    CRITICAL_SECTION lock;
    GhosttyTerminal terminal;
    GhosttyRenderState state;
    GhosttyRenderStateRowIterator rows;
    GhosttyRenderStateRowCells cells;
    GhosttyKeyEncoder encoder;
    GhosttyKeyEvent key;
    GhosttySelectionGesture gesture;
    COORD grid;
    HFONT fonts[4];
    HBITMAP bitmap;
    SIZE bitmap_size;
    int points, width, height, padding, wheel;
    WCHAR surrogate;
} App;

HRESULT pty_start(App *app, WCHAR *command);
void pty_stop(Pty *pty);
bool pty_write(Pty *pty, const void *bytes, size_t len);

bool set_font(App *app, int points, UINT dpi);
void paint(App *app, HDC target);
void resize_grid(App *app);
bool key_down(App *app, WPARAM vk);
void type_char(App *app, WCHAR unit, bool alt);
void select_text(App *app, UINT message, LPARAM position);
void scroll(App *app, int delta);
void paste(App *app);
