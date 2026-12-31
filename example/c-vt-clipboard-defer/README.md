# Example: `ghostty-vt` Deferred Clipboard Replies

Answer clipboard reads and writes after the `clipboard_read` and
`clipboard_write` callbacks return, so asking the person using the terminal
doesn't block the VT stream. The callbacks defer each request with
`ghostty_clipboard_read_defer` and `ghostty_clipboard_write_defer`, and the
answers go out later through `ghostty_terminal_clipboard_read_reply` and
`ghostty_terminal_clipboard_write_reply`.

It covers OSC 52 and Kitty clipboard protocol (OSC 5522) requests, a reply
that remembers a session grant so the next read needs no prompt, copying a
write's contents before deferring it, a denied write, and freeing a request
that is never answered.

This uses a `build.zig` and `Zig` to build the C program so that we
can reuse a lot of our build logic and depend directly on our source
tree, but Ghostty emits a standard C library that can be used with any
C tooling.

## Usage

Run the program:

```shell-session
zig build run
```
