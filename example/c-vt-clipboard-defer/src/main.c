#include <ghostty/vt.h>
#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>

// An embedder that asks the person using the terminal before a program
// may use the clipboard. A real one would show a prompt and answer when
// they respond, while the terminal keeps running. Here the callbacks queue
// each request, and main() plays the person answering later.

#define MAX_PENDING 8
#define MAX_CONTENTS 1024

typedef struct {
  bool is_read;
  GhosttyClipboardReadDeferred read;
  GhosttyClipboardWriteDeferred write;

  // A write's contents are borrowed only for the duration of the
  // callback, so the request keeps its own copy of the text to commit.
  GhosttyClipboardLocation location;
  char contents[MAX_CONTENTS];
  size_t contents_len;
} Pending;

typedef struct {
  Pending pending[MAX_PENDING];
  size_t pending_len;

  // The system clipboard, as far as this example is concerned.
  char clipboard[MAX_CONTENTS];
  size_t clipboard_len;
} App;

void on_write_pty(GhosttyTerminal terminal,
                  void* userdata,
                  const uint8_t* data,
                  size_t len) {
  (void)terminal;
  (void)userdata;
  printf("  to the program (%zu bytes): ", len);
  for (size_t i = 0; i < len; i++) {
    if (data[i] == 0x1B) {
      printf("\\e");
    } else if (data[i] == 0x07) {
      printf("\\a");
    } else {
      putchar(data[i]);
    }
  }
  printf("\n");
}

static void print_name(GhosttyString name) {
  if (name.len == 0) {
    printf("a program");
    return;
  }
  printf("\"");
  fwrite(name.ptr, 1, name.len, stdout);
  printf("\"");
}

//! [clipboard-defer-read]
void on_clipboard_read(GhosttyTerminal terminal,
                       void* userdata,
                       const GhosttyClipboardRead* read) {
  (void)terminal;
  App* app = (App*)userdata;

  // A read the person already allowed, with "remember", needs no prompt:
  // answer it now, as a synchronous embedder would.
  if (read->granted) {
    printf("  ");
    print_name(read->name);
    printf(" reads the clipboard, already allowed\n");
    GhosttyClipboardContent content = {
        .mime = {.ptr = (const uint8_t*)"text/plain", .len = 10},
        .data = {.ptr = (const uint8_t*)app->clipboard,
                 .len = app->clipboard_len},
    };
    GhosttyClipboardReadReply reply =
        GHOSTTY_INIT_SIZED(GhosttyClipboardReadReply);
    reply.result = GHOSTTY_CLIPBOARD_READ_RESULT_SUCCESS;
    reply.contents = &content;
    reply.contents_len = 1;
    read->reply(read, &reply);
    return;
  }

  // Otherwise take the reply out of the callback and ask. Returning sends
  // nothing; the program waits, and the terminal keeps running.
  if (app->pending_len == MAX_PENDING) {
    return;  // Returning without a reply refuses the read.
  }
  Pending* pending = &app->pending[app->pending_len];
  memset(pending, 0, sizeof(*pending));
  pending->is_read = true;
  if (ghostty_clipboard_read_defer(read, &pending->read) != GHOSTTY_SUCCESS) {
    return;
  }
  app->pending_len++;

  printf("  ");
  print_name(read->name);
  printf(" wants to read the clipboard: asking\n");
}
//! [clipboard-defer-read]

//! [clipboard-defer-write]
void on_clipboard_write(GhosttyTerminal terminal,
                        void* userdata,
                        const GhosttyClipboardWrite* write) {
  (void)terminal;
  App* app = (App*)userdata;
  if (app->pending_len == MAX_PENDING) {
    return;  // Returning without a reply denies the write.
  }

  // Copy what we would commit before the callback returns: the request's
  // contents are only valid until then. This example keeps the text.
  Pending* pending = &app->pending[app->pending_len];
  memset(pending, 0, sizeof(*pending));
  pending->location = write->location;
  for (size_t i = 0; i < write->contents_len; i++) {
    const GhosttyClipboardContent* c = &write->contents[i];
    if (c->mime.len == 10 && memcmp(c->mime.ptr, "text/plain", 10) == 0 &&
        c->data.len <= MAX_CONTENTS) {
      memcpy(pending->contents, c->data.ptr, c->data.len);
      pending->contents_len = c->data.len;
      break;
    }
  }

  if (ghostty_clipboard_write_defer(write, &pending->write) !=
      GHOSTTY_SUCCESS) {
    return;
  }
  app->pending_len++;

  printf("  ");
  print_name(write->name);
  printf(" wants to write \"%.*s\" to the clipboard: asking\n",
         (int)pending->contents_len, pending->contents);
}
//! [clipboard-defer-write]

//! [clipboard-defer-answer]
// The person answered the oldest request. Called on the terminal's thread,
// as ghostty_terminal_vt_write() is.
static void answer(GhosttyTerminal terminal,
                   App* app,
                   bool allow,
                   bool remember) {
  if (app->pending_len == 0) {
    return;
  }
  Pending pending = app->pending[0];
  app->pending_len--;
  memmove(&app->pending[0], &app->pending[1],
          app->pending_len * sizeof(app->pending[0]));

  printf("  %s%s\n", allow ? "allowed" : "denied",
         allow && remember ? ", and remember" : "");

  if (pending.is_read) {
    GhosttyClipboardContent content = {
        .mime = {.ptr = (const uint8_t*)"text/plain", .len = 10},
        .data = {.ptr = (const uint8_t*)app->clipboard,
                 .len = app->clipboard_len},
    };
    GhosttyClipboardReadReply reply =
        GHOSTTY_INIT_SIZED(GhosttyClipboardReadReply);
    reply.result = allow ? GHOSTTY_CLIPBOARD_READ_RESULT_SUCCESS
                         : GHOSTTY_CLIPBOARD_READ_RESULT_DENIED;
    reply.contents = allow ? &content : NULL;
    reply.contents_len = allow ? 1 : 0;
    reply.remember = remember;

    // Sends the reply through write_pty and frees the deferred read.
    ghostty_terminal_clipboard_read_reply(terminal, pending.read, &reply);
    return;
  }

  if (allow) {
    memcpy(app->clipboard, pending.contents, pending.contents_len);
    app->clipboard_len = pending.contents_len;
  }
  GhosttyClipboardWriteReply reply =
      GHOSTTY_INIT_SIZED(GhosttyClipboardWriteReply);
  reply.result = allow ? GHOSTTY_CLIPBOARD_WRITE_RESULT_SUCCESS
                       : GHOSTTY_CLIPBOARD_WRITE_RESULT_DENIED;
  reply.remember = remember;

  // For an OSC 5522 write this sends the commit status; an OSC 52 write
  // has none, so nothing is sent. Either way the deferred write is freed.
  ghostty_terminal_clipboard_write_reply(terminal, pending.write, &reply);
}
//! [clipboard-defer-answer]

static void send(GhosttyTerminal terminal, const char* label, const char* seq) {
  printf("%s:\n", label);
  ghostty_terminal_vt_write(terminal, (const uint8_t*)seq, strlen(seq));
}

int main() {
  GhosttyTerminal terminal = NULL;
  if (ghostty_terminal_new(NULL, &terminal, 80, 24) != GHOSTTY_SUCCESS) {
    fprintf(stderr, "Failed to create terminal\n");
    return 1;
  }

  App app = {0};
  const char* initial = "Hello from the clipboard";
  app.clipboard_len = strlen(initial);
  memcpy(app.clipboard, initial, app.clipboard_len);

  ghostty_terminal_set(terminal, GHOSTTY_TERMINAL_OPT_USERDATA, &app);
  ghostty_terminal_set(terminal, GHOSTTY_TERMINAL_OPT_WRITE_PTY,
                       (const void*)on_write_pty);
  ghostty_terminal_set(terminal, GHOSTTY_TERMINAL_OPT_CLIPBOARD_READ,
                       (const void*)on_clipboard_read);
  ghostty_terminal_set(terminal, GHOSTTY_TERMINAL_OPT_CLIPBOARD_WRITE,
                       (const void*)on_clipboard_write);

  // 1. An OSC 52 read. While it waits, the terminal goes on processing
  //    output, and the reply goes out once the person answers.
  send(terminal, "OSC 52 read", "\x1B]52;c;?\x1B\\");
  send(terminal, "More output while the read waits", "still running\r\n");
  printf("The person answers:\n");
  answer(terminal, &app, true, false);

  // 2. A Kitty clipboard protocol (OSC 5522) read with a session password
  //    (pw="secret", name="example"). Allowing it with "remember" grants
  //    the next read with that password, which needs no prompt.
  const char* kitty_read =
      "\x1B]5522;type=read:id=1:pw=c2VjcmV0:name=ZXhhbXBsZQ==;"
      "dGV4dC9wbGFpbg==\x1B\\";
  send(terminal, "OSC 5522 read", kitty_read);
  printf("The person answers:\n");
  answer(terminal, &app, true, true);
  send(terminal, "The same program reads again", kitty_read);

  // 3. An OSC 5522 write: the commit status waits for the person, and the
  //    clipboard only changes if they allow it.
  const char* kitty_write =
      "\x1B]5522;type=write:id=2:name=ZXhhbXBsZQ==\x1B\\"
      "\x1B]5522;type=wdata:mime=dGV4dC9wbGFpbg==;SGVsbG8gZnJvbSBraXR0eQ=="
      "\x1B\\"
      "\x1B]5522;type=wdata\x1B\\";
  send(terminal, "OSC 5522 write", kitty_write);
  printf("The person answers:\n");
  answer(terminal, &app, true, false);
  printf("  clipboard is now \"%.*s\"\n", (int)app.clipboard_len,
         app.clipboard);

  send(terminal, "Another OSC 5522 write", kitty_write);
  printf("The person answers:\n");
  answer(terminal, &app, false, false);

  // 4. An OSC 52 write has no reply to send, but deferring it works the
  //    same, so every write can be handled alike.
  send(terminal, "OSC 52 write", "\x1B]52;c;SGVsbG8gZnJvbSBPU0MgNTI=\x1B\\");
  printf("The person answers:\n");
  answer(terminal, &app, true, false);
  printf("  clipboard is now \"%.*s\"\n", (int)app.clipboard_len,
         app.clipboard);

  // 5. A request still waiting when the terminal closes is freed without
  //    an answer: there is no one left to send it to.
  send(terminal, "OSC 52 read, never answered", "\x1B]52;c;?\x1B\\");
  for (size_t i = 0; i < app.pending_len; i++) {
    if (app.pending[i].is_read) {
      ghostty_clipboard_read_deferred_free(app.pending[i].read);
    } else {
      ghostty_clipboard_write_deferred_free(app.pending[i].write);
    }
  }
  app.pending_len = 0;

  ghostty_terminal_free(terminal);
  return 0;
}
