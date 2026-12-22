#include "app.h"

// Keep both directions draining independently. ConPTY can block on output
// while the child is not consuming input (for example during a large paste).
struct Packet {
    Packet *next;
    DWORD len;
    uint8_t bytes[];
};

static DWORD WINAPI read_output(void *context) {
    App *app = context;
    uint8_t bytes[32768];
    DWORD len;
    while (ReadFile(app->pty.output, bytes, sizeof bytes, &len, NULL) && len) {
        EnterCriticalSection(&app->lock);
        ghostty_terminal_vt_write(app->terminal, bytes, len);
        LeaveCriticalSection(&app->lock);
        InvalidateRect(app->window, NULL, FALSE);
    }
    return 0;
}

static DWORD WINAPI write_input(void *context) {
    Pty *pty = context;
    for (;;) {
        AcquireSRWLockExclusive(&pty->lock);
        Packet *p = pty->head;
        bool stop = pty->stopping;
        if (p) {
            pty->queued -= p->len;
            pty->head = p->next;
            if (!p->next) pty->tail = NULL;
        }
        ReleaseSRWLockExclusive(&pty->lock);
        if (stop) {
            free(p);
            return 0;
        }
        if (!p) {
            WaitForSingleObject(pty->wake, INFINITE);
            continue;
        }

        DWORD offset = 0, written;
        while (offset < p->len) {
            if (!WriteFile(pty->input, p->bytes + offset, p->len - offset,
                           &written, NULL) || !written) {
                free(p);
                return 1;
            }
            offset += written;
        }
        free(p);
    }
}

bool pty_write(Pty *pty, const void *bytes, size_t len) {
    if (!len) return true;
    AcquireSRWLockExclusive(&pty->lock);
    Packet *p = NULL;
    if (!pty->stopping && len <= 16 * 1024 * 1024 - pty->queued)
        p = malloc(sizeof *p + len);
    if (p) {
        p->next = NULL;
        p->len = (DWORD)len;
        memcpy(p->bytes, bytes, len);
        if (pty->tail) pty->tail->next = p;
        else pty->head = p;
        pty->tail = p;
        pty->queued += len;
        SetEvent(pty->wake);
    }
    ReleaseSRWLockExclusive(&pty->lock);
    return p != NULL;
}

static HRESULT spawn(Pty *pty, WCHAR *command) {
    SIZE_T size = 0;
    InitializeProcThreadAttributeList(NULL, 1, 0, &size);
    STARTUPINFOEXW info = {0};
    info.StartupInfo.cb = sizeof info;
    info.lpAttributeList = malloc(size);
    if (!info.lpAttributeList) return E_OUTOFMEMORY;
    if (!InitializeProcThreadAttributeList(info.lpAttributeList, 1, 0, &size)) {
        HRESULT error = HRESULT_FROM_WIN32(GetLastError());
        free(info.lpAttributeList);
        return error;
    }

    PROCESS_INFORMATION child;
    HRESULT result = S_OK;
    if (!UpdateProcThreadAttribute(info.lpAttributeList, 0,
            PROC_THREAD_ATTRIBUTE_PSEUDOCONSOLE, pty->console,
            sizeof pty->console, NULL, NULL) ||
        !CreateProcessW(NULL, command, NULL, NULL, FALSE,
            EXTENDED_STARTUPINFO_PRESENT, NULL, NULL, &info.StartupInfo, &child)) {
        result = HRESULT_FROM_WIN32(GetLastError());
    } else {
        CloseHandle(child.hThread);
        pty->process = child.hProcess;
    }
    DeleteProcThreadAttributeList(info.lpAttributeList);
    free(info.lpAttributeList);
    return result;
}

// Always call pty_stop, including after a partially successful start.
HRESULT pty_start(App *app, WCHAR *command) {
    Pty *pty = &app->pty;
    HANDLE in = NULL, out = NULL;
    pty->wake = CreateEventW(NULL, FALSE, FALSE, NULL);
    if (!pty->wake || !CreatePipe(&in, &pty->input, NULL, 0))
        return HRESULT_FROM_WIN32(GetLastError());
    if (!CreatePipe(&pty->output, &out, NULL, 0)) {
        HRESULT error = HRESULT_FROM_WIN32(GetLastError());
        CloseHandle(in);
        return error;
    }

    HRESULT result = CreatePseudoConsole(app->grid, in, out, 0, &pty->console);
    CloseHandle(in);
    CloseHandle(out);
    if (FAILED(result)) return result;

    pty->reader = CreateThread(NULL, 0, read_output, app, 0, NULL);
    if (!pty->reader) return HRESULT_FROM_WIN32(GetLastError());
    pty->writer = CreateThread(NULL, 0, write_input, pty, 0, NULL);
    if (!pty->writer) return HRESULT_FROM_WIN32(GetLastError());
    return spawn(pty, command);
}

void pty_stop(Pty *pty) {
    AcquireSRWLockExclusive(&pty->lock);
    pty->stopping = true;
    ReleaseSRWLockExclusive(&pty->lock);
    if (pty->writer) {
        SetEvent(pty->wake);
        CancelSynchronousIo(pty->writer);
    }
    // Keep the reader alive to drain the final frame during console teardown.
    if (pty->console) ClosePseudoConsole(pty->console);
    if (pty->reader) WaitForSingleObject(pty->reader, INFINITE);
    if (pty->writer) WaitForSingleObject(pty->writer, INFINITE);
    HANDLE handles[] = {pty->reader, pty->writer, pty->input, pty->output,
                        pty->wake, pty->process};
    for (size_t i = 0; i < ARRAYSIZE(handles); i++)
        if (handles[i]) CloseHandle(handles[i]);
    while (pty->head) {
        Packet *p = pty->head;
        pty->head = p->next;
        free(p);
    }
}
