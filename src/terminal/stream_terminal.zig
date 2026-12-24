const std = @import("std");
const Allocator = std.mem.Allocator;
const build_options = @import("terminal_options");
const testing = std.testing;
const apc = @import("apc.zig");
const xt_checksum = @import("xt_checksum.zig");
const clipboard = @import("clipboard.zig");
const csi = @import("csi.zig");
const dcs = @import("dcs.zig");
const device_attributes = @import("device_attributes.zig");
const device_status = @import("device_status.zig");
const stream = @import("stream.zig");
const Action = stream.Action;
const Screen = @import("Screen.zig");
const color = @import("color.zig");
const modes = @import("modes.zig");
const osc = @import("osc.zig");
const osc_color = @import("osc/parsers/color.zig");
const kitty_clipboard = @import("kitty/clipboard.zig");
const kitty_color = @import("kitty/color.zig");
const paste_pkg = @import("paste.zig");
const dnd = @import("dnd.zig");
const kitty_dnd = @import("kitty/dnd.zig");
const lib = @import("lib.zig");
const size_report = @import("size_report.zig");
const simd = @import("../simd/main.zig");
const terminfo = @import("../terminfo/main.zig");
const Terminal = @import("Terminal.zig");

const log = std.log.scoped(.stream_terminal);

/// This is a Stream implementation that processes actions against
/// a Terminal and updates the Terminal state.
pub const Stream = stream.Stream(Handler);

/// A stream handler that updates terminal state. By default, it is
/// readonly in the sense that it only updates terminal state and ignores
/// all other sequences that require a response or otherwise have side
/// effects (e.g. clipboards).
///
/// You can manually set various effects callbacks in the `effects` field
/// to implement certain effects such as bells, titles, clipboard, etc.
pub const Handler = struct {
    /// The terminal state to modify.
    terminal: *Terminal,

    /// True after an error prevented a terminal-owned semantic update.
    ///
    /// When an error happens during terminal processing, streams continue
    /// forward and remain best-effort. A terminal can't really stop in
    /// the middle it must go on. But this is flagged to true to let
    /// consumers know some sort of unhandle-able error state happened
    /// (e.g. an allocation failure).
    ///
    /// Only non-handled outcomes set this. Gracefully handled outcomes
    /// that don't meaningfully negatively impact the terminal state
    /// such as hitting Kitty image limits, failure to write a response,
    /// do not flag this.
    semantic_failure: bool = false,

    /// Callbacks for certain effects that handlers may have. These
    /// may or may not fully replace internal handling of certain effects,
    /// but they allow for the handler to trigger or query external
    /// effects.
    effects: Effects = .readonly,

    /// Whether CSI 21 t may report the terminal title. This is disabled by
    /// default because reporting an attacker-controlled title to the pty can
    /// inject text into the input stream of the foreground process.
    title_report: bool = false,

    /// Whether DECRQCRA may report the checksum of an area of the screen,
    /// and XTCHECKSUM may change how it's calculated. This is disabled by
    /// default because a program can checksum one cell at a time and so
    /// read back everything on the screen, including output from other
    /// programs.
    xt_checksum_report: bool = false,

    /// Collects APC strings (`ESC _ ... ESC \`) as they arrive. Programs
    /// use APC to send commands to the terminal, such as Kitty graphics.
    ///
    /// A command runs only when its APC ends with the string terminator.
    /// If the program cancels the APC with CAN or SUB, or another 8-bit
    /// control byte aborts it, the command is discarded. For example, this
    /// input stores no image because CAN (0x18) cancels it:
    ///
    /// ```
    /// ESC _ G a=t,f=24,s=1,v=1,i=7;AAAA 0x18
    /// ```
    apc_handler: apc.Handler = .{},

    /// The DCS command handler maintains state for DCS queries.
    dcs_handler: dcs.Handler = .{},

    /// The in-flight Kitty clipboard protocol (OSC 5522) write
    /// transaction, if any. Null means no transaction is active.
    /// Heap-allocated since transactions are rare and short-lived.
    kitty_clipboard_write: ?*kitty_clipboard.WriteState = null,

    /// Kitty clipboard protocol (OSC 5522) session password grants,
    /// recorded when a clipboard_read or clipboard_write reply asks to
    /// remember the user's decision.
    kitty_clipboard_grants: kitty_clipboard.Grants = .{},

    /// Maximum total decoded bytes accumulated by one Kitty clipboard
    /// protocol (OSC 5522) write transaction, captured when the
    /// transaction begins. Data beyond the limit fails the transaction
    /// with EFBIG.
    kitty_clipboard_write_max_bytes: usize = kitty_clipboard.max_write_size,

    /// Called for escape sequences this library does not implement, so you
    /// can implement them yourself. See `UnknownSequence` for the kinds of
    /// sequences that are reported.
    ///
    /// Nothing is reported until you also set a byte limit for each kind
    /// you want. The limits default to zero, which turns reporting off:
    ///
    ///   - APC: `apc_handler.unknown_max_bytes`
    ///   - OSC: `Stream.Options.osc_unknown_max_bytes` when creating the
    ///     stream, or `stream.parser.osc_parser.unknown_max_bytes` later.
    ///
    /// This example handles a made-up OSC 7400 and ignores everything
    /// else:
    ///
    /// ```zig
    /// fn onUnknown(handler: *Handler, seq: Handler.UnknownSequence) void {
    ///     const v = switch (seq) {
    ///         .osc => |v| v,
    ///         else => return,
    ///     };
    ///
    ///     // Match the number and its ";" so "74000;" is not included.
    ///     const prefix = "7400;";
    ///     if (v.truncated or !std.mem.startsWith(u8, v.content, prefix)) return;
    ///     handleStatus(handler, v.content[prefix.len..]);
    /// }
    ///
    /// var handler: Handler = .init(&terminal);
    /// handler.unknown_sequence = &onUnknown;
    /// var stream: Stream = .init(.{
    ///     .allocator = alloc,
    ///     .handler = handler,
    ///     .osc_unknown_max_bytes = 4096,
    /// });
    /// ```
    ///
    /// Only complete sequences are reported. A sequence the program
    /// cancels with CAN or SUB, or that another 8-bit control byte
    /// aborts, is discarded without calling this.
    ///
    /// The callback runs while the stream processes input. It may write a
    /// reply to the pty, and the reply stays in order with the terminal's
    /// own replies. It must not feed more input to the same stream.
    unknown_sequence: ?*const fn (*Handler, UnknownSequence) void = null,

    /// The name of the terminfo entry this terminal runs as, reported in
    /// response to an XTGETTCAP query for "TN".
    ///
    /// The memory must remain valid for the lifetime of the handler.
    /// Empty names and names longer than `max_terminfo_name_bytes` are
    /// silently ignored.
    terminfo_name: ?[]const u8 = null,

    /// Maximum byte length accepted for `terminfo_name`.
    pub const max_terminfo_name_bytes = 128;

    pub const Effects = struct {
        /// Called when the terminal needs to write data back to the pty,
        /// e.g. in response to a DECRQM query. The data is only valid
        /// during the lifetime of the call so callers must copy it
        /// if it needs to be stored or used after the call returns.
        write_pty: ?*const fn (*Handler, []const u8) void,

        /// Called when the bell is rung (BEL).
        bell: ?*const fn (*Handler) void,

        /// Called when the running program requests a desktop notification
        /// via OSC 9 or OSC 777. The title and body are borrowed and only
        /// valid for the duration of the callback.
        desktop_notification: ?*const fn (*Handler, Action.ShowDesktopNotification) void,

        /// Called when the running program changes how it takes drops
        /// onto the terminal in a way the embedder may need to act on,
        /// such as registering to accept drops, requesting dropped data,
        /// or concluding a drop. Kitty's OSC 72 is the only drag and drop
        /// protocol today. Native drag events flow the other way, by
        /// calling `kitty.dnd.State` (`handler.terminal.kitty_dnd`)
        /// directly and writing to the pty (see `ptyWriter`); that may be
        /// done from within this callback.
        ///
        /// When null, drops need an embedder to connect them to the OS,
        /// so programs can't register to accept them and fall back to
        /// their behavior without the protocol. With neither this nor
        /// `drag`, OSC 72 is ignored entirely (including queries).
        drop: ?*const fn (*Handler, dnd.DropEvent) void,

        /// Called when the running program changes the drag it offers
        /// out of the terminal in a way the embedder may need to act on,
        /// such as enabling offering drags, asking to start one, or
        /// providing data a drop target wanted. As with `drop`, native
        /// drag events flow the other way through `kitty.dnd.State`.
        ///
        /// When null, drags out of the terminal need an embedder to
        /// connect them to the OS, so programs' drag offers are refused.
        drag: ?*const fn (*Handler, dnd.DragEvent) void,

        /// Called in response to a color scheme DSR query (CSI ? 996 n).
        /// Returns the current color scheme. Return null to silently
        /// ignore the query.
        color_scheme: ?*const fn (*Handler) ?device_status.ColorScheme,

        /// Called in response to a device attributes query (CSI c,
        /// CSI > c, CSI = c). Returns the response to encode and
        /// write back to the pty.
        device_attributes: ?*const fn (*Handler) device_attributes.Attributes,

        /// Called in response to ENQ (0x05). Returns the raw response
        /// bytes to write back to the pty. The returned memory must be
        /// valid for the lifetime of the call.
        enquiry: ?*const fn (*Handler) []const u8,

        /// Called for XTWINOPS size queries (CSI 14/16/18/19 t) and when VT input
        /// enables in-band size reports (mode 2048). Returns the current
        /// terminal geometry used for encoding. Return null to suppress the
        /// XTWINOPS response or mode 2048 report.
        size: ?*const fn (*Handler) ?size_report.Size,

        /// Called when the terminal title changes via escape sequences
        /// (e.g. OSC 0/2). The new title can be queried via
        /// handler.terminal.getTitle().
        title_changed: ?*const fn (*Handler) void,

        /// Called when the terminal pwd changes via escape sequences
        /// (e.g. OSC 7). The new pwd can be queried via
        /// handler.terminal.getPwd().
        pwd_changed: ?*const fn (*Handler) void,

        /// Called when the running program reports progress via OSC 9;4.
        progress_report: ?*const fn (*Handler, osc.Command.ProgressReport) void,

        /// Called when the running program sends a program status report
        /// (OSC 7501). Programs use these to say what they are doing, such
        /// as working, done, or waiting on the user. The report's
        /// text is only valid until this returns, so copy what you keep.
        ///
        /// A full reset (RIS) removes every record. When that happens, the
        /// terminal calls this with a `clear` report without an id, and
        /// then calls `reset`.
        ///
        /// Setting this also makes the terminal answer the support query,
        /// `OSC 7501 ; ?`, through `write_pty`. The reply is
        /// `osc.program_status.query_reply`, which lists the states and
        /// kinds the terminal accepts. While this is null, the query gets
        /// no reply, so a program that asks sees the protocol as
        /// unsupported. Asking is optional, so reports may still arrive.
        /// They are dropped.
        program_status: ?*const fn (*Handler, osc.Command.ProgramStatus.Report) void,

        /// Called when the shell reports a step of a command through
        /// shell integration: a prompt starts, input starts, output
        /// starts, or the command ends. See `SemanticPrompt` for the
        /// steps and an example.
        ///
        /// The terminal has already applied the sequence when this is
        /// called. A sequence the terminal rejects is never reported.
        semantic_prompt: ?*const fn (*Handler, SemanticPrompt) void,

        /// Called after the running program performs a full reset (RIS,
        /// `ESC c`). The terminal has already reset itself, which clears
        /// the screen, scrollback, title, and pwd. `title_changed` and
        /// `pwd_changed` are not called for this, so update anything that
        /// shows them here.
        ///
        /// A full reset also removes the progress report and program
        /// status records, and `progress_report` and `program_status` are
        /// called for that before this is called. A soft reset (DECSTR)
        /// doesn't call this.
        ///
        /// Shells don't report the end of a command that a reset
        /// interrupts, so clear any state you keep for the current
        /// command here.
        reset: ?*const fn (*Handler) void,

        /// Called when the running program asks to resize the window. See
        /// `ResizeWindow` for the kinds of requests. The terminal isn't
        /// resized by this; it's up to the embedder whether to allow the
        /// request, and if so to resize the terminal itself.
        resize_window: ?*const fn (*Handler, ResizeWindow) void,

        /// Called when the running program writes to a clipboard.
        ///
        /// Writes may be answered later: `write.deferReply` returns a
        /// value that the embedder answers with once the write is done
        /// or refused (see `replyClipboardWrite`), and the terminal sends
        /// nothing in the meantime. Only an OSC 5522 write has a reply to
        /// send; for the others it does nothing.
        clipboard_write: ?*const fn (*Handler, clipboard.Write) void,

        /// Called when the running program requests clipboard contents
        /// (OSC 52 with a "?" payload, or a Kitty clipboard (OSC 5522)
        /// read). Answering one lets the program read the user's
        /// clipboard, so the embedder is expected to mediate consent.
        ///
        /// Reads are synchronous: the callback must answer through
        /// `read.reply` before it returns, so an embedder that needs to
        /// ask the user must block (e.g. run a modal prompt) while the
        /// stream waits. Returning without a reply, or replying with any
        /// failure, answers the program with an empty clipboard (OSC 52)
        /// or the matching protocol status (OSC 5522) so it doesn't hang.
        /// If this is null, OSC 52 reads are ignored and OSC 5522 reads
        /// are refused with EPERM.
        ///
        /// Reads may instead be answered later: `read.deferReply` returns
        /// a value that the embedder answers with whenever it has a
        /// reply (see `replyClipboardRead`), and the terminal sends
        /// nothing in the meantime.
        ///
        /// OSC 5522 reads are only served while `kitty_clipboard_read` is
        /// set; otherwise they are refused with EPERM.
        ///
        /// OSC 5522 requests carry the program's MIME list, name, and
        /// password grant state; a reply that sets `remember` records a
        /// session grant so later requests with the same password arrive
        /// with `granted` set. Kitty itself serves a request for only the
        /// targets listing (`list` with no `mimes`) without prompting.
        clipboard_read: ?*const fn (*Handler, clipboard.Read) void,

        /// Serve Kitty clipboard protocol (OSC 5522) reads through
        /// `clipboard_read`, and enable Kitty paste events (mode 5522):
        /// `paste` sends the program an event instead of the text, and
        /// the program's follow-up read arrives at `clipboard_read` with
        /// `granted` set since the user already pasted. See `paste`.
        ///
        /// Clear this to serve OSC 52 reads alone. It does nothing unless
        /// `clipboard_read` is set. OSC 5522 writes go through
        /// `clipboard_write` regardless.
        kitty_clipboard_read: bool = true,

        /// Called in response to an XTVERSION query. Returns the version
        /// string to report (e.g. "ghostty 1.2.3"). The returned memory
        /// must be valid for the lifetime of the call. The maximum length
        /// is 256 bytes; longer strings will be silently ignored.
        xtversion: ?*const fn (*Handler) []const u8,

        /// Called with `true` when the running program asks the terminal
        /// to stop updating the screen, and with `false` when it allows
        /// updates again. The time in between is a "render hold". Programs
        /// use a hold so that the user never sees a half-drawn frame.
        ///
        /// Today the only source of a hold is synchronized output (mode
        /// 2026). The hold begins when VT input sets the mode. It ends
        /// when VT input resets the mode, on a full reset, and on a resize
        /// through `Handler.resize`. The calls always come in pairs:
        /// setting the mode during a hold does nothing, and neither does
        /// resetting it when there is no hold. Writing `terminal.modes`
        /// directly never calls this.
        ///
        /// When a hold begins, nothing after the sequence that began it
        /// has been processed yet, so the terminal contains exactly the
        /// frame the program wants left on screen. A renderer can capture
        /// that frame from within this callback (e.g. `RenderState.update`)
        /// and then skip updates until the hold ends. Checking the mode
        /// before each draw instead can't do this. It leaves whatever was
        /// drawn last on screen, and it loses a finished frame entirely
        /// when one hold ends and the next begins between two draws.
        ///
        /// The terminal has no clock so it never ends a hold on its own.
        /// The caller must use a timeout so that a program that never
        /// releases its hold can't freeze the screen.
        render_hold: ?*const fn (*Handler, bool) void,

        /// No effects means that the stream effectively becomes readonly
        /// that only affects pure terminal state and ignores all side
        /// effects beyond that.
        pub const readonly: Effects = .{
            .bell = null,
            .clipboard_read = null,
            .clipboard_write = null,
            .color_scheme = null,
            .desktop_notification = null,
            .device_attributes = null,
            .drop = null,
            .drag = null,
            .enquiry = null,
            .progress_report = null,
            .program_status = null,
            .reset = null,
            .semantic_prompt = null,
            .resize_window = null,
            .size = null,
            .render_hold = null,
            .title_changed = null,
            .pwd_changed = null,
            .write_pty = null,
            .xtversion = null,
        };
    };

    /// A sequence this library does not implement, passed to the
    /// `unknown_sequence` callback. The data is only valid until the
    /// callback returns. Copy it if you need it later.
    ///
    /// More kinds of sequences may be added later, so switch on this with
    /// an `else` branch that ignores kinds you don't handle.
    pub const UnknownSequence = union(enum) {
        /// An APC sequence (`ESC _`) whose identifier is not implemented.
        apc: String,

        /// An OSC sequence (`ESC ]`) whose number is not implemented.
        osc: Osc,

        /// Content between a string sequence's introducer and terminator.
        pub const String = struct {
            content: []const u8,
            truncated: bool,
        };

        /// An OSC sequence whose number is not implemented.
        pub const Osc = osc.Command.Unknown;
    };

    /// A request from the running program to resize the window, passed to
    /// the `resize_window` effect.
    ///
    /// More kinds of requests may be added later.
    pub const ResizeWindow = union(enum) {
        /// Resize the window's text area to a size in rows and columns
        /// (CSI 8 ; rows ; columns t or DECCOLM). A zero means the
        /// program asked to keep that dimension.
        grid: Grid,

        pub const Grid = Action.ResizeWindow;
    };

    /// A shell integration event, passed to the `semantic_prompt` effect.
    ///
    /// Many shells tell the terminal where each prompt, command, and
    /// command output begins. Each command goes through four steps, and
    /// the effect is called once for each step the shell reports:
    ///
    ///   1. `prompt_start`: the shell starts drawing a prompt.
    ///   2. `input_start`: the prompt is drawn and the user can type.
    ///   3. `output_start`: the user submitted the command and it runs.
    ///   4. `command_end`: the command finished.
    ///
    /// Then the shell draws the next prompt and the steps start over.
    ///
    /// Shells differ in what they report. Many don't send the command
    /// line or the exit code, and some skip steps, so handle each event
    /// on its own instead of expecting a strict order. A shell may also
    /// start the same prompt more than once, for example when it redraws
    /// the prompt after a resize, so treat a repeated `prompt_start` as
    /// harmless.
    ///
    /// The event describes what happened, not how the shell said it.
    /// Today events come from OSC 133. More shell integration protocols
    /// may report through this same type later.
    ///
    /// The strings are only valid until the callback returns. Copy them
    /// if you need them later.
    ///
    /// This example logs each command's result:
    ///
    /// ```zig
    /// fn onSemanticPrompt(handler: *Handler, event: Handler.SemanticPrompt) void {
    ///     _ = handler;
    ///     switch (event.kind) {
    ///         .command_end => if (event.exit_code) |code| {
    ///             log.info("command exited with {}", .{code});
    ///         } else {
    ///             log.info("command finished", .{});
    ///         },
    ///         else => {},
    ///     }
    /// }
    ///
    /// var handler: Handler = .init(&terminal);
    /// handler.effects.semantic_prompt = &onSemanticPrompt;
    /// ```
    pub const SemanticPrompt = struct {
        /// Which step of the command this event reports.
        kind: Kind,

        /// Which prompt is starting, for `prompt_start`. Always
        /// `primary` for other kinds.
        prompt_kind: PromptKind = .primary,

        /// The command's exit code, for `command_end` when the shell
        /// reported one. Null otherwise.
        exit_code: ?i32 = null,

        /// The command line about to run, for `output_start`. The shell
        /// sends it encoded, and this is the decoded text. Empty if the
        /// shell didn't send one or it couldn't be decoded.
        command: []const u8 = "",

        /// A description of what went wrong, for `command_end` when the
        /// shell sent one. Empty otherwise. Few shells send this, and the
        /// exit code is the usual way to tell whether a command failed.
        err: []const u8 = "",

        /// C: GhosttySemanticPromptKind
        pub const Kind = lib.Enum(lib.target, &.{
            // Never reported. This exists so that a zeroed C value is not
            // mistaken for a real event.
            "invalid",

            // The shell started drawing a prompt.
            "prompt_start",

            // The prompt is drawn and the user can start typing.
            "input_start",

            // The user submitted the command and it started running.
            "output_start",

            // The command finished running.
            "command_end",
        });

        /// C: GhosttySemanticPromptPromptKind
        pub const PromptKind = lib.Enum(lib.target, &.{
            // The main prompt shown before each command. This is used
            // when the shell doesn't say which prompt it is drawing.
            "primary",

            // A prompt drawn at the right edge of the line.
            "right",

            // A prompt at the start of an extra line of a command that
            // spans several lines.
            "continuation",

            // Another prompt for an extra line of input, such as bash's
            // PS2. Shells differ in whether they report extra lines as
            // continuation or secondary prompts, so most callers should
            // treat the two the same.
            "secondary",
        });
    };

    pub fn init(terminal: *Terminal) Handler {
        return .{
            .terminal = terminal,
        };
    }

    pub fn deinit(self: *Handler) void {
        self.kittyClipboardAbort();
        self.kitty_clipboard_grants.deinit(self.terminal.gpa());
        self.apc_handler.deinit();
        self.dcs_handler.deinit();
    }

    /// Resize the terminal and apply any side effects (if supported)
    /// as a result of that.
    ///
    /// This is different than a direct `Terminal.resize` operation
    /// because it also handles the side effects like mode 2048 in-band
    /// size reports if write_pty is set.
    pub fn resize(self: *Handler, value: Terminal.Resize) !void {
        // Resize always turns off synchronized output, ending its hold.
        const sync = self.terminal.modes.get(.synchronized_output);
        try self.terminal.resize(self.terminal.gpa(), value);
        if (sync) self.renderHold(false);

        // Mode 2048 reports require complete, current cell pixel geometry.
        const cell_size = value.cell_size_px orelse return;

        // If we have no in-band size reports enabled then do nothing.
        if (!self.terminal.modes.get(.in_band_size_reports)) return;

        // If we have no write_pty effect, do nothing.
        const write_pty = self.effects.write_pty orelse return;

        // The maximum mode-2048 response is covered by size_report's maximum
        // value test. Reserve the final byte for the callback's sentinel.
        var buf: [128]u8 = undefined;
        var writer: std.Io.Writer = .fixed(buf[0 .. buf.len - 1]);
        size_report.encode(&writer, .mode_2048, .{
            .rows = value.rows,
            .columns = value.cols,
            .cell_width = cell_size.width,
            .cell_height = cell_size.height,
        }) catch unreachable;
        buf[writer.end] = 0;
        write_pty(self, buf[0..writer.end :0]);
    }

    /// A paste request; see `paste`.
    pub const Paste = paste_pkg.Request;

    pub const PasteError = Allocator.Error || std.Io.RandomSecureError || error{
        /// The data could inject commands and allow_unsafe was false.
        /// Nothing was written.
        UnsafePaste,

        /// The contents reader failed. Nothing was written.
        ReadFailed,

        /// No write_pty effect is set, so nothing can be written.
        NoWritePty,
    };

    /// The size of the chunks a paste streams to write_pty in.
    pub const paste_chunk_size = 4096;

    /// Paste into the terminal, applying the terminal's current state
    /// as necessary to owner mode 5522, bracketed paste, unsafe paste, etc.
    /// Returns true if anything was written to the pty.
    ///
    /// The output streams to write_pty in chunks of `paste_chunk_size`.
    /// The contents are read at most once and only the pasted text
    /// representation is ever read, buffered whole while it is checked
    /// and encoded; see `terminal.paste`.
    pub fn paste(self: *Handler, req: Paste) PasteError!bool {
        if (self.effects.write_pty == null) return error.NoWritePty;

        var buf: [paste_chunk_size]u8 = undefined;
        var pty: PtyWriter = .init(self, &buf);
        // Delivered on error too: a partial paste has its frame closed
        // and the program must see that.
        defer pty.writer.flush() catch unreachable;

        return paste_pkg.paste(.{
            .terminal = self.terminal,
            .alloc = self.terminal.gpa(),
            // Paste events need the program's follow-up Kitty
            // clipboard read served.
            .kitty_clipboard = if (self.kittyClipboardReadEnabled()) .{
                .grants = &self.kitty_clipboard_grants,
                .io = self.terminal.io(),
            } else null,
            .writer = &pty.writer,
        }, req) catch |err| switch (err) {
            // The pty writer never fails.
            error.WriteFailed => unreachable,
            error.ReadFailed,
            error.OutOfMemory,
            error.UnsafePaste,
            error.EntropyUnavailable,
            error.Canceled,
            => |e| e,
        };
    }

    /// A writer to the pty for responding to the program outside of
    /// processing its output, e.g. reporting native drag and drop
    /// activity with `kitty.dnd.State`. Use it in place (it must not be
    /// copied after use begins) and flush it when done.
    pub fn ptyWriter(self: *Handler, buffer: []u8) PtyWriter {
        return .init(self, buffer);
    }

    pub fn vt(
        self: *Handler,
        comptime action: Action.Tag,
        value: Action.Value(action),
    ) void {
        self.vtFallible(action, value) catch |err| self.vtFailed(action, err);
    }

    /// The stream's hook for runs it knows are printable ASCII.
    pub fn vtPrintAscii(self: *Handler, bytes: []const u8) void {
        self.terminal.printSliceAscii(bytes) catch |err| self.vtFailed(.print_slice, err);
    }

    /// This is noinline to keep failure handling and logging out of the
    /// hot VT action path.
    noinline fn vtFailed(self: *Handler, action: Action.Tag, err: anyerror) void {
        @branchHint(.cold);
        self.semantic_failure = true;
        log.warn("error handling VT action action={} err={}", .{ action, err });
    }

    fn unknownSequence(self: *Handler, value: UnknownSequence) void {
        const func = self.unknown_sequence orelse return;
        func(self, value);
    }

    inline fn vtFallible(
        self: *Handler,
        comptime action: Action.Tag,
        value: Action.Value(action),
    ) !void {
        switch (action) {
            .print => try self.terminal.print(value.cp),
            .print_slice => try self.terminal.printSlice(value.cps),
            .print_repeat => try self.terminal.printRepeat(value),
            .backspace => self.terminal.backspace(),
            .carriage_return => self.terminal.carriageReturn(),
            .linefeed => try self.terminal.linefeed(),
            .index => try self.terminal.index(),
            .next_line => {
                try self.terminal.index();
                self.terminal.carriageReturn();
            },
            .reverse_index => self.terminal.reverseIndex(),
            .back_index => self.terminal.backIndex(),
            .forward_index => self.terminal.forwardIndex(),
            .cursor_up => self.terminal.cursorUp(value.value),
            .cursor_down => self.terminal.cursorDown(value.value),
            .cursor_left => self.terminal.cursorLeft(value.value),
            .cursor_right => self.terminal.cursorRight(value.value),
            .cursor_pos => self.terminal.setCursorPos(value.row, value.col),
            .cursor_col => self.terminal.setCursorCol(value.value),
            .cursor_row => self.terminal.setCursorRow(value.value),
            .cursor_col_relative => self.terminal.cursorColRelative(value.value),
            .cursor_row_relative => self.terminal.cursorRowRelative(value.value),
            .cursor_style => self.terminal.setCursorStyle(value),
            .erase_display_below => self.terminal.eraseDisplay(.below, value),
            .erase_display_above => self.terminal.eraseDisplay(.above, value),
            .erase_display_complete => self.terminal.eraseDisplay(.complete, value),
            .erase_display_scrollback => self.terminal.eraseDisplay(.scrollback, value),
            .erase_display_scroll_complete => self.terminal.eraseDisplay(.scroll_complete, value),
            .erase_line_right => self.terminal.eraseLine(.right, value),
            .erase_line_left => self.terminal.eraseLine(.left, value),
            .erase_line_complete => self.terminal.eraseLine(.complete, value),
            .erase_line_right_unless_pending_wrap => self.terminal.eraseLine(.right_unless_pending_wrap, value),
            .delete_chars => self.terminal.deleteChars(value),
            .erase_chars => self.terminal.eraseChars(value),
            .insert_lines => self.terminal.insertLines(value),
            .insert_blanks => self.terminal.insertBlanks(value),
            .insert_columns => self.terminal.insertColumns(value),
            .delete_columns => self.terminal.deleteColumns(value),
            .delete_lines => self.terminal.deleteLines(value),
            .scroll_up => try self.terminal.scrollUp(value),
            .scroll_down => self.terminal.scrollDown(value),
            .horizontal_tab => self.horizontalTab(value),
            .horizontal_tab_back => self.horizontalTabBack(value),
            .tab_clear_current => self.terminal.tabClear(.current),
            .tab_clear_all => self.terminal.tabClear(.all),
            .tab_set => self.terminal.tabSet(),
            .tab_reset => self.terminal.tabReset(),
            .set_mode => try self.setMode(value.mode, true),
            .reset_mode => try self.setMode(value.mode, false),
            .save_mode => self.terminal.modes.save(value.mode),
            .restore_mode => {
                const prev = self.terminal.modes.get(value.mode);
                const v = self.terminal.modes.restore(value.mode);

                // Restore writes the value directly. Put the old value
                // back for synchronized output so that setMode can see
                // the change and report the render hold.
                if (value.mode == .synchronized_output) {
                    self.terminal.modes.set(value.mode, prev);
                }

                try self.setMode(value.mode, v);
            },
            .top_and_bottom_margin => self.terminal.setTopAndBottomMargin(value.top_left, value.bottom_right),
            .left_and_right_margin => self.terminal.setLeftAndRightMargin(value.top_left, value.bottom_right),
            .left_and_right_margin_ambiguous => {
                if (self.terminal.modes.get(.enable_left_and_right_margin)) {
                    self.terminal.setLeftAndRightMargin(0, 0);
                } else {
                    self.terminal.saveCursor();
                }
            },
            .save_cursor => self.terminal.saveCursor(),
            .restore_cursor => self.terminal.restoreCursor(),
            .invoke_charset => self.terminal.invokeCharset(value.bank, value.charset, value.locking),
            .configure_charset => self.terminal.configureCharset(value.slot, value.charset),
            .set_attributes => try self.terminal.setAttributes(value.parser()),
            .protected_mode_off => self.terminal.setProtectedMode(.off),
            .protected_mode_iso => self.terminal.setProtectedMode(.iso),
            .protected_mode_dec => self.terminal.setProtectedMode(.dec),
            .mouse_shift_capture => self.terminal.flags.mouse_shift_capture = if (value) .true else .false,
            .xt_checksum_extension => if (self.xt_checksum_report) {
                self.terminal.flags.xt_checksum = value.flags;
            },
            .kitty_keyboard_push => self.terminal.screens.active.kitty_keyboard.push(value.flags),
            .kitty_keyboard_pop => self.terminal.screens.active.kitty_keyboard.pop(@intCast(value)),
            .kitty_keyboard_set => self.terminal.screens.active.kitty_keyboard.set(.set, value.flags),
            .kitty_keyboard_set_or => self.terminal.screens.active.kitty_keyboard.set(.@"or", value.flags),
            .kitty_keyboard_set_not => self.terminal.screens.active.kitty_keyboard.set(.not, value.flags),
            .modify_key_format => {
                self.terminal.flags.modify_other_keys_2 = false;
                switch (value) {
                    .other_keys_numeric => self.terminal.flags.modify_other_keys_2 = true,
                    else => {},
                }
            },
            .active_status_display => self.terminal.status_display = value,
            .decaln => try self.terminal.decaln(),
            .soft_reset => self.terminal.softReset(),
            .full_reset => {
                // A reset turns off synchronized output, ending its hold.
                const sync = self.terminal.modes.get(.synchronized_output);
                const was_132 = self.terminal.modes.get(.enable_mode_3) and
                    self.terminal.modes.get(.@"132_column");
                self.terminal.fullReset();
                if (sync) self.renderHold(false);

                // xterm goes back to 80 columns if DECCOLM had set 132.
                if (was_132) self.resizeWindow(.{ .rows = 0, .columns = 80 });

                // Full reset clears grants
                self.kitty_clipboard_grants.deinit(self.terminal.gpa());
                self.kitty_clipboard_grants = .{};

                // Clear the progress bar and program status records
                self.progressReport(.{ .state = .remove });
                self.programStatusReport(.{ .state = .clear });

                if (self.effects.reset) |func| func(self);
            },
            .start_hyperlink => try self.terminal.screens.active.startHyperlink(value.uri, value.id),
            .end_hyperlink => self.terminal.screens.active.endHyperlink(),
            .semantic_prompt => try self.semanticPrompt(value),
            .mouse_shape => self.terminal.mouse_shape = value,
            .mouse_shape_reset => self.terminal.mouse_shape = .text,
            .color_operation => self.colorOperation(
                &value.requests,
                value.terminator,
            ) catch |err| log.warn("error reporting OSC color err={}", .{err}),
            .kitty_color_report => self.kittyColorOperation(value) catch |err| {
                log.warn("error reporting Kitty colors err={}", .{err});
            },
            .kitty_clipboard => self.kittyClipboard(value) catch |err| {
                // Clipboard operations are external effects, not terminal
                // state; a failed transaction was already answered.
                log.warn("error handling kitty clipboard err={}", .{err});
            },

            // APC
            .apc_start => self.apc_handler.start(),
            .apc_put => self.apc_handler.feed(self.terminal.gpa(), value),
            .apc_put_slice => self.apc_handler.feedSlice(self.terminal.gpa(), value.bytes),
            .apc_end => self.apcEnd(value.terminated),

            // Unrecognized OSC. The OSC parser already dropped aborted
            // sequences, so everything that reaches here is reported.
            .osc_unknown => self.unknownSequence(.{ .osc = value }),

            // Effect-based handlers
            .bell => self.bell(),
            .show_desktop_notification => self.desktopNotification(value),
            .device_attributes => self.reportDeviceAttributes(value),
            .device_status => self.deviceStatus(value),
            .enquiry => self.reportEnquiry(),
            .kitty_keyboard_query => self.queryKittyKeyboard(),
            .modify_key_query => self.queryModifyOtherKeys(),
            .request_mode => self.requestMode(value.mode),
            .request_mode_unknown => self.requestModeUnknown(value.mode, value.ansi),
            .size_report => self.reportSize(value),
            .window_title => try self.windowTitle(value.title),
            .report_pwd => try self.reportPwd(value.url),
            .progress_report => self.progressReport(value),
            .program_status => self.programStatus(value),
            .resize_window => self.resizeWindow(value),
            .xtversion => self.reportXtversion(),
            .request_xt_checksum => self.reportXtChecksum(value),
            .clipboard_contents => self.clipboardContents(
                value.kind,
                value.data,
                value.terminator,
            ) catch |err| {
                // Clipboard operations are external effects, not terminal state.
                log.warn("error handling clipboard operation err={}", .{err});
            },
            .kitty_dnd => self.kittyDnd(value) catch |err| {
                // Drag and drop is a self-contained subsystem: an OOM
                // updating its state or a failure writing a response
                // degrades it without corrupting terminal state, so we log.
                log.warn("error handling kitty dnd err={}", .{err});
            },

            .dcs_hook => try self.dcsHook(value),
            .dcs_put => try self.dcsPut(value),
            .dcs_unhook => try self.dcsUnhook(),

            // Have no terminal-modifying effect
            .title_push,
            .title_pop,
            => {},
        }
    }

    inline fn writePty(self: *Handler, data: []const u8) void {
        const func = self.effects.write_pty orelse return;
        func(self, data);
    }

    fn dcsHook(self: *Handler, value: Action.Value(.dcs_hook)) !void {
        var cmd = self.dcs_handler.hook(
            self.terminal.gpa(),
            value,
        ) orelse return;
        defer cmd.deinit();
        try self.dcsCommand(&cmd);
    }

    fn dcsPut(self: *Handler, value: u8) !void {
        var cmd = self.dcs_handler.put(value) orelse return;
        defer cmd.deinit();
        try self.dcsCommand(&cmd);
    }

    fn dcsUnhook(self: *Handler) !void {
        var cmd = self.dcs_handler.unhook() orelse return;
        defer cmd.deinit();
        try self.dcsCommand(&cmd);
    }

    fn dcsCommand(self: *Handler, cmd: *dcs.Command) !void {
        switch (cmd.*) {
            .decrqss => |request| {
                var response: [
                    dcs.Command.DECRQSS.max_response_bytes + 1
                ]u8 = undefined;
                const encoded = try request.encode(
                    self.terminal,
                    response[0 .. response.len - 1],
                );
                response[encoded.len] = 0;
                self.writePty(response[0..encoded.len :0]);
            },

            .xtgettcap => |*gettcap| {
                if (self.effects.write_pty == null) return;
                const map = comptime terminfo.ghostty.xtgettcapMap();
                while (gettcap.next()) |key| {
                    if (std.mem.eql(u8, key, encoded_tn_key)) {
                        self.writeTerminfoName();
                        continue;
                    }
                    self.writePty(map.get(key) orelse continue);
                }
            },

            .tmux => {},
        }
    }

    // Hex-encoded "TN", the XTGETTCAP key naming the terminfo entry.
    // The static map also carries this key with Ghostty's own name, so
    // it is intercepted before the lookup: an embedder that never
    // configured a name must not be reported as Ghostty's entry.
    const encoded_tn_key = &std.fmt.bytesToHex("TN", .upper);

    /// Answer an XTGETTCAP "TN" query from the configured terminfo name.
    /// Unset, empty, or over-long names leave the query unanswered.
    fn writeTerminfoName(self: *Handler) void {
        const name = self.terminfo_name orelse return;
        if (name.len == 0 or name.len > max_terminfo_name_bytes) return;

        // Fixed upper bound for an encoded "TN" reply calculated
        // at comptime from our max terminfo size.
        const max_tn_response_bytes =
            comptime "\x1bP1+r".len + encoded_tn_key.len + "=".len +
            (max_terminfo_name_bytes * 2) + "\x1b\\".len +
            1; // null terminator

        // Values are hex-encoded uppercase, matching the static map. The
        // buffer fits any name allowed above, so the print cannot fail.
        var buf: [max_tn_response_bytes]u8 = undefined;
        self.writePty(std.mem.printSentinel(
            &buf,
            "\x1bP1+r" ++ encoded_tn_key ++ "={X}\x1b\\",
            .{name},
            0,
        ) catch unreachable);
    }

    fn bell(self: *Handler) void {
        const func = self.effects.bell orelse return;
        func(self);
    }

    fn desktopNotification(
        self: *Handler,
        notification: Action.ShowDesktopNotification,
    ) void {
        const func = self.effects.desktop_notification orelse return;
        func(self, notification);
    }

    fn semanticPrompt(self: *Handler, cmd: osc.Command.SemanticPrompt) !void {
        try self.terminal.semanticPrompt(cmd);
        const func = self.effects.semantic_prompt orelse return;
        switch (cmd.action) {
            .fresh_line => {},

            // A and N accept the same k= option as P, and the terminal
            // applies it, so report it for all three.
            .fresh_line_new_prompt,
            .new_command,
            .prompt_start,
            => func(self, .{
                .kind = .prompt_start,
                .prompt_kind = if (cmd.readOption(.prompt_kind)) |v| switch (v) {
                    .initial => .primary,
                    .right => .right,
                    .continuation => .continuation,
                    .secondary => .secondary,
                } else .primary,
            }),

            .end_prompt_start_input,
            .end_prompt_start_input_terminate_eol,
            => func(self, .{ .kind = .input_start }),

            .end_input_start_output => {
                // Decoding never makes the command line longer, so a
                // buffer the size of the raw options always fits it. If
                // the buffer can't be allocated or the command line
                // can't be decoded, we still report the step with an
                // empty command.
                const alloc = self.terminal.gpa();
                const buf = alloc.alloc(u8, cmd.options_unvalidated.len) catch |err| {
                    log.warn("error allocating semantic prompt command line err={}", .{err});
                    func(self, .{ .kind = .output_start });
                    return;
                };
                defer alloc.free(buf);
                var writer: std.Io.Writer = .fixed(buf);
                const command: []const u8 = if (cmd.writeCommandLine(&writer))
                    writer.buffered()
                else |_|
                    "";
                func(self, .{ .kind = .output_start, .command = command });
            },

            .end_command => func(self, .{
                .kind = .command_end,
                .exit_code = cmd.readOption(.exit_code),
                .err = cmd.readOption(.err) orelse "",
            }),
        }
    }

    fn progressReport(self: *Handler, report: osc.Command.ProgressReport) void {
        const func = self.effects.progress_report orelse return;
        func(self, report);
    }

    fn programStatus(self: *Handler, cmd: osc.Command.ProgramStatus) void {
        switch (cmd) {
            .report => |report| self.programStatusReport(report),

            // Only claim support when something handles the reports. The
            // reply is always the same fixed bytes: `?` and the lists of
            // states and kinds we accept. The specification never allows
            // sending report contents back to the program.
            .query => |terminator| if (self.effects.program_status != null) {
                switch (terminator) {
                    inline else => |t| self.writePty(
                        "\x1b]7501;" ++
                            osc.program_status.query_reply ++
                            comptime t.string(),
                    ),
                }
            },
        }
    }

    fn programStatusReport(
        self: *Handler,
        report: osc.Command.ProgramStatus.Report,
    ) void {
        const func = self.effects.program_status orelse return;
        func(self, report);
    }

    fn resizeWindow(self: *Handler, size: Action.ResizeWindow) void {
        const func = self.effects.resize_window orelse return;
        func(self, .{ .grid = size });
    }

    fn clipboardContents(
        self: *Handler,
        kind: u8,
        data: []const u8,
        terminator: osc.Terminator,
    ) !void {
        const location: clipboard.Location = switch (kind) {
            's' => .selection,
            'p' => .primary,
            else => .standard,
        };

        // OSC 52 uses a "?" payload to request the clipboard contents.
        if (data.len == 1 and data[0] == '?') {
            self.clipboardRead(location, terminator);
            return;
        }

        const func = self.effects.clipboard_write orelse return;

        // OSC 52 uses an empty payload to clear the selected clipboard.
        if (data.len == 0) {
            func(self, .{
                .location = location,
                .contents = &.{},
                .name = "",
                .granted = false,
                .can_remember = false,
                .reply_ctx = self,
                .reply_fn = &ignoreWriteReply,
                .defer_fn = &deferNoWriteReply,
            });
            return;
        }

        // Decode the base64 payload with the SIMD decoder (the same one
        // used for Kitty clipboard payloads) rather than the scalar std
        // implementation; clipboard payloads can be megabytes. The
        // Kitty clipboard spec governs OSC 52 base64 handling too: a
        // request with characters outside the base64 alphabet is
        // discarded entirely (never partially decoded), while a
        // missing-padding tail is tolerated since OSC 52 has no way
        // to report errors to the client.
        const alloc = self.terminal.gpa();
        const buf = try alloc.alloc(u8, simd.base64.maxLen(data));
        defer alloc.free(buf);
        const decoded = simd.base64.decodeStrict(data, buf, .optional) catch {
            log.warn("OSC 52 clipboard write is not valid base64, ignoring", .{});
            return;
        };

        const contents = [_]clipboard.Content{.{
            .mime = "text/plain",
            .data = decoded,
        }};
        func(self, .{
            .location = location,
            .contents = &contents,
            .name = "",
            .granted = false,
            .can_remember = false,
            .reply_ctx = self,
            .reply_fn = &ignoreWriteReply,
            .defer_fn = &deferNoWriteReply,
        });
    }

    /// Reply target for clipboard writes on protocols without a write
    /// acknowledgement (OSC 52, OSC 1337 Copy): the reply is accepted
    /// and discarded.
    fn ignoreWriteReply(_: *anyopaque, _: clipboard.Write.Result) void {}

    /// Deferral for the same writes: a reply that writes nothing, so an
    /// embedder can treat every write alike.
    fn deferNoWriteReply(_: *anyopaque) ?clipboard.Write.Deferred {
        return .none;
    }

    fn clipboardRead(
        self: *Handler,
        location: clipboard.Location,
        terminator: osc.Terminator,
    ) void {
        const func = self.effects.clipboard_read orelse return;

        var state: ClipboardReadState = .{
            .handler = self,
            .req = .{ .location = location, .terminator = terminator },
        };
        func(self, .{
            .location = location,
            .mimes = &.{"text/plain"},
            .list = false,
            .name = "",
            .granted = false,
            .can_remember = false,
            .reply_ctx = &state,
            .reply_fn = &ClipboardReadState.reply,
            .defer_fn = &ClipboardReadState.deferReply,
        });

        // The program is waiting on us, so a callback that returned
        // without a (successful) reply, and didn't defer it, gets an
        // empty clipboard rather than silence.
        if (!state.replied) self.osc52ReplyRead(&state.req, .{ .success = .{} }) catch |err| {
            log.warn("error replying to clipboard read err={}", .{err});
        };
    }

    /// Reply state for one OSC 52 clipboard read. This lives on the
    /// clipboardRead stack frame, so it is only valid during the callback.
    /// A deferred reply leaves with a copy of `req` instead.
    const ClipboardReadState = struct {
        handler: *Handler,
        req: clipboard.Read.Deferred.Osc52,
        replied: bool = false,

        fn reply(ctx: *anyopaque, result: clipboard.Read.Result) void {
            const self: *ClipboardReadState = @ptrCast(@alignCast(ctx));
            if (self.replied) {
                log.warn("clipboard read replied more than once, ignoring", .{});
                return;
            }

            self.handler.osc52ReplyRead(&self.req, result) catch |err| {
                // Leave replied unset so clipboardRead falls back to the
                // empty reply.
                log.warn("error replying to clipboard read err={}", .{err});
                return;
            };
            self.replied = true;
        }

        fn deferReply(ctx: *anyopaque) ?clipboard.Read.Deferred {
            const self: *ClipboardReadState = @ptrCast(@alignCast(ctx));
            if (self.replied) return null;
            self.replied = true;
            return .{ .osc52 = self.req };
        }
    };

    /// Answer an OSC 52 read with `result` through `write_pty`.
    fn osc52ReplyRead(
        self: *Handler,
        req: *const clipboard.Read.Deferred.Osc52,
        result: clipboard.Read.Result,
    ) error{WriteFailed}!void {
        // The reply is base64 text, which fits on the stack unless the
        // clipboard is large.
        var stack_buf: [256]u8 = undefined;
        var stack: std.heap.BufferFirstAllocator = .init(&stack_buf, self.terminal.gpa());
        var aw: std.Io.Writer.Allocating = .init(stack.allocator());
        defer aw.deinit();
        try req.reply(&aw.writer, result);
        self.writePty(aw.written());
    }

    /// Handle one Kitty clipboard protocol (OSC 5522) packet.
    fn kittyClipboard(
        self: *Handler,
        v: Action.Value(.kitty_clipboard),
    ) error{OutOfMemory}!void {
        // Decode and validate the metadata.
        var arena: std.heap.ArenaAllocator = .init(self.terminal.gpa());
        defer arena.deinit();
        const meta = (kitty_clipboard.Metadata.parse(
            arena.allocator(),
            v.metadata,
        ) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.InvalidValue => {
                const state = self.kitty_clipboard_write orelse return;
                switch (kitty_clipboard.Metadata.operation(v.metadata) orelse return) {
                    .wdata, .walias => self.kittyClipboardFinish(
                        state,
                        .EINVAL,
                        v.terminator,
                    ),
                    .read, .write => {},
                }
                return;
            },
        }) orelse return;

        const payload = v.payload orelse "";
        switch (meta.op) {
            .read => try self.kittyClipboardRead(&meta, payload, v.terminator),
            .write => try self.kittyClipboardWriteBegin(&meta, v.terminator),
            .wdata => try self.kittyClipboardData(&meta, payload, v.terminator),
            .walias => try self.kittyClipboardAlias(&meta, payload, v.terminator),
        }
    }

    /// Whether Kitty clipboard protocol (OSC 5522) reads, and with them
    /// Kitty paste events, are served. See `Effects.kitty_clipboard_read`.
    fn kittyClipboardReadEnabled(self: *const Handler) bool {
        return self.effects.kitty_clipboard_read and
            self.effects.clipboard_read != null;
    }

    fn kittyClipboardRead(
        self: *Handler,
        meta: *const kitty_clipboard.Metadata,
        payload: []const u8,
        terminator: osc.Terminator,
    ) error{OutOfMemory}!void {
        // The payload is the requested MIME list. Kitty drops a read
        // request with an undecodable payload without any response.
        const alloc = self.terminal.gpa();
        const decoded = kitty_clipboard.Payload.init(
            alloc,
            payload,
        ) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.Invalid => return,
        };
        defer decoded.deinit(alloc);
        if (!decoded.isValidUtf8()) return;

        // Without a clipboard_read effect nothing can serve the read,
        // and the embedder may have turned OSC 5522 reads off. EPERM is
        // the protocol's denial so clients degrade gracefully.
        const func = if (self.kittyClipboardReadEnabled())
            self.effects.clipboard_read.?
        else {
            self.kittyClipboardRespond(&.{
                .op = .read,
                .status = .EPERM,
                .id = meta.id,
                .terminator = terminator,
            });
            return;
        };

        // The targets type ('.') asks for the listing of available
        // types rather than data. Requested types beyond the cap are
        // dropped and simply never served, which is how the protocol
        // reports an unavailable type anyway.
        var mimes_buf: [kitty_clipboard.max_read_mimes][]const u8 = undefined;
        const mimes, const list = mimes: {
            var targets = false;
            var len: usize = 0;
            var it = decoded.mimeIterator();
            while (it.next()) |mime| {
                if (std.mem.eql(u8, mime, kitty_clipboard.targets_mime)) {
                    targets = true;
                    continue;
                }
                if (len == mimes_buf.len) continue;
                mimes_buf[len] = mime;
                len += 1;
            }
            break :mimes .{ mimes_buf[0..len], targets };
        };

        // Per the spec a password without a name is no password. A
        // stored grant for it lets the embedder skip its prompt. A
        // prompt-exempt request never consults the grants: the
        // embedder serves it without a prompt anyway, and consuming a
        // one-time paste password on a listing would burn the grant
        // before the follow-up data read.
        const pw: []const u8 = if (meta.name.len > 0) meta.pw else "";
        const granted = !kitty_clipboard.readPromptExempt(mimes.len) and
            self.kitty_clipboard_grants.use(alloc, pw, .read);

        var state: KittyClipboardReadState = .{
            .handler = self,
            .req = .{
                .primary = meta.loc == .primary,
                .id = meta.id,
                .mimes = mimes,
                .list = list,
                .terminator = terminator,
            },
            .pw = pw,
        };
        func(self, .{
            .location = meta.loc,
            .mimes = mimes,
            .list = list,
            .name = meta.name,
            .granted = granted,
            .can_remember = pw.len > 0,
            .reply_ctx = &state,
            .reply_fn = &KittyClipboardReadState.reply,
            .defer_fn = &KittyClipboardReadState.deferReply,
        });

        // The program is waiting on us, so a callback that returned
        // without a reply, and didn't defer it, is answered as a denial
        // rather than silence.
        if (!state.replied) state.respondStatus(.EPERM);
    }

    /// Reply state for one Kitty clipboard read. This lives on the
    /// kittyClipboardRead stack frame, so it is only valid during the
    /// callback. A deferred reply leaves with a copy of the request
    /// instead.
    const KittyClipboardReadState = struct {
        handler: *Handler,
        req: kitty_clipboard.ReadRequest,

        /// The effective password, empty when the request had none.
        pw: []const u8,
        replied: bool = false,

        fn reply(ctx: *anyopaque, result: clipboard.Read.Result) void {
            const self: *KittyClipboardReadState = @ptrCast(@alignCast(ctx));
            if (self.replied) {
                log.warn("clipboard read replied more than once, ignoring", .{});
                return;
            }
            self.replied = true;
            self.handler.kittyClipboardReplyRead(&self.req, self.pw, result);
        }

        fn deferReply(ctx: *anyopaque) ?clipboard.Read.Deferred {
            const self: *KittyClipboardReadState = @ptrCast(@alignCast(ctx));
            if (self.replied) return null;
            self.replied = true;
            return .{ .kitty = .init(&self.req, self.pw) };
        }

        /// Answer with a single status packet.
        fn respondStatus(
            self: *const KittyClipboardReadState,
            status: kitty_clipboard.Status,
        ) void {
            self.handler.kittyClipboardRespond(&.{
                .op = .read,
                .status = status,
                .id = self.req.id,
                .terminator = self.req.terminator,
            });
        }
    };

    /// Answer a deferred clipboard read (see `clipboard.Read.deferReply`)
    /// through `write_pty`. For an OSC 5522 read this also records the
    /// session grant a successful result asks to `remember`, which
    /// `Deferred.reply` alone can't.
    ///
    /// Call it as the stream is called: on this handler, which must
    /// still be alive, with whatever lock guards the terminal held.
    pub fn replyClipboardRead(
        self: *Handler,
        deferred: *const clipboard.Read.Deferred,
        result: clipboard.Read.Result,
    ) void {
        switch (deferred.*) {
            .osc52 => |*req| self.osc52ReplyRead(req, result) catch |err| {
                log.warn("error replying to clipboard read err={}", .{err});
            },
            .kitty => |*k| {
                var mimes: [kitty_clipboard.max_read_mimes][]const u8 = undefined;
                self.kittyClipboardReplyRead(&k.request(&mimes), k.pw(), result);
            },
        }
    }

    /// Answer a Kitty clipboard read with `result`, recording the grant
    /// it asks to remember when the request carried a password `pw`.
    fn kittyClipboardReplyRead(
        self: *Handler,
        req: *const kitty_clipboard.ReadRequest,
        pw: []const u8,
        result: clipboard.Read.Result,
    ) void {
        // Remembering is only offered when the request carried a
        // usable password.
        switch (result) {
            .success => |success| if (success.remember and pw.len > 0) {
                self.kitty_clipboard_grants.grant(
                    self.terminal.gpa(),
                    pw,
                    .read,
                    false,
                ) catch |err| {
                    log.warn("error recording clipboard grant err={}", .{err});
                };
            },
            else => {},
        }

        if (self.effects.write_pty == null) return;

        // Status packets fit on the stack; DATA packets carry the
        // clipboard contents and fall back to the heap.
        var stack_buf: [1024]u8 = undefined;
        var stack: std.heap.BufferFirstAllocator = .init(&stack_buf, self.terminal.gpa());
        const alloc = stack.allocator();
        var aw: std.Io.Writer.Allocating = .init(alloc);
        defer aw.deinit();
        kitty_clipboard.encodeReadReply(&aw.writer, req, result) catch |err| {
            log.warn("error replying to clipboard read err={}", .{err});
            self.kittyClipboardRespond(&.{
                .op = .read,
                .status = .EIO,
                .id = req.id,
                .terminator = req.terminator,
            });
            return;
        };
        self.writePty(aw.written());
    }

    fn kittyClipboardWriteBegin(
        self: *Handler,
        meta: *const kitty_clipboard.Metadata,
        terminator: osc.Terminator,
    ) error{OutOfMemory}!void {
        // A new write silently replaces any in-flight transaction.
        self.kittyClipboardAbort();

        // Without a clipboard_write effect a commit can never succeed,
        // so fail the transaction up front instead of spooling data
        // we'd only throw away. Later wdata packets are ignored.
        if (self.effects.clipboard_write == null) {
            self.kittyClipboardRespond(&.{
                .op = .write,
                .status = .ENOSYS,
                .id = meta.id,
                .terminator = terminator,
            });
            return;
        }

        // Setup our write state
        const alloc = self.terminal.gpa();
        const state = try alloc.create(kitty_clipboard.WriteState);
        errdefer alloc.destroy(state);
        state.* = try .init(alloc, meta, .{
            .max_size = self.kitty_clipboard_write_max_bytes,
        });
        self.kitty_clipboard_write = state;
    }

    fn kittyClipboardData(
        self: *Handler,
        meta: *const kitty_clipboard.Metadata,
        payload: []const u8,
        terminator: osc.Terminator,
    ) error{OutOfMemory}!void {
        // Data without a transaction is silently ignored.
        const state = self.kitty_clipboard_write orelse return;

        // A wdata packet without a MIME type commits the transaction.
        if (meta.mime.len == 0) return self.kittyClipboardCommit(
            state,
            terminator,
        );

        state.data(
            self.terminal.gpa(),
            meta,
            payload,
        ) catch |err| switch (err) {
            // Failing to spool matches kitty's EIO for a failed buffer
            // write.
            error.OutOfMemory => {
                self.kittyClipboardFinish(
                    state,
                    .EIO,
                    terminator,
                );
                return error.OutOfMemory;
            },

            // Data over the write limit aborts the transaction and is
            // reported to the client.
            error.TooLarge => self.kittyClipboardFinish(
                state,
                .EFBIG,
                terminator,
            ),

            // An invalid base64 payload stream aborts the transaction.
            error.Invalid => self.kittyClipboardFinish(
                state,
                .EINVAL,
                terminator,
            ),
        };
    }

    fn kittyClipboardAlias(
        self: *Handler,
        meta: *const kitty_clipboard.Metadata,
        payload: []const u8,
        terminator: osc.Terminator,
    ) error{OutOfMemory}!void {
        // Aliases without a transaction are silently ignored. Once a
        // transaction exists, a missing target MIME type is invalid and
        // aborts the transaction.
        const state = self.kitty_clipboard_write orelse return;
        if (meta.mime.len == 0) return self.kittyClipboardFinish(
            state,
            .EINVAL,
            terminator,
        );

        state.alias(
            self.terminal.gpa(),
            meta,
            payload,
        ) catch |err| switch (err) {
            error.OutOfMemory => {
                self.kittyClipboardFinish(
                    state,
                    .EIO,
                    terminator,
                );
                return error.OutOfMemory;
            },

            // An undecodable alias payload aborts the transaction.
            error.Invalid => self.kittyClipboardFinish(
                state,
                .EINVAL,
                terminator,
            ),
        };
    }

    fn kittyClipboardCommit(
        self: *Handler,
        state: *kitty_clipboard.WriteState,
        terminator: osc.Terminator,
    ) error{OutOfMemory}!void {
        const alloc = self.terminal.gpa();
        const committed = state.commit(alloc) catch |err| switch (err) {
            error.OutOfMemory => {
                self.kittyClipboardFinish(state, .EIO, terminator);
                return error.OutOfMemory;
            },

            // The last MIME type's payload stream was not correctly
            // padded, which aborts the transaction.
            error.Invalid => {
                self.kittyClipboardFinish(state, .EINVAL, terminator);
                return;
            },
        };
        defer committed.deinit(alloc);

        // The effect can't be null here (checked when the transaction
        // began) but if an embedder cleared it mid-transaction that's
        // ENOSYS.
        const func = self.effects.clipboard_write orelse {
            self.kittyClipboardFinish(state, .ENOSYS, terminator);
            return;
        };

        // Per the spec a password without a name is no password. A
        // stored grant for it lets the embedder skip its prompt.
        const pw: []const u8 = if (committed.name.len > 0) committed.pw else "";
        const granted = self.kitty_clipboard_grants.use(alloc, pw, .write);

        var reply_state: KittyClipboardWriteReplyState = .{
            .handler = self,
            .id = state.id,
            .pw = pw,
            .terminator = terminator,
        };
        func(self, .{
            .location = committed.loc,
            .contents = committed.contents,
            .name = committed.name,
            .granted = granted,
            .can_remember = pw.len > 0,
            .reply_ctx = &reply_state,
            .reply_fn = &KittyClipboardWriteReplyState.reply,
            .defer_fn = &KittyClipboardWriteReplyState.deferReply,
        });

        // A deferred reply is the embedder's to send; the transaction
        // is over either way.
        if (reply_state.deferred) return self.kittyClipboardAbort();

        // The program is waiting on the commit status, so a callback
        // that returned without a reply, and didn't defer it, is
        // answered as a denial rather than silence.
        self.kittyClipboardFinish(
            state,
            reply_state.status orelse .EPERM,
            terminator,
        );
    }

    /// Reply state for one Kitty clipboard write. This lives on the
    /// kittyClipboardCommit stack frame, so it is only valid during the
    /// callback. A deferred reply leaves with a copy of what it echoes
    /// instead.
    const KittyClipboardWriteReplyState = struct {
        handler: *Handler,

        /// The transaction's id, echoed in the commit status.
        id: []const u8,

        /// The effective password, empty when the request had none.
        pw: []const u8,

        terminator: osc.Terminator,

        /// The replied commit status, mapped 1:1 from the reply result;
        /// null until the callback replies.
        status: ?kitty_clipboard.Status = null,

        /// The callback took the reply away to give later.
        deferred: bool = false,

        fn reply(ctx: *anyopaque, result: clipboard.Write.Result) void {
            const self: *KittyClipboardWriteReplyState = @ptrCast(@alignCast(ctx));
            if (self.status != null or self.deferred) {
                log.warn("clipboard write replied more than once, ignoring", .{});
                return;
            }
            self.handler.kittyClipboardRememberWrite(self.pw, result);
            self.status = kitty_clipboard.writeStatus(result);
        }

        fn deferReply(ctx: *anyopaque) ?clipboard.Write.Deferred {
            const self: *KittyClipboardWriteReplyState = @ptrCast(@alignCast(ctx));
            if (self.status != null or self.deferred) return null;
            self.deferred = true;
            return .{ .kitty = .init(self.id, self.pw, self.terminator) };
        }
    };

    /// Record the session grant a successful write reply asks to
    /// remember. Remembering is only offered when the request carried a
    /// usable password `pw`.
    fn kittyClipboardRememberWrite(
        self: *Handler,
        pw: []const u8,
        result: clipboard.Write.Result,
    ) void {
        switch (result) {
            .success => |success| if (success.remember and pw.len > 0) {
                self.kitty_clipboard_grants.grant(
                    self.terminal.gpa(),
                    pw,
                    .write,
                    false,
                ) catch |err| {
                    log.warn("error recording clipboard grant err={}", .{err});
                };
            },
            else => {},
        }
    }

    /// Answer a deferred clipboard write (see `clipboard.Write.deferReply`)
    /// through `write_pty`. For an OSC 5522 write this also records the
    /// session grant a successful result asks to `remember`, which
    /// `Deferred.reply` alone can't; for a protocol without a write
    /// acknowledgement it does nothing.
    ///
    /// Call it as the stream is called: on this handler, which must
    /// still be alive, with whatever lock guards the terminal held.
    pub fn replyClipboardWrite(
        self: *Handler,
        deferred: *const clipboard.Write.Deferred,
        result: clipboard.Write.Result,
    ) void {
        const k = switch (deferred.*) {
            .none => return,
            .kitty => |*k| k,
        };
        self.kittyClipboardRememberWrite(k.pw(), result);
        self.kittyClipboardRespond(&.{
            .op = .write,
            .status = kitty_clipboard.writeStatus(result),
            .id = k.id(),
            .terminator = k.terminator,
        });
    }

    /// Answer a write transaction with its final status and drop it.
    /// The id echoed is the one from the transaction's opening write
    /// packet, matching kitty.
    fn kittyClipboardFinish(
        self: *Handler,
        state: *const kitty_clipboard.WriteState,
        status: kitty_clipboard.Status,
        terminator: osc.Terminator,
    ) void {
        self.kittyClipboardRespond(&.{
            .op = .write,
            .status = status,
            .id = state.id,
            .terminator = terminator,
        });
        self.kittyClipboardAbort();
    }

    /// Drop any in-flight write transaction without responding.
    fn kittyClipboardAbort(self: *Handler) void {
        if (self.kitty_clipboard_write) |state| {
            const alloc = self.terminal.gpa();
            state.deinit(alloc);
            alloc.destroy(state);
            self.kitty_clipboard_write = null;
        }
    }

    /// Encode and write a single response packet. Unlike kitty, which
    /// always terminates responses with ST, we echo the terminator of
    /// the request being answered, matching our other OSC responses.
    fn kittyClipboardRespond(
        self: *Handler,
        response: *const kitty_clipboard.Response,
    ) void {
        if (self.effects.write_pty == null) return;

        // Our responses carry at most a status and the echoed id so
        // they virtually always fit on the stack.
        var stack_buf: [1024]u8 = undefined;
        var stack: std.heap.BufferFirstAllocator = .init(&stack_buf, self.terminal.gpa());
        const alloc = stack.allocator();
        var aw: std.Io.Writer.Allocating = .init(alloc);
        defer aw.deinit();
        response.encode(&aw.writer) catch return;
        const resp = aw.toOwnedSliceSentinel(0) catch return;
        defer alloc.free(resp);
        self.writePty(resp);
    }

    /// Handle an OSC 72 drag and drop command.
    fn kittyDnd(
        self: *Handler,
        v: Action.KittyDnd,
    ) (Allocator.Error || std.Io.Writer.Error)!void {
        if (self.effects.drop == null and self.effects.drag == null) return;

        // Responses are usually small (queries, errors), so fall back
        // to the heap only when needed.
        var stack_buf: [512]u8 = undefined;
        var stack: std.heap.BufferFirstAllocator = .init(&stack_buf, self.terminal.gpa());
        const response_alloc = stack.allocator();
        var aw: std.Io.Writer.Allocating = .init(response_alloc);
        defer aw.deinit();

        // The state is allocated on registration and owned by the
        // terminal, so it uses the terminal's allocator, not the
        // response's.
        const events = try kitty_dnd.handleCommand(
            &self.terminal.kitty_dnd,
            self.terminal.gpa(),
            &aw.writer,
            .{
                .drop = self.effects.drop != null,
                .drag = self.effects.drag != null,
            },
            self.terminal.kitty_dnd_limits,
            v,
        );

        if (aw.written().len > 0) {
            const written = aw.toOwnedSliceSentinel(0) catch return;
            defer response_alloc.free(written);
            self.writePty(written);
        }

        // Delivered after the responses are written so the effect may
        // write its own (e.g. serving a data request immediately). The
        // details are read from the state as each is delivered, since
        // an earlier effect call may have changed it.
        for (events.slice()) |ev| {
            if (kitty_dnd.isDrop(ev)) {
                const func = self.effects.drop orelse continue;
                const drop_ev = kitty_dnd.dropEvent(self.terminal.kitty_dnd, ev) orelse continue;
                func(self, drop_ev);
            } else {
                if (self.effects.drag == null) continue;
                var drag_stack_buf: [1024]u8 = undefined;
                var drag_stack: std.heap.BufferFirstAllocator = .init(&drag_stack_buf, self.terminal.gpa());
                try kitty_dnd.dragEvents(
                    &self.terminal.kitty_dnd,
                    drag_stack.allocator(),
                    ev,
                    self,
                    emitDrag,
                );
            }
        }
    }

    fn emitDrag(self: *Handler, ev: dnd.DragEvent) void {
        const func = self.effects.drag orelse return;
        func(self, ev);
    }

    fn reportDeviceAttributes(self: *Handler, req: device_attributes.Req) void {
        const func = self.effects.device_attributes orelse return;
        const attrs = func(self);

        var stack_buf: [128]u8 = undefined;
        var stack: std.heap.BufferFirstAllocator = .init(&stack_buf, self.terminal.gpa());
        const alloc = stack.allocator();

        var aw: std.Io.Writer.Allocating = .init(alloc);
        defer aw.deinit();

        attrs.encode(req, &aw.writer) catch return;

        const written = aw.toOwnedSliceSentinel(0) catch return;
        defer alloc.free(written);
        self.writePty(written);
    }

    /// The cursor position for a CPR/DECXCPR report, honoring origin mode
    /// (relative to the scrolling region when DECOM is set).
    fn cursorReportPos(self: *Handler) struct { x: usize, y: usize } {
        return if (self.terminal.modes.get(.origin)) .{
            .x = self.terminal.screens.active.cursor.x -| self.terminal.scrolling_region.left,
            .y = self.terminal.screens.active.cursor.y -| self.terminal.scrolling_region.top,
        } else .{
            .x = self.terminal.screens.active.cursor.x,
            .y = self.terminal.screens.active.cursor.y,
        };
    }

    fn deviceStatus(self: *Handler, value: Action.DeviceStatus) void {
        switch (value.request) {
            .operating_status => self.writePty("\x1B[0n"),

            .printer_status,
            .udk_status,
            .locator_status,
            .locator_type,
            .macro_space,
            .data_integrity,
            .multiple_sessions,
            => self.writePty(device_status.fixedReport(value.request).?),

            .keyboard_status => {
                // Without a device attributes callback the terminal reports
                // no attributes at all, so assume the default conformance.
                const level = if (self.effects.device_attributes) |func|
                    func(self).primary.conformance_level
                else
                    (device_attributes.Primary{}).conformance_level;

                var buf: [device_status.max_keyboard_report_encode_size + 1]u8 = undefined;
                var writer: std.Io.Writer = .fixed(buf[0..device_status.max_keyboard_report_encode_size]);
                device_status.encodeKeyboardReport(&writer, level) catch return;
                buf[writer.end] = 0;
                self.writePty(buf[0..writer.end :0]);
            },

            .memory_checksum => {
                var buf: [device_status.max_memory_checksum_report_encode_size + 1]u8 = undefined;
                var writer: std.Io.Writer = .fixed(buf[0..device_status.max_memory_checksum_report_encode_size]);
                device_status.encodeMemoryChecksumReport(&writer, value.id) catch return;
                buf[writer.end] = 0;
                self.writePty(buf[0..writer.end :0]);
            },

            .cursor_position => {
                const pos = self.cursorReportPos();

                var buf: [64]u8 = undefined;
                const resp = std.mem.printSentinel(
                    &buf,
                    "\x1B[{};{}R",
                    .{ pos.y + 1, pos.x + 1 },
                    0,
                ) catch return;
                self.writePty(resp);
            },

            // DECXCPR: extended cursor position adds a page number. Ghostty has
            // no page memory, so the page is always 1.
            .cursor_position_extended => {
                const pos = self.cursorReportPos();

                var buf: [64]u8 = undefined;
                const resp = std.mem.printSentinel(
                    &buf,
                    "\x1B[?{};{};1R",
                    .{
                        pos.y + 1,
                        pos.x + 1,
                    },
                    0,
                ) catch return;
                self.writePty(resp);
            },

            .color_scheme => {
                const func = self.effects.color_scheme orelse return;
                const scheme = func(self) orelse return;
                var buf: [device_status.max_color_scheme_report_encode_size + 1]u8 = undefined;
                var writer: std.Io.Writer = .fixed(buf[0..device_status.max_color_scheme_report_encode_size]);
                device_status.encodeColorSchemeReport(&writer, scheme) catch return;
                buf[writer.end] = 0;
                self.writePty(buf[0..writer.end :0]);
            },

            .visibility => self.sendVisibilityReport(),
        }
    }

    fn sendVisibilityReport(self: *Handler) void {
        const write_pty = self.effects.write_pty orelse return;

        var buf: [device_status.max_visibility_report_encode_size + 1]u8 = undefined;
        var writer: std.Io.Writer = .fixed(buf[0..device_status.max_visibility_report_encode_size]);
        device_status.encodeVisibilityReport(
            &writer,
            if (self.terminal.flags.visible) .potentially_visible else .not_visible,
        ) catch return;
        buf[writer.end] = 0;
        write_pty(self, buf[0..writer.end :0]);
    }

    fn reportEnquiry(self: *Handler) void {
        const func = self.effects.enquiry orelse return;
        const response = func(self);
        if (response.len == 0) return;
        var buf: [256]u8 = undefined;
        if (response.len >= buf.len) return;
        @memcpy(buf[0..response.len], response);
        buf[response.len] = 0;
        self.writePty(buf[0..response.len :0]);
    }

    fn reportXtversion(self: *Handler) void {
        const version = if (self.effects.xtversion) |func| func(self) else "";
        var buf: [288]u8 = undefined;
        const resp = std.mem.printSentinel(
            &buf,
            "\x1BP>|{s}\x1B\\",
            .{if (version.len > 0) version else "libghostty"},
            0,
        ) catch return;
        self.writePty(resp);
    }

    fn reportXtChecksum(self: *Handler, req: xt_checksum.Request) void {
        if (!self.xt_checksum_report) return;
        var buf: [xt_checksum.max_encode_size + 1]u8 = undefined;
        var writer: std.Io.Writer = .fixed(&buf);
        xt_checksum.encode(
            &writer,
            req.id,
            self.terminal.rectXtChecksum(req),
        ) catch unreachable;
        const len = writer.buffered().len;
        buf[len] = 0;
        self.writePty(buf[0..len :0]);
    }

    fn reportSize(self: *Handler, style: csi.SizeReportStyle) void {
        // Almost all size reports will fit in 256 bytes so try that
        // on the stack before falling back to a heap allocation.
        var stack_buf: [256]u8 = undefined;
        var stack: std.heap.BufferFirstAllocator = .init(&stack_buf, self.terminal.gpa());
        const alloc = stack.allocator();

        // Allocating writing to accumulate the response.
        var aw: std.Io.Writer.Allocating = .init(alloc);
        defer aw.deinit();

        // Build the response.
        switch (style) {
            .csi_21_t => {
                if (!self.title_report) return;
                const title = self.terminal.getTitle() orelse "";
                aw.writer.print("\x1b]l{s}\x1b\\", .{title}) catch return;
            },

            .csi_14_t, .csi_16_t, .csi_18_t, .csi_19_t => {
                const get_size = self.effects.size orelse return;
                const s = get_size(self) orelse return;
                const report_style: size_report.Style = switch (style) {
                    .csi_14_t => .csi_14_t,
                    .csi_16_t => .csi_16_t,
                    .csi_18_t => .csi_18_t,
                    .csi_19_t => .csi_19_t,
                    .csi_21_t => unreachable,
                };
                size_report.encode(
                    &aw.writer,
                    report_style,
                    s,
                ) catch |err| {
                    log.warn("error encoding size report err={}", .{err});
                    return;
                };
            },
        }

        const resp = aw.toOwnedSliceSentinel(0) catch return;
        defer alloc.free(resp);
        self.writePty(resp);
    }

    fn reportMode2048(self: *Handler) void {
        const get_size = self.effects.size orelse return;
        const current = get_size(self) orelse return;

        var buf: [128]u8 = undefined;
        var writer: std.Io.Writer = .fixed(buf[0 .. buf.len - 1]);
        size_report.encode(&writer, .mode_2048, current) catch return;
        buf[writer.end] = 0;
        self.writePty(buf[0..writer.end :0]);
    }

    fn windowTitle(self: *Handler, title_raw: []const u8) !void {
        // Prevent DoS attacks by limiting title length.
        const max_title_len = 1024;
        const title = if (title_raw.len > max_title_len) title: {
            log.warn("title length {d} exceeds max length {d}, truncating", .{
                title_raw.len,
                max_title_len,
            });
            break :title title_raw[0..max_title_len];
        } else title_raw;

        try self.terminal.setTitle(title);

        const func = self.effects.title_changed orelse return;
        func(self);
    }

    fn reportPwd(self: *Handler, url_raw: []const u8) !void {
        // Prevent DoS attacks by limiting url length. Headroom for
        // Linux PATH_MAX (4096) plus URI scheme/host and percent-encoding.
        const max_url_len = 4096;
        const url = if (url_raw.len > max_url_len) url: {
            log.warn("pwd url length {d} exceeds max length {d}, truncating", .{
                url_raw.len,
                max_url_len,
            });
            break :url url_raw[0..max_url_len];
        } else url_raw;

        // We store the raw payload unparsed. Embedders read it via
        // getPwd() and are responsible for decoding any URI scheme.
        try self.terminal.setPwd(url);

        const func = self.effects.pwd_changed orelse return;
        func(self);
    }

    fn requestMode(self: *Handler, mode: modes.Mode) void {
        var report = self.terminal.modes.getReport(.fromMode(mode));

        // Kitty paste events (mode 5522) can't work without Kitty
        // clipboard reads, so if those aren't served mark it as
        // unrecognized.
        if (mode == .kitty_paste_events and
            !self.kittyClipboardReadEnabled())
        {
            report.state = .not_recognized;
        }

        self.sendModeReport(report);
    }

    fn requestModeUnknown(self: *Handler, mode_raw: u16, ansi: bool) void {
        const report = self.terminal.modes.getReport(.{
            .value = mode_raw,
            .ansi = ansi,
        });
        self.sendModeReport(report);
    }

    fn sendModeReport(self: *Handler, report: modes.Report) void {
        var buf: [modes.Report.max_size + 1]u8 = undefined;
        var writer: std.Io.Writer = .fixed(&buf);
        report.encode(&writer) catch |err| {
            log.warn("error encoding mode report err={}", .{err});
            return;
        };
        const len = writer.buffered().len;
        buf[len] = 0;
        self.writePty(buf[0..len :0]);
    }

    fn queryKittyKeyboard(self: *Handler) void {
        // Max response is "\x1b[?31u\x00" (7 bytes): the flags are a u5 (max 31).
        var buf: [32]u8 = undefined;
        const resp = std.mem.printSentinel(
            &buf,
            "\x1b[?{}u",
            .{
                self.terminal.screens.active.kitty_keyboard.current().int(),
            },
            0,
        ) catch return;
        self.writePty(resp);
    }

    fn queryModifyOtherKeys(self: *Handler) void {
        if (self.effects.write_pty == null) return;
        // XTQMODKEYS reply: `CSI > 4 ; Pv m`.
        var report_buf: [16]u8 = undefined;
        const report = self.terminal.modifyOtherKeysReport(&report_buf) catch return;
        var buf: [24]u8 = undefined;
        const resp = std.mem.printSentinel(&buf, "\x1b[{s}", .{report}, 0) catch return;
        self.writePty(resp);
    }

    inline fn horizontalTab(self: *Handler, count: u16) void {
        for (0..count) |_| {
            const x = self.terminal.screens.active.cursor.x;
            self.terminal.horizontalTab();
            if (x == self.terminal.screens.active.cursor.x) break;
        }
    }

    inline fn horizontalTabBack(self: *Handler, count: u16) void {
        for (0..count) |_| {
            const x = self.terminal.screens.active.cursor.x;
            self.terminal.horizontalTabBack();
            if (x == self.terminal.screens.active.cursor.x) break;
        }
    }

    /// Report that a render hold began or ended. See `Effects.render_hold`.
    inline fn renderHold(self: *Handler, held: bool) void {
        const func = self.effects.render_hold orelse return;
        func(self, held);
    }

    fn setMode(self: *Handler, mode: modes.Mode, enabled: bool) !void {
        // Synchronized output is reported as a render hold. We only report
        // real changes. Reporting a set during a hold would be harmful
        // because the screen is half-drawn at that point and the callback
        // is expected to capture it.
        if (mode == .synchronized_output) {
            if (self.terminal.modes.get(mode) == enabled) return;
            self.terminal.modes.set(mode, enabled);
            self.renderHold(enabled);
            return;
        }

        // Set the mode on the terminal
        self.terminal.modes.set(mode, enabled);

        // Some modes require additional processing
        switch (mode) {
            .autorepeat,
            .reverse_colors,
            => {},

            .origin => self.terminal.setCursorPos(1, 1),

            .enable_left_and_right_margin => if (!enabled) {
                self.terminal.scrolling_region.left = 0;
                self.terminal.scrolling_region.right = self.terminal.cols - 1;
            },

            .alt_screen_legacy => try self.terminal.switchScreenMode(.@"47", enabled),
            .alt_screen => try self.terminal.switchScreenMode(.@"1047", enabled),
            .alt_screen_save_cursor_clear_enter => try self.terminal.switchScreenMode(.@"1049", enabled),

            .save_cursor => if (enabled) {
                self.terminal.saveCursor();
            } else {
                self.terminal.restoreCursor();
            },

            .enable_mode_3 => {},

            .@"132_column" => if (self.terminal.deccolm(
                if (enabled) .@"132_cols" else .@"80_cols",
            )) |req| self.resizeWindow(req),

            // Handled above
            .synchronized_output => unreachable,

            .linefeed,
            .focus_event,
            => {},

            // Enabling mode 2048 reports already-committed pixel geometry.
            // Waiting for the next resize leaves late-enabling clients without
            // the dimensions they need for their first image frame.
            .in_band_size_reports => if (enabled) self.reportMode2048(),

            .report_visibility => if (enabled) self.sendVisibilityReport(),

            .mouse_event_x10 => {
                if (enabled) {
                    self.terminal.flags.mouse_event = .x10;
                } else {
                    self.terminal.flags.mouse_event = .none;
                }
            },
            .mouse_event_normal => {
                if (enabled) {
                    self.terminal.flags.mouse_event = .normal;
                } else {
                    self.terminal.flags.mouse_event = .none;
                }
            },
            .mouse_event_button => {
                if (enabled) {
                    self.terminal.flags.mouse_event = .button;
                } else {
                    self.terminal.flags.mouse_event = .none;
                }
            },
            .mouse_event_any => {
                if (enabled) {
                    self.terminal.flags.mouse_event = .any;
                } else {
                    self.terminal.flags.mouse_event = .none;
                }
            },

            .mouse_format_utf8 => self.terminal.flags.mouse_format = if (enabled) .utf8 else .x10,
            .mouse_format_sgr => self.terminal.flags.mouse_format = if (enabled) .sgr else .x10,
            .mouse_format_urxvt => self.terminal.flags.mouse_format = if (enabled) .urxvt else .x10,
            .mouse_format_sgr_pixels => self.terminal.flags.mouse_format = if (enabled) .sgr_pixels else .x10,

            else => {},
        }
    }

    fn colorOperation(
        self: *Handler,
        requests: *const osc_color.List,
        terminator: osc.Terminator,
    ) !void {
        if (requests.count() == 0) return;

        var stack_buf: [1024]u8 = undefined;
        var stack: std.heap.BufferFirstAllocator = .init(&stack_buf, self.terminal.gpa());
        const alloc = stack.allocator();
        var response: std.Io.Writer.Allocating = .init(alloc);
        defer response.deinit();
        const writer = &response.writer;

        var it = requests.constIterator(0);
        while (it.next()) |req| {
            switch (req.*) {
                .set => |set| {
                    switch (set.target) {
                        .palette => |i| {
                            self.terminal.flags.dirty.palette = true;
                            self.terminal.colors.palette.set(i, set.color);
                        },
                        .dynamic => |dynamic| switch (dynamic) {
                            .foreground => self.terminal.colors.foreground.set(set.color),
                            .background => self.terminal.colors.background.set(set.color),
                            .cursor => self.terminal.colors.cursor.set(set.color),
                            .pointer_foreground,
                            .pointer_background,
                            .tektronix_foreground,
                            .tektronix_background,
                            .highlight_background,
                            .tektronix_cursor,
                            .highlight_foreground,
                            => {},
                        },
                        .special => {},
                    }
                },

                .reset => |target| switch (target) {
                    .palette => |i| {
                        self.terminal.flags.dirty.palette = true;
                        self.terminal.colors.palette.reset(i);
                    },
                    .dynamic => |dynamic| switch (dynamic) {
                        .foreground => self.terminal.colors.foreground.reset(),
                        .background => self.terminal.colors.background.reset(),
                        .cursor => self.terminal.colors.cursor.reset(),
                        .pointer_foreground,
                        .pointer_background,
                        .tektronix_foreground,
                        .tektronix_background,
                        .highlight_background,
                        .tektronix_cursor,
                        .highlight_foreground,
                        => {},
                    },
                    .special => {},
                },

                .reset_palette => {
                    const mask = &self.terminal.colors.palette.mask;
                    var mask_it = mask.iterator(.{});
                    while (mask_it.next()) |i| {
                        self.terminal.flags.dirty.palette = true;
                        self.terminal.colors.palette.reset(@intCast(i));
                    }
                    mask.* = .empty;
                },

                .query => |target| {
                    if (self.effects.write_pty == null) continue;
                    const c = self.terminal.colorForXterm(target) orelse continue;
                    try writeXtermColorReport(writer, target, c, terminator);
                },

                .reset_special => {},
            }
        }

        if (response.written().len > 0) {
            const resp = try response.toOwnedSliceSentinel(0);
            defer alloc.free(resp);
            self.writePty(resp);
        }
    }

    fn writeXtermColorReport(
        writer: *std.Io.Writer,
        target: osc_color.Target,
        c: color.RGB,
        terminator: osc.Terminator,
    ) !void {
        switch (target) {
            .palette => |i| {
                try writer.print("\x1b]4;{d};", .{i});
                try c.encodeRgb16(writer);
                try writer.writeAll(terminator.string());
            },
            .dynamic => |dynamic| switch (dynamic) {
                .foreground,
                .background,
                .cursor,
                => {
                    try writer.print("\x1b]{d};", .{@backingInt(dynamic)});
                    try c.encodeRgb16(writer);
                    try writer.writeAll(terminator.string());
                },
                .pointer_foreground,
                .pointer_background,
                .tektronix_foreground,
                .tektronix_background,
                .highlight_background,
                .tektronix_cursor,
                .highlight_foreground,
                => {},
            },
            .special => {},
        }
    }

    fn kittyColorOperation(
        self: *Handler,
        request: kitty_color.OSC,
    ) !void {
        var stack_buf: [1024]u8 = undefined;
        var stack: std.heap.BufferFirstAllocator = .init(&stack_buf, self.terminal.gpa());
        const alloc = stack.allocator();
        var response: std.Io.Writer.Allocating = .init(alloc);
        defer response.deinit();
        const writer = &response.writer;

        for (request.list.items) |item| {
            switch (item) {
                .set => |v| switch (v.key) {
                    .palette => |palette| {
                        self.terminal.flags.dirty.palette = true;
                        self.terminal.colors.palette.set(palette, v.color);
                    },
                    .special => |special| switch (special) {
                        .foreground => self.terminal.colors.foreground.set(v.color),
                        .background => self.terminal.colors.background.set(v.color),
                        .cursor => self.terminal.colors.cursor.set(v.color),
                        else => {},
                    },
                },
                .reset => |key| switch (key) {
                    .palette => |palette| {
                        self.terminal.flags.dirty.palette = true;
                        self.terminal.colors.palette.reset(palette);
                    },
                    .special => |special| switch (special) {
                        .foreground => self.terminal.colors.foreground.reset(),
                        .background => self.terminal.colors.background.reset(),
                        .cursor => self.terminal.colors.cursor.reset(),
                        else => {},
                    },
                },
                .query => |key| {
                    if (self.effects.write_pty == null) continue;
                    const c = self.terminal.colorForKitty(key) orelse {
                        if (!key.hasTerminalQueryColor()) continue;
                        if (response.written().len == 0) try writer.writeAll("\x1b]21");
                        try writer.print(";{f}=", .{key});
                        continue;
                    };

                    if (response.written().len == 0) try writer.writeAll("\x1b]21");
                    try writer.print(";{f}=", .{key});
                    try c.encodeRgb8(writer);
                },
            }
        }

        if (response.written().len > 0) {
            try writer.writeAll(request.terminator.string());
            const resp = try response.toOwnedSliceSentinel(0);
            defer alloc.free(resp);
            self.writePty(resp);
        }
    }

    /// Finish the current APC and run its command. `terminated` is false
    /// when the APC was cancelled or aborted, and then nothing runs.
    fn apcEnd(self: *Handler, terminated: bool) void {
        const io = self.terminal.io();
        const alloc = self.terminal.gpa();
        var result = self.apc_handler.end() orelse return;
        defer result.deinit(alloc);

        // ECMA-48 says a cancelled or aborted string is thrown away, so
        // its command must not run. We still call end() above so the APC
        // handler resets and frees what it collected.
        if (!terminated) return;

        switch (result) {
            .unknown => |*unknown| {
                self.unknownSequence(.{ .apc = .{
                    .content = unknown.content,
                    .truncated = unknown.truncated,
                } });
            },
            .kitty => |*kitty_cmd| if (comptime build_options.kitty_graphics) {
                if (self.terminal.kittyGraphics(
                    io,
                    alloc,
                    kitty_cmd,
                )) |resp| resp: {
                    // Don't waste time encoding if we can't write responses
                    // anyways.
                    if (self.effects.write_pty == null) break :resp;

                    // Encode and write the response if we have one.
                    var buf: [1024]u8 = undefined;
                    var writer: std.Io.Writer = .fixed(&buf);
                    resp.encode(&writer) catch return;
                    writer.writeByte(0) catch return;
                    const final = writer.buffered();
                    if (final.len > 3) self.writePty(final[0 .. final.len - 1 :0]);
                }
            },

            .glyph => |*glyph_req| if (comptime build_options.glyph_protocol) {
                const resp = self.terminal.glyphProtocol(alloc, glyph_req);
                if (resp) |r| resp_block: {
                    // Don't waste time encoding if we can't write responses
                    // anyways.
                    if (self.effects.write_pty == null) break :resp_block;

                    // Glyph responses are short and bounded by the protocol
                    // fields we emit, so this matches the Kitty response
                    // buffer size above with ample headroom.
                    var buf: [apc.glyph.Response.max_wire_bytes]u8 = undefined;
                    var writer: std.Io.Writer = .fixed(&buf);
                    r.formatWire(&writer) catch return;
                    writer.writeByte(0) catch return;
                    const final = writer.buffered();
                    self.writePty(final[0 .. final.len - 1 :0]);
                }
            },
        }
    }
};

/// A writer that delivers everything through the write_pty effect:
/// the buffer as it fills, and data that doesn't fit it directly.
/// Never fails, since the effect can't.
pub const PtyWriter = struct {
    handler: *Handler,
    writer: std.Io.Writer,

    pub fn init(handler: *Handler, buffer: []u8) PtyWriter {
        return .{
            .handler = handler,
            .writer = .{
                .vtable = &.{ .drain = drain },
                .buffer = buffer,
            },
        };
    }

    fn drain(
        w: *std.Io.Writer,
        data: []const []const u8,
        splat: usize,
    ) std.Io.Writer.Error!usize {
        const self: *PtyWriter = @alignCast(@fieldParentPtr("writer", w));

        // Buffered bytes go first to keep the order.
        if (w.end > 0) {
            self.handler.writePty(w.buffer[0..w.end]);
            w.end = 0;
        }

        var consumed: usize = 0;
        for (data[0 .. data.len - 1]) |slice| {
            if (slice.len > 0) self.handler.writePty(slice);
            consumed += slice.len;
        }

        const pattern = data[data.len - 1];
        for (0..splat) |_| {
            if (pattern.len > 0) self.handler.writePty(pattern);
            consumed += pattern.len;
        }
        return consumed;
    }
};

test "render hold effect fires on synchronized output transitions only" {
    var t: Terminal = try .init(testing.io, testing.allocator, .{ .cols = 80, .rows = 24 });
    defer t.deinit(testing.allocator);

    const S = struct {
        var events: [8]bool = undefined;
        var len: usize = 0;

        fn hold(_: *Handler, held: bool) void {
            events[len] = held;
            len += 1;
        }
    };
    S.len = 0;

    var handler: Handler = .init(&t);
    handler.effects.render_hold = &S.hold;
    var s: Stream = .init(.{ .allocator = testing.allocator, .handler = handler });
    defer s.deinit();

    // Reset without a hold is ignored
    s.nextSlice("\x1b[?2026l");
    try testing.expectEqual(0, S.len);

    // A set during a hold is ignored since the screen is half-drawn
    s.nextSlice("\x1b[?2026hA\x1b[?2026hB\x1b[?2026l\x1b[?2026l");
    try testing.expectEqualSlices(bool, &.{ true, false }, S.events[0..S.len]);

    // Save and restore report the same way as set and reset
    S.len = 0;
    s.nextSlice("\x1b[?2026s\x1b[?2026h\x1b[?2026r\x1b[?2026r");
    try testing.expectEqualSlices(bool, &.{ true, false }, S.events[0..S.len]);
    try testing.expect(!t.modes.get(.synchronized_output));

    // Full reset
    S.len = 0;
    s.nextSlice("\x1b[?2026h\x1bc\x1bc");
    try testing.expectEqualSlices(bool, &.{ true, false }, S.events[0..S.len]);

    // Resize
    S.len = 0;
    s.nextSlice("\x1b[?2026h");
    try s.handler.resize(.{ .cols = 80, .rows = 24 });
    try s.handler.resize(.{ .cols = 80, .rows = 24 });
    try testing.expectEqualSlices(bool, &.{ true, false }, S.events[0..S.len]);
}

test "render hold effect can snapshot the frame when the hold begins" {
    const alloc = testing.allocator;
    const RenderState = @import("render.zig").RenderState;
    var t: Terminal = try .init(testing.io, alloc, .{ .cols = 10, .rows = 3 });
    defer t.deinit(alloc);

    // This is how a renderer is expected to use the effect: capture the
    // frame when the hold begins and then leave the render state alone
    // until the hold ends.
    const S = struct {
        var state: RenderState = .empty;
        var snapshots: usize = 0;

        fn hold(h: *Handler, held: bool) void {
            if (!held) return;
            state.update(testing.allocator, h.terminal) catch unreachable;
            snapshots += 1;
        }

        fn char(y: usize, x: usize) u21 {
            return state.row_data.items(.cells)[y].get(x).raw.codepoint();
        }
    };
    S.state = .empty;
    S.snapshots = 0;
    defer S.state.deinit(alloc);

    var handler: Handler = .init(&t);
    handler.effects.render_hold = &S.hold;
    var s: Stream = .init(.{ .allocator = alloc, .handler = handler });
    defer s.deinit();

    // Normal output, the start of a hold, and part of the next frame all
    // arrive in one write with no draw in between. The captured frame
    // must have all of the output before the hold and none after.
    s.nextSlice("AB\x1b[?2026h\x1b[HXY");
    try testing.expectEqual(1, S.snapshots);
    try testing.expectEqual('A', S.char(0, 0));
    try testing.expectEqual('B', S.char(0, 1));

    // The frame is finished and the next hold begins before we ever
    // draw. The finished frame must be captured, not lost.
    s.nextSlice("Z\x1b[?2026l\x1b[?2026h\x1b[H123");
    try testing.expectEqual(2, S.snapshots);
    try testing.expectEqual('X', S.char(0, 0));
    try testing.expectEqual('Y', S.char(0, 1));
    try testing.expectEqual('Z', S.char(0, 2));
}

test "resize clears synchronized output on unchanged cell dimensions" {
    var t: Terminal = try .init(testing.io, testing.allocator, .{ .cols = 80, .rows = 24 });
    defer t.deinit(testing.allocator);

    var s: Stream = .init(.{ .allocator = testing.allocator, .handler = .init(&t) });
    defer s.deinit();

    t.modes.set(.synchronized_output, true);
    try s.handler.resize(.{
        .cols = 80,
        .rows = 24,
        .cell_size_px = .{ .width = 9, .height = 18 },
    });

    try testing.expect(!t.modes.get(.synchronized_output));
    try testing.expectEqual(@as(u32, 720), t.width_px);
    try testing.expectEqual(@as(u32, 432), t.height_px);
}

test "unknown APC effect callback" {
    var t: Terminal = try .init(testing.io, testing.allocator, .{ .cols = 80, .rows = 24 });
    defer t.deinit(testing.allocator);

    const S = struct {
        var count: usize = 0;
        var osc_count: usize = 0;
        var content: [16]u8 = undefined;
        var content_len: usize = undefined;
        var truncated: bool = undefined;

        fn unknownSequence(_: *Handler, value: Handler.UnknownSequence) void {
            switch (value) {
                .apc => |apc_value| {
                    content_len = apc_value.content.len;
                    @memcpy(content[0..apc_value.content.len], apc_value.content);
                    truncated = apc_value.truncated;
                },
                .osc => osc_count += 1,
            }
            count += 1;
        }
    };
    S.count = 0;
    S.osc_count = 0;

    var handler: Handler = .init(&t);
    handler.unknown_sequence = &S.unknownSequence;
    handler.apc_handler.unknown_max_bytes = 8;
    var s: Stream = .init(.{
        .allocator = testing.allocator,
        .handler = handler,
    });
    defer s.deinit();

    // The APC limit does not enable OSC capture, so unknown OSCs are
    // still ignored.
    s.nextSlice("\x1B]999;abcdef\x07");
    s.nextSlice("\x1B_abcd;payload\x1B\\");

    try testing.expectEqual(@as(usize, 1), S.count);
    try testing.expectEqual(@as(usize, 0), S.osc_count);
    try testing.expectEqualStrings("abcd;pay", S.content[0..S.content_len]);
    try testing.expect(S.truncated);

    // Aborted unknown APCs are suppressed.
    s.nextSlice("\x1B_Xpayload\x18");
    try testing.expectEqual(@as(usize, 1), S.count);
}

test "unknown OSC effect callback" {
    var t: Terminal = try .init(testing.io, testing.allocator, .{ .cols = 80, .rows = 24 });
    defer t.deinit(testing.allocator);

    const S = struct {
        var count: usize = 0;
        var content: [32]u8 = undefined;
        var content_len: usize = undefined;
        var terminator: osc.Terminator = undefined;

        fn unknownSequence(_: *Handler, value: Handler.UnknownSequence) void {
            const v = switch (value) {
                .osc => |v| v,
                .apc => unreachable,
            };
            content_len = v.content.len;
            @memcpy(content[0..v.content.len], v.content);
            terminator = v.terminator;
            count += 1;
        }
    };
    S.count = 0;

    var handler: Handler = .init(&t);
    handler.unknown_sequence = &S.unknownSequence;
    var s: Stream = .init(.{
        .allocator = testing.allocator,
        .handler = handler,
        .osc_unknown_max_bytes = 24,
    });
    defer s.deinit();

    // ST through the stream's fast path.
    s.nextSlice("\x1B]7400;status=busy\x1B\\");
    try testing.expectEqual(@as(usize, 1), S.count);
    try testing.expectEqualStrings("7400;status=busy", S.content[0..S.content_len]);
    try testing.expectEqual(osc.Terminator.st, S.terminator);

    // BEL through the stream's fast path.
    s.nextSlice("\x1B]7400;?\x07");
    try testing.expectEqual(@as(usize, 2), S.count);
    try testing.expectEqualStrings("7400;?", S.content[0..S.content_len]);
    try testing.expectEqual(osc.Terminator.bel, S.terminator);

    // Split across writes.
    s.nextSlice("\x1B]74");
    s.nextSlice("00;a");
    s.nextSlice("b\x07");
    try testing.expectEqual(@as(usize, 3), S.count);
    try testing.expectEqualStrings("7400;ab", S.content[0..S.content_len]);

    // Byte-at-a-time through the scalar path.
    for ("\x1B]7400;cd\x1B\\") |ch| s.next(ch);
    try testing.expectEqual(@as(usize, 4), S.count);
    try testing.expectEqualStrings("7400;cd", S.content[0..S.content_len]);

    // CAN and SUB abort through the generic parser and are suppressed.
    s.nextSlice("\x1B]7400;x\x18");
    s.nextSlice("\x1B]7400;x\x1A");
    try testing.expectEqual(@as(usize, 4), S.count);

    // Supported OSCs still take their normal path.
    s.nextSlice("\x1B]2;title\x07");
    try testing.expectEqual(@as(usize, 4), S.count);
    try testing.expectEqualStrings("title", t.getTitle().?);

    // Clearing the limit restores the old behavior.
    s.parser.osc_parser.unknown_max_bytes = 0;
    s.nextSlice("\x1B]7400;x\x07");
    try testing.expectEqual(@as(usize, 4), S.count);
}

test "resize reports mode 2048 geometry" {
    var t: Terminal = try .init(testing.io, testing.allocator, .{ .cols = 80, .rows = 24 });
    defer t.deinit(testing.allocator);

    const S = struct {
        var response: [128]u8 = undefined;
        var response_len: usize = 0;

        fn writePty(_: *Handler, data: []const u8) void {
            @memcpy(response[0..data.len], data);
            response_len = data.len;
        }
    };
    S.response_len = 0;

    var handler: Handler = .init(&t);
    handler.effects.write_pty = &S.writePty;
    var s: Stream = .init(.{ .allocator = testing.allocator, .handler = handler });
    defer s.deinit();

    t.modes.set(.in_band_size_reports, true);
    try s.handler.resize(.{
        .cols = 100,
        .rows = 40,
        .cell_size_px = .{ .width = 9, .height = 18 },
    });

    try testing.expectEqualStrings(
        "\x1B[48;40;100;720;900t",
        S.response[0..S.response_len],
    );
}

test "resize suppresses mode 2048 reports" {
    const S = struct {
        var calls: usize = 0;

        fn writePty(_: *Handler, _: []const u8) void {
            calls += 1;
        }
    };
    S.calls = 0;

    var t: Terminal = try .init(testing.io, testing.allocator, .{ .cols = 80, .rows = 24 });
    defer t.deinit(testing.allocator);
    var handler: Handler = .init(&t);
    handler.effects.write_pty = &S.writePty;
    var s: Stream = .init(.{ .allocator = testing.allocator, .handler = handler });
    defer s.deinit();

    // Disabled mode suppresses a report even with pixels and a callback.
    try s.handler.resize(.{
        .cols = 80,
        .rows = 24,
        .cell_size_px = .{ .width = 9, .height = 18 },
    });
    try testing.expectEqual(@as(usize, 0), S.calls);

    // Missing pixel geometry suppresses a report even with the mode enabled.
    t.modes.set(.in_band_size_reports, true);
    try s.handler.resize(.{ .cols = 80, .rows = 24 });
    try testing.expectEqual(@as(usize, 0), S.calls);

    // A read-only stream has no write effect and remains successful.
    var readonly_terminal: Terminal = try .init(
        testing.io,
        testing.allocator,
        .{ .cols = 80, .rows = 24 },
    );
    defer readonly_terminal.deinit(testing.allocator);
    readonly_terminal.modes.set(.in_band_size_reports, true);
    var readonly_stream: Stream = .init(.{
        .allocator = testing.allocator,
        .handler = .init(&readonly_terminal),
    });
    defer readonly_stream.deinit();
    try readonly_stream.handler.resize(.{
        .cols = 80,
        .rows = 24,
        .cell_size_px = .{ .width = 9, .height = 18 },
    });
    try testing.expectEqual(@as(usize, 0), S.calls);
}

test "resize failure preserves terminal state and does not write" {
    var failing = testing.FailingAllocator.init(testing.allocator, .{});
    const alloc = failing.allocator();
    var t: Terminal = try .init(testing.io, alloc, .{ .cols = 10, .rows = 1 });
    defer t.deinit(alloc);

    const S = struct {
        var called: bool = false;

        fn writePty(_: *Handler, _: []const u8) void {
            called = true;
        }
    };
    S.called = false;

    var handler: Handler = .init(&t);
    handler.effects.write_pty = &S.writePty;
    var s: Stream = .init(.{ .allocator = alloc, .handler = handler });
    defer s.deinit();

    t.modes.set(.synchronized_output, true);
    t.modes.set(.in_band_size_reports, true);
    failing.fail_index = failing.alloc_index;
    try testing.expectError(error.OutOfMemory, s.handler.resize(.{
        .cols = 513,
        .rows = 1,
        .cell_size_px = .{ .width = 9, .height = 18 },
    }));

    try testing.expect(t.modes.get(.synchronized_output));
    try testing.expect(!S.called);
    try testing.expectEqual(@as(@TypeOf(t.cols), 10), t.cols);
    try testing.expectEqual(@as(u32, 0), t.width_px);
    try testing.expectEqual(@as(u32, 0), t.height_px);
}

test "resize effects do not change canonical terminal state" {
    var authoritative: Terminal = try .init(
        testing.io,
        testing.allocator,
        .{ .cols = 10, .rows = 5 },
    );
    defer authoritative.deinit(testing.allocator);
    var readonly: Terminal = try .init(
        testing.io,
        testing.allocator,
        .{ .cols = 10, .rows = 5 },
    );
    defer readonly.deinit(testing.allocator);

    const S = struct {
        fn writePty(_: *Handler, _: []const u8) void {}
    };
    var authoritative_handler: Handler = .init(&authoritative);
    authoritative_handler.effects.write_pty = &S.writePty;
    var authoritative_stream: Stream = .init(.{
        .allocator = testing.allocator,
        .handler = authoritative_handler,
    });
    defer authoritative_stream.deinit();
    var readonly_stream: Stream = .init(.{
        .allocator = testing.allocator,
        .handler = .init(&readonly),
    });
    defer readonly_stream.deinit();

    authoritative.modes.set(.in_band_size_reports, true);
    readonly.modes.set(.in_band_size_reports, true);
    const value: Terminal.Resize = .{
        .cols = 20,
        .rows = 10,
        .cell_size_px = .{ .width = 9, .height = 18 },
    };
    try authoritative_stream.handler.resize(value);
    try readonly_stream.handler.resize(value);

    try testing.expectEqual(authoritative.cols, readonly.cols);
    try testing.expectEqual(authoritative.rows, readonly.rows);
    try testing.expectEqual(authoritative.width_px, readonly.width_px);
    try testing.expectEqual(authoritative.height_px, readonly.height_px);
    try testing.expect(std.meta.eql(authoritative.modes, readonly.modes));
    try testing.expect(std.meta.eql(
        authoritative.scrolling_region,
        readonly.scrolling_region,
    ));
}

test "basic print" {
    var t: Terminal = try .init(testing.io, testing.allocator, .{ .cols = 10, .rows = 10 });
    defer t.deinit(testing.allocator);

    var s: Stream = .init(.{ .allocator = testing.allocator, .handler = .init(&t) });
    defer s.deinit();

    s.nextSlice("Hello");
    try testing.expectEqual(@as(usize, 5), t.screens.active.cursor.x);
    try testing.expectEqual(@as(usize, 0), t.screens.active.cursor.y);

    const str = try t.plainString(testing.allocator);
    defer testing.allocator.free(str);
    try testing.expectEqualStrings("Hello", str);
}

test "semantic failure is sticky while processing continues" {
    var failing = testing.FailingAllocator.init(testing.allocator, .{});
    const alloc = failing.allocator();
    var t: Terminal = try .init(testing.io, alloc, .{ .cols = 10, .rows = 2 });
    defer t.deinit(alloc);

    var s: Stream = .init(.{ .allocator = alloc, .handler = .init(&t) });
    defer s.deinit();
    try testing.expect(!s.handler.semantic_failure);

    // Setting the title is a terminal-owned semantic update. Force its
    // allocation to fail at the central vtFallible boundary.
    failing.fail_index = failing.alloc_index;
    s.nextSlice("\x1B]2;unavailable\x1B\\");
    try testing.expect(s.handler.semantic_failure);

    // Later input and RIS remain best-effort and never clear the diagnostic.
    failing.fail_index = std.math.maxInt(usize);
    s.nextSlice("ignored");
    s.nextSlice("\x1Bc");
    s.nextSlice("OK");
    try testing.expect(s.handler.semantic_failure);

    const str = try t.plainString(testing.allocator);
    defer testing.allocator.free(str);
    try testing.expectEqualStrings("OK", str);

    // A new execution root starts without inheriting the diagnostic.
    var fresh = Handler.init(&t);
    defer fresh.deinit();
    try testing.expect(!fresh.semantic_failure);
}

test "cursor movement" {
    var t: Terminal = try .init(testing.io, testing.allocator, .{ .cols = 10, .rows = 10 });
    defer t.deinit(testing.allocator);

    var s: Stream = .init(.{ .allocator = testing.allocator, .handler = .init(&t) });
    defer s.deinit();

    // Move cursor using escape sequences
    s.nextSlice("Hello\x1B[1;1H");
    try testing.expectEqual(@as(usize, 0), t.screens.active.cursor.x);
    try testing.expectEqual(@as(usize, 0), t.screens.active.cursor.y);

    // Move to position 2,3
    s.nextSlice("\x1B[2;3H");
    try testing.expectEqual(@as(usize, 2), t.screens.active.cursor.x);
    try testing.expectEqual(@as(usize, 1), t.screens.active.cursor.y);
}

test "erase operations" {
    var t: Terminal = try .init(testing.io, testing.allocator, .{ .cols = 20, .rows = 10 });
    defer t.deinit(testing.allocator);

    var s: Stream = .init(.{ .allocator = testing.allocator, .handler = .init(&t) });
    defer s.deinit();

    // Print some text
    s.nextSlice("Hello World");
    try testing.expectEqual(@as(usize, 11), t.screens.active.cursor.x);
    try testing.expectEqual(@as(usize, 0), t.screens.active.cursor.y);

    // Move cursor to position 1,6 and erase from cursor to end of line
    s.nextSlice("\x1B[1;6H");
    s.nextSlice("\x1B[K");

    const str = try t.plainString(testing.allocator);
    defer testing.allocator.free(str);
    try testing.expectEqualStrings("Hello", str);
}

test "tabs" {
    var t: Terminal = try .init(testing.io, testing.allocator, .{ .cols = 80, .rows = 10 });
    defer t.deinit(testing.allocator);

    var s: Stream = .init(.{ .allocator = testing.allocator, .handler = .init(&t) });
    defer s.deinit();

    s.nextSlice("A\tB");
    try testing.expectEqual(@as(usize, 9), t.screens.active.cursor.x);

    const str = try t.plainString(testing.allocator);
    defer testing.allocator.free(str);
    try testing.expectEqualStrings("A       B", str);
}

test "modes" {
    var t: Terminal = try .init(testing.io, testing.allocator, .{ .cols = 80, .rows = 24 });
    defer t.deinit(testing.allocator);

    var s: Stream = .init(.{ .allocator = testing.allocator, .handler = .init(&t) });
    defer s.deinit();

    // Test wraparound mode
    try testing.expect(t.modes.get(.wraparound));
    s.nextSlice("\x1B[?7l"); // Disable wraparound
    try testing.expect(!t.modes.get(.wraparound));
    s.nextSlice("\x1B[?7h"); // Enable wraparound
    try testing.expect(t.modes.get(.wraparound));
}

test "scrolling regions" {
    var t: Terminal = try .init(testing.io, testing.allocator, .{ .cols = 80, .rows = 24 });
    defer t.deinit(testing.allocator);

    var s: Stream = .init(.{ .allocator = testing.allocator, .handler = .init(&t) });
    defer s.deinit();

    // Set scrolling region from line 5 to 20
    s.nextSlice("\x1B[5;20r");
    try testing.expectEqual(@as(usize, 4), t.scrolling_region.top);
    try testing.expectEqual(@as(usize, 19), t.scrolling_region.bottom);
    try testing.expectEqual(@as(usize, 0), t.scrolling_region.left);
    try testing.expectEqual(@as(usize, 79), t.scrolling_region.right);
}

test "charsets" {
    var t: Terminal = try .init(testing.io, testing.allocator, .{ .cols = 80, .rows = 24 });
    defer t.deinit(testing.allocator);

    var s: Stream = .init(.{ .allocator = testing.allocator, .handler = .init(&t) });
    defer s.deinit();

    // Configure G0 as DEC special graphics
    s.nextSlice("\x1B(0");
    s.nextSlice("`"); // Should print diamond character

    const str = try t.plainString(testing.allocator);
    defer testing.allocator.free(str);
    try testing.expectEqualStrings("◆", str);
}

test "alt screen" {
    var t: Terminal = try .init(testing.io, testing.allocator, .{ .cols = 10, .rows = 5 });
    defer t.deinit(testing.allocator);

    var s: Stream = .init(.{ .allocator = testing.allocator, .handler = .init(&t) });
    defer s.deinit();

    // Write to primary screen
    s.nextSlice("Primary");
    try testing.expectEqual(.primary, t.screens.active_key);

    // Switch to alt screen
    s.nextSlice("\x1B[?1049h");
    try testing.expectEqual(.alternate, t.screens.active_key);

    // Write to alt screen
    s.nextSlice("Alt");

    // Switch back to primary
    s.nextSlice("\x1B[?1049l");
    try testing.expectEqual(.primary, t.screens.active_key);

    const str = try t.plainString(testing.allocator);
    defer testing.allocator.free(str);
    try testing.expectEqualStrings("Primary", str);
}

test "cursor save and restore" {
    var t: Terminal = try .init(testing.io, testing.allocator, .{ .cols = 80, .rows = 24 });
    defer t.deinit(testing.allocator);

    var s: Stream = .init(.{ .allocator = testing.allocator, .handler = .init(&t) });
    defer s.deinit();

    // Move cursor to 10,15
    s.nextSlice("\x1B[10;15H");
    try testing.expectEqual(@as(usize, 14), t.screens.active.cursor.x);
    try testing.expectEqual(@as(usize, 9), t.screens.active.cursor.y);

    // Save cursor
    s.nextSlice("\x1B7");

    // Move cursor elsewhere
    s.nextSlice("\x1B[1;1H");
    try testing.expectEqual(@as(usize, 0), t.screens.active.cursor.x);
    try testing.expectEqual(@as(usize, 0), t.screens.active.cursor.y);

    // Restore cursor
    s.nextSlice("\x1B8");
    try testing.expectEqual(@as(usize, 14), t.screens.active.cursor.x);
    try testing.expectEqual(@as(usize, 9), t.screens.active.cursor.y);
}

test "attributes" {
    var t: Terminal = try .init(testing.io, testing.allocator, .{ .cols = 80, .rows = 24 });
    defer t.deinit(testing.allocator);

    var s: Stream = .init(.{ .allocator = testing.allocator, .handler = .init(&t) });
    defer s.deinit();

    // Set bold and write text
    s.nextSlice("\x1B[1mBold\x1B[0m");

    // Verify we can write attributes - just check the string was written
    const str = try t.plainString(testing.allocator);
    defer testing.allocator.free(str);
    try testing.expectEqualStrings("Bold", str);
}

test "SGR with several attributes interns one style" {
    const Style = @import("style.zig").Style;

    var t: Terminal = try .init(testing.io, testing.allocator, .{ .cols = 80, .rows = 24 });
    defer t.deinit(testing.allocator);

    var s: Stream = .init(.{ .allocator = testing.allocator, .handler = .init(&t) });
    defer s.deinit();

    // A styled cell that keeps its style alive.
    s.nextSlice("\x1B[31mA");
    const screen = t.screens.active;
    const page = screen.cursor.page_pin.node.page();
    try testing.expectEqual(@as(usize, 1), page.styles.count());

    // Reset, then several attributes in one sequence.
    s.nextSlice("\x1B[0;1;3;4;38;2;10;20;30;48;5;200mBC");
    try testing.expectEqual(@as(usize, 2), page.styles.count());

    const id = screen.cursor.style_id;
    const want = page.styles.get(page.memory, id);
    try testing.expect(want.eql(screen.cursor.style));
    try testing.expect(want.flags.bold);
    try testing.expect(want.flags.italic);
    try testing.expectEqual(.single, want.flags.underline);
    try testing.expectEqual(
        Style.Color.rgb(.{ .r = 10, .g = 20, .b = 30 }),
        want.fg_color,
    );
    try testing.expectEqual(Style.Color.palette(200), want.bg_color);

    // Both printed cells reference the new style.
    for (1..3) |x| {
        const cell = screen.pages.getCell(.{ .active = .{
            .x = @intCast(x),
        } }).?.cell;
        try testing.expectEqual(id, cell.style_id);
    }

    // The first cell keeps its own style.
    const a = screen.pages.getCell(.{ .active = .{} }).?.cell;
    try testing.expect(a.style_id != id);
    try testing.expectEqual(
        Style.Color.palette(1),
        page.styles.get(page.memory, a.style_id).fg_color,
    );

    // A sequence that ends where it started changes nothing.
    s.nextSlice("\x1B[0;1;3;4;38;2;10;20;30;48;5;200m");
    try testing.expectEqual(id, screen.cursor.style_id);
    try testing.expectEqual(@as(usize, 2), page.styles.count());

    // A sequence that ends at the default style releases nothing in use.
    s.nextSlice("\x1B[1;0m");
    try testing.expectEqual(@as(u16, 0), screen.cursor.style_id);
    try testing.expectEqual(@as(usize, 2), page.styles.count());
}

test "DECRQSS responses" {
    var t: Terminal = try .init(
        testing.io,
        testing.allocator,
        .{ .cols = 80, .rows = 24 },
    );
    defer t.deinit(testing.allocator);

    const S = struct {
        var response: [dcs.Command.DECRQSS.max_response_bytes]u8 = undefined;
        var response_len: usize = 0;
        var calls: usize = 0;

        fn reset() void {
            response_len = 0;
            calls = 0;
        }

        fn writePty(_: *Handler, data: []const u8) void {
            @memcpy(response[0..data.len], data);
            response_len = data.len;
            calls += 1;
        }

        fn expectResponse(expected: []const u8) !void {
            try testing.expectEqual(@as(usize, 1), calls);
            try testing.expectEqualStrings(
                expected,
                response[0..response_len],
            );
            reset();
        }
    };
    S.reset();

    var handler: Handler = .init(&t);
    handler.effects.write_pty = &S.writePty;
    var s: Stream = .init(.{ .allocator = testing.allocator, .handler = handler });
    defer s.deinit();

    // SGR
    s.nextSlice("\x1B[1m\x1BP$qm\x1B\\");
    try S.expectResponse("\x1BP1$r0;1m\x1B\\");

    // Overline
    s.nextSlice("\x1B[0;53m\x1BP$qm\x1B\\");
    try S.expectResponse("\x1BP1$r0;53m\x1B\\");

    // Several attributes in one sequence
    s.nextSlice("\x1B[0;1;3;4:3;38;5;100;48;2;1;2;3m\x1BP$qm\x1B\\");
    try S.expectResponse("\x1BP1$r0;1;3;4:3;38:5:100;48:2::1:2:3m\x1B\\");
    s.nextSlice("\x1B[0;53m");

    // Requests larger than the parser's fixed request buffer are ignored,
    // and the next DCS command must still be processed normally.
    s.nextSlice("\x1BP$qfoob\x1B\\");
    try testing.expectEqual(@as(usize, 0), S.calls);
    try testing.expect(!s.handler.semantic_failure);
    s.nextSlice("\x1BP$qm\x1B\\");
    try S.expectResponse("\x1BP1$r0;53m\x1B\\");
}

test "DECRQSS without write effect is ignored" {
    var t: Terminal = try .init(
        testing.io,
        testing.allocator,
        .{ .cols = 80, .rows = 24 },
    );
    defer t.deinit(testing.allocator);

    var s: Stream = .init(.{ .allocator = testing.allocator, .handler = .init(&t) });
    defer s.deinit();

    s.nextSlice("\x1BP$qm\x1B\\");
    try testing.expect(!s.handler.semantic_failure);
}

test "XTGETTCAP responses" {
    var t: Terminal = try .init(
        testing.io,
        testing.allocator,
        .{ .cols = 80, .rows = 24 },
    );
    defer t.deinit(testing.allocator);

    const S = struct {
        var response: [128]u8 = undefined;
        var response_len: usize = 0;
        var calls: usize = 0;

        fn reset() void {
            response_len = 0;
            calls = 0;
        }

        fn writePty(_: *Handler, data: []const u8) void {
            @memcpy(response[0..data.len], data);
            response_len = data.len;
            calls += 1;
        }

        fn expectResponse(expected: []const u8) !void {
            try testing.expectEqual(@as(usize, 1), calls);
            try testing.expectEqualStrings(
                expected,
                response[0..response_len],
            );
            reset();
        }
    };
    S.reset();

    var handler: Handler = .init(&t);
    handler.effects.write_pty = &S.writePty;
    var s: Stream = .init(.{ .allocator = testing.allocator, .handler = handler });
    defer s.deinit();

    // The full capability table comes from the static terminfo map; this
    // checks the wiring for a valued and a valueless (boolean) capability.
    s.nextSlice("\x1BP+q" ++ std.fmt.bytesToHex("Co", .upper) ++ "\x1B\\");
    try S.expectResponse("\x1BP1+r" ++ std.fmt.bytesToHex("Co", .upper) ++ "=" ++
        std.fmt.bytesToHex("256", .upper) ++ "\x1B\\");
    s.nextSlice("\x1BP+q" ++ std.fmt.bytesToHex("am", .upper) ++ "\x1B\\");
    try S.expectResponse("\x1BP1+r" ++ std.fmt.bytesToHex("am", .upper) ++ "\x1B\\");

    // One response per requested key; lowercase hex is normalized by the
    // DCS parser. The capture holds the last ("Co") reply.
    s.nextSlice("\x1BP+q" ++ std.fmt.bytesToHex("am", .lower) ++ ";" ++
        std.fmt.bytesToHex("Co", .lower) ++ "\x1B\\");
    try testing.expectEqual(@as(usize, 2), S.calls);
    try testing.expectEqualStrings(
        "\x1BP1+r" ++ std.fmt.bytesToHex("Co", .upper) ++ "=" ++
            std.fmt.bytesToHex("256", .upper) ++ "\x1B\\",
        S.response[0..S.response_len],
    );
    S.reset();

    // Unknown and malformed keys are skipped without an error.
    s.nextSlice("\x1BP+qWHO;5;GG\x1B\\");
    try testing.expectEqual(@as(usize, 0), S.calls);
    try testing.expect(!s.handler.semantic_failure);
}

test "XTGETTCAP without write effect is ignored" {
    var t: Terminal = try .init(
        testing.io,
        testing.allocator,
        .{ .cols = 80, .rows = 24 },
    );
    defer t.deinit(testing.allocator);

    var s: Stream = .init(.{ .allocator = testing.allocator, .handler = .init(&t) });
    defer s.deinit();

    s.nextSlice("\x1BP+q" ++ std.fmt.bytesToHex("TN", .upper) ++ ";" ++
        std.fmt.bytesToHex("am", .upper) ++ "\x1B\\");
    try testing.expect(!s.handler.semantic_failure);
}

test "XTGETTCAP TN responses" {
    var t: Terminal = try .init(
        testing.io,
        testing.allocator,
        .{ .cols = 80, .rows = 24 },
    );
    defer t.deinit(testing.allocator);

    const S = struct {
        var response: [512]u8 = undefined;
        var response_len: usize = 0;
        var calls: usize = 0;

        fn reset() void {
            response_len = 0;
            calls = 0;
        }

        fn writePty(_: *Handler, data: []const u8) void {
            @memcpy(response[0..data.len], data);
            response_len = data.len;
            calls += 1;
        }

        fn expectResponse(expected: []const u8) !void {
            try testing.expectEqual(@as(usize, 1), calls);
            try testing.expectEqualStrings(
                expected,
                response[0..response_len],
            );
            reset();
        }
    };
    S.reset();

    var handler: Handler = .init(&t);
    handler.effects.write_pty = &S.writePty;
    var s: Stream = .init(.{ .allocator = testing.allocator, .handler = handler });
    defer s.deinit();

    const tn_query = "\x1BP+q" ++ std.fmt.bytesToHex("TN", .upper) ++ "\x1B\\";

    // While no name is configured the query goes unanswered.
    s.nextSlice(tn_query);
    try testing.expectEqual(@as(usize, 0), S.calls);

    // A configured name is reported hex-encoded.
    s.handler.terminfo_name = "xterm-256color";
    s.nextSlice(tn_query);
    try S.expectResponse("\x1BP1+r" ++ std.fmt.bytesToHex("TN", .upper) ++ "=" ++
        std.fmt.bytesToHex("xterm-256color", .upper) ++ "\x1B\\");

    // A maximum-length name is still reported in full.
    const max_name: [Handler.max_terminfo_name_bytes]u8 = @splat('a');
    s.handler.terminfo_name = &max_name;
    s.nextSlice(tn_query);
    try S.expectResponse("\x1BP1+r" ++ std.fmt.bytesToHex("TN", .upper) ++ "=" ++
        std.fmt.bytesToHex(max_name, .upper) ++ "\x1B\\");

    // An empty name is silent; "Co" is still answered.
    s.handler.terminfo_name = "";
    s.nextSlice("\x1BP+q" ++ std.fmt.bytesToHex("TN", .upper) ++ ";" ++
        std.fmt.bytesToHex("Co", .upper) ++ "\x1B\\");
    try S.expectResponse("\x1BP1+r" ++ std.fmt.bytesToHex("Co", .upper) ++ "=" ++
        std.fmt.bytesToHex("256", .upper) ++ "\x1B\\");

    // As are names beyond the maximum length.
    const long_name: [Handler.max_terminfo_name_bytes + 1]u8 = @splat('a');
    s.handler.terminfo_name = &long_name;
    s.nextSlice(tn_query);
    try testing.expectEqual(@as(usize, 0), S.calls);
    try testing.expect(!s.handler.semantic_failure);
}

test "DCS command memory is released" {
    var t: Terminal = try .init(
        testing.io,
        testing.allocator,
        .{ .cols = 80, .rows = 24 },
    );
    defer t.deinit(testing.allocator);

    var s: Stream = .init(.{ .allocator = testing.allocator, .handler = .init(&t) });

    // A completed command transfers its allocation to Command; dcsCommand
    // must release it even when there is no write effect.
    s.nextSlice("\x1BP+q536D756C78\x1B\\");

    // An incomplete command remains owned by the handler and must be released
    // when the stream is deinitialized. testing.allocator detects either leak.
    s.nextSlice("\x1BP+q536D756C78");
    s.deinit();
}

test "DECALN screen alignment" {
    var t: Terminal = try .init(testing.io, testing.allocator, .{ .cols = 10, .rows = 3 });
    defer t.deinit(testing.allocator);

    var s: Stream = .init(.{ .allocator = testing.allocator, .handler = .init(&t) });
    defer s.deinit();

    // Run DECALN
    s.nextSlice("\x1B#8");

    // Verify entire screen is filled with 'E'
    const str = try t.plainString(testing.allocator);
    defer testing.allocator.free(str);
    try testing.expectEqualStrings("EEEEEEEEEE\nEEEEEEEEEE\nEEEEEEEEEE", str);

    // Cursor should be at 1,1
    try testing.expectEqual(@as(usize, 0), t.screens.active.cursor.x);
    try testing.expectEqual(@as(usize, 0), t.screens.active.cursor.y);
}

test "full reset" {
    var t: Terminal = try .init(testing.io, testing.allocator, .{ .cols = 80, .rows = 24 });
    defer t.deinit(testing.allocator);

    var s: Stream = .init(.{ .allocator = testing.allocator, .handler = .init(&t) });
    defer s.deinit();

    // Make some changes
    s.nextSlice("Hello");
    s.nextSlice("\x1B[10;20H");
    s.nextSlice("\x1B[5;20r"); // Set scroll region
    s.nextSlice("\x1B[?7l"); // Disable wraparound
    s.nextSlice("\x1B_25a1;r;cp=e0a0;AAAAAAAAAAAAAA==\x1B\\");
    try testing.expect(t.glyph_glossary.contains(0xE0A0));

    // Full reset
    s.nextSlice("\x1Bc");

    // Verify reset state
    try testing.expectEqual(@as(usize, 0), t.screens.active.cursor.x);
    try testing.expectEqual(@as(usize, 0), t.screens.active.cursor.y);
    try testing.expectEqual(@as(usize, 0), t.scrolling_region.top);
    try testing.expectEqual(@as(usize, 23), t.scrolling_region.bottom);
    try testing.expect(t.modes.get(.wraparound));
    try testing.expect(!t.glyph_glossary.contains(0xE0A0));
}

test "glyph protocol APC with write_pty callback" {
    if (comptime !build_options.glyph_protocol) return error.SkipZigTest;

    var t: Terminal = try .init(testing.io, testing.allocator, .{ .cols = 80, .rows = 24 });
    defer t.deinit(testing.allocator);

    const S = struct {
        var last_response: ?[:0]const u8 = null;
        fn writePty(_: *Handler, data: []const u8) void {
            if (last_response) |old| testing.allocator.free(old);
            last_response = testing.allocator.dupeSentinel(u8, data, 0) catch @panic("OOM");
        }
    };
    S.last_response = null;
    defer if (S.last_response) |old| testing.allocator.free(old);

    var handler: Handler = .init(&t);
    handler.effects.write_pty = &S.writePty;

    var s: Stream = .init(.{ .allocator = testing.allocator, .handler = handler });
    defer s.deinit();

    s.nextSlice("\x1B_25a1;s\x1B\\");
    try testing.expectEqualStrings("\x1B_25a1;s;fmt=glyf\x1B\\", S.last_response.?);

    s.nextSlice("\x1B_25a1;r;cp=e0a0;AAAAAAAAAAAAAA==\x1B\\");
    try testing.expectEqualStrings("\x1B_25a1;r;cp=e0a0;status=0\x1B\\", S.last_response.?);
    try testing.expect(t.glyph_glossary.contains(0xE0A0));
}

test "ignores query actions" {
    var t: Terminal = try .init(testing.io, testing.allocator, .{ .cols = 80, .rows = 24 });
    defer t.deinit(testing.allocator);

    var s: Stream = .init(.{ .allocator = testing.allocator, .handler = .init(&t) });
    defer s.deinit();

    // These should be ignored without error
    s.nextSlice("\x1B[c"); // Device attributes
    s.nextSlice("\x1B[5n"); // Device status report
    s.nextSlice("\x1B[6n"); // Cursor position report
    s.nextSlice("\x1B]4;0;?\x1B\\"); // OSC color query
    s.nextSlice("\x1B]21;foreground=?\x1B\\"); // Kitty color query
    s.nextSlice("\x1B]52;c;%%%invalid-base64%%%\x1B\\");
    s.nextSlice("\x1B_Ga=p,i=999\x1B\\"); // Missing Kitty image
    s.nextSlice("\x1B_25a1;r;cp=41;%%%invalid%%%\x1B\\"); // Rejected glyph

    // Query, malformed input, protocol failure responses, and external-effect
    // failures do not imply that terminal-owned semantic state diverged.
    try testing.expect(!s.handler.semantic_failure);

    // Terminal should still be functional
    s.nextSlice("Test");
    const str = try t.plainString(testing.allocator);
    defer testing.allocator.free(str);
    try testing.expectEqualStrings("Test", str);
}

test "OSC 4 set and reset palette" {
    var t: Terminal = try .init(testing.io, testing.allocator, .{ .cols = 10, .rows = 10 });
    defer t.deinit(testing.allocator);

    var s: Stream = .init(.{ .allocator = testing.allocator, .handler = .init(&t) });
    defer s.deinit();

    // Save default color
    const default_color_0 = t.colors.palette.original[0];

    // Set color 0 to red
    s.nextSlice("\x1b]4;0;rgb:ff/00/00\x1b\\");
    try testing.expectEqual(@as(u8, 0xff), t.colors.palette.current[0].r);
    try testing.expectEqual(@as(u8, 0x00), t.colors.palette.current[0].g);
    try testing.expectEqual(@as(u8, 0x00), t.colors.palette.current[0].b);
    try testing.expect(t.colors.palette.mask.isSet(0));

    // Reset color 0
    s.nextSlice("\x1b]104;0\x1b\\");
    try testing.expectEqual(default_color_0, t.colors.palette.current[0]);
    try testing.expect(!t.colors.palette.mask.isSet(0));
}

test "OSC 104 reset all palette colors" {
    var t: Terminal = try .init(testing.io, testing.allocator, .{ .cols = 10, .rows = 10 });
    defer t.deinit(testing.allocator);

    var s: Stream = .init(.{ .allocator = testing.allocator, .handler = .init(&t) });
    defer s.deinit();

    // Set multiple colors
    s.nextSlice("\x1b]4;0;rgb:ff/00/00\x1b\\");
    s.nextSlice("\x1b]4;1;rgb:00/ff/00\x1b\\");
    s.nextSlice("\x1b]4;2;rgb:00/00/ff\x1b\\");
    try testing.expect(t.colors.palette.mask.isSet(0));
    try testing.expect(t.colors.palette.mask.isSet(1));
    try testing.expect(t.colors.palette.mask.isSet(2));

    // Reset all palette colors
    s.nextSlice("\x1b]104\x1b\\");
    try testing.expectEqual(t.colors.palette.original[0], t.colors.palette.current[0]);
    try testing.expectEqual(t.colors.palette.original[1], t.colors.palette.current[1]);
    try testing.expectEqual(t.colors.palette.original[2], t.colors.palette.current[2]);
    try testing.expect(!t.colors.palette.mask.isSet(0));
    try testing.expect(!t.colors.palette.mask.isSet(1));
    try testing.expect(!t.colors.palette.mask.isSet(2));
}

test "OSC 10 set and reset foreground color" {
    var t: Terminal = try .init(testing.io, testing.allocator, .{ .cols = 10, .rows = 10 });
    defer t.deinit(testing.allocator);

    var s: Stream = .init(.{ .allocator = testing.allocator, .handler = .init(&t) });
    defer s.deinit();

    // Initially unset
    try testing.expect(t.colors.foreground.get() == null);

    // Set foreground to red
    s.nextSlice("\x1b]10;rgb:ff/00/00\x1b\\");
    const fg = t.colors.foreground.get().?;
    try testing.expectEqual(@as(u8, 0xff), fg.r);
    try testing.expectEqual(@as(u8, 0x00), fg.g);
    try testing.expectEqual(@as(u8, 0x00), fg.b);

    // Reset foreground
    s.nextSlice("\x1b]110\x1b\\");
    try testing.expect(t.colors.foreground.get() == null);
}

test "OSC 11 set and reset background color" {
    var t: Terminal = try .init(testing.io, testing.allocator, .{ .cols = 10, .rows = 10 });
    defer t.deinit(testing.allocator);

    var s: Stream = .init(.{ .allocator = testing.allocator, .handler = .init(&t) });
    defer s.deinit();

    const default: color.RGB = .{ .r = 0x10, .g = 0x20, .b = 0x30 };
    t.colors.background.default = default;

    // Set background to green
    s.nextSlice("\x1b]11;rgb:00/ff/00\x1b\\");
    const bg = t.colors.background.get().?;
    try testing.expectEqual(@as(u8, 0x00), bg.r);
    try testing.expectEqual(@as(u8, 0xff), bg.g);
    try testing.expectEqual(@as(u8, 0x00), bg.b);

    // Reset background
    s.nextSlice("\x1b]111\x1b\\");
    try testing.expectEqual(default, t.colors.background.get().?);
    try testing.expectEqual(null, t.colors.background.override);

    // A reset color continues to follow later configuration changes.
    const updated: color.RGB = .{ .r = 0x40, .g = 0x50, .b = 0x60 };
    t.colors.background.default = updated;
    try testing.expectEqual(updated, t.colors.background.get().?);
}

test "OSC 12 set and reset cursor color" {
    var t: Terminal = try .init(testing.io, testing.allocator, .{ .cols = 10, .rows = 10 });
    defer t.deinit(testing.allocator);

    var s: Stream = .init(.{ .allocator = testing.allocator, .handler = .init(&t) });
    defer s.deinit();

    // Set cursor to blue
    s.nextSlice("\x1b]12;rgb:00/00/ff\x1b\\");
    const cursor = t.colors.cursor.get().?;
    try testing.expectEqual(@as(u8, 0x00), cursor.r);
    try testing.expectEqual(@as(u8, 0x00), cursor.g);
    try testing.expectEqual(@as(u8, 0xff), cursor.b);

    // Reset cursor
    s.nextSlice("\x1b]112\x1b\\");
    // After reset, cursor might be null (using default)
}

test "OSC color query responses" {
    var t: Terminal = try .init(testing.io, testing.allocator, .{ .cols = 10, .rows = 10 });
    defer t.deinit(testing.allocator);

    const S = struct {
        var last_response: ?[:0]const u8 = null;

        fn reset() void {
            if (last_response) |old| testing.allocator.free(old);
            last_response = null;
        }

        fn writePty(_: *Handler, data: []const u8) void {
            reset();
            last_response = testing.allocator.dupeSentinel(u8, data, 0) catch @panic("OOM");
        }
    };
    S.last_response = null;
    defer S.reset();

    var handler: Handler = .init(&t);
    handler.effects.write_pty = &S.writePty;

    var s: Stream = .init(.{ .allocator = testing.allocator, .handler = handler });
    defer s.deinit();

    s.nextSlice("\x1b]10;?\x1b\\");
    try testing.expect(S.last_response == null);

    s.nextSlice("\x1b]11;?\x1b\\");
    try testing.expect(S.last_response == null);

    s.nextSlice("\x1b]4;2;rgb:12/34/56;2;?\x1b\\");
    try testing.expectEqualStrings(
        "\x1b]4;2;rgb:1212/3434/5656\x1b\\",
        S.last_response.?,
    );

    s.nextSlice("\x1b]10;rgb:01/02/03\x1b\\");
    s.nextSlice("\x1b]11;rgb:04/05/06\x1b\\");
    s.nextSlice("\x1b]12;rgb:07/08/09\x1b\\");
    s.nextSlice("\x1b]10;?;?;?\x1b\\");
    try testing.expectEqualStrings(
        "\x1b]10;rgb:0101/0202/0303\x1b\\" ++
            "\x1b]11;rgb:0404/0505/0606\x1b\\" ++
            "\x1b]12;rgb:0707/0808/0909\x1b\\",
        S.last_response.?,
    );

    s.nextSlice("\x1b]112\x1b\\");
    s.nextSlice("\x1b]12;?\x07");
    try testing.expectEqualStrings(
        "\x1b]12;rgb:0101/0202/0303\x07",
        S.last_response.?,
    );
}

test "kitty color protocol set palette" {
    var t: Terminal = try .init(testing.io, testing.allocator, .{ .cols = 10, .rows = 10 });
    defer t.deinit(testing.allocator);

    var s: Stream = .init(.{ .allocator = testing.allocator, .handler = .init(&t) });
    defer s.deinit();

    // Set palette color 5 to magenta using kitty protocol
    s.nextSlice("\x1b]21;5=rgb:ff/00/ff\x1b\\");
    try testing.expectEqual(@as(u8, 0xff), t.colors.palette.current[5].r);
    try testing.expectEqual(@as(u8, 0x00), t.colors.palette.current[5].g);
    try testing.expectEqual(@as(u8, 0xff), t.colors.palette.current[5].b);
    try testing.expect(t.colors.palette.mask.isSet(5));
    try testing.expect(t.flags.dirty.palette);
}

test "kitty color protocol reset palette" {
    var t: Terminal = try .init(testing.io, testing.allocator, .{ .cols = 10, .rows = 10 });
    defer t.deinit(testing.allocator);

    var s: Stream = .init(.{ .allocator = testing.allocator, .handler = .init(&t) });
    defer s.deinit();

    // Set and then reset palette color
    const original = t.colors.palette.original[7];
    s.nextSlice("\x1b]21;7=rgb:aa/bb/cc\x1b\\");
    try testing.expect(t.colors.palette.mask.isSet(7));

    s.nextSlice("\x1b]21;7=\x1b\\");
    try testing.expectEqual(original, t.colors.palette.current[7]);
    try testing.expect(!t.colors.palette.mask.isSet(7));
}

test "kitty color protocol set foreground" {
    var t: Terminal = try .init(testing.io, testing.allocator, .{ .cols = 10, .rows = 10 });
    defer t.deinit(testing.allocator);

    var s: Stream = .init(.{ .allocator = testing.allocator, .handler = .init(&t) });
    defer s.deinit();

    // Set foreground using kitty protocol
    s.nextSlice("\x1b]21;foreground=rgb:12/34/56\x1b\\");
    const fg = t.colors.foreground.get().?;
    try testing.expectEqual(@as(u8, 0x12), fg.r);
    try testing.expectEqual(@as(u8, 0x34), fg.g);
    try testing.expectEqual(@as(u8, 0x56), fg.b);
}

test "kitty color protocol set background" {
    var t: Terminal = try .init(testing.io, testing.allocator, .{ .cols = 10, .rows = 10 });
    defer t.deinit(testing.allocator);

    var s: Stream = .init(.{ .allocator = testing.allocator, .handler = .init(&t) });
    defer s.deinit();

    // Set background using kitty protocol
    s.nextSlice("\x1b]21;background=rgb:78/9a/bc\x1b\\");
    const bg = t.colors.background.get().?;
    try testing.expectEqual(@as(u8, 0x78), bg.r);
    try testing.expectEqual(@as(u8, 0x9a), bg.g);
    try testing.expectEqual(@as(u8, 0xbc), bg.b);
}

test "kitty color protocol set cursor" {
    var t: Terminal = try .init(testing.io, testing.allocator, .{ .cols = 10, .rows = 10 });
    defer t.deinit(testing.allocator);

    var s: Stream = .init(.{ .allocator = testing.allocator, .handler = .init(&t) });
    defer s.deinit();

    // Set cursor using kitty protocol
    s.nextSlice("\x1b]21;cursor=rgb:de/f0/12\x1b\\");
    const cursor = t.colors.cursor.get().?;
    try testing.expectEqual(@as(u8, 0xde), cursor.r);
    try testing.expectEqual(@as(u8, 0xf0), cursor.g);
    try testing.expectEqual(@as(u8, 0x12), cursor.b);
}

test "kitty color protocol reset foreground" {
    var t: Terminal = try .init(testing.io, testing.allocator, .{ .cols = 10, .rows = 10 });
    defer t.deinit(testing.allocator);

    var s: Stream = .init(.{ .allocator = testing.allocator, .handler = .init(&t) });
    defer s.deinit();

    // Set and reset foreground
    s.nextSlice("\x1b]21;foreground=rgb:11/22/33\x1b\\");
    try testing.expect(t.colors.foreground.get() != null);

    s.nextSlice("\x1b]21;foreground=\x1b\\");
    // After reset, should be unset
    try testing.expect(t.colors.foreground.get() == null);
}

test "kitty color protocol query responses" {
    var t: Terminal = try .init(testing.io, testing.allocator, .{ .cols = 10, .rows = 10 });
    defer t.deinit(testing.allocator);

    const S = struct {
        var last_response: ?[:0]const u8 = null;

        fn reset() void {
            if (last_response) |old| testing.allocator.free(old);
            last_response = null;
        }

        fn writePty(_: *Handler, data: []const u8) void {
            reset();
            last_response = testing.allocator.dupeSentinel(u8, data, 0) catch @panic("OOM");
        }
    };
    S.last_response = null;
    defer S.reset();

    var handler: Handler = .init(&t);
    handler.effects.write_pty = &S.writePty;

    var s: Stream = .init(.{ .allocator = testing.allocator, .handler = handler });
    defer s.deinit();

    s.nextSlice("\x1b]21;background=?\x1b\\");
    try testing.expectEqualStrings(
        "\x1b]21;background=\x1b\\",
        S.last_response.?,
    );

    s.nextSlice("\x1b]21;foreground=rgb:12/34/56;2=rgb:aa/bb/cc\x1b\\");
    s.nextSlice("\x1b]21;foreground=?;background=?;2=?\x1b\\");
    try testing.expectEqualStrings(
        "\x1b]21;foreground=rgb:12/34/56;background=;2=rgb:aa/bb/cc\x1b\\",
        S.last_response.?,
    );
}

test "palette dirty flag set on color change" {
    var t: Terminal = try .init(testing.io, testing.allocator, .{ .cols = 10, .rows = 10 });
    defer t.deinit(testing.allocator);

    var s: Stream = .init(.{ .allocator = testing.allocator, .handler = .init(&t) });
    defer s.deinit();

    // Clear dirty flag
    t.flags.dirty.palette = false;

    // Setting palette color should set dirty flag
    s.nextSlice("\x1b]4;0;rgb:ff/00/00\x1b\\");
    try testing.expect(t.flags.dirty.palette);

    // Clear and test reset
    t.flags.dirty.palette = false;
    s.nextSlice("\x1b]104;0\x1b\\");
    try testing.expect(t.flags.dirty.palette);

    // Clear and test kitty protocol
    t.flags.dirty.palette = false;
    s.nextSlice("\x1b]21;1=rgb:00/ff/00\x1b\\");
    try testing.expect(t.flags.dirty.palette);
}

test "semantic prompt fresh line" {
    var t: Terminal = try .init(testing.io, testing.allocator, .{ .cols = 10, .rows = 10 });
    defer t.deinit(testing.allocator);

    var s: Stream = .init(.{ .allocator = testing.allocator, .handler = .init(&t) });
    defer s.deinit();

    s.nextSlice("Hello");
    s.nextSlice("\x1b]133;L\x07");
    try testing.expectEqual(@as(usize, 0), t.screens.active.cursor.x);
    try testing.expectEqual(@as(usize, 1), t.screens.active.cursor.y);
}

test "semantic prompt fresh line new prompt" {
    var t: Terminal = try .init(testing.io, testing.allocator, .{ .cols = 10, .rows = 10 });
    defer t.deinit(testing.allocator);

    var s: Stream = .init(.{ .allocator = testing.allocator, .handler = .init(&t) });
    defer s.deinit();

    // Write some text and then send OSC 133;A (fresh_line_new_prompt)
    s.nextSlice("Hello");
    s.nextSlice("\x1b]133;A\x07");

    // Should do a fresh line (carriage return + index)
    try testing.expectEqual(@as(usize, 0), t.screens.active.cursor.x);
    try testing.expectEqual(@as(usize, 1), t.screens.active.cursor.y);

    // Should set cursor semantic_content to prompt
    try testing.expectEqual(.prompt, t.screens.active.cursor.semantic_content);

    // Test with redraw option
    s.nextSlice("prompt$ ");
    s.nextSlice("\x1b]133;A;redraw=1\x07");
    try testing.expect(t.flags.shell_redraws_prompt == .true);
}

test "semantic prompt end of input, then start output" {
    var t: Terminal = try .init(testing.io, testing.allocator, .{ .cols = 10, .rows = 10 });
    defer t.deinit(testing.allocator);

    var s: Stream = .init(.{ .allocator = testing.allocator, .handler = .init(&t) });
    defer s.deinit();

    // Write some text and then send OSC 133;A (fresh_line_new_prompt)
    s.nextSlice("Hello");
    s.nextSlice("\x1b]133;A\x07");
    s.nextSlice("prompt$ ");
    s.nextSlice("\x1b]133;B\x07");
    try testing.expectEqual(.input, t.screens.active.cursor.semantic_content);
    s.nextSlice("\x1b]133;C\x07");
    try testing.expectEqual(.output, t.screens.active.cursor.semantic_content);
}

test "semantic prompt prompt_start" {
    var t: Terminal = try .init(testing.io, testing.allocator, .{ .cols = 10, .rows = 10 });
    defer t.deinit(testing.allocator);

    var s: Stream = .init(.{ .allocator = testing.allocator, .handler = .init(&t) });
    defer s.deinit();

    // Write some text
    s.nextSlice("Hello");

    // OSC 133;P marks the start of a prompt (without fresh line behavior)
    s.nextSlice("\x1b]133;P\x07");
    try testing.expectEqual(.prompt, t.screens.active.cursor.semantic_content);
    try testing.expectEqual(@as(usize, 5), t.screens.active.cursor.x);
    try testing.expectEqual(@as(usize, 0), t.screens.active.cursor.y);
}

test "semantic prompt new_command" {
    var t: Terminal = try .init(testing.io, testing.allocator, .{ .cols = 10, .rows = 10 });
    defer t.deinit(testing.allocator);

    var s: Stream = .init(.{ .allocator = testing.allocator, .handler = .init(&t) });
    defer s.deinit();

    // Write some text
    s.nextSlice("Hello");
    s.nextSlice("\x1b]133;N\x07");

    // Should behave like fresh_line_new_prompt - cursor moves to column 0
    // on next line since we had content
    try testing.expectEqual(@as(usize, 0), t.screens.active.cursor.x);
    try testing.expectEqual(@as(usize, 1), t.screens.active.cursor.y);
    try testing.expectEqual(.prompt, t.screens.active.cursor.semantic_content);
}

test "semantic prompt new_command at column zero" {
    var t: Terminal = try .init(testing.io, testing.allocator, .{ .cols = 10, .rows = 10 });
    defer t.deinit(testing.allocator);

    var s: Stream = .init(.{ .allocator = testing.allocator, .handler = .init(&t) });
    defer s.deinit();

    // OSC 133;N when already at column 0 should stay on same line
    s.nextSlice("\x1b]133;N\x07");
    try testing.expectEqual(@as(usize, 0), t.screens.active.cursor.x);
    try testing.expectEqual(@as(usize, 0), t.screens.active.cursor.y);
    try testing.expectEqual(.prompt, t.screens.active.cursor.semantic_content);
}

test "semantic prompt end_prompt_start_input_terminate_eol clears on linefeed" {
    var t: Terminal = try .init(testing.io, testing.allocator, .{ .cols = 10, .rows = 10 });
    defer t.deinit(testing.allocator);

    var s: Stream = .init(.{ .allocator = testing.allocator, .handler = .init(&t) });
    defer s.deinit();

    // Set input terminated by EOL
    s.nextSlice("\x1b]133;I\x07");
    try testing.expectEqual(.input, t.screens.active.cursor.semantic_content);

    // Linefeed should reset semantic content to output
    s.nextSlice("\n");
    try testing.expectEqual(.output, t.screens.active.cursor.semantic_content);
}

test "bell effect callback" {
    var t: Terminal = try .init(testing.io, testing.allocator, .{ .cols = 80, .rows = 24 });
    defer t.deinit(testing.allocator);

    // Test bell with null callback (default readonly effects) doesn't crash
    {
        var s: Stream = .init(.{ .allocator = testing.allocator, .handler = .init(&t) });
        defer s.deinit();

        s.nextSlice("\x07");

        // Terminal should still be functional after bell
        s.nextSlice("AfterBell");
        const str = try t.plainString(testing.allocator);
        defer testing.allocator.free(str);
        try testing.expectEqualStrings("AfterBell", str);
    }

    t.fullReset();

    // Test bell with a callback
    {
        const S = struct {
            var bell_count: usize = 0;
            fn bell(_: *Handler) void {
                bell_count += 1;
            }
        };
        S.bell_count = 0;

        var handler: Handler = .init(&t);
        handler.effects.bell = &S.bell;

        var s: Stream = .init(.{ .allocator = testing.allocator, .handler = handler });
        defer s.deinit();

        s.nextSlice("\x07");
        try testing.expectEqual(@as(usize, 1), S.bell_count);

        s.nextSlice("\x07\x07");
        try testing.expectEqual(@as(usize, 3), S.bell_count);
    }
}

test "desktop_notification effect callback" {
    var t: Terminal = try .init(testing.io, testing.allocator, .{ .cols = 80, .rows = 24 });
    defer t.deinit(testing.allocator);

    // A null callback (the default readonly effects) silently ignores
    // notifications and leaves the terminal usable.
    {
        var s: Stream = .init(.{ .allocator = testing.allocator, .handler = .init(&t) });
        defer s.deinit();

        s.nextSlice("\x1B]9;Ignored\x1B\\AfterNotification");
        const str = try t.plainString(testing.allocator);
        defer testing.allocator.free(str);
        try testing.expectEqualStrings("AfterNotification", str);
    }

    t.fullReset();

    const S = struct {
        var count: usize = 0;
        var last_title: []const u8 = "";
        var last_body: []const u8 = "";

        fn desktopNotification(
            _: *Handler,
            notification: Action.ShowDesktopNotification,
        ) void {
            count += 1;
            last_title = notification.title;
            last_body = notification.body;
        }
    };
    S.count = 0;
    S.last_title = "";
    S.last_body = "";

    var handler: Handler = .init(&t);
    handler.effects.desktop_notification = &S.desktopNotification;

    var s: Stream = .init(.{ .allocator = testing.allocator, .handler = handler });
    defer s.deinit();

    // OSC 9 is split across writes and carries only a body.
    s.nextSlice("\x1B]9;Build ");
    try testing.expectEqual(@as(usize, 0), S.count);
    s.nextSlice("complete\x1B\\");
    try testing.expectEqual(@as(usize, 1), S.count);
    try testing.expectEqualStrings("", S.last_title);
    try testing.expectEqualStrings("Build complete", S.last_body);

    // OSC 777 preserves its separate title and body fields.
    s.nextSlice("\x1B]777;notify;Codex;Needs attention\x07");
    try testing.expectEqual(@as(usize, 2), S.count);
    try testing.expectEqualStrings("Codex", S.last_title);
    try testing.expectEqualStrings("Needs attention", S.last_body);
}

test "resize_window effect callback" {
    var t: Terminal = try .init(testing.io, testing.allocator, .{ .cols = 80, .rows = 24 });
    defer t.deinit(testing.allocator);

    const S = struct {
        var calls: usize = 0;
        var last: Handler.ResizeWindow.Grid = .{ .rows = 0, .columns = 0 };

        fn resizeWindow(_: *Handler, request: Handler.ResizeWindow) void {
            calls += 1;
            switch (request) {
                .grid => |grid| last = grid,
            }
        }
    };
    S.calls = 0;

    var handler: Handler = .init(&t);
    handler.effects.resize_window = &S.resizeWindow;

    var s: Stream = .init(.{ .allocator = testing.allocator, .handler = handler });
    defer s.deinit();

    s.nextSlice("\x1b[8;30;100t");
    try testing.expectEqual(1, S.calls);
    try testing.expectEqual(Handler.ResizeWindow.Grid{ .rows = 30, .columns = 100 }, S.last);

    // An omitted dimension is reported as zero.
    s.nextSlice("\x1b[8;;120t");
    try testing.expectEqual(2, S.calls);
    try testing.expectEqual(Handler.ResizeWindow.Grid{ .rows = 0, .columns = 120 }, S.last);

    // The request alone doesn't resize the terminal.
    try testing.expectEqual(80, t.cols);
    try testing.expectEqual(24, t.rows);
}

test "resize_window without effect" {
    var t: Terminal = try .init(testing.io, testing.allocator, .{ .cols = 80, .rows = 24 });
    defer t.deinit(testing.allocator);

    var s: Stream = .init(.{ .allocator = testing.allocator, .handler = .init(&t) });
    defer s.deinit();

    s.nextSlice("\x1b[8;30;100t");
    try testing.expectEqual(80, t.cols);
    try testing.expectEqual(24, t.rows);
}

test "DECCOLM resized by the effect lays out the rest of the write" {
    var t: Terminal = try .init(testing.io, testing.allocator, .{ .cols = 5, .rows = 3 });
    defer t.deinit(testing.allocator);

    const S = struct {
        fn resizeWindow(h: *Handler, req: Handler.ResizeWindow) void {
            h.terminal.resize(testing.allocator, .{
                .cols = req.grid.columns,
                .rows = h.terminal.rows,
            }) catch unreachable;
        }
    };
    var handler: Handler = .init(&t);
    handler.effects.resize_window = &S.resizeWindow;
    var s: Stream = .init(.{ .allocator = testing.allocator, .handler = handler });
    defer s.deinit();

    // The text after DECCOLM is in the same write, so it must already see 132.
    s.nextSlice("\x1b[?40h\x1b[?3h\x1b[1;132HX");
    try testing.expectEqual(132, t.cols);
    try testing.expectEqual(131, t.screens.active.cursor.x);

    // RIS goes back to 80 columns.
    s.nextSlice("\x1bc");
    try testing.expectEqual(80, t.cols);
}

test "DECCOLM without resize_window effect" {
    var t: Terminal = try .init(testing.io, testing.allocator, .{ .cols = 5, .rows = 3 });
    defer t.deinit(testing.allocator);

    var s: Stream = .init(.{ .allocator = testing.allocator, .handler = .init(&t) });
    defer s.deinit();

    s.nextSlice("old\r\ntext\x1b[?40h\x1b[?3h123456");
    const str = try t.plainString(testing.allocator);
    defer testing.allocator.free(str);
    try testing.expectEqualStrings("12345\n6", str);
}

test "progress_report effect callback" {
    var t: Terminal = try .init(testing.io, testing.allocator, .{ .cols = 80, .rows = 24 });
    defer t.deinit(testing.allocator);

    // A null callback (the default readonly effects) silently ignores reports.
    {
        var s: Stream = .init(.{ .allocator = testing.allocator, .handler = .init(&t) });
        defer s.deinit();
        s.nextSlice("\x1B]9;4;1;25\x1B\\");
    }

    const S = struct {
        var count: usize = 0;
        var last_state: osc.Command.ProgressReport.State = .remove;
        var last_progress: ?u8 = null;

        fn progressReport(_: *Handler, report: osc.Command.ProgressReport) void {
            count += 1;
            last_state = report.state;
            last_progress = report.progress;
        }
    };
    S.count = 0;
    S.last_state = .remove;
    S.last_progress = null;

    var handler: Handler = .init(&t);
    handler.effects.progress_report = &S.progressReport;

    var s: Stream = .init(.{ .allocator = testing.allocator, .handler = handler });
    defer s.deinit();

    const cases = [_]struct {
        sequence: []const u8,
        state: osc.Command.ProgressReport.State,
        progress: ?u8,
    }{
        .{ .sequence = "\x1B]9;4;0;\x1B\\", .state = .remove, .progress = null },
        .{ .sequence = "\x1B]9;4;1;42\x07", .state = .set, .progress = 42 },
        .{ .sequence = "\x1B]9;4;2;7\x1B\\", .state = .@"error", .progress = 7 },
        .{ .sequence = "\x1B]9;4;3\x1B\\", .state = .indeterminate, .progress = null },
        .{ .sequence = "\x1B]9;4;4;75\x1B\\", .state = .pause, .progress = 75 },
    };

    for (cases, 1..) |case, expected_count| {
        // Split each sequence to verify parsing survives PTY read boundaries.
        const midpoint = case.sequence.len / 2;
        s.nextSlice(case.sequence[0..midpoint]);
        try testing.expectEqual(expected_count - 1, S.count);
        s.nextSlice(case.sequence[midpoint..]);
        try testing.expectEqual(expected_count, S.count);
        try testing.expectEqual(case.state, S.last_state);
        try testing.expectEqual(case.progress, S.last_progress);
    }

    // A full reset (RIS) removes any active progress bar.
    s.nextSlice("\x1B]9;4;1;50\x1B\\");
    try testing.expectEqual(@as(usize, cases.len + 1), S.count);
    try testing.expectEqual(osc.Command.ProgressReport.State.set, S.last_state);
    s.nextSlice("\x1Bc");
    try testing.expectEqual(@as(usize, cases.len + 2), S.count);
    try testing.expectEqual(osc.Command.ProgressReport.State.remove, S.last_state);
    try testing.expectEqual(@as(?u8, null), S.last_progress);
}

test "program_status effect callback" {
    var t: Terminal = try .init(testing.io, testing.allocator, .{ .cols = 80, .rows = 24 });
    defer t.deinit(testing.allocator);

    const S = struct {
        var count: usize = 0;
        var last_state: ?osc.Command.ProgramStatus.State = null;
        var last_id: [64]u8 = undefined;
        var last_id_len: ?usize = null;
        var last_message: [64]u8 = undefined;
        var last_message_len: ?usize = null;
        var written: [128]u8 = undefined;
        var written_len: usize = 0;

        fn reset() void {
            count = 0;
            last_state = null;
            last_id_len = null;
            last_message_len = null;
            written_len = 0;
        }

        fn programStatus(_: *Handler, report: osc.Command.ProgramStatus.Report) void {
            count += 1;
            last_state = report.state;
            last_id_len = if (report.readOption(.id)) |v| copy(&last_id, v) else null;
            var message: std.Io.Writer = .fixed(&last_message);
            report.writeText(.msg, &message) catch unreachable;
            last_message_len = message.buffered().len;
        }

        fn writePty(_: *Handler, data: []const u8) void {
            written_len += copy(written[written_len..], data);
        }

        fn copy(dst: []u8, src: []const u8) usize {
            @memcpy(dst[0..src.len], src);
            return src.len;
        }
    };

    // Without a callback, reports are ignored and the query isn't
    // answered so the program sees the protocol as unsupported.
    {
        S.reset();
        var handler: Handler = .init(&t);
        handler.effects.write_pty = &S.writePty;
        var s: Stream = .init(.{ .allocator = testing.allocator, .handler = handler });
        defer s.deinit();
        s.nextSlice("\x1B]7501;?\x1B\\\x1B]7501;state=idle\x1B\\");
        try testing.expectEqual(@as(usize, 0), S.written_len);
    }

    S.reset();
    var handler: Handler = .init(&t);
    handler.effects.write_pty = &S.writePty;
    handler.effects.program_status = &S.programStatus;
    var s: Stream = .init(.{ .allocator = testing.allocator, .handler = handler });
    defer s.deinit();

    // The query is answered with `?`, the states and kinds we accept,
    // and the same terminator the query used.
    const reply = "\x1B]7501;?:states=idle,working,done,blocked,error" ++
        ":kinds=permission,question,auth";
    s.nextSlice("\x1B]7501;?\x1B\\");
    try testing.expectEqualStrings(reply ++ "\x1B\\", S.written[0..S.written_len]);
    S.written_len = 0;
    s.nextSlice("\x1B]7501;?\x07");
    try testing.expectEqualStrings(reply ++ "\x07", S.written[0..S.written_len]);
    try testing.expectEqual(@as(usize, 0), S.count);
    S.written_len = 0;

    // A report split across writes. "Syncing photos"
    s.nextSlice("\x1B]7501;state=working:id=sync:msg=U3lu");
    try testing.expectEqual(@as(usize, 0), S.count);
    s.nextSlice("Y2luZyBwaG90b3M=\x1B\\");
    try testing.expectEqual(@as(usize, 1), S.count);
    try testing.expectEqual(.working, S.last_state.?);
    try testing.expectEqualStrings("sync", S.last_id[0..S.last_id_len.?]);
    try testing.expectEqualStrings("Syncing photos", S.last_message[0..S.last_message_len.?]);

    // A full reset clears every record.
    s.nextSlice("\x1Bc");
    try testing.expectEqual(@as(usize, 2), S.count);
    try testing.expectEqual(.clear, S.last_state.?);
    try testing.expect(S.last_id_len == null);
    try testing.expectEqual(@as(?usize, 0), S.last_message_len);

    // Nothing from the reports was echoed back.
    try testing.expectEqual(@as(usize, 0), S.written_len);
}

test "semantic_prompt effect callback" {
    var t: Terminal = try .init(testing.io, testing.allocator, .{ .cols = 80, .rows = 24 });
    defer t.deinit(testing.allocator);

    // A null callback (the default readonly effects) silently ignores events.
    {
        var s: Stream = .init(.{ .allocator = testing.allocator, .handler = .init(&t) });
        defer s.deinit();
        s.nextSlice("\x1B]133;C;cmdline_url=ls\x1B\\");
    }

    const S = struct {
        var count: usize = 0;
        var last: Handler.SemanticPrompt = .{ .kind = .invalid };
        var last_cursor_x: usize = 0;
        var command_buf: [64]u8 = undefined;
        var err_buf: [64]u8 = undefined;

        fn semanticPrompt(handler: *Handler, event: Handler.SemanticPrompt) void {
            count += 1;
            last = event;
            last_cursor_x = handler.terminal.screens.active.cursor.x;

            // The strings are borrowed, so copy them.
            @memcpy(command_buf[0..event.command.len], event.command);
            last.command = command_buf[0..event.command.len];
            @memcpy(err_buf[0..event.err.len], event.err);
            last.err = err_buf[0..event.err.len];
        }
    };
    S.count = 0;

    var handler: Handler = .init(&t);
    handler.effects.semantic_prompt = &S.semanticPrompt;

    var s: Stream = .init(.{ .allocator = testing.allocator, .handler = handler });
    defer s.deinit();

    // The effect fires after the terminal applied the fresh line.
    s.nextSlice("abc");
    s.nextSlice("\x1B]133;A\x07");
    try testing.expectEqual(@as(usize, 1), S.count);
    try testing.expectEqual(Handler.SemanticPrompt.Kind.prompt_start, S.last.kind);
    try testing.expectEqual(Handler.SemanticPrompt.PromptKind.primary, S.last.prompt_kind);
    try testing.expectEqual(@as(usize, 0), S.last_cursor_x);

    s.nextSlice("\x1B]133;P;k=r\x07");
    try testing.expectEqual(@as(usize, 2), S.count);
    try testing.expectEqual(Handler.SemanticPrompt.Kind.prompt_start, S.last.kind);
    try testing.expectEqual(Handler.SemanticPrompt.PromptKind.right, S.last.prompt_kind);

    s.nextSlice("\x1B]133;P;k=c\x07");
    try testing.expectEqual(@as(usize, 3), S.count);
    try testing.expectEqual(Handler.SemanticPrompt.PromptKind.continuation, S.last.prompt_kind);

    s.nextSlice("\x1B]133;P;k=s\x07");
    try testing.expectEqual(@as(usize, 4), S.count);
    try testing.expectEqual(Handler.SemanticPrompt.PromptKind.secondary, S.last.prompt_kind);

    // An unknown prompt kind is primary.
    s.nextSlice("\x1B]133;P;k=x\x07");
    try testing.expectEqual(@as(usize, 5), S.count);
    try testing.expectEqual(Handler.SemanticPrompt.PromptKind.primary, S.last.prompt_kind);

    s.nextSlice("\x1B]133;N\x07");
    try testing.expectEqual(@as(usize, 6), S.count);
    try testing.expectEqual(Handler.SemanticPrompt.Kind.prompt_start, S.last.kind);
    try testing.expectEqual(Handler.SemanticPrompt.PromptKind.primary, S.last.prompt_kind);

    s.nextSlice("\x1B]133;B\x07");
    try testing.expectEqual(@as(usize, 7), S.count);
    try testing.expectEqual(Handler.SemanticPrompt.Kind.input_start, S.last.kind);

    s.nextSlice("\x1B]133;I\x07");
    try testing.expectEqual(@as(usize, 8), S.count);
    try testing.expectEqual(Handler.SemanticPrompt.Kind.input_start, S.last.kind);

    s.nextSlice("\x1B]133;C;cmdline_url=ls%20-la\x07");
    try testing.expectEqual(@as(usize, 9), S.count);
    try testing.expectEqual(Handler.SemanticPrompt.Kind.output_start, S.last.kind);
    try testing.expectEqualStrings("ls -la", S.last.command);

    s.nextSlice("\x1B]133;C;cmdline='echo hi'\x07");
    try testing.expectEqual(@as(usize, 10), S.count);
    try testing.expectEqualStrings("echo hi", S.last.command);

    // No command line, and an undecodable one, are both empty.
    s.nextSlice("\x1B]133;C\x07");
    try testing.expectEqual(@as(usize, 11), S.count);
    try testing.expectEqual(Handler.SemanticPrompt.Kind.output_start, S.last.kind);
    try testing.expectEqualStrings("", S.last.command);

    s.nextSlice("\x1B]133;C;cmdline='bad\x07");
    try testing.expectEqual(@as(usize, 12), S.count);
    try testing.expectEqualStrings("", S.last.command);

    s.nextSlice("\x1B]133;D;1\x07");
    try testing.expectEqual(@as(usize, 13), S.count);
    try testing.expectEqual(Handler.SemanticPrompt.Kind.command_end, S.last.kind);
    try testing.expectEqual(@as(?i32, 1), S.last.exit_code);
    try testing.expectEqualStrings("", S.last.err);

    s.nextSlice("\x1B]133;D\x07");
    try testing.expectEqual(@as(usize, 14), S.count);
    try testing.expectEqual(Handler.SemanticPrompt.Kind.command_end, S.last.kind);
    try testing.expectEqual(@as(?i32, null), S.last.exit_code);

    s.nextSlice("\x1B]133;D;-2;err=boom\x07");
    try testing.expectEqual(@as(usize, 15), S.count);
    try testing.expectEqual(@as(?i32, -2), S.last.exit_code);
    try testing.expectEqualStrings("boom", S.last.err);

    // Fresh line alone is layout, not lifecycle.
    s.nextSlice("\x1B]133;L\x07");
    try testing.expectEqual(@as(usize, 15), S.count);

    // Sequences the parser rejects report nothing.
    s.nextSlice("\x1B]133;Lx\x07");
    s.nextSlice("\x1B]133;Z\x07");
    try testing.expectEqual(@as(usize, 15), S.count);
}

test "reset effect callback" {
    var t: Terminal = try .init(testing.io, testing.allocator, .{ .cols = 80, .rows = 24 });
    defer t.deinit(testing.allocator);

    const S = struct {
        var events: [8]u8 = undefined;
        var len: usize = 0;
        var reset_cursor_x: usize = 0;

        fn progressReport(_: *Handler, _: osc.Command.ProgressReport) void {
            events[len] = 'p';
            len += 1;
        }

        fn reset(handler: *Handler) void {
            reset_cursor_x = handler.terminal.screens.active.cursor.x;
            events[len] = 'r';
            len += 1;
        }
    };
    S.len = 0;
    S.reset_cursor_x = 0;

    var handler: Handler = .init(&t);
    handler.effects.progress_report = &S.progressReport;
    handler.effects.reset = &S.reset;

    var s: Stream = .init(.{ .allocator = testing.allocator, .handler = handler });
    defer s.deinit();

    // A soft reset (DECSTR) doesn't report a reset.
    s.nextSlice("\x1B[!p");
    try testing.expectEqualStrings("", S.events[0..S.len]);

    // A full reset reports the progress removal first, and the terminal
    // already reset itself when the reset is reported.
    s.nextSlice("abc\x1Bc");
    try testing.expectEqualStrings("pr", S.events[0..S.len]);
    try testing.expectEqual(@as(usize, 0), S.reset_cursor_x);
}

test "clipboard_write effect callback" {
    var t: Terminal = try .init(testing.io, testing.allocator, .{ .cols = 80, .rows = 24 });
    defer t.deinit(testing.allocator);

    // A null callback (the default readonly effects) silently ignores writes.
    {
        var s: Stream = .init(.{ .allocator = testing.allocator, .handler = .init(&t) });
        defer s.deinit();

        s.nextSlice("\x1B]52;c;aGVsbG8=\x1B\\");

        // Terminal should still be functional after the ignored sequence
        s.nextSlice("AfterClipboard");
        const str = try t.plainString(testing.allocator);
        defer testing.allocator.free(str);
        try testing.expectEqualStrings("AfterClipboard", str);
    }

    t.fullReset();

    const S = struct {
        var count: usize = 0;
        var result: clipboard.Write.Result = .{ .success = .{} };
        var last_location: clipboard.Location = .standard;
        var last_contents_len: usize = 0;
        var last_mime: ?[]u8 = null;
        var last_data: ?[]u8 = null;

        fn clearCapture() void {
            if (last_mime) |value| testing.allocator.free(value);
            if (last_data) |value| testing.allocator.free(value);
            last_mime = null;
            last_data = null;
            last_contents_len = 0;
        }

        fn clipboardWrite(_: *Handler, write: clipboard.Write) void {
            clearCapture();
            count += 1;
            last_location = write.location;
            last_contents_len = write.contents.len;
            if (write.contents.len > 0) {
                last_mime = testing.allocator.dupe(u8, write.contents[0].mime) catch
                    @panic("failed to capture clipboard MIME type");
                last_data = testing.allocator.dupe(u8, write.contents[0].data) catch
                    @panic("failed to capture clipboard data");
            }
            write.reply(result);
        }
    };
    S.count = 0;
    S.result = .denied;
    S.clearCapture();
    defer S.clearCapture();

    var handler: Handler = .init(&t);
    handler.effects.clipboard_write = &S.clipboardWrite;

    var s: Stream = .init(.{ .allocator = testing.allocator, .handler = handler });
    defer s.deinit();

    // Selectors are normalized and payloads are decoded before the callback.
    const cases = [_]struct {
        sequence: []const u8,
        location: clipboard.Location,
        data: []const u8,
    }{
        .{ .sequence = "\x1B]52;c;aGVsbG8=\x1B\\", .location = .standard, .data = "hello" },
        .{ .sequence = "\x1B]52;s;d29ybGQ=\x07", .location = .selection, .data = "world" },
        .{ .sequence = "\x1B]52;p;cHJpbWFyeQ==\x1B\\", .location = .primary, .data = "primary" },
        .{ .sequence = "\x1B]52;0;Y3V0\x1B\\", .location = .standard, .data = "cut" },
        .{ .sequence = "\x1B]52;x;ZmFsbGJhY2s=\x1B\\", .location = .standard, .data = "fallback" },
        .{ .sequence = "\x1B]52;c;YQBi\x1B\\", .location = .standard, .data = "a\x00b" },
        // Missing padding is tolerated for OSC 52 since it has no way
        // to report errors to the client, matching kitty.
        .{ .sequence = "\x1B]52;c;dW5wYWRkZWQ\x1B\\", .location = .standard, .data = "unpadded" },
    };

    for (cases, 1..) |case, expected_count| {
        s.nextSlice(case.sequence);
        try testing.expectEqual(expected_count, S.count);
        try testing.expectEqual(case.location, S.last_location);
        try testing.expectEqual(@as(usize, 1), S.last_contents_len);
        try testing.expectEqualStrings("text/plain", S.last_mime.?);
        try testing.expectEqualSlices(u8, case.data, S.last_data.?);
    }

    // Empty data is a clear, represented by an empty contents slice.
    s.nextSlice("\x1B]52;s;\x1B\\");
    try testing.expectEqual(@as(usize, cases.len + 1), S.count);
    try testing.expectEqual(clipboard.Location.selection, S.last_location);
    try testing.expectEqual(@as(usize, 0), S.last_contents_len);
    try testing.expect(S.last_mime == null);
    try testing.expect(S.last_data == null);

    // Reads and malformed base64 are ignored. The whole request is
    // discarded on invalid characters (including whitespace) rather
    // than decoding around them, per the Kitty clipboard spec that
    // governs OSC 52 base64 handling.
    s.nextSlice("\x1B]52;c;?\x1B\\");
    s.nextSlice("\x1B]52;c;***\x1B\\");
    s.nextSlice("\x1B]52;c;SGVs!!!bG8=\x1B\\");
    s.nextSlice("\x1B]52;c;aGVs bG8=\x1B\\");
    try testing.expectEqual(@as(usize, cases.len + 1), S.count);

    // OSC 1337 Copy shares the normalized clipboard write path.
    s.nextSlice("\x1B]1337;Copy=:aVRlcm0y\x1B\\");
    try testing.expectEqual(@as(usize, cases.len + 2), S.count);
    try testing.expectEqual(clipboard.Location.standard, S.last_location);
    try testing.expectEqualStrings("text/plain", S.last_mime.?);
    try testing.expectEqualStrings("iTerm2", S.last_data.?);

    // Parsing across write boundaries still invokes exactly one atomic write.
    s.nextSlice("\x1B]52;p;ZnJh");
    s.nextSlice("Z21lbnRlZA==\x1B");
    s.nextSlice("\\");
    try testing.expectEqual(@as(usize, cases.len + 3), S.count);
    try testing.expectEqual(clipboard.Location.primary, S.last_location);
    try testing.expectEqualStrings("text/plain", S.last_mime.?);
    try testing.expectEqualStrings("fragmented", S.last_data.?);

    // Reply results are intentionally ignored for protocols without a
    // write acknowledgement. The denied reply above did not stop later writes.
    try testing.expect(S.result == .denied);
}

test "clipboard_read effect callback" {
    var t: Terminal = try .init(testing.io, testing.allocator, .{ .cols = 80, .rows = 24 });
    defer t.deinit(testing.allocator);

    const S = struct {
        var written: std.ArrayList(u8) = .empty;
        var count: usize = 0;
        var last_location: clipboard.Location = .standard;
        var last_mimes: []const []const u8 = &.{};
        var last_list: bool = true;
        var last_name: []const u8 = "unset";
        var last_granted: bool = true;
        var last_can_remember: bool = true;
        var result: ?clipboard.Read.Result = .{ .success = .{ .contents = &.{.{
            .mime = "text/plain",
            .data = "hello",
        }} } };
        var reply_twice: bool = false;

        fn writePty(_: *Handler, data: []const u8) void {
            written.appendSlice(testing.allocator, data) catch @panic("OOM");
        }

        fn clipboardRead(_: *Handler, read: clipboard.Read) void {
            count += 1;
            last_location = read.location;
            last_mimes = read.mimes;
            last_list = read.list;
            last_name = read.name;
            last_granted = read.granted;
            last_can_remember = read.can_remember;
            if (result) |r| read.reply(r);
            if (reply_twice) read.reply(.{ .success = .{ .contents = &.{.{
                .mime = "text/plain",
                .data = "again",
            }} } });
        }
    };
    defer S.written.deinit(testing.allocator);

    // A null callback (the default readonly effects) silently ignores reads.
    {
        var handler: Handler = .init(&t);
        handler.effects.write_pty = &S.writePty;
        var s: Stream = .init(.{ .allocator = testing.allocator, .handler = handler });
        defer s.deinit();

        s.nextSlice("\x1B]52;c;?\x1B\\");
        try testing.expectEqual(0, S.written.items.len);
    }

    var handler: Handler = .init(&t);
    handler.effects.write_pty = &S.writePty;
    handler.effects.clipboard_read = &S.clipboardRead;
    var s: Stream = .init(.{ .allocator = testing.allocator, .handler = handler });
    defer s.deinit();

    // Success echoes the normalized selector and request terminator.
    s.nextSlice("\x1B]52;c;?\x1B\\");
    try testing.expectEqual(1, S.count);
    try testing.expectEqual(clipboard.Location.standard, S.last_location);
    try testing.expectEqual(1, S.last_mimes.len);
    try testing.expectEqualStrings("text/plain", S.last_mimes[0]);
    try testing.expect(!S.last_list);
    try testing.expectEqualStrings("", S.last_name);
    try testing.expect(!S.last_granted);
    try testing.expect(!S.last_can_remember);
    try testing.expectEqualStrings("\x1B]52;c;aGVsbG8=\x1B\\", S.written.items);

    S.written.clearRetainingCapacity();
    s.nextSlice("\x1B]52;p;?\x07");
    try testing.expectEqual(clipboard.Location.primary, S.last_location);
    try testing.expectEqualStrings("\x1B]52;p;aGVsbG8=\x07", S.written.items);

    // Only the first text representation is used.
    S.written.clearRetainingCapacity();
    S.result = .{
        .success = .{
            .contents = &.{
                .{ .mime = "image/png", .data = "\x89PNG" },
                .{ .mime = "UTF8_STRING", .data = "hi" },
            },
            // OSC 52 has no session passwords, so remember is ignored.
            .remember = true,
        },
    };
    s.nextSlice("\x1B]52;s;?\x1B\\");
    try testing.expectEqual(clipboard.Location.selection, S.last_location);
    try testing.expectEqualStrings("\x1B]52;s;aGk=\x1B\\", S.written.items);

    // Every failure, no text, and no reply all answer with an empty
    // clipboard.
    for ([_]?clipboard.Read.Result{
        .denied,
        .unsupported,
        .busy,
        .io_error,
        .{ .success = .{} },
        null,
    }) |result| {
        S.written.clearRetainingCapacity();
        S.result = result;
        s.nextSlice("\x1B]52;c;?\x1B\\");
        try testing.expectEqualStrings("\x1B]52;c;\x1B\\", S.written.items);
    }

    // A second reply is ignored.
    S.written.clearRetainingCapacity();
    S.result = .{ .success = .{ .contents = &.{.{ .mime = "text/plain", .data = "hello" }} } };
    S.reply_twice = true;
    s.nextSlice("\x1B]52;c;?\x1B\\");
    try testing.expectEqualStrings("\x1B]52;c;aGVsbG8=\x1B\\", S.written.items);
}

test "clipboard_write allocation failure is ignored" {
    var t: Terminal = try .init(testing.io, testing.allocator, .{ .cols = 80, .rows = 24 });
    defer t.deinit(testing.allocator);

    const S = struct {
        var count: usize = 0;

        fn clipboardWrite(_: *Handler, write: clipboard.Write) void {
            count += 1;
            write.reply(.{ .success = .{} });
        }
    };
    S.count = 0;

    var handler: Handler = .init(&t);
    handler.effects.clipboard_write = &S.clipboardWrite;

    var s: Stream = .init(.{ .allocator = testing.allocator, .handler = handler });
    defer s.deinit();

    // Only the decoded scratch data uses the terminal allocator here. Swap in
    // an allocator that always fails, then restore it before terminal teardown.
    {
        const alloc = t.screens.active.alloc;
        t.screens.active.alloc = testing.failing_allocator;
        defer t.screens.active.alloc = alloc;
        s.nextSlice("\x1B]52;c;aGVsbG8=\x1B\\");
    }
    try testing.expectEqual(@as(usize, 0), S.count);
    try testing.expect(!s.handler.semantic_failure);
}

/// Shared capture state for the Kitty clipboard (OSC 5522) tests below:
/// records every pty response and the most recent clipboard write.
const KittyClipboardCapture = struct {
    var responses: [1024]u8 = undefined;
    var responses_len: usize = 0;

    // Write capture. A null write_result returns without replying.
    var write_count: usize = 0;
    var write_result: ?clipboard.Write.Result = .{ .success = .{} };
    var write_reply_twice: bool = false;
    var last_location: clipboard.Location = .standard;
    var last_contents_len: usize = 0;
    var last_mimes: [8][64]u8 = undefined;
    var last_mime_lens: [8]usize = @splat(0);
    var last_data: [8][256]u8 = undefined;
    var last_data_lens: [8]usize = @splat(0);
    var last_write_name: [64]u8 = undefined;
    var last_write_name_len: usize = 0;
    var last_write_granted: bool = false;
    var last_write_can_remember: bool = false;

    // Read capture. A null read_result returns without replying.
    var read_count: usize = 0;
    var read_result: ?clipboard.Read.Result = null;
    var read_reply_twice: bool = false;
    var last_read_location: clipboard.Location = .standard;
    var last_read_mimes: [8][64]u8 = undefined;
    var last_read_mime_lens: [8]usize = @splat(0);
    var last_read_mimes_len: usize = 0;
    var last_read_list: bool = false;
    var last_read_name: [64]u8 = undefined;
    var last_read_name_len: usize = 0;
    var last_read_granted: bool = false;
    var last_read_can_remember: bool = false;

    fn reset() void {
        responses_len = 0;
        write_count = 0;
        write_result = .{ .success = .{} };
        write_reply_twice = false;
        last_location = .standard;
        last_contents_len = 0;
        last_mime_lens = @splat(0);
        last_data_lens = @splat(0);
        last_write_name_len = 0;
        last_write_granted = false;
        last_write_can_remember = false;
        read_count = 0;
        read_result = null;
        read_reply_twice = false;
        last_read_location = .standard;
        last_read_mime_lens = @splat(0);
        last_read_mimes_len = 0;
        last_read_list = false;
        last_read_name_len = 0;
        last_read_granted = false;
        last_read_can_remember = false;
    }

    fn writePty(_: *Handler, data: []const u8) void {
        @memcpy(responses[responses_len..][0..data.len], data);
        responses_len += data.len;
    }

    fn clipboardWrite(_: *Handler, write: clipboard.Write) void {
        write_count += 1;
        last_location = write.location;
        last_contents_len = write.contents.len;
        for (write.contents[0..@min(write.contents.len, last_mimes.len)], 0..) |content, i| {
            last_mime_lens[i] = content.mime.len;
            @memcpy(last_mimes[i][0..content.mime.len], content.mime);
            last_data_lens[i] = content.data.len;
            @memcpy(last_data[i][0..content.data.len], content.data);
        }
        last_write_name_len = write.name.len;
        @memcpy(last_write_name[0..write.name.len], write.name);
        last_write_granted = write.granted;
        last_write_can_remember = write.can_remember;
        if (write_result) |r| write.reply(r);
        if (write_reply_twice) write.reply(.io_error);
    }

    fn clipboardRead(_: *Handler, read: clipboard.Read) void {
        read_count += 1;
        last_read_location = read.location;
        last_read_mimes_len = read.mimes.len;
        for (read.mimes[0..@min(read.mimes.len, last_read_mimes.len)], 0..) |mime, i| {
            last_read_mime_lens[i] = mime.len;
            @memcpy(last_read_mimes[i][0..mime.len], mime);
        }
        last_read_list = read.list;
        last_read_name_len = read.name.len;
        @memcpy(last_read_name[0..read.name.len], read.name);
        last_read_granted = read.granted;
        last_read_can_remember = read.can_remember;
        if (read_result) |r| read.reply(r);
        if (read_reply_twice) read.reply(.denied);
    }

    fn responseSlice() []const u8 {
        return responses[0..responses_len];
    }

    fn readMimeAt(i: usize) []const u8 {
        return last_read_mimes[i][0..last_read_mime_lens[i]];
    }

    fn readName() []const u8 {
        return last_read_name[0..last_read_name_len];
    }

    fn writeName() []const u8 {
        return last_write_name[0..last_write_name_len];
    }

    fn mimeAt(i: usize) []const u8 {
        return last_mimes[i][0..last_mime_lens[i]];
    }

    fn dataAt(i: usize) []const u8 {
        return last_data[i][0..last_data_lens[i]];
    }
};

test "kitty clipboard write transaction round trip" {
    var t: Terminal = try .init(testing.io, testing.allocator, .{ .cols = 80, .rows = 24 });
    defer t.deinit(testing.allocator);

    const S = KittyClipboardCapture;
    S.reset();

    var handler: Handler = .init(&t);
    handler.effects.write_pty = &S.writePty;
    handler.effects.clipboard_write = &S.clipboardWrite;
    var s: Stream = .init(.{ .allocator = testing.allocator, .handler = handler });
    defer s.deinit();

    // Begin a write, stream two MIME types (one chunked), alias the
    // plain text, and commit. Only the commit produces a response.
    s.nextSlice("\x1B]5522;type=write:id=42\x1B\\");
    s.nextSlice("\x1B]5522;type=wdata:mime=dGV4dC9wbGFpbg==;R2hvc3Q=\x1B\\"); // "Ghost"
    s.nextSlice("\x1B]5522;type=wdata:mime=dGV4dC9wbGFpbg==;dHk=\x1B\\"); // "ty"
    s.nextSlice("\x1B]5522;type=wdata:mime=dGV4dC9odG1s;PGI+aGk8L2I+\x1B\\"); // "<b>hi</b>"
    // Alias "TEXT UTF8_STRING" -> text/plain.
    s.nextSlice("\x1B]5522;type=walias:mime=dGV4dC9wbGFpbg==;VEVYVCBVVEY4X1NUUklORw==\x1B\\");
    try testing.expectEqual(@as(usize, 0), S.write_count);
    try testing.expectEqual(@as(usize, 0), S.responses_len);

    s.nextSlice("\x1B]5522;type=wdata\x1B\\");
    try testing.expectEqual(@as(usize, 1), S.write_count);
    try testing.expectEqual(clipboard.Location.standard, S.last_location);
    try testing.expectEqual(@as(usize, 4), S.last_contents_len);
    try testing.expectEqualStrings("text/plain", S.mimeAt(0));
    try testing.expectEqualStrings("Ghostty", S.dataAt(0));
    try testing.expectEqualStrings("text/html", S.mimeAt(1));
    try testing.expectEqualStrings("<b>hi</b>", S.dataAt(1));
    try testing.expectEqualStrings("TEXT", S.mimeAt(2));
    try testing.expectEqualStrings("Ghostty", S.dataAt(2));
    try testing.expectEqualStrings("UTF8_STRING", S.mimeAt(3));
    try testing.expectEqualStrings("Ghostty", S.dataAt(3));
    try testing.expectEqualStrings(
        "\x1B]5522;type=write:status=DONE:id=42\x1B\\",
        S.responseSlice(),
    );

    // A commit with no transaction in flight is silently ignored.
    s.nextSlice("\x1B]5522;type=wdata\x1B\\");
    try testing.expectEqual(@as(usize, 1), S.write_count);
}

test "kitty clipboard write result maps to response status" {
    var t: Terminal = try .init(testing.io, testing.allocator, .{ .cols = 80, .rows = 24 });
    defer t.deinit(testing.allocator);

    const S = KittyClipboardCapture;

    var handler: Handler = .init(&t);
    handler.effects.write_pty = &S.writePty;
    handler.effects.clipboard_write = &S.clipboardWrite;
    var s: Stream = .init(.{ .allocator = testing.allocator, .handler = handler });
    defer s.deinit();

    const cases = [_]struct {
        result: ?clipboard.Write.Result,
        response: []const u8,
    }{
        .{ .result = .{ .success = .{} }, .response = "\x1B]5522;type=write:status=DONE\x1B\\" },
        .{ .result = .denied, .response = "\x1B]5522;type=write:status=EPERM\x1B\\" },
        .{ .result = .unsupported, .response = "\x1B]5522;type=write:status=ENOSYS\x1B\\" },
        .{ .result = .busy, .response = "\x1B]5522;type=write:status=EBUSY\x1B\\" },
        .{ .result = .invalid_data, .response = "\x1B]5522;type=write:status=EINVAL\x1B\\" },
        .{ .result = .io_error, .response = "\x1B]5522;type=write:status=EIO\x1B\\" },
        // No reply at all is a denial rather than silence.
        .{ .result = null, .response = "\x1B]5522;type=write:status=EPERM\x1B\\" },
    };

    for (cases) |case| {
        S.reset();
        S.write_result = case.result;

        // An immediately-committed write with no data is a clear.
        s.nextSlice("\x1B]5522;type=write\x1B\\");
        s.nextSlice("\x1B]5522;type=wdata\x1B\\");
        try testing.expectEqual(@as(usize, 1), S.write_count);
        try testing.expectEqual(@as(usize, 0), S.last_contents_len);
        try testing.expectEqualStrings(case.response, S.responseSlice());
    }

    // A second reply is ignored.
    S.reset();
    S.write_reply_twice = true;
    s.nextSlice("\x1B]5522;type=write\x1B\\");
    s.nextSlice("\x1B]5522;type=wdata\x1B\\");
    try testing.expectEqualStrings(
        "\x1B]5522;type=write:status=DONE\x1B\\",
        S.responseSlice(),
    );

    // The response echoes the request terminator, unlike kitty which
    // always uses ST.
    S.reset();
    s.nextSlice("\x1B]5522;type=write:loc=primary\x07");
    s.nextSlice("\x1B]5522;type=wdata\x07");
    try testing.expectEqual(clipboard.Location.primary, S.last_location);
    try testing.expectEqualStrings(
        "\x1B]5522;type=write:status=DONE\x07",
        S.responseSlice(),
    );

    // A system without a primary selection answers a loc=primary write
    // with ENOSYS, echoing the id.
    S.reset();
    S.write_result = .unsupported;
    s.nextSlice("\x1B]5522;type=write:loc=primary:id=p1\x1B\\");
    s.nextSlice("\x1B]5522;type=wdata\x1B\\");
    try testing.expectEqual(clipboard.Location.primary, S.last_location);
    try testing.expectEqualStrings(
        "\x1B]5522;type=write:status=ENOSYS:id=p1\x1B\\",
        S.responseSlice(),
    );
}

test "kitty clipboard write without clipboard effect responds ENOSYS" {
    var t: Terminal = try .init(testing.io, testing.allocator, .{ .cols = 80, .rows = 24 });
    defer t.deinit(testing.allocator);

    const S = KittyClipboardCapture;
    S.reset();

    var handler: Handler = .init(&t);
    handler.effects.write_pty = &S.writePty;
    var s: Stream = .init(.{ .allocator = testing.allocator, .handler = handler });
    defer s.deinit();

    // The transaction fails as soon as it begins; the rest of it is
    // ignored without further responses.
    s.nextSlice("\x1B]5522;type=write:id=x\x1B\\");
    try testing.expectEqualStrings(
        "\x1B]5522;type=write:status=ENOSYS:id=x\x1B\\",
        S.responseSlice(),
    );
    s.nextSlice("\x1B]5522;type=wdata:mime=dGV4dC9wbGFpbg==;R2hvc3Q=\x1B\\");
    s.nextSlice("\x1B]5522;type=wdata\x1B\\");
    try testing.expectEqualStrings(
        "\x1B]5522;type=write:status=ENOSYS:id=x\x1B\\",
        S.responseSlice(),
    );
}

test "clipboard_read deferred reply" {
    var t: Terminal = try .init(testing.io, testing.allocator, .{ .cols = 80, .rows = 24 });
    defer t.deinit(testing.allocator);

    const S = struct {
        var written: std.ArrayList(u8) = .empty;
        var deferred: ?clipboard.Read.Deferred = null;
        var reply_after_defer: bool = false;
        var defer_after_reply: bool = false;

        fn writePty(_: *Handler, data: []const u8) void {
            written.appendSlice(testing.allocator, data) catch @panic("OOM");
        }

        fn clipboardRead(_: *Handler, read: clipboard.Read) void {
            if (defer_after_reply) {
                read.reply(.{ .success = .{ .contents = &.{.{
                    .mime = "text/plain",
                    .data = "now",
                }} } });
                deferred = read.deferReply();
                return;
            }

            deferred = read.deferReply();
            if (reply_after_defer) read.reply(.{ .success = .{ .contents = &.{.{
                .mime = "text/plain",
                .data = "now",
            }} } });
        }
    };
    defer S.written.deinit(testing.allocator);

    var handler: Handler = .init(&t);
    handler.effects.write_pty = &S.writePty;
    handler.effects.clipboard_read = &S.clipboardRead;
    var s: Stream = .init(.{ .allocator = testing.allocator, .handler = handler });
    defer s.deinit();

    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();

    // A deferred read sends nothing while the stream runs, and the
    // reply written later carries the request's selector and terminator.
    s.nextSlice("\x1B]52;c;?\x1B\\");
    try testing.expectEqual(0, S.written.items.len);
    const st = S.deferred orelse return error.TestUnexpectedResult;
    try st.reply(&out.writer, .{ .success = .{ .contents = &.{
        .{ .mime = "image/png", .data = "png" },
        .{ .mime = "text/plain", .data = "hello" },
    } } });
    try testing.expectEqualStrings("\x1B]52;c;aGVsbG8=\x1B\\", out.written());

    out.clearRetainingCapacity();
    s.nextSlice("\x1B]52;p;?\x07");
    try testing.expectEqual(0, S.written.items.len);
    const bel = S.deferred orelse return error.TestUnexpectedResult;
    try bel.reply(&out.writer, .{ .success = .{ .contents = &.{.{
        .mime = "text/plain",
        .data = "hello",
    }} } });
    try testing.expectEqualStrings("\x1B]52;p;aGVsbG8=\x07", out.written());

    // Any failure answers with an empty clipboard.
    out.clearRetainingCapacity();
    s.nextSlice("\x1B]52;s;?\x1B\\");
    const denied = S.deferred orelse return error.TestUnexpectedResult;
    try denied.reply(&out.writer, .denied);
    try testing.expectEqualStrings("\x1B]52;s;\x1B\\", out.written());
    try testing.expectEqual(0, S.written.items.len);

    // Deferring is the one answer, so a reply after it is ignored.
    S.reply_after_defer = true;
    s.nextSlice("\x1B]52;c;?\x1B\\");
    try testing.expect(S.deferred != null);
    try testing.expectEqual(0, S.written.items.len);

    // A read already answered can't be deferred.
    S.reply_after_defer = false;
    S.defer_after_reply = true;
    s.nextSlice("\x1B]52;c;?\x1B\\");
    try testing.expect(S.deferred == null);
    try testing.expectEqualStrings("\x1B]52;c;bm93\x1B\\", S.written.items);
}

test "kitty clipboard read deferred reply" {
    var t: Terminal = try .init(testing.io, testing.allocator, .{ .cols = 80, .rows = 24 });
    defer t.deinit(testing.allocator);

    const S = struct {
        var written: std.ArrayList(u8) = .empty;
        var deferred: ?clipboard.Read.Deferred = null;
        var granted: bool = false;

        fn writePty(_: *Handler, data: []const u8) void {
            written.appendSlice(testing.allocator, data) catch @panic("OOM");
        }

        fn clipboardRead(_: *Handler, read: clipboard.Read) void {
            granted = read.granted;
            deferred = read.deferReply();
        }
    };
    defer S.written.deinit(testing.allocator);

    var handler: Handler = .init(&t);
    handler.effects.write_pty = &S.writePty;
    handler.effects.clipboard_read = &S.clipboardRead;
    var s: Stream = .init(.{ .allocator = testing.allocator, .handler = handler });
    defer s.deinit();

    // A deferred read sends nothing while the stream runs. Its reply,
    // given later, echoes the request and serves only what it asked
    // for. pw="secret", name="app".
    s.nextSlice("\x1B]5522;type=read:loc=primary:id=1:pw=c2VjcmV0:name=YXBw;dGV4dC9wbGFpbg==\x07");
    try testing.expect(!S.granted);
    try testing.expectEqual(0, S.written.items.len);
    const first = S.deferred orelse return error.TestUnexpectedResult;
    S.deferred = null;
    try testing.expect(first.kitty.primary);
    s.handler.replyClipboardRead(&first, .{ .success = .{
        .contents = &.{
            .{ .mime = "image/png", .data = "png" },
            .{ .mime = "text/plain", .data = "hello" },
        },
        .remember = true,
    } });
    try testing.expectEqualStrings(
        "\x1B]5522;type=read:status=OK:loc=primary:id=1\x07" ++
            "\x1B]5522;type=read:status=DATA:id=1:mime=dGV4dC9wbGFpbg==;aGVsbG8=\x07" ++
            "\x1B]5522;type=read:status=DONE:id=1\x07",
        S.written.items,
    );

    // It was remembered: the next request with the password is granted.
    S.written.clearRetainingCapacity();
    s.nextSlice("\x1B]5522;type=read:id=2:pw=c2VjcmV0:name=YXBw;dGV4dC9wbGFpbg==\x1B\\");
    try testing.expect(S.granted);
    const second = S.deferred orelse return error.TestUnexpectedResult;
    S.deferred = null;
    s.handler.replyClipboardRead(&second, .denied);
    try testing.expectEqualStrings(
        "\x1B]5522;type=read:status=EPERM:id=2\x1B\\",
        S.written.items,
    );

    // A deferred OSC 52 read is answered through the same call.
    S.written.clearRetainingCapacity();
    s.nextSlice("\x1B]52;c;?\x1B\\");
    const osc52 = S.deferred orelse return error.TestUnexpectedResult;
    try testing.expectEqual(clipboard.Location.standard, osc52.osc52.location);
    s.handler.replyClipboardRead(&osc52, .{ .success = .{ .contents = &.{.{
        .mime = "text/plain",
        .data = "hello",
    }} } });
    try testing.expectEqualStrings("\x1B]52;c;aGVsbG8=\x1B\\", S.written.items);
}

test "kitty clipboard write deferred reply" {
    var t: Terminal = try .init(testing.io, testing.allocator, .{ .cols = 80, .rows = 24 });
    defer t.deinit(testing.allocator);

    const S = struct {
        var written: std.ArrayList(u8) = .empty;
        var deferred: ?clipboard.Write.Deferred = null;
        var granted: bool = false;
        var reply_after_defer: bool = false;

        fn writePty(_: *Handler, data: []const u8) void {
            written.appendSlice(testing.allocator, data) catch @panic("OOM");
        }

        fn clipboardWrite(_: *Handler, write: clipboard.Write) void {
            granted = write.granted;
            deferred = write.deferReply();
            // Already answered, by deferring: ignored.
            if (reply_after_defer) write.reply(.io_error);
            // A reply that is sent can't be taken twice. OSC 52's,
            // which sends nothing, may.
            if (deferred) |d| if (d == .kitty and write.deferReply() != null) @panic("deferred twice");
        }
    };
    defer S.written.deinit(testing.allocator);

    var handler: Handler = .init(&t);
    handler.effects.write_pty = &S.writePty;
    handler.effects.clipboard_write = &S.clipboardWrite;
    var s: Stream = .init(.{ .allocator = testing.allocator, .handler = handler });
    defer s.deinit();

    // A deferred write sends nothing at its commit. Its status, given
    // later, echoes the transaction's id. pw="secret", name="app".
    S.reply_after_defer = true;
    s.nextSlice("\x1B]5522;type=write:id=7:pw=c2VjcmV0:name=YXBw\x07");
    s.nextSlice("\x1B]5522;type=wdata:mime=dGV4dC9wbGFpbg==;aGk=\x07");
    s.nextSlice("\x1B]5522;type=wdata\x07");
    try testing.expect(!S.granted);
    try testing.expectEqual(0, S.written.items.len);
    const first = S.deferred orelse return error.TestUnexpectedResult;
    S.deferred = null;
    try testing.expect(first == .kitty);
    s.handler.replyClipboardWrite(&first, .{ .success = .{ .remember = true } });
    try testing.expectEqualStrings(
        "\x1B]5522;type=write:status=DONE:id=7\x07",
        S.written.items,
    );

    // It was remembered: the next write with the password is granted,
    // and a refusal is EPERM.
    S.reply_after_defer = false;
    S.written.clearRetainingCapacity();
    s.nextSlice("\x1B]5522;type=write:id=8:pw=c2VjcmV0:name=YXBw\x1B\\");
    s.nextSlice("\x1B]5522;type=wdata:mime=dGV4dC9wbGFpbg==;aGk=\x1B\\");
    s.nextSlice("\x1B]5522;type=wdata\x1B\\");
    try testing.expect(S.granted);
    const second = S.deferred orelse return error.TestUnexpectedResult;
    S.deferred = null;
    try testing.expectEqual(0, S.written.items.len);
    s.handler.replyClipboardWrite(&second, .denied);
    try testing.expectEqualStrings(
        "\x1B]5522;type=write:status=EPERM:id=8\x1B\\",
        S.written.items,
    );

    // A deferred OSC 52 write has nothing to answer.
    S.written.clearRetainingCapacity();
    s.nextSlice("\x1B]52;c;aGk=\x1B\\");
    const osc52 = S.deferred orelse return error.TestUnexpectedResult;
    try testing.expect(osc52 == .none);
    s.handler.replyClipboardWrite(&osc52, .{ .success = .{} });
    try testing.expectEqual(0, S.written.items.len);
}

test "kitty clipboard read without effect is denied with EPERM" {
    var t: Terminal = try .init(testing.io, testing.allocator, .{ .cols = 80, .rows = 24 });
    defer t.deinit(testing.allocator);

    const S = KittyClipboardCapture;
    S.reset();

    var handler: Handler = .init(&t);
    handler.effects.write_pty = &S.writePty;
    handler.effects.clipboard_write = &S.clipboardWrite;
    var s: Stream = .init(.{ .allocator = testing.allocator, .handler = handler });
    defer s.deinit();

    // The denial never includes loc (only OK responses do) and echoes
    // the sanitized id.
    s.nextSlice("\x1B]5522;type=read:loc=primary:id=*4 2*;dGV4dC9wbGFpbg==\x1B\\");
    try testing.expectEqualStrings(
        "\x1B]5522;type=read:status=EPERM:id=42\x1B\\",
        S.responseSlice(),
    );

    // A missing payload is an empty MIME list, still answered.
    S.reset();
    s.nextSlice("\x1B]5522;type=read\x07");
    try testing.expectEqualStrings(
        "\x1B]5522;type=read:status=EPERM\x07",
        S.responseSlice(),
    );

    // An undecodable payload is dropped without a response.
    S.reset();
    s.nextSlice("\x1B]5522;type=read;!!!\x1B\\");
    try testing.expectEqual(@as(usize, 0), S.responses_len);
}

test "kitty clipboard read round trip" {
    var t: Terminal = try .init(testing.io, testing.allocator, .{ .cols = 80, .rows = 24 });
    defer t.deinit(testing.allocator);

    const S = KittyClipboardCapture;
    S.reset();

    var handler: Handler = .init(&t);
    handler.effects.write_pty = &S.writePty;
    handler.effects.clipboard_read = &S.clipboardRead;
    var s: Stream = .init(.{ .allocator = testing.allocator, .handler = handler });
    defer s.deinit();

    S.read_result = .{
        .success = .{
            .contents = &.{
                // Unrequested representations are never served, and the
                // served ones follow request order, not reply order.
                .{ .mime = "image/png", .data = "\x89PNG" },
                .{ .mime = "text/html", .data = "<b>hi</b>" },
                .{ .mime = "text/plain", .data = "Ghostty" },
            },
            .available = &.{ "text/plain", "text/html" },
        },
    };

    // Request the targets listing plus two types from the primary
    // selection: ". text/plain text/html".
    s.nextSlice("\x1B]5522;type=read:loc=primary:id=r1;LiB0ZXh0L3BsYWluIHRleHQvaHRtbA==\x1B\\");
    try testing.expectEqual(@as(usize, 1), S.read_count);
    try testing.expectEqual(clipboard.Location.primary, S.last_read_location);
    try testing.expectEqual(@as(usize, 2), S.last_read_mimes_len);
    try testing.expectEqualStrings("text/plain", S.readMimeAt(0));
    try testing.expectEqualStrings("text/html", S.readMimeAt(1));
    try testing.expect(S.last_read_list);
    try testing.expectEqualStrings("", S.readName());
    try testing.expect(!S.last_read_granted);
    try testing.expect(!S.last_read_can_remember);
    try testing.expectEqualStrings(
        "\x1B]5522;type=read:status=OK:loc=primary:id=r1\x1B\\" ++
            "\x1B]5522;type=read:status=DATA:id=r1:mime=Lg==;dGV4dC9wbGFpbiB0ZXh0L2h0bWwK\x1B\\" ++
            "\x1B]5522;type=read:status=DATA:id=r1:mime=dGV4dC9wbGFpbg==;R2hvc3R0eQ==\x1B\\" ++
            "\x1B]5522;type=read:status=DATA:id=r1:mime=dGV4dC9odG1s;PGI+aGk8L2I+\x1B\\" ++
            "\x1B]5522;type=read:status=DONE:id=r1\x1B\\",
        S.responseSlice(),
    );

    // Without the listing request `available` is ignored. The response
    // echoes the request terminator.
    S.responses_len = 0;
    s.nextSlice("\x1B]5522;type=read:id=r2;dGV4dC9wbGFpbg==\x07");
    try testing.expectEqual(clipboard.Location.standard, S.last_read_location);
    try testing.expectEqual(@as(usize, 1), S.last_read_mimes_len);
    try testing.expect(!S.last_read_list);
    try testing.expectEqualStrings(
        "\x1B]5522;type=read:status=OK:id=r2\x07" ++
            "\x1B]5522;type=read:status=DATA:id=r2:mime=dGV4dC9wbGFpbg==;R2hvc3R0eQ==\x07" ++
            "\x1B]5522;type=read:status=DONE:id=r2\x07",
        S.responseSlice(),
    );

    // A listing-only request carries no types.
    S.responses_len = 0;
    s.nextSlice("\x1B]5522;type=read;Lg==\x1B\\");
    try testing.expectEqual(@as(usize, 0), S.last_read_mimes_len);
    try testing.expect(S.last_read_list);
    try testing.expectEqualStrings(
        "\x1B]5522;type=read:status=OK\x1B\\" ++
            "\x1B]5522;type=read:status=DATA:mime=Lg==;dGV4dC9wbGFpbiB0ZXh0L2h0bWwK\x1B\\" ++
            "\x1B]5522;type=read:status=DONE\x1B\\",
        S.responseSlice(),
    );
}

test "kitty clipboard read result maps to response status" {
    var t: Terminal = try .init(testing.io, testing.allocator, .{ .cols = 80, .rows = 24 });
    defer t.deinit(testing.allocator);

    const S = KittyClipboardCapture;

    var handler: Handler = .init(&t);
    handler.effects.write_pty = &S.writePty;
    handler.effects.clipboard_read = &S.clipboardRead;
    var s: Stream = .init(.{ .allocator = testing.allocator, .handler = handler });
    defer s.deinit();

    const cases = [_]struct {
        result: ?clipboard.Read.Result,
        response: []const u8,
    }{
        .{ .result = .denied, .response = "\x1B]5522;type=read:status=EPERM:id=x\x1B\\" },
        .{ .result = .unsupported, .response = "\x1B]5522;type=read:status=ENOSYS:id=x\x1B\\" },
        .{ .result = .busy, .response = "\x1B]5522;type=read:status=EBUSY:id=x\x1B\\" },
        .{ .result = .io_error, .response = "\x1B]5522;type=read:status=EIO:id=x\x1B\\" },
        // No reply at all is a denial rather than silence.
        .{ .result = null, .response = "\x1B]5522;type=read:status=EPERM:id=x\x1B\\" },
        // A success with nothing to serve is still OK then DONE.
        .{ .result = .{ .success = .{} }, .response = "\x1B]5522;type=read:status=OK:id=x\x1B\\" ++
            "\x1B]5522;type=read:status=DONE:id=x\x1B\\" },
    };

    for (cases) |case| {
        S.reset();
        S.read_result = case.result;
        s.nextSlice("\x1B]5522;type=read:id=x;dGV4dC9wbGFpbg==\x1B\\");
        try testing.expectEqual(@as(usize, 1), S.read_count);
        try testing.expectEqualStrings(case.response, S.responseSlice());
    }

    // A second reply is ignored.
    S.reset();
    S.read_result = .{ .success = .{ .contents = &.{.{ .mime = "text/plain", .data = "hello" }} } };
    S.read_reply_twice = true;
    s.nextSlice("\x1B]5522;type=read;dGV4dC9wbGFpbg==\x1B\\");
    try testing.expectEqualStrings(
        "\x1B]5522;type=read:status=OK\x1B\\" ++
            "\x1B]5522;type=read:status=DATA:mime=dGV4dC9wbGFpbg==;aGVsbG8=\x1B\\" ++
            "\x1B]5522;type=read:status=DONE\x1B\\",
        S.responseSlice(),
    );
}

test "kitty clipboard read caps requested types" {
    var t: Terminal = try .init(testing.io, testing.allocator, .{ .cols = 80, .rows = 24 });
    defer t.deinit(testing.allocator);

    const S = KittyClipboardCapture;
    S.reset();

    var handler: Handler = .init(&t);
    handler.effects.write_pty = &S.writePty;
    handler.effects.clipboard_read = &S.clipboardRead;
    var s: Stream = .init(.{ .allocator = testing.allocator, .handler = handler });
    defer s.deinit();

    // "a/0 a/1 a/2 a/3 a/4 a/5 .": extras are dropped but the listing
    // request after them still counts.
    S.read_result = .{ .success = .{} };
    s.nextSlice("\x1B]5522;type=read;YS8wIGEvMSBhLzIgYS8zIGEvNCBhLzUgLg==\x1B\\");
    try testing.expectEqual(@as(usize, 1), S.read_count);
    try testing.expectEqual(kitty_clipboard.max_read_mimes, S.last_read_mimes_len);
    try testing.expectEqualStrings("a/0", S.readMimeAt(0));
    try testing.expectEqualStrings("a/3", S.readMimeAt(kitty_clipboard.max_read_mimes - 1));
    try testing.expect(S.last_read_list);
}

test "kitty clipboard read password grants" {
    var t: Terminal = try .init(testing.io, testing.allocator, .{ .cols = 80, .rows = 24 });
    defer t.deinit(testing.allocator);

    const S = KittyClipboardCapture;
    S.reset();

    var handler: Handler = .init(&t);
    handler.effects.write_pty = &S.writePty;
    handler.effects.clipboard_read = &S.clipboardRead;
    var s: Stream = .init(.{ .allocator = testing.allocator, .handler = handler });
    defer s.deinit();

    // Every read requests a data type ("text/plain"): a request with
    // no data types never consults the grants at all.
    //
    // pw="secret", name="app": the first request isn't granted but the
    // reply may ask to remember it.
    S.read_result = .{ .success = .{ .remember = true } };
    s.nextSlice("\x1B]5522;type=read:pw=c2VjcmV0:name=YXBw;dGV4dC9wbGFpbg==\x1B\\");
    try testing.expectEqual(@as(usize, 1), S.read_count);
    try testing.expectEqualStrings("app", S.readName());
    try testing.expect(!S.last_read_granted);
    try testing.expect(S.last_read_can_remember);

    // The same password is now granted; a different one is not.
    S.read_result = .{ .success = .{} };
    s.nextSlice("\x1B]5522;type=read:pw=c2VjcmV0:name=YXBw;dGV4dC9wbGFpbg==\x1B\\");
    try testing.expect(S.last_read_granted);
    s.nextSlice("\x1B]5522;type=read:pw=b3RoZXI=:name=YXBw;dGV4dC9wbGFpbg==\x1B\\");
    try testing.expect(!S.last_read_granted);
    try testing.expect(S.last_read_can_remember);

    // A password without a name doesn't count: it is neither granted
    // nor rememberable, even if the reply asks.
    S.read_result = .{ .success = .{ .remember = true } };
    s.nextSlice("\x1B]5522;type=read:pw=c2VjcmV0;dGV4dC9wbGFpbg==\x1B\\");
    try testing.expectEqualStrings("", S.readName());
    try testing.expect(!S.last_read_granted);
    try testing.expect(!S.last_read_can_remember);
    s.nextSlice("\x1B]5522;type=read:pw=b3RoZXI=;dGV4dC9wbGFpbg==\x1B\\");
    try testing.expect(!S.last_read_can_remember);
    S.read_result = .{ .success = .{} };
    s.nextSlice("\x1B]5522;type=read:pw=b3RoZXI=:name=YXBw;dGV4dC9wbGFpbg==\x1B\\");
    try testing.expect(!S.last_read_granted);

    // A grant is advisory: the request is still forwarded and the
    // embedder may deny it.
    S.responses_len = 0;
    S.read_result = .denied;
    s.nextSlice("\x1B]5522;type=read:id=d:pw=c2VjcmV0:name=YXBw;dGV4dC9wbGFpbg==\x1B\\");
    try testing.expect(S.last_read_granted);
    try testing.expectEqualStrings(
        "\x1B]5522;type=read:status=EPERM:id=d\x1B\\",
        S.responseSlice(),
    );

    // Grants are freed with the stream (the testing allocator catches
    // the leak otherwise).
}

test "kitty clipboard read targets-only never consumes a one-time grant" {
    var t: Terminal = try .init(testing.io, testing.allocator, .{ .cols = 80, .rows = 24 });
    defer t.deinit(testing.allocator);

    const S = KittyClipboardCapture;
    S.reset();

    var handler: Handler = .init(&t);
    handler.effects.write_pty = &S.writePty;
    handler.effects.clipboard_read = &S.clipboardRead;
    var s: Stream = .init(.{ .allocator = testing.allocator, .handler = handler });
    defer s.deinit();

    // A one-time read grant, as minted for a paste event.
    try s.handler.kitty_clipboard_grants.grant(testing.allocator, "otp", .read, true);

    // A targets-only read (payload ".") is prompt-exempt so it never
    // consults, and must not burn, the one-time password.
    S.read_result = .{ .success = .{} };
    s.nextSlice("\x1B]5522;type=read:pw=b3Rw:name=YXBw;Lg==\x1B\\");
    try testing.expectEqual(@as(usize, 1), S.read_count);
    try testing.expect(S.last_read_list);
    try testing.expectEqual(@as(usize, 0), S.last_read_mimes_len);
    try testing.expect(!S.last_read_granted);

    // The follow-up data read still consumes the grant, exactly once.
    s.nextSlice("\x1B]5522;type=read:pw=b3Rw:name=YXBw;dGV4dC9wbGFpbg==\x1B\\");
    try testing.expect(S.last_read_granted);
    s.nextSlice("\x1B]5522;type=read:pw=b3Rw:name=YXBw;dGV4dC9wbGFpbg==\x1B\\");
    try testing.expect(!S.last_read_granted);
}

test "kitty clipboard write password grants" {
    var t: Terminal = try .init(testing.io, testing.allocator, .{ .cols = 80, .rows = 24 });
    defer t.deinit(testing.allocator);

    const S = KittyClipboardCapture;
    S.reset();

    var handler: Handler = .init(&t);
    handler.effects.write_pty = &S.writePty;
    handler.effects.clipboard_write = &S.clipboardWrite;
    handler.effects.clipboard_read = &S.clipboardRead;
    var s: Stream = .init(.{ .allocator = testing.allocator, .handler = handler });
    defer s.deinit();

    // pw="secret", name="app": the first commit isn't granted but the
    // reply may ask to remember it.
    S.write_result = .{ .success = .{ .remember = true } };
    s.nextSlice("\x1B]5522;type=write:pw=c2VjcmV0:name=YXBw\x1B\\");
    s.nextSlice("\x1B]5522;type=wdata\x1B\\");
    try testing.expectEqual(@as(usize, 1), S.write_count);
    try testing.expectEqualStrings("app", S.writeName());
    try testing.expect(!S.last_write_granted);
    try testing.expect(S.last_write_can_remember);

    // The same password is now granted; a different one is not.
    S.write_result = .{ .success = .{} };
    s.nextSlice("\x1B]5522;type=write:pw=c2VjcmV0:name=YXBw\x1B\\");
    s.nextSlice("\x1B]5522;type=wdata\x1B\\");
    try testing.expect(S.last_write_granted);
    s.nextSlice("\x1B]5522;type=write:pw=b3RoZXI=:name=YXBw\x1B\\");
    s.nextSlice("\x1B]5522;type=wdata\x1B\\");
    try testing.expect(!S.last_write_granted);
    try testing.expect(S.last_write_can_remember);

    // Directions are independent: a write grant doesn't satisfy reads.
    S.read_result = .{ .success = .{} };
    s.nextSlice("\x1B]5522;type=read:pw=c2VjcmV0:name=YXBw\x1B\\");
    try testing.expect(!S.last_read_granted);

    // A password without a name doesn't count: it is neither granted
    // nor rememberable, even if the reply asks.
    S.write_result = .{ .success = .{ .remember = true } };
    s.nextSlice("\x1B]5522;type=write:pw=c2VjcmV0\x1B\\");
    s.nextSlice("\x1B]5522;type=wdata\x1B\\");
    try testing.expectEqualStrings("", S.writeName());
    try testing.expect(!S.last_write_granted);
    try testing.expect(!S.last_write_can_remember);

    // A grant is advisory: the request is still forwarded and the
    // embedder may deny it.
    S.responses_len = 0;
    S.write_result = .denied;
    s.nextSlice("\x1B]5522;type=write:id=d:pw=c2VjcmV0:name=YXBw\x1B\\");
    s.nextSlice("\x1B]5522;type=wdata\x1B\\");
    try testing.expect(S.last_write_granted);
    try testing.expectEqualStrings(
        "\x1B]5522;type=write:status=EPERM:id=d\x1B\\",
        S.responseSlice(),
    );

    // Grants are freed with the stream (the testing allocator catches
    // the leak otherwise).
}

test "kitty clipboard malformed packets are silently dropped" {
    var t: Terminal = try .init(testing.io, testing.allocator, .{ .cols = 80, .rows = 24 });
    defer t.deinit(testing.allocator);

    const S = KittyClipboardCapture;
    S.reset();

    var handler: Handler = .init(&t);
    handler.effects.write_pty = &S.writePty;
    handler.effects.clipboard_write = &S.clipboardWrite;
    var s: Stream = .init(.{ .allocator = testing.allocator, .handler = handler });
    defer s.deinit();

    // Missing type, unknown type, bare metadata record, invalid mime
    // base64, and orphaned transaction packets all drop silently.
    s.nextSlice("\x1B]5522;loc=primary\x1B\\");
    s.nextSlice("\x1B]5522;type=bobr\x1B\\");
    s.nextSlice("\x1B]5522;type=read:bare\x1B\\");
    s.nextSlice("\x1B]5522;type=wdata:mime=!!!;R2hvc3Q=\x1B\\");
    s.nextSlice("\x1B]5522;type=wdata:mime=dGV4dC9wbGFpbg==;R2hvc3Q=\x1B\\");
    s.nextSlice("\x1B]5522;type=walias:mime=dGV4dC9wbGFpbg==;VEVYVA==\x1B\\");
    try testing.expectEqual(@as(usize, 0), S.write_count);
    try testing.expectEqual(@as(usize, 0), S.responses_len);
    try testing.expect(!s.handler.semantic_failure);

    // The terminal is still functional afterwards.
    s.nextSlice("ok");
    const str = try t.plainString(testing.allocator);
    defer testing.allocator.free(str);
    try testing.expectEqualStrings("ok", str);
}

test "kitty clipboard new write replaces in-flight transaction" {
    var t: Terminal = try .init(testing.io, testing.allocator, .{ .cols = 80, .rows = 24 });
    defer t.deinit(testing.allocator);

    const S = KittyClipboardCapture;
    S.reset();

    var handler: Handler = .init(&t);
    handler.effects.write_pty = &S.writePty;
    handler.effects.clipboard_write = &S.clipboardWrite;
    var s: Stream = .init(.{ .allocator = testing.allocator, .handler = handler });
    defer s.deinit();

    s.nextSlice("\x1B]5522;type=write:id=old\x1B\\");
    s.nextSlice("\x1B]5522;type=wdata:mime=dGV4dC9wbGFpbg==;b2xk\x1B\\"); // "old"
    s.nextSlice("\x1B]5522;type=write:id=new\x1B\\");
    s.nextSlice("\x1B]5522;type=wdata:mime=dGV4dC9wbGFpbg==;bmV3\x1B\\"); // "new"
    s.nextSlice("\x1B]5522;type=wdata\x1B\\");

    try testing.expectEqual(@as(usize, 1), S.write_count);
    try testing.expectEqual(@as(usize, 1), S.last_contents_len);
    try testing.expectEqualStrings("new", S.dataAt(0));
    try testing.expectEqualStrings(
        "\x1B]5522;type=write:status=DONE:id=new\x1B\\",
        S.responseSlice(),
    );
}

test "kitty clipboard invalid write packets abort with EINVAL" {
    var t: Terminal = try .init(testing.io, testing.allocator, .{ .cols = 80, .rows = 24 });
    defer t.deinit(testing.allocator);

    const S = KittyClipboardCapture;
    S.reset();

    var handler: Handler = .init(&t);
    handler.effects.write_pty = &S.writePty;
    handler.effects.clipboard_write = &S.clipboardWrite;
    var s: Stream = .init(.{ .allocator = testing.allocator, .handler = handler });
    defer s.deinit();

    const invalid_packets = [_][]const u8{
        // Alias payload decodes to a non-UTF-8 byte.
        "\x1B]5522;type=walias:mime=dGV4dC9wbGFpbg==;/w==\x1B\\",
        // Alias has no target MIME type.
        "\x1B]5522;type=walias;VEVYVA==\x1B\\",
        // Alias target MIME decodes to non-UTF-8 bytes.
        "\x1B]5522;type=walias:mime=//4=;VEVYVA==\x1B\\",
        // Write data MIME decodes to non-UTF-8 bytes.
        "\x1B]5522;type=wdata:mime=//4=;R2hvc3Q=\x1B\\",
    };

    for (invalid_packets) |packet| {
        S.responses_len = 0;
        s.nextSlice("\x1B]5522;type=write:id=w\x1B\\");
        s.nextSlice("\x1B]5522;type=wdata:mime=dGV4dC9wbGFpbg==;R2hvc3Q=\x1B\\");
        s.nextSlice(packet);
        try testing.expectEqualStrings(
            "\x1B]5522;type=write:status=EINVAL:id=w\x1B\\",
            S.responseSlice(),
        );
        try testing.expect(!s.handler.semantic_failure);

        // The transaction is gone: a commit does nothing further.
        s.nextSlice("\x1B]5522;type=wdata\x1B\\");
        try testing.expectEqual(@as(usize, 0), S.write_count);
        try testing.expectEqualStrings(
            "\x1B]5522;type=write:status=EINVAL:id=w\x1B\\",
            S.responseSlice(),
        );
    }
}

test "kitty clipboard invalid read text does not abort a write" {
    var t: Terminal = try .init(testing.io, testing.allocator, .{ .cols = 80, .rows = 24 });
    defer t.deinit(testing.allocator);

    const S = KittyClipboardCapture;
    S.reset();
    S.read_result = .{ .success = .{} };

    var handler: Handler = .init(&t);
    handler.effects.write_pty = &S.writePty;
    handler.effects.clipboard_read = &S.clipboardRead;
    handler.effects.clipboard_write = &S.clipboardWrite;
    var s: Stream = .init(.{ .allocator = testing.allocator, .handler = handler });
    defer s.deinit();

    s.nextSlice("\x1B]5522;type=write:id=w\x1B\\");
    s.nextSlice("\x1B]5522;type=wdata:mime=dGV4dC9wbGFpbg==;R2hvc3Q=\x1B\\");

    // The read payload decodes to a non-UTF-8 byte. It is dropped without
    // invoking the clipboard effect or disturbing the write transaction.
    s.nextSlice("\x1B]5522;type=read;/w==\x1B\\");
    try testing.expectEqual(@as(usize, 0), S.read_count);
    try testing.expectEqual(@as(usize, 0), S.responses_len);

    s.nextSlice("\x1B]5522;type=wdata\x1B\\");
    try testing.expectEqual(@as(usize, 1), S.write_count);
    try testing.expectEqualStrings(
        "\x1B]5522;type=write:status=DONE:id=w\x1B\\",
        S.responseSlice(),
    );
}

test "kitty clipboard oversized text write aborts with EFBIG" {
    var t: Terminal = try .init(testing.io, testing.allocator, .{ .cols = 80, .rows = 24 });
    defer t.deinit(testing.allocator);

    const S = KittyClipboardCapture;
    S.reset();

    var handler: Handler = .init(&t);
    handler.effects.write_pty = &S.writePty;
    handler.effects.clipboard_write = &S.clipboardWrite;
    var s: Stream = .init(.{ .allocator = testing.allocator, .handler = handler });
    defer s.deinit();

    // Shrink the limit so the test doesn't have to stream the
    // default 64MiB.
    s.handler.kitty_clipboard_write_max_bytes = 4;

    s.nextSlice("\x1B]5522;type=write:id=w\x1B\\");
    s.nextSlice("\x1B]5522;type=wdata:mime=dGV4dC9wbGFpbg==;SGVsbA==\x1B\\"); // "Hell"
    try testing.expectEqual(@as(usize, 0), S.responses_len);
    s.nextSlice("\x1B]5522;type=wdata:mime=dGV4dC9wbGFpbg==;bw==\x1B\\"); // "o"
    try testing.expectEqualStrings(
        "\x1B]5522;type=write:status=EFBIG:id=w\x1B\\",
        S.responseSlice(),
    );
    try testing.expect(!s.handler.semantic_failure);

    // The transaction is gone: later data and the commit do nothing.
    s.nextSlice("\x1B]5522;type=wdata:mime=dGV4dC9wbGFpbg==;IQ==\x1B\\");
    s.nextSlice("\x1B]5522;type=wdata\x1B\\");
    try testing.expectEqual(@as(usize, 0), S.write_count);
    try testing.expectEqualStrings(
        "\x1B]5522;type=write:status=EFBIG:id=w\x1B\\",
        S.responseSlice(),
    );
}

test "kitty clipboard invalid wdata chunk aborts with EINVAL" {
    var t: Terminal = try .init(testing.io, testing.allocator, .{ .cols = 80, .rows = 24 });
    defer t.deinit(testing.allocator);

    const S = KittyClipboardCapture;
    S.reset();

    var handler: Handler = .init(&t);
    handler.effects.write_pty = &S.writePty;
    handler.effects.clipboard_write = &S.clipboardWrite;
    var s: Stream = .init(.{ .allocator = testing.allocator, .handler = handler });
    defer s.deinit();

    s.nextSlice("\x1B]5522;type=write:id=w\x1B\\");
    s.nextSlice("\x1B]5522;type=wdata:mime=dGV4dC9wbGFpbg==;SGVsbG8=\x1B\\"); // "Hello"
    s.nextSlice("\x1B]5522;type=wdata:mime=dGV4dC9wbGFpbg==;!!!bad!!!\x1B\\");
    try testing.expectEqualStrings(
        "\x1B]5522;type=write:status=EINVAL:id=w\x1B\\",
        S.responseSlice(),
    );
    try testing.expect(!s.handler.semantic_failure);

    // The transaction is gone: later data and the commit do nothing.
    s.nextSlice("\x1B]5522;type=wdata:mime=dGV4dC9wbGFpbg==;V29ybGQ=\x1B\\"); // "World"
    s.nextSlice("\x1B]5522;type=wdata\x1B\\");
    try testing.expectEqual(@as(usize, 0), S.write_count);
    try testing.expectEqualStrings(
        "\x1B]5522;type=write:status=EINVAL:id=w\x1B\\",
        S.responseSlice(),
    );
}

test "kitty clipboard wdata chunks split one base64 stream" {
    var t: Terminal = try .init(testing.io, testing.allocator, .{ .cols = 80, .rows = 24 });
    defer t.deinit(testing.allocator);

    const S = KittyClipboardCapture;
    S.reset();

    var handler: Handler = .init(&t);
    handler.effects.write_pty = &S.writePty;
    handler.effects.clipboard_write = &S.clipboardWrite;
    var s: Stream = .init(.{ .allocator = testing.allocator, .handler = handler });
    defer s.deinit();

    // "some data" encoded as one stream, split at non-group
    // boundaries across packets.
    s.nextSlice("\x1B]5522;type=write\x1B\\");
    s.nextSlice("\x1B]5522;type=wdata:mime=dGV4dC9wbGFpbg==;c29\x1B\\");
    s.nextSlice("\x1B]5522;type=wdata:mime=dGV4dC9wbGFpbg==;tZSBk\x1B\\");
    s.nextSlice("\x1B]5522;type=wdata:mime=dGV4dC9wbGFpbg==;YXRh\x1B\\");
    s.nextSlice("\x1B]5522;type=wdata\x1B\\");

    try testing.expectEqual(@as(usize, 1), S.write_count);
    try testing.expectEqualStrings("some data", S.dataAt(0));
    try testing.expectEqualStrings(
        "\x1B]5522;type=write:status=DONE\x1B\\",
        S.responseSlice(),
    );
}

test "kitty clipboard unpadded wdata stream aborts at commit" {
    var t: Terminal = try .init(testing.io, testing.allocator, .{ .cols = 80, .rows = 24 });
    defer t.deinit(testing.allocator);

    const S = KittyClipboardCapture;
    S.reset();

    var handler: Handler = .init(&t);
    handler.effects.write_pty = &S.writePty;
    handler.effects.clipboard_write = &S.clipboardWrite;
    var s: Stream = .init(.{ .allocator = testing.allocator, .handler = handler });
    defer s.deinit();

    // "Hello" without its final padding byte: every packet decodes,
    // but the stream ends mid-group so the commit reports EINVAL.
    s.nextSlice("\x1B]5522;type=write:id=w\x1B\\");
    s.nextSlice("\x1B]5522;type=wdata:mime=dGV4dC9wbGFpbg==;SGVsbG8\x1B\\");
    try testing.expectEqual(@as(usize, 0), S.responses_len);
    s.nextSlice("\x1B]5522;type=wdata\x1B\\");
    try testing.expectEqual(@as(usize, 0), S.write_count);
    try testing.expectEqualStrings(
        "\x1B]5522;type=write:status=EINVAL:id=w\x1B\\",
        S.responseSlice(),
    );
    try testing.expect(!s.handler.semantic_failure);
}

test "kitty clipboard in-flight transaction is freed on deinit" {
    var t: Terminal = try .init(testing.io, testing.allocator, .{ .cols = 80, .rows = 24 });
    defer t.deinit(testing.allocator);

    const S = KittyClipboardCapture;
    S.reset();

    var handler: Handler = .init(&t);
    handler.effects.write_pty = &S.writePty;
    handler.effects.clipboard_write = &S.clipboardWrite;
    var s: Stream = .init(.{ .allocator = testing.allocator, .handler = handler });
    defer s.deinit();

    // Never committed: stream deinit must free the transaction (the
    // testing allocator catches the leak otherwise).
    s.nextSlice("\x1B]5522;type=write\x1B\\");
    s.nextSlice("\x1B]5522;type=wdata:mime=dGV4dC9wbGFpbg==;R2hvc3Q=\x1B\\");
    try testing.expectEqual(@as(usize, 0), S.write_count);
}

test "kitty clipboard allocation failure is ignored" {
    var t: Terminal = try .init(testing.io, testing.allocator, .{ .cols = 80, .rows = 24 });
    defer t.deinit(testing.allocator);

    const S = KittyClipboardCapture;
    S.reset();

    var handler: Handler = .init(&t);
    handler.effects.write_pty = &S.writePty;
    handler.effects.clipboard_write = &S.clipboardWrite;
    var s: Stream = .init(.{ .allocator = testing.allocator, .handler = handler });
    defer s.deinit();

    // Only transaction state uses the terminal allocator here. Swap in
    // an allocator that always fails, then restore it before teardown.
    {
        const alloc = t.screens.active.alloc;
        t.screens.active.alloc = testing.failing_allocator;
        defer t.screens.active.alloc = alloc;
        s.nextSlice("\x1B]5522;type=write\x1B\\");
    }

    // Clipboard writes are external effects, best-effort like OSC 52;
    // the failed transaction never started and is not a semantic
    // failure.
    try testing.expect(!s.handler.semantic_failure);
    s.nextSlice("\x1B]5522;type=wdata:mime=dGV4dC9wbGFpbg==;R2hvc3Q=\x1B\\");
    s.nextSlice("\x1B]5522;type=wdata\x1B\\");
    try testing.expectEqual(@as(usize, 0), S.write_count);
    try testing.expectEqual(@as(usize, 0), S.responses_len);
}

test "kitty clipboard without write_pty still commits writes" {
    var t: Terminal = try .init(testing.io, testing.allocator, .{ .cols = 80, .rows = 24 });
    defer t.deinit(testing.allocator);

    const S = KittyClipboardCapture;
    S.reset();

    var handler: Handler = .init(&t);
    handler.effects.clipboard_write = &S.clipboardWrite;
    var s: Stream = .init(.{ .allocator = testing.allocator, .handler = handler });
    defer s.deinit();

    s.nextSlice("\x1B]5522;type=write\x1B\\");
    s.nextSlice("\x1B]5522;type=wdata:mime=dGV4dC9wbGFpbg==;R2hvc3Q=\x1B\\");
    s.nextSlice("\x1B]5522;type=wdata\x1B\\");
    try testing.expectEqual(@as(usize, 1), S.write_count);
    try testing.expectEqualStrings("Ghost", S.dataAt(0));

    // Reads are dropped without a way to respond.
    s.nextSlice("\x1B]5522;type=read\x1B\\");
    try testing.expectEqual(@as(usize, 0), S.responses_len);
}

test "request mode DECRQM with write_pty callback" {
    var t: Terminal = try .init(testing.io, testing.allocator, .{ .cols = 80, .rows = 24 });
    defer t.deinit(testing.allocator);

    // Without callback, DECRQM should not crash
    {
        var s: Stream = .init(.{ .allocator = testing.allocator, .handler = .init(&t) });
        defer s.deinit();

        // DECRQM for mode 7 (wraparound) — should be silently ignored
        s.nextSlice("\x1B[?7$p");
        s.nextSlice("\x1B[4$p");
    }

    t.fullReset();

    // With callback, DECRQM should produce a response
    {
        const S = struct {
            var last_response: ?[:0]const u8 = null;
            fn writePty(_: *Handler, data: []const u8) void {
                if (last_response) |old| testing.allocator.free(old);
                last_response = testing.allocator.dupeSentinel(u8, data, 0) catch @panic("OOM");
            }
        };
        S.last_response = null;
        defer if (S.last_response) |old| testing.allocator.free(old);

        var handler: Handler = .init(&t);
        handler.effects.write_pty = &S.writePty;

        var s: Stream = .init(.{ .allocator = testing.allocator, .handler = handler });
        defer s.deinit();

        // Wraparound mode (7) is set by default
        s.nextSlice("\x1B[?7$p");
        try testing.expectEqualStrings("\x1B[?7;1$y", S.last_response.?);

        // Disable wraparound and query again
        s.nextSlice("\x1B[?7l");
        s.nextSlice("\x1B[?7$p");
        try testing.expectEqualStrings("\x1B[?7;2$y", S.last_response.?);

        // A large unknown mode must not alias wraparound mode 7.
        const before = t.modes;
        s.nextSlice("\x1B[?32775$p");
        try testing.expectEqualStrings("\x1B[?32775;0$y", S.last_response.?);
        try testing.expectEqualDeep(before, t.modes);

        // Query an unknown mode
        s.nextSlice("\x1B[?9999$p");
        try testing.expectEqualStrings("\x1B[?9999;0$y", S.last_response.?);

        // Query DECECM, which Ghostty recognizes but does not allow changing
        s.nextSlice("\x1B[?117$p");
        try testing.expectEqualStrings("\x1B[?117;4$y", S.last_response.?);
    }
}

test "request mode DECRQM ANSI responses" {
    var t: Terminal = try .init(testing.io, testing.allocator, .{ .cols = 80, .rows = 24 });
    defer t.deinit(testing.allocator);

    const S = struct {
        var response: [32]u8 = undefined;
        var len: usize = 0;
        var calls: usize = 0;

        fn writePty(_: *Handler, data: []const u8) void {
            @memcpy(response[0..data.len], data);
            len = data.len;
            calls += 1;
        }
    };
    var handler: Handler = .init(&t);
    handler.effects.write_pty = &S.writePty;
    var s: Stream = .init(.{ .allocator = testing.allocator, .handler = handler });
    defer s.deinit();

    inline for (.{
        .{ "2", modes.Mode.disable_keyboard },
        .{ "4", modes.Mode.insert },
        .{ "12", modes.Mode.send_receive_mode },
        .{ "20", modes.Mode.linefeed },
    }) |mode| {
        inline for (.{ false, true, false }) |enabled| {
            s.nextSlice("\x1b[" ++ mode[0] ++ (if (enabled) "h" else "l"));
            try testing.expectEqual(enabled, t.modes.get(mode[1]));
            const query = "\x1b[" ++ mode[0] ++ "$p";
            for (0..query.len + 1) |split| {
                S.calls = 0;
                S.len = 0;
                s.nextSlice(query[0..split]);
                if (split < query.len) try testing.expectEqual(0, S.calls);
                s.nextSlice(query[split..]);
                try testing.expectEqual(1, S.calls);
                try testing.expectEqualStrings("\x1b[" ++ mode[0] ++ (if (enabled) ";1$y" else ";2$y"), S.response[0..S.len]);
                try testing.expectEqual(enabled, t.modes.get(mode[1]));
            }
        }
    }

    // The two namespaces must report independent states for mode 4.
    s.nextSlice("\x1b[4h\x1b[?4l");
    const cases = .{
        .{ "\x1b[4$p", "\x1b[4;1$y" },
        .{ "\x1b[?4$p", "\x1b[?4;2$y" },
        .{ "\x1b[9999$p", "\x1b[9999;0$y" },
        // Unimplemented ANSI modes report permanently reset (xterm parity).
        .{ "\x1b[1$p", "\x1b[1;4$y" },
        .{ "\x1b[19$p", "\x1b[19;4$y" },
    };
    inline for (cases) |case| {
        S.calls = 0;
        S.len = 0;
        s.nextSlice(case[0]);
        try testing.expectEqual(1, S.calls);
        try testing.expectEqualStrings(case[1], S.response[0..S.len]);
    }
}

test "stream: CSI W with intermediate but no params" {
    // Regression test from AFL++ crash. CSI ? W without
    // parameters caused an out-of-bounds access on input.params[0].
    var t: Terminal = try .init(testing.io, testing.allocator, .{
        .cols = 80,
        .rows = 24,
        .max_scrollback_bytes = 100,
    });
    defer t.deinit(testing.allocator);

    var s: Stream = .init(.{ .allocator = testing.allocator, .handler = .init(&t) });
    defer s.deinit();

    s.nextSlice("\x1b[?W");
}

test "window_title effect is called" {
    var t: Terminal = try .init(testing.io, testing.allocator, .{ .cols = 80, .rows = 24 });
    defer t.deinit(testing.allocator);

    const S = struct {
        var title_changed_count: usize = 0;
        fn titleChanged(_: *Handler) void {
            title_changed_count += 1;
        }
    };
    S.title_changed_count = 0;

    var handler: Handler = .init(&t);
    handler.effects.title_changed = &S.titleChanged;

    var s: Stream = .init(.{ .allocator = testing.allocator, .handler = handler });
    defer s.deinit();

    // Set window title via OSC 2
    s.nextSlice("\x1b]2;Hello World\x1b\\");
    try testing.expectEqualStrings("Hello World", t.getTitle().?);
    try testing.expectEqual(@as(usize, 1), S.title_changed_count);
}

test "window_title effect not called without callback" {
    var t: Terminal = try .init(testing.io, testing.allocator, .{ .cols = 80, .rows = 24 });
    defer t.deinit(testing.allocator);

    var s: Stream = .init(.{ .allocator = testing.allocator, .handler = .init(&t) });
    defer s.deinit();

    // Should not crash when no callback is set
    s.nextSlice("\x1b]2;Hello World\x1b\\");

    // Title should still be set on terminal state
    try testing.expectEqualStrings("Hello World", t.getTitle().?);

    // Terminal should still be functional
    s.nextSlice("Test");
    const str = try t.plainString(testing.allocator);
    defer testing.allocator.free(str);
    try testing.expectEqualStrings("Test", str);
}

test "window_title effect with empty title" {
    var t: Terminal = try .init(testing.io, testing.allocator, .{ .cols = 80, .rows = 24 });
    defer t.deinit(testing.allocator);

    const S = struct {
        var title_changed_count: usize = 0;
        fn titleChanged(_: *Handler) void {
            title_changed_count += 1;
        }
    };
    S.title_changed_count = 0;

    var handler: Handler = .init(&t);
    handler.effects.title_changed = &S.titleChanged;

    var s: Stream = .init(.{ .allocator = testing.allocator, .handler = handler });
    defer s.deinit();

    // Set empty window title
    s.nextSlice("\x1b]2;\x1b\\");
    try testing.expect(t.getTitle() == null);
    try testing.expectEqual(@as(usize, 1), S.title_changed_count);
}

test "window_title not changed by cancelled OSC" {
    var t: Terminal = try .init(testing.io, testing.allocator, .{ .cols = 80, .rows = 24 });
    defer t.deinit(testing.allocator);

    const S = struct {
        var title_changed_count: usize = 0;
        fn titleChanged(_: *Handler) void {
            title_changed_count += 1;
        }
    };
    S.title_changed_count = 0;

    var handler: Handler = .init(&t);
    handler.effects.title_changed = &S.titleChanged;

    var s: Stream = .init(.{ .allocator = testing.allocator, .handler = handler });
    defer s.deinit();

    s.nextSlice("\x1b]2;before\x07");
    try testing.expectEqualStrings("before", t.getTitle().?);
    try testing.expectEqual(@as(usize, 1), S.title_changed_count);

    // Cancelled with CAN and SUB, fed in one slice.
    s.nextSlice("\x1b]2;can\x18");
    try testing.expectEqualStrings("before", t.getTitle().?);
    try testing.expectEqual(@as(usize, 1), S.title_changed_count);
    s.nextSlice("\x1b]2;sub\x1a");
    try testing.expectEqualStrings("before", t.getTitle().?);
    try testing.expectEqual(@as(usize, 1), S.title_changed_count);

    // Cancelled with CAN and SUB, fed one byte at a time.
    for ("\x1b]2;can\x18") |c| s.next(c);
    try testing.expectEqualStrings("before", t.getTitle().?);
    try testing.expectEqual(@as(usize, 1), S.title_changed_count);
    for ("\x1b]2;sub\x1a") |c| s.next(c);
    try testing.expectEqualStrings("before", t.getTitle().?);
    try testing.expectEqual(@as(usize, 1), S.title_changed_count);

    // An OSC that ends normally after a cancel still takes effect.
    s.nextSlice("\x1b]2;after\x1b\\");
    try testing.expectEqualStrings("after", t.getTitle().?);
    try testing.expectEqual(@as(usize, 2), S.title_changed_count);
}

test "modifyOtherKeys query XTQMODKEYS" {
    var t: Terminal = try .init(testing.io, testing.allocator, .{ .cols = 80, .rows = 24 });
    defer t.deinit(testing.allocator);

    const S = struct {
        var written: ?[]const u8 = null;
        var written_buf: [64]u8 = undefined;
        fn writePty(_: *Handler, data: []const u8) void {
            std.debug.assert(data.len <= written_buf.len);
            @memcpy(written_buf[0..data.len], data);
            written = written_buf[0..data.len];
        }
    };
    S.written = null;

    var handler: Handler = .init(&t);
    handler.effects.write_pty = &S.writePty;

    var s: Stream = .init(.{ .allocator = testing.allocator, .handler = handler });
    defer s.deinit();

    // Default modifyOtherKeys is mode 1 (ambiguous keys already numeric)
    s.nextSlice("\x1b[?4m");
    try testing.expectEqualStrings("\x1b[>4;1m", S.written.?);

    // Enable numeric (mode 2) form and query again
    S.written = null;
    s.nextSlice("\x1b[>4;2m");
    s.nextSlice("\x1b[?4m");
    try testing.expectEqualStrings("\x1b[>4;2m", S.written.?);

    // Reset back to default and confirm we report mode 1 again
    S.written = null;
    s.nextSlice("\x1b[>4m");
    s.nextSlice("\x1b[?4m");
    try testing.expectEqualStrings("\x1b[>4;1m", S.written.?);
}

test "kitty_keyboard_query" {
    var t: Terminal = try .init(testing.io, testing.allocator, .{ .cols = 80, .rows = 24 });
    defer t.deinit(testing.allocator);

    const S = struct {
        var written: ?[]const u8 = null;
        var written_buf: [64]u8 = undefined;
        fn writePty(_: *Handler, data: []const u8) void {
            std.debug.assert(data.len <= written_buf.len);
            @memcpy(written_buf[0..data.len], data);
            written = written_buf[0..data.len];
        }
    };
    S.written = null;

    var handler: Handler = .init(&t);
    handler.effects.write_pty = &S.writePty;

    var s: Stream = .init(.{ .allocator = testing.allocator, .handler = handler });
    defer s.deinit();

    // Default kitty keyboard flags should be 0
    s.nextSlice("\x1b[?u");
    try testing.expectEqualStrings("\x1b[?0u", S.written.?);

    // Push kitty keyboard mode with flags and query again
    S.written = null;
    s.nextSlice("\x1b[>1u"); // push with disambiguate flag
    s.nextSlice("\x1b[?u");
    try testing.expectEqualStrings("\x1b[?1u", S.written.?);
}

test "xtversion default" {
    var t: Terminal = try .init(testing.io, testing.allocator, .{ .cols = 80, .rows = 24 });
    defer t.deinit(testing.allocator);

    const S = struct {
        var written: ?[]const u8 = null;
        var written_buf: [64]u8 = undefined;
        fn writePty(_: *Handler, data: []const u8) void {
            std.debug.assert(data.len <= written_buf.len);
            @memcpy(written_buf[0..data.len], data);
            written = written_buf[0..data.len];
        }
    };
    S.written = null;

    var handler: Handler = .init(&t);
    handler.effects.write_pty = &S.writePty;

    var s: Stream = .init(.{ .allocator = testing.allocator, .handler = handler });
    defer s.deinit();

    // Without xtversion effect set, should report "libghostty"
    s.nextSlice("\x1b[>0q");
    try testing.expectEqualStrings("\x1bP>|libghostty\x1b\\", S.written.?);
}

test "xtversion with effect" {
    var t: Terminal = try .init(testing.io, testing.allocator, .{ .cols = 80, .rows = 24 });
    defer t.deinit(testing.allocator);

    const S = struct {
        var written: ?[]const u8 = null;
        var written_buf: [64]u8 = undefined;
        fn writePty(_: *Handler, data: []const u8) void {
            std.debug.assert(data.len <= written_buf.len);
            @memcpy(written_buf[0..data.len], data);
            written = written_buf[0..data.len];
        }
        fn xtversion(_: *Handler) []const u8 {
            return "ghostty 1.2.3";
        }
    };
    S.written = null;

    var handler: Handler = .init(&t);
    handler.effects.write_pty = &S.writePty;
    handler.effects.xtversion = &S.xtversion;

    var s: Stream = .init(.{ .allocator = testing.allocator, .handler = handler });
    defer s.deinit();

    s.nextSlice("\x1b[>0q");
    try testing.expectEqualStrings("\x1bP>|ghostty 1.2.3\x1b\\", S.written.?);
}

test "xtversion with empty string effect" {
    var t: Terminal = try .init(testing.io, testing.allocator, .{ .cols = 80, .rows = 24 });
    defer t.deinit(testing.allocator);

    const S = struct {
        var written: ?[]const u8 = null;
        var written_buf: [64]u8 = undefined;
        fn writePty(_: *Handler, data: []const u8) void {
            std.debug.assert(data.len <= written_buf.len);
            @memcpy(written_buf[0..data.len], data);
            written = written_buf[0..data.len];
        }
        fn xtversion(_: *Handler) []const u8 {
            return "";
        }
    };
    S.written = null;

    var handler: Handler = .init(&t);
    handler.effects.write_pty = &S.writePty;
    handler.effects.xtversion = &S.xtversion;

    var s: Stream = .init(.{ .allocator = testing.allocator, .handler = handler });
    defer s.deinit();

    // Empty string from effect should fall back to "libghostty"
    s.nextSlice("\x1b[>0q");
    try testing.expectEqualStrings("\x1bP>|libghostty\x1b\\", S.written.?);
}

test "size report csi_14_t with effect" {
    var t: Terminal = try .init(testing.io, testing.allocator, .{ .cols = 80, .rows = 24 });
    defer t.deinit(testing.allocator);

    const S = struct {
        var written: ?[]const u8 = null;
        fn writePty(_: *Handler, data: []const u8) void {
            written = testing.allocator.dupe(u8, data) catch @panic("OOM");
        }
        fn getSize(_: *Handler) ?size_report.Size {
            return .{ .rows = 24, .columns = 80, .cell_width = 9, .cell_height = 18 };
        }
    };
    S.written = null;

    var handler: Handler = .init(&t);
    handler.effects.write_pty = &S.writePty;
    handler.effects.size = &S.getSize;

    var s: Stream = .init(.{ .allocator = testing.allocator, .handler = handler });
    defer s.deinit();

    // CSI 14 t - report text area size in pixels
    s.nextSlice("\x1b[14t");
    defer testing.allocator.free(S.written.?);
    try testing.expectEqualStrings("\x1b[4;432;720t", S.written.?);
}

test "mode 2048 enable reports current geometry and disable is silent" {
    var t: Terminal = try .init(testing.io, testing.allocator, .{ .cols = 80, .rows = 24 });
    defer t.deinit(testing.allocator);

    const S = struct {
        var response: [128]u8 = undefined;
        var response_len: usize = 0;
        var calls: usize = 0;

        fn writePty(_: *Handler, data: []const u8) void {
            @memcpy(response[0..data.len], data);
            response_len = data.len;
            calls += 1;
        }

        fn getSize(_: *Handler) ?size_report.Size {
            return .{ .rows = 24, .columns = 80, .cell_width = 8, .cell_height = 16 };
        }
    };
    S.response_len = 0;
    S.calls = 0;

    var handler: Handler = .init(&t);
    handler.effects.write_pty = &S.writePty;
    handler.effects.size = &S.getSize;

    var s: Stream = .init(.{ .allocator = testing.allocator, .handler = handler });
    defer s.deinit();

    s.nextSlice("\x1b[?2048h");
    s.nextSlice("\x1b[?2048h");

    try testing.expectEqual(@as(usize, 2), S.calls);
    try testing.expectEqualStrings("\x1b[48;24;80;384;640t", S.response[0..S.response_len]);

    s.nextSlice("\x1b[?2048l");
    try testing.expectEqual(@as(usize, 2), S.calls);
    try testing.expect(!t.modes.get(.in_band_size_reports));
}

test "mode 2048 enable tolerates missing effects" {
    const S = struct {
        var calls: usize = 0;

        fn writePty(_: *Handler, _: []const u8) void {
            calls += 1;
        }

        fn getSize(_: *Handler) ?size_report.Size {
            return .{ .rows = 24, .columns = 80, .cell_width = 8, .cell_height = 16 };
        }
    };
    S.calls = 0;

    var no_size_terminal: Terminal = try .init(
        testing.io,
        testing.allocator,
        .{ .cols = 80, .rows = 24 },
    );
    defer no_size_terminal.deinit(testing.allocator);
    var no_size_handler: Handler = .init(&no_size_terminal);
    no_size_handler.effects.write_pty = &S.writePty;
    var no_size_stream: Stream = .init(.{
        .allocator = testing.allocator,
        .handler = no_size_handler,
    });
    defer no_size_stream.deinit();

    no_size_stream.nextSlice("\x1b[?2048h");
    try testing.expect(no_size_terminal.modes.get(.in_band_size_reports));
    try testing.expectEqual(@as(usize, 0), S.calls);

    var no_write_terminal: Terminal = try .init(
        testing.io,
        testing.allocator,
        .{ .cols = 80, .rows = 24 },
    );
    defer no_write_terminal.deinit(testing.allocator);
    var no_write_handler: Handler = .init(&no_write_terminal);
    no_write_handler.effects.size = &S.getSize;
    var no_write_stream: Stream = .init(.{
        .allocator = testing.allocator,
        .handler = no_write_handler,
    });
    defer no_write_stream.deinit();

    no_write_stream.nextSlice("\x1b[?2048h");
    try testing.expect(no_write_terminal.modes.get(.in_band_size_reports));
    try testing.expectEqual(@as(usize, 0), S.calls);
}

test "size report csi_16_t with effect" {
    var t: Terminal = try .init(testing.io, testing.allocator, .{ .cols = 80, .rows = 24 });
    defer t.deinit(testing.allocator);

    const S = struct {
        var written: ?[]const u8 = null;
        fn writePty(_: *Handler, data: []const u8) void {
            written = testing.allocator.dupe(u8, data) catch @panic("OOM");
        }
        fn getSize(_: *Handler) ?size_report.Size {
            return .{ .rows = 24, .columns = 80, .cell_width = 9, .cell_height = 18 };
        }
    };
    S.written = null;

    var handler: Handler = .init(&t);
    handler.effects.write_pty = &S.writePty;
    handler.effects.size = &S.getSize;

    var s: Stream = .init(.{ .allocator = testing.allocator, .handler = handler });
    defer s.deinit();

    // CSI 16 t - report cell size in pixels
    s.nextSlice("\x1b[16t");
    defer testing.allocator.free(S.written.?);
    try testing.expectEqualStrings("\x1b[6;18;9t", S.written.?);
}

test "size report csi_18_t with effect" {
    var t: Terminal = try .init(testing.io, testing.allocator, .{ .cols = 80, .rows = 24 });
    defer t.deinit(testing.allocator);

    const S = struct {
        var written: ?[]const u8 = null;
        fn writePty(_: *Handler, data: []const u8) void {
            written = testing.allocator.dupe(u8, data) catch @panic("OOM");
        }
        fn getSize(_: *Handler) ?size_report.Size {
            return .{ .rows = 24, .columns = 80, .cell_width = 9, .cell_height = 18 };
        }
    };
    S.written = null;

    var handler: Handler = .init(&t);
    handler.effects.write_pty = &S.writePty;
    handler.effects.size = &S.getSize;

    var s: Stream = .init(.{ .allocator = testing.allocator, .handler = handler });
    defer s.deinit();

    // CSI 18 t - report text area size in characters
    s.nextSlice("\x1b[18t");
    defer testing.allocator.free(S.written.?);
    try testing.expectEqualStrings("\x1b[8;24;80t", S.written.?);
}

test "size report csi_19_t with effect" {
    var t: Terminal = try .init(testing.io, testing.allocator, .{ .cols = 80, .rows = 24 });
    defer t.deinit(testing.allocator);

    const S = struct {
        var written: ?[]const u8 = null;
        fn writePty(_: *Handler, data: []const u8) void {
            written = testing.allocator.dupe(u8, data) catch @panic("OOM");
        }
        fn getSize(_: *Handler) ?size_report.Size {
            return .{ .rows = 24, .columns = 80, .cell_width = 9, .cell_height = 18 };
        }
    };
    S.written = null;

    var handler: Handler = .init(&t);
    handler.effects.write_pty = &S.writePty;
    handler.effects.size = &S.getSize;

    var s: Stream = .init(.{ .allocator = testing.allocator, .handler = handler });
    defer s.deinit();

    // CSI 19 t - report screen size in characters
    s.nextSlice("\x1b[19t");
    defer testing.allocator.free(S.written.?);
    try testing.expectEqualStrings("\x1b[9;24;80t", S.written.?);
}

test "size report no effect callback" {
    var t: Terminal = try .init(testing.io, testing.allocator, .{ .cols = 80, .rows = 24 });
    defer t.deinit(testing.allocator);

    const S = struct {
        var written: ?[]const u8 = null;
        fn writePty(_: *Handler, data: []const u8) void {
            written = testing.allocator.dupe(u8, data) catch @panic("OOM");
        }
    };
    S.written = null;

    var handler: Handler = .init(&t);
    handler.effects.write_pty = &S.writePty;

    var s: Stream = .init(.{ .allocator = testing.allocator, .handler = handler });
    defer s.deinit();

    // Without size effect, size reports should be silently ignored
    s.nextSlice("\x1b[14t");
    try testing.expect(S.written == null);
}

test "size report csi_21_t title disabled by default" {
    var t: Terminal = try .init(testing.io, testing.allocator, .{ .cols = 80, .rows = 24 });
    defer t.deinit(testing.allocator);

    const S = struct {
        var written: ?[]const u8 = null;
        fn writePty(_: *Handler, data: []const u8) void {
            written = testing.allocator.dupe(u8, data) catch @panic("OOM");
        }
    };
    S.written = null;

    var handler: Handler = .init(&t);
    handler.effects.write_pty = &S.writePty;

    var s: Stream = .init(.{ .allocator = testing.allocator, .handler = handler });
    defer s.deinit();

    // Set a title first
    s.nextSlice("\x1b]2;My Title\x1b\\");

    // CSI 21 t - report title (no size effect needed)
    s.nextSlice("\x1b[21t");
    try testing.expect(S.written == null);
}

test "size report csi_21_t title enabled" {
    var t: Terminal = try .init(testing.io, testing.allocator, .{ .cols = 80, .rows = 24 });
    defer t.deinit(testing.allocator);

    const S = struct {
        var written: ?[]const u8 = null;
        fn writePty(_: *Handler, data: []const u8) void {
            written = testing.allocator.dupe(u8, data) catch @panic("OOM");
        }
    };
    S.written = null;

    var handler: Handler = .init(&t);
    handler.effects.write_pty = &S.writePty;
    handler.title_report = true;

    var s: Stream = .init(.{ .allocator = testing.allocator, .handler = handler });
    defer s.deinit();

    // Set a title first
    s.nextSlice("\x1b]2;My Title\x1b\\");

    // CSI 21 t - report title (no size effect needed)
    s.nextSlice("\x1b[21t");
    defer testing.allocator.free(S.written.?);
    try testing.expectEqualStrings("\x1b]lMy Title\x1b\\", S.written.?);
}

test "DECRQCRA disabled" {
    var t: Terminal = try .init(testing.io, testing.allocator, .{ .cols = 80, .rows = 24 });
    defer t.deinit(testing.allocator);

    const S = struct {
        var written: ?[]const u8 = null;
        fn writePty(_: *Handler, data: []const u8) void {
            written = testing.allocator.dupe(u8, data) catch @panic("OOM");
        }
    };
    S.written = null;

    var handler: Handler = .init(&t);
    handler.effects.write_pty = &S.writePty;

    var s: Stream = .init(.{ .allocator = testing.allocator, .handler = handler });
    defer s.deinit();

    s.nextSlice("hello\x1b[1;1;1;1;1;5*y");
    try testing.expect(S.written == null);
}

test "DECRQCRA enabled" {
    var t: Terminal = try .init(testing.io, testing.allocator, .{ .cols = 80, .rows = 24 });
    defer t.deinit(testing.allocator);

    const S = struct {
        var written: ?[]const u8 = null;
        fn writePty(_: *Handler, data: []const u8) void {
            if (written) |old| testing.allocator.free(old);
            written = testing.allocator.dupe(u8, data) catch @panic("OOM");
        }
    };
    S.written = null;
    defer if (S.written) |v| testing.allocator.free(v);

    var handler: Handler = .init(&t);
    handler.effects.write_pty = &S.writePty;
    handler.xt_checksum_report = true;

    var s: Stream = .init(.{ .allocator = testing.allocator, .handler = handler });
    defer s.deinit();

    // "hello" sums to 0x214, which the DEC checksum negates.
    s.nextSlice("hello\x1b[3;1;1;1;1;5*y");
    try testing.expectEqualStrings("\x1bP3!~FDEC\x1b\\", S.written.?);

    // XTCHECKSUM 1 turns off the negation.
    s.nextSlice("\x1b[1#y\x1b[4;1;1;1;1;5*y");
    try testing.expectEqualStrings("\x1bP4!~0214\x1b\\", S.written.?);

    // A full reset restores the DEC checksum.
    s.nextSlice("\x1bchello\x1b[5;1;1;1;1;5*y");
    try testing.expectEqualStrings("\x1bP5!~FDEC\x1b\\", S.written.?);
}

test "XTCHECKSUM ignored without xt checksum report" {
    var t: Terminal = try .init(testing.io, testing.allocator, .{ .cols = 80, .rows = 24 });
    defer t.deinit(testing.allocator);

    const handler: Handler = .init(&t);
    var s: Stream = .init(.{ .allocator = testing.allocator, .handler = handler });
    defer s.deinit();

    s.nextSlice("\x1b[1#y");
    try testing.expectEqual(xt_checksum.Flags{}, t.flags.xt_checksum);
}

test "enquiry no effect" {
    var t: Terminal = try .init(testing.io, testing.allocator, .{ .cols = 80, .rows = 24 });
    defer t.deinit(testing.allocator);

    const S = struct {
        var written: ?[]const u8 = null;
        fn writePty(_: *Handler, data: []const u8) void {
            written = testing.allocator.dupe(u8, data) catch @panic("OOM");
        }
    };
    S.written = null;

    var handler: Handler = .init(&t);
    handler.effects.write_pty = &S.writePty;

    var s: Stream = .init(.{ .allocator = testing.allocator, .handler = handler });
    defer s.deinit();

    // ENQ without enquiry effect should not write anything
    s.nextSlice("\x05");
    try testing.expect(S.written == null);
}

test "enquiry with effect" {
    var t: Terminal = try .init(testing.io, testing.allocator, .{ .cols = 80, .rows = 24 });
    defer t.deinit(testing.allocator);

    const S = struct {
        var written: ?[]const u8 = null;
        fn writePty(_: *Handler, data: []const u8) void {
            written = testing.allocator.dupe(u8, data) catch @panic("OOM");
        }
        fn enquiry(_: *Handler) []const u8 {
            return "ghostty";
        }
    };
    S.written = null;

    var handler: Handler = .init(&t);
    handler.effects.write_pty = &S.writePty;
    handler.effects.enquiry = &S.enquiry;

    var s: Stream = .init(.{ .allocator = testing.allocator, .handler = handler });
    defer s.deinit();

    s.nextSlice("\x05");
    defer testing.allocator.free(S.written.?);
    try testing.expectEqualStrings("ghostty", S.written.?);
}

test "enquiry with empty response" {
    var t: Terminal = try .init(testing.io, testing.allocator, .{ .cols = 80, .rows = 24 });
    defer t.deinit(testing.allocator);

    const S = struct {
        var written: ?[]const u8 = null;
        fn writePty(_: *Handler, data: []const u8) void {
            written = testing.allocator.dupe(u8, data) catch @panic("OOM");
        }
        fn enquiry(_: *Handler) []const u8 {
            return "";
        }
    };
    S.written = null;

    var handler: Handler = .init(&t);
    handler.effects.write_pty = &S.writePty;
    handler.effects.enquiry = &S.enquiry;

    var s: Stream = .init(.{ .allocator = testing.allocator, .handler = handler });
    defer s.deinit();

    // Empty enquiry response should not write anything
    s.nextSlice("\x05");
    try testing.expect(S.written == null);
}

test "device status: operating status" {
    var t: Terminal = try .init(testing.io, testing.allocator, .{ .cols = 80, .rows = 24 });
    defer t.deinit(testing.allocator);

    const S = struct {
        var written: ?[]const u8 = null;
        fn writePty(_: *Handler, data: []const u8) void {
            if (written) |old| testing.allocator.free(old);
            written = testing.allocator.dupe(u8, data) catch @panic("OOM");
        }
    };
    S.written = null;
    defer if (S.written) |old| testing.allocator.free(old);

    var handler: Handler = .init(&t);
    handler.effects.write_pty = &S.writePty;

    var s: Stream = .init(.{ .allocator = testing.allocator, .handler = handler });
    defer s.deinit();

    // CSI 5 n — operating status report
    s.nextSlice("\x1B[5n");
    try testing.expectEqualStrings("\x1B[0n", S.written.?);
}

test "device status: cursor position" {
    var t: Terminal = try .init(testing.io, testing.allocator, .{ .cols = 80, .rows = 24 });
    defer t.deinit(testing.allocator);

    const S = struct {
        var written: ?[]const u8 = null;
        fn writePty(_: *Handler, data: []const u8) void {
            if (written) |old| testing.allocator.free(old);
            written = testing.allocator.dupe(u8, data) catch @panic("OOM");
        }
    };
    S.written = null;
    defer if (S.written) |old| testing.allocator.free(old);

    var handler: Handler = .init(&t);
    handler.effects.write_pty = &S.writePty;

    var s: Stream = .init(.{ .allocator = testing.allocator, .handler = handler });
    defer s.deinit();

    // Default position is 0,0 — reported as 1,1
    s.nextSlice("\x1B[6n");
    try testing.expectEqualStrings("\x1B[1;1R", S.written.?);

    // Move cursor to row 5, col 10
    s.nextSlice("\x1B[5;10H");
    s.nextSlice("\x1B[6n");
    try testing.expectEqualStrings("\x1B[5;10R", S.written.?);
}

test "device status: cursor position with origin mode" {
    var t: Terminal = try .init(testing.io, testing.allocator, .{ .cols = 80, .rows = 24 });
    defer t.deinit(testing.allocator);

    const S = struct {
        var written: ?[]const u8 = null;
        fn writePty(_: *Handler, data: []const u8) void {
            if (written) |old| testing.allocator.free(old);
            written = testing.allocator.dupe(u8, data) catch @panic("OOM");
        }
    };
    S.written = null;
    defer if (S.written) |old| testing.allocator.free(old);

    var handler: Handler = .init(&t);
    handler.effects.write_pty = &S.writePty;

    var s: Stream = .init(.{ .allocator = testing.allocator, .handler = handler });
    defer s.deinit();

    // Set scroll region rows 5-20
    s.nextSlice("\x1B[5;20r");
    // Enable origin mode
    s.nextSlice("\x1B[?6h");
    // Move to row 3, col 5 within the region
    s.nextSlice("\x1B[3;5H");
    // Query cursor position
    s.nextSlice("\x1B[6n");
    // Should report position relative to the scroll region
    try testing.expectEqualStrings("\x1B[3;5R", S.written.?);
}

test "device status: extended cursor position" {
    var t: Terminal = try .init(testing.io, testing.allocator, .{ .cols = 80, .rows = 24 });
    defer t.deinit(testing.allocator);

    const S = struct {
        var written: ?[]const u8 = null;
        fn writePty(_: *Handler, data: []const u8) void {
            if (written) |old| testing.allocator.free(old);
            written = testing.allocator.dupe(u8, data) catch @panic("OOM");
        }
    };
    S.written = null;
    defer if (S.written) |old| testing.allocator.free(old);

    var handler: Handler = .init(&t);
    handler.effects.write_pty = &S.writePty;

    var s: Stream = .init(.{ .allocator = testing.allocator, .handler = handler });
    defer s.deinit();

    // DECXCPR (CSI ? 6 n) reports CSI ? row ; col ; page R.
    // Ghostty has no page memory, so page is always 1.
    s.nextSlice("\x1B[5;3H");
    s.nextSlice("\x1B[?6n");
    try testing.expectEqualStrings("\x1B[?5;3;1R", S.written.?);
}

test "device status: extended cursor position with origin mode" {
    var t: Terminal = try .init(testing.io, testing.allocator, .{ .cols = 80, .rows = 24 });
    defer t.deinit(testing.allocator);

    const S = struct {
        var written: ?[]const u8 = null;
        fn writePty(_: *Handler, data: []const u8) void {
            if (written) |old| testing.allocator.free(old);
            written = testing.allocator.dupe(u8, data) catch @panic("OOM");
        }
    };
    S.written = null;
    defer if (S.written) |old| testing.allocator.free(old);

    var handler: Handler = .init(&t);
    handler.effects.write_pty = &S.writePty;

    var s: Stream = .init(.{ .allocator = testing.allocator, .handler = handler });
    defer s.deinit();

    // Set scroll region rows 5-20
    s.nextSlice("\x1B[5;20r");
    // Enable origin mode
    s.nextSlice("\x1B[?6h");
    // Move to row 3, col 5 within the region
    s.nextSlice("\x1B[3;5H");
    // DECXCPR reports position relative to the scroll region, plus page 1
    s.nextSlice("\x1B[?6n");
    try testing.expectEqualStrings("\x1B[?3;5;1R", S.written.?);
}

test "device status: hardware Ghostty doesn't have" {
    var t: Terminal = try .init(testing.io, testing.allocator, .{ .cols = 80, .rows = 24 });
    defer t.deinit(testing.allocator);

    const S = struct {
        var written: ?[]const u8 = null;
        fn writePty(_: *Handler, data: []const u8) void {
            if (written) |old| testing.allocator.free(old);
            written = testing.allocator.dupe(u8, data) catch @panic("OOM");
        }
    };
    S.written = null;
    defer if (S.written) |old| testing.allocator.free(old);

    var handler: Handler = .init(&t);
    handler.effects.write_pty = &S.writePty;

    var s: Stream = .init(.{ .allocator = testing.allocator, .handler = handler });
    defer s.deinit();

    const cases = [_]struct { input: []const u8, expected: []const u8 }{
        .{ .input = "\x1B[?15n", .expected = "\x1B[?13n" },
        .{ .input = "\x1B[?25n", .expected = "\x1B[?21n" },
        .{ .input = "\x1B[?55n", .expected = "\x1B[?50n" },
        .{ .input = "\x1B[?56n", .expected = "\x1B[?57;0n" },
        .{ .input = "\x1B[?62n", .expected = "\x1B[0*{" },
        .{ .input = "\x1B[?63;123n", .expected = "\x1BP123!~0000\x1B\\" },
        .{ .input = "\x1B[?75n", .expected = "\x1B[?70n" },
        .{ .input = "\x1B[?85n", .expected = "\x1B[?83n" },
    };
    for (cases) |case| {
        s.nextSlice(case.input);
        try testing.expectEqualStrings(case.expected, S.written.?);
    }
}

test "device status: keyboard follows conformance level" {
    var t: Terminal = try .init(testing.io, testing.allocator, .{ .cols = 80, .rows = 24 });
    defer t.deinit(testing.allocator);

    const S = struct {
        var written: ?[]const u8 = null;
        var level: device_attributes.ConformanceLevel = .vt220;
        fn writePty(_: *Handler, data: []const u8) void {
            if (written) |old| testing.allocator.free(old);
            written = testing.allocator.dupe(u8, data) catch @panic("OOM");
        }
        fn da(_: *Handler) device_attributes.Attributes {
            return .{ .primary = .{ .conformance_level = level } };
        }
    };
    S.written = null;
    defer if (S.written) |old| testing.allocator.free(old);

    var handler: Handler = .init(&t);
    handler.effects.write_pty = &S.writePty;

    var s: Stream = .init(.{ .allocator = testing.allocator, .handler = handler });
    defer s.deinit();

    // Without a device attributes callback, the default level.
    s.nextSlice("\x1B[?26n");
    try testing.expectEqualStrings("\x1B[?27;0n", S.written.?);

    s.handler.effects.device_attributes = &S.da;
    S.level = .vt420;
    s.nextSlice("\x1B[?26n");
    try testing.expectEqualStrings("\x1B[?27;0;0;0n", S.written.?);

    S.level = .vt320;
    s.nextSlice("\x1B[?26n");
    try testing.expectEqualStrings("\x1B[?27;0;0n", S.written.?);
}

test "device status: color scheme dark" {
    var t: Terminal = try .init(testing.io, testing.allocator, .{ .cols = 80, .rows = 24 });
    defer t.deinit(testing.allocator);

    const S = struct {
        var written: ?[]const u8 = null;
        fn writePty(_: *Handler, data: []const u8) void {
            if (written) |old| testing.allocator.free(old);
            written = testing.allocator.dupe(u8, data) catch @panic("OOM");
        }
        fn colorScheme(_: *Handler) ?device_status.ColorScheme {
            return .dark;
        }
    };
    S.written = null;
    defer if (S.written) |old| testing.allocator.free(old);

    var handler: Handler = .init(&t);
    handler.effects.write_pty = &S.writePty;
    handler.effects.color_scheme = &S.colorScheme;

    var s: Stream = .init(.{ .allocator = testing.allocator, .handler = handler });
    defer s.deinit();

    // CSI ? 996 n — color scheme query
    s.nextSlice("\x1B[?996n");
    try testing.expectEqualStrings("\x1B[?997;1n", S.written.?);
}

test "device status: color scheme light" {
    var t: Terminal = try .init(testing.io, testing.allocator, .{ .cols = 80, .rows = 24 });
    defer t.deinit(testing.allocator);

    const S = struct {
        var written: ?[]const u8 = null;
        fn writePty(_: *Handler, data: []const u8) void {
            if (written) |old| testing.allocator.free(old);
            written = testing.allocator.dupe(u8, data) catch @panic("OOM");
        }
        fn colorScheme(_: *Handler) ?device_status.ColorScheme {
            return .light;
        }
    };
    S.written = null;
    defer if (S.written) |old| testing.allocator.free(old);

    var handler: Handler = .init(&t);
    handler.effects.write_pty = &S.writePty;
    handler.effects.color_scheme = &S.colorScheme;

    var s: Stream = .init(.{ .allocator = testing.allocator, .handler = handler });
    defer s.deinit();

    // CSI ? 996 n — color scheme query
    s.nextSlice("\x1B[?996n");
    try testing.expectEqualStrings("\x1B[?997;2n", S.written.?);
}

test "device status: color scheme without callback" {
    var t: Terminal = try .init(testing.io, testing.allocator, .{ .cols = 80, .rows = 24 });
    defer t.deinit(testing.allocator);

    const S = struct {
        var written: ?[]const u8 = null;
        fn writePty(_: *Handler, data: []const u8) void {
            if (written) |old| testing.allocator.free(old);
            written = testing.allocator.dupe(u8, data) catch @panic("OOM");
        }
    };
    S.written = null;
    defer if (S.written) |old| testing.allocator.free(old);

    var handler: Handler = .init(&t);
    handler.effects.write_pty = &S.writePty;

    var s: Stream = .init(.{ .allocator = testing.allocator, .handler = handler });
    defer s.deinit();

    // Without color_scheme effect, query should be silently ignored
    s.nextSlice("\x1B[?996n");
    try testing.expect(S.written == null);
}

test "visibility reports" {
    var t: Terminal = try .init(testing.io, testing.allocator, .{ .cols = 80, .rows = 24 });
    defer t.deinit(testing.allocator);

    const S = struct {
        var written: ?[]const u8 = null;
        var count: usize = 0;

        fn writePty(_: *Handler, data: []const u8) void {
            if (written) |old| testing.allocator.free(old);
            written = testing.allocator.dupe(u8, data) catch @panic("OOM");
            count += 1;
        }
    };
    S.written = null;
    S.count = 0;
    defer if (S.written) |old| testing.allocator.free(old);

    var handler: Handler = .init(&t);
    handler.effects.write_pty = &S.writePty;

    var s: Stream = .init(.{ .allocator = testing.allocator, .handler = handler });
    defer s.deinit();

    // Mode 2033 is supported and initially disabled.
    s.nextSlice("\x1B[?2033$p");
    try testing.expectEqualStrings("\x1B[?2033;2$y", S.written.?);

    // A one-shot query reports the current state without enabling the mode.
    s.nextSlice("\x1B[?998n");
    try testing.expectEqualStrings("\x1B[?999;1n", S.written.?);
    try testing.expect(!t.modes.get(.report_visibility));

    // Enabling always sends an immediate report, even when already enabled.
    t.flags.visible = false;
    s.nextSlice("\x1B[?2033h");
    try testing.expectEqualStrings("\x1B[?999;2n", S.written.?);
    const count = S.count;
    s.nextSlice("\x1B[?2033h");
    try testing.expectEqual(count + 1, S.count);

    // Disabling sends no report.
    s.nextSlice("\x1B[?2033l");
    try testing.expectEqual(count + 1, S.count);

    // A terminal reset preserves the view's externally owned visibility.
    s.nextSlice("\x1Bc");
    s.nextSlice("\x1B[?998n");
    try testing.expectEqualStrings("\x1B[?999;2n", S.written.?);
}

test "device status: readonly ignores all" {
    var t: Terminal = try .init(testing.io, testing.allocator, .{ .cols = 80, .rows = 24 });
    defer t.deinit(testing.allocator);

    var s: Stream = .init(.{ .allocator = testing.allocator, .handler = .init(&t) });
    defer s.deinit();

    // All device status queries should be silently ignored without effects
    s.nextSlice("\x1B[5n");
    s.nextSlice("\x1B[6n");
    s.nextSlice("\x1B[?996n");
    s.nextSlice("\x1B[?998n");
    s.nextSlice("\x1B[?26n");
    s.nextSlice("\x1B[?63;1n");

    // Terminal should still be functional
    s.nextSlice("Test");
    const str = try t.plainString(testing.allocator);
    defer testing.allocator.free(str);
    try testing.expectEqualStrings("Test", str);
}

test "device attributes: primary DA" {
    var t: Terminal = try .init(testing.io, testing.allocator, .{ .cols = 80, .rows = 24 });
    defer t.deinit(testing.allocator);

    const S = struct {
        var written: ?[]const u8 = null;
        fn writePty(_: *Handler, data: []const u8) void {
            if (written) |old| testing.allocator.free(old);
            written = testing.allocator.dupe(u8, data) catch @panic("OOM");
        }
        fn da(_: *Handler) device_attributes.Attributes {
            return .{};
        }
    };
    S.written = null;
    defer if (S.written) |old| testing.allocator.free(old);

    var handler: Handler = .init(&t);
    handler.effects.write_pty = &S.writePty;
    handler.effects.device_attributes = &S.da;

    var s: Stream = .init(.{ .allocator = testing.allocator, .handler = handler });
    defer s.deinit();

    s.nextSlice("\x1B[c");
    try testing.expectEqualStrings("\x1b[?62;22c", S.written.?);
}

test "device attributes: secondary DA" {
    var t: Terminal = try .init(testing.io, testing.allocator, .{ .cols = 80, .rows = 24 });
    defer t.deinit(testing.allocator);

    const S = struct {
        var written: ?[]const u8 = null;
        fn writePty(_: *Handler, data: []const u8) void {
            if (written) |old| testing.allocator.free(old);
            written = testing.allocator.dupe(u8, data) catch @panic("OOM");
        }
        fn da(_: *Handler) device_attributes.Attributes {
            return .{};
        }
    };
    S.written = null;
    defer if (S.written) |old| testing.allocator.free(old);

    var handler: Handler = .init(&t);
    handler.effects.write_pty = &S.writePty;
    handler.effects.device_attributes = &S.da;

    var s: Stream = .init(.{ .allocator = testing.allocator, .handler = handler });
    defer s.deinit();

    s.nextSlice("\x1B[>c");
    try testing.expectEqualStrings("\x1b[>1;0;0c", S.written.?);
}

test "device attributes: tertiary DA" {
    var t: Terminal = try .init(testing.io, testing.allocator, .{ .cols = 80, .rows = 24 });
    defer t.deinit(testing.allocator);

    const S = struct {
        var written: ?[]const u8 = null;
        fn writePty(_: *Handler, data: []const u8) void {
            if (written) |old| testing.allocator.free(old);
            written = testing.allocator.dupe(u8, data) catch @panic("OOM");
        }
        fn da(_: *Handler) device_attributes.Attributes {
            return .{};
        }
    };
    S.written = null;
    defer if (S.written) |old| testing.allocator.free(old);

    var handler: Handler = .init(&t);
    handler.effects.write_pty = &S.writePty;
    handler.effects.device_attributes = &S.da;

    var s: Stream = .init(.{ .allocator = testing.allocator, .handler = handler });
    defer s.deinit();

    s.nextSlice("\x1B[=c");
    try testing.expectEqualStrings("\x1bP!|00000000\x1b\\", S.written.?);
}

test "device attributes: readonly ignores" {
    var t: Terminal = try .init(testing.io, testing.allocator, .{ .cols = 80, .rows = 24 });
    defer t.deinit(testing.allocator);

    var s: Stream = .init(.{ .allocator = testing.allocator, .handler = .init(&t) });
    defer s.deinit();

    // All DA queries should be silently ignored without effects
    s.nextSlice("\x1B[c");
    s.nextSlice("\x1B[>c");
    s.nextSlice("\x1B[=c");

    // Terminal should still be functional
    s.nextSlice("Test");
    const str = try t.plainString(testing.allocator);
    defer testing.allocator.free(str);
    try testing.expectEqualStrings("Test", str);
}

test "device attributes: custom response" {
    var t: Terminal = try .init(testing.io, testing.allocator, .{ .cols = 80, .rows = 24 });
    defer t.deinit(testing.allocator);

    const S = struct {
        var written: ?[]const u8 = null;
        fn writePty(_: *Handler, data: []const u8) void {
            if (written) |old| testing.allocator.free(old);
            written = testing.allocator.dupe(u8, data) catch @panic("OOM");
        }
        fn da(_: *Handler) device_attributes.Attributes {
            return .{
                .primary = .{
                    .conformance_level = .vt420,
                    .features = &.{ .ansi_color, .clipboard },
                },
                .secondary = .{
                    .device_type = .vt420,
                    .firmware_version = 100,
                },
            };
        }
    };
    S.written = null;
    defer if (S.written) |old| testing.allocator.free(old);

    var handler: Handler = .init(&t);
    handler.effects.write_pty = &S.writePty;
    handler.effects.device_attributes = &S.da;

    var s: Stream = .init(.{ .allocator = testing.allocator, .handler = handler });
    defer s.deinit();

    s.nextSlice("\x1B[c");
    try testing.expectEqualStrings("\x1b[?64;22;52c", S.written.?);

    s.nextSlice("\x1B[>c");
    try testing.expectEqualStrings("\x1b[>41;100;0c", S.written.?);
}

test "kitty graphics APC response" {
    if (comptime !build_options.kitty_graphics) return error.SkipZigTest;

    var t: Terminal = try .init(testing.io, testing.allocator, .{ .cols = 10, .rows = 10 });
    defer t.deinit(testing.allocator);

    const S = struct {
        var written: ?[]const u8 = null;
        fn writePty(_: *Handler, data: []const u8) void {
            if (written) |old| testing.allocator.free(old);
            written = testing.allocator.dupe(u8, data) catch @panic("OOM");
        }
    };
    S.written = null;
    defer if (S.written) |old| testing.allocator.free(old);

    var handler: Handler = .init(&t);
    handler.effects.write_pty = &S.writePty;

    var s: Stream = .init(.{ .allocator = testing.allocator, .handler = handler });
    defer s.deinit();

    // Send a kitty graphics transmit command with image id 1
    s.nextSlice("\x1b_Ga=t,t=d,f=24,i=1,s=1,v=2,c=10,r=1;////////\x1b\\");

    // Should have written a response back
    try testing.expectEqualStrings("\x1b_Gi=1;OK\x1b\\", S.written.?);
}

test "kitty graphics via APC" {
    if (comptime !build_options.kitty_graphics) return error.SkipZigTest;

    var t: Terminal = try .init(testing.io, testing.allocator, .{ .cols = 10, .rows = 10 });
    defer t.deinit(testing.allocator);

    const handler: Handler = .init(&t);
    var s: Stream = .init(.{ .allocator = testing.allocator, .handler = handler });
    defer s.deinit();

    // Send a kitty graphics transmit command via APC:
    // ESC _ G <payload> ESC \
    // a=t,t=d,f=24,i=1,s=1,v=2,c=10,r=1;//////// (1x2 RGB direct)
    s.nextSlice("\x1b_Ga=t,t=d,f=24,i=1,s=1,v=2,c=10,r=1;////////\x1b\\");

    const storage = &t.screens.active.kitty_images;
    const img = storage.imageById(1).?;
    try testing.expectEqual(.rgb, img.format);
}

test "kitty graphics APC cancelled or aborted is discarded" {
    if (comptime !build_options.kitty_graphics) return error.SkipZigTest;

    // CAN (0x18) and SUB (0x1A) cancel the APC, and CSI (0x9B), like
    // any 8-bit control other than ST, aborts it. Either way the
    // transmit command must not run, so image 7 is never stored.
    for ([_][]const u8{ "\x18", "\x1a", "\x9b" }) |ending| {
        var t: Terminal = try .init(testing.io, testing.allocator, .{ .cols = 10, .rows = 10 });
        defer t.deinit(testing.allocator);

        const handler: Handler = .init(&t);
        var s: Stream = .init(.{ .allocator = testing.allocator, .handler = handler });
        defer s.deinit();

        s.nextSlice("\x1b_Ga=t,f=24,s=1,v=1,i=7;AAAA");
        s.nextSlice(ending);

        const storage = &t.screens.active.kitty_images;
        try testing.expect(storage.imageById(7) == null);
    }
}

test "continuation reconstructs standard stream without duplicate effects" {
    const S = struct {
        var bell_count: usize = 0;
        var title_count: usize = 0;
        var write_count: usize = 0;
        var notification_count: usize = 0;
        var clipboard_count: usize = 0;

        fn bell(_: *Handler) void {
            bell_count += 1;
        }

        fn titleChanged(_: *Handler) void {
            title_count += 1;
        }

        fn writePty(_: *Handler, _: []const u8) void {
            write_count += 1;
        }

        fn desktopNotification(
            _: *Handler,
            _: Action.ShowDesktopNotification,
        ) void {
            notification_count += 1;
        }

        fn clipboardWrite(
            _: *Handler,
            write: clipboard.Write,
        ) void {
            clipboard_count += 1;
            write.reply(.{ .success = .{} });
        }

        fn reset() void {
            bell_count = 0;
            title_count = 0;
            write_count = 0;
            notification_count = 0;
            clipboard_count = 0;
        }
    };
    S.reset();

    const committed = "A\n\x07" ++
        "\x1b]2;title\x1b\\" ++
        "\x1b[5n" ++
        "\x1b]9;body\x1b\\" ++
        "\x1b]52;c;aA==\x1b\\";

    var source_terminal: Terminal = try .init(
        testing.io,
        testing.allocator,
        .{ .cols = 80, .rows = 24 },
    );
    defer source_terminal.deinit(testing.allocator);

    var source_handler: Handler = .init(&source_terminal);
    source_handler.effects.bell = &S.bell;
    source_handler.effects.title_changed = &S.titleChanged;
    source_handler.effects.write_pty = &S.writePty;
    source_handler.effects.desktop_notification = &S.desktopNotification;
    source_handler.effects.clipboard_write = &S.clipboardWrite;
    var source = Stream.init(.{
        .allocator = testing.allocator,
        .handler = source_handler,
        .continuation_max_bytes = 1024,
    });
    defer source.deinit();

    // Terminal mutation and all callbacks have already committed. The
    // unfinished CSI is the only input needed to recreate the stream state.
    source.nextSlice(committed ++ "\x1b[31");
    try testing.expectEqual(@as(usize, 1), S.bell_count);
    try testing.expectEqual(@as(usize, 1), S.title_count);
    try testing.expectEqual(@as(usize, 1), S.write_count);
    try testing.expectEqual(@as(usize, 1), S.notification_count);
    try testing.expectEqual(@as(usize, 1), S.clipboard_count);

    var continuation_buf: [1024]u8 = undefined;
    var continuation_writer: std.Io.Writer = .fixed(&continuation_buf);
    try source.writeContinuation(&continuation_writer);
    try testing.expectEqualStrings("\x1b[31", continuation_writer.buffered());

    var restored_terminal: Terminal = try .init(
        testing.io,
        testing.allocator,
        .{ .cols = 80, .rows = 24 },
    );
    defer restored_terminal.deinit(testing.allocator);

    // Stand in for restoring the already-committed terminal snapshot.
    {
        var snapshot_stream: Stream = .init(.{
            .allocator = testing.allocator,
            .handler = .init(&restored_terminal),
        });
        defer snapshot_stream.deinit();
        snapshot_stream.nextSlice(committed);
    }

    const before = try restored_terminal.plainString(testing.allocator);
    defer testing.allocator.free(before);
    const before_x = restored_terminal.screens.active.cursor.x;
    const before_y = restored_terminal.screens.active.cursor.y;
    const before_style = restored_terminal.screens.active.cursor.style_id;
    const before_title = restored_terminal.getTitle().?;

    var restored_handler: Handler = .init(&restored_terminal);
    restored_handler.effects.bell = &S.bell;
    restored_handler.effects.title_changed = &S.titleChanged;
    restored_handler.effects.write_pty = &S.writePty;
    restored_handler.effects.desktop_notification = &S.desktopNotification;
    restored_handler.effects.clipboard_write = &S.clipboardWrite;
    var restored = Stream.init(.{
        .allocator = testing.allocator,
        .handler = restored_handler,
        .continuation_max_bytes = 1024,
    });
    defer restored.deinit();

    S.reset();
    restored.nextSlice(continuation_writer.buffered());
    try testing.expectEqual(@as(usize, 0), S.bell_count);
    try testing.expectEqual(@as(usize, 0), S.title_count);
    try testing.expectEqual(@as(usize, 0), S.write_count);
    try testing.expectEqual(@as(usize, 0), S.notification_count);
    try testing.expectEqual(@as(usize, 0), S.clipboard_count);
    const after = try restored_terminal.plainString(testing.allocator);
    defer testing.allocator.free(after);
    try testing.expectEqualStrings(before, after);
    try testing.expectEqual(before_x, restored_terminal.screens.active.cursor.x);
    try testing.expectEqual(before_y, restored_terminal.screens.active.cursor.y);
    try testing.expectEqual(before_style, restored_terminal.screens.active.cursor.style_id);
    try testing.expectEqualStrings(before_title, restored_terminal.getTitle().?);

    source.nextSlice("mB");
    restored.nextSlice("mB");
    const source_text = try source_terminal.plainString(testing.allocator);
    defer testing.allocator.free(source_text);
    const restored_text = try restored_terminal.plainString(testing.allocator);
    defer testing.allocator.free(restored_text);
    try testing.expectEqualStrings(source_text, restored_text);
    try testing.expectEqual(
        source_terminal.screens.active.cursor.style_id,
        restored_terminal.screens.active.cursor.style_id,
    );
}

/// A drop effect for tests that only need OSC 72 processed.
fn testIgnoreDrop(_: *Handler, _: dnd.DropEvent) void {}

test "kitty dnd: ignored without drop effect" {
    const S = struct {
        var pty: std.ArrayList(u8) = .empty;
        fn writePty(_: *Handler, data: []const u8) void {
            pty.appendSlice(testing.allocator, data) catch unreachable;
        }
    };
    S.pty = .empty;
    defer S.pty.deinit(testing.allocator);

    var t: Terminal = try .init(testing.io, testing.allocator, .{ .cols = 80, .rows = 24 });
    defer t.deinit(testing.allocator);

    var handler: Handler = .init(&t);
    handler.effects.write_pty = &S.writePty;
    var s: Stream = .init(.{ .allocator = testing.allocator, .handler = handler });
    defer s.deinit();

    // Without an embedder to connect the protocol to the OS, queries go
    // unanswered and registrations are not recorded, so programs fall
    // back to their behavior without the protocol.
    s.nextSlice("\x1B]72;t=q\x1B\\");
    s.nextSlice("\x1B]72;t=a;text/plain\x1B\\");
    try testing.expectEqualStrings("", S.pty.items);
    try testing.expect(t.kitty_dnd == null);
}

test "kitty dnd: query response" {
    const S = struct {
        var pty: std.ArrayList(u8) = .empty;
        fn writePty(_: *Handler, data: []const u8) void {
            pty.appendSlice(testing.allocator, data) catch unreachable;
        }
    };
    S.pty = .empty;
    defer S.pty.deinit(testing.allocator);

    var t: Terminal = try .init(testing.io, testing.allocator, .{ .cols = 80, .rows = 24 });
    defer t.deinit(testing.allocator);

    var handler: Handler = .init(&t);
    handler.effects.write_pty = &S.writePty;
    handler.effects.drop = &testIgnoreDrop;
    var s: Stream = .init(.{ .allocator = testing.allocator, .handler = handler });
    defer s.deinit();

    s.nextSlice("\x1B]72;t=q:i=3\x1B\\");
    try testing.expectEqualStrings("\x1b]72;t=q:i=3\x1b\\", S.pty.items);
}

test "kitty dnd: register, drop, and serve data from the effect" {
    const S = struct {
        var pty: std.ArrayList(u8) = .empty;
        fn writePty(_: *Handler, data: []const u8) void {
            pty.appendSlice(testing.allocator, data) catch unreachable;
        }

        // Serves data requests immediately, from within the effect,
        // as an embedder with synchronous access to the data would.
        fn drop(handler: *Handler, ev: dnd.DropEvent) void {
            if (ev != .data_request) return;
            const target = &handler.terminal.kitty_dnd.?.drop;
            var buf: [64]u8 = undefined;
            var pty_writer = handler.ptyWriter(&buf);
            defer pty_writer.writer.flush() catch unreachable;
            testing.expectEqualStrings("text/plain", ev.data_request.mime) catch unreachable;
            var id: ?u32 = ev.data_request.id;
            while (id) |i| {
                target.respondData(&pty_writer.writer, i, "hello") catch unreachable;
                const next = target.respondEnd(&pty_writer.writer, i) catch unreachable;
                id = if (next) |r| r.id else null;
            }
        }
    };
    S.pty = .empty;
    defer S.pty.deinit(testing.allocator);

    var t: Terminal = try .init(testing.io, testing.allocator, .{ .cols = 80, .rows = 24 });
    defer t.deinit(testing.allocator);

    var handler: Handler = .init(&t);
    handler.effects.write_pty = &S.writePty;
    handler.effects.drop = &S.drop;
    var s: Stream = .init(.{ .allocator = testing.allocator, .handler = handler });
    defer s.deinit();

    // Client registers to accept drops.
    s.nextSlice("\x1B]72;t=a;text/plain text/uri-list\x1B\\");
    try testing.expectEqualStrings("", S.pty.items);
    try testing.expect(t.kitty_dnd != null);

    // A native drop arrives; the embedder feeds it to the terminal
    // state and delivers the produced event bytes itself.
    {
        var aw: std.Io.Writer.Allocating = .init(testing.allocator);
        defer aw.deinit();
        try testing.expect(!try t.kitty_dnd.?.drop.dragDrop(testing.allocator, &aw.writer, .{
            .cell_x = 2,
            .cell_y = 1,
            .pixel_x = 20,
            .pixel_y = 18,
            .operations = .{ .copy = true },
        }, &.{"text/plain"}));
        try testing.expectEqualStrings(
            "\x1b]72;t=M:x=2:y=1:X=20:Y=18:o=1:m=0;text/plain \x1b\\",
            aw.written(),
        );
    }

    // The client requests the data, which the effect serves, and
    // concludes.
    s.nextSlice("\x1B]72;t=r:x=1\x1B\\");
    try testing.expectEqualStrings(
        "\x1b]72;t=r:x=1:m=0;aGVsbG8=\x1b\\" ++ "\x1b]72;t=r:x=1\x1b\\",
        S.pty.items,
    );
    S.pty.clearRetainingCapacity();

    s.nextSlice("\x1B]72;t=r\x1B\\");
    try testing.expectEqualStrings("", S.pty.items);
    try testing.expect(t.kitty_dnd.?.drop.request() == null);
    try testing.expect(!t.kitty_dnd.?.drop.dropped);
}

test "kitty dnd: state updates work without write_pty effect" {
    var t: Terminal = try .init(testing.io, testing.allocator, .{ .cols = 80, .rows = 24 });
    defer t.deinit(testing.allocator);

    var handler: Handler = .init(&t);
    handler.effects.drop = &testIgnoreDrop;
    var s: Stream = .init(.{ .allocator = testing.allocator, .handler = handler });
    defer s.deinit();

    // Queries produce no output (nowhere to write) but registration
    // state still updates.
    s.nextSlice("\x1B]72;t=q\x1B\\");
    s.nextSlice("\x1B]72;t=a\x1B\\");
    try testing.expect(t.kitty_dnd != null);

    // The terminal remains functional.
    s.nextSlice("ok");
    const str = try t.plainString(testing.allocator);
    defer testing.allocator.free(str);
    try testing.expectEqualStrings("ok", str);
}

test "kitty dnd: registration survives terminal reset" {
    const S = struct {
        var pty: std.ArrayList(u8) = .empty;
        fn writePty(_: *Handler, data: []const u8) void {
            pty.appendSlice(testing.allocator, data) catch unreachable;
        }
    };
    S.pty = .empty;
    defer S.pty.deinit(testing.allocator);

    var t: Terminal = try .init(testing.io, testing.allocator, .{ .cols = 80, .rows = 24 });
    defer t.deinit(testing.allocator);

    var handler: Handler = .init(&t);
    handler.effects.write_pty = &S.writePty;
    handler.effects.drop = &testIgnoreDrop;
    var s: Stream = .init(.{ .allocator = testing.allocator, .handler = handler });
    defer s.deinit();

    // Start a chunked command, then reset mid-chunk.
    s.nextSlice("\x1B]72;t=a:i=5\x1B\\");
    s.nextSlice("\x1B]72;t=m:o=1:m=1;text/pl\x1B\\");
    s.nextSlice("\x1Bc");

    // Registration survives (matching kitty), chunking was interrupted
    // so a new command is not treated as a continuation.
    try testing.expect(t.kitty_dnd != null);
    try testing.expect(!t.kitty_dnd.?.chunking.active);
    s.nextSlice("\x1B]72;t=q\x1B\\");
    try testing.expectEqualStrings("\x1b]72;t=q\x1b\\", S.pty.items);
}

test "kitty dnd: effect reports registration, acceptance, and conclusion" {
    const S = struct {
        var events: std.ArrayList(std.meta.Tag(dnd.DropEvent)) = .empty;
        var mimes: std.ArrayList(u8) = .empty;

        fn clear() void {
            events.deinit(testing.allocator);
            events = .empty;
            mimes.deinit(testing.allocator);
            mimes = .empty;
        }

        var operation: dnd.Operation = .none;

        fn drop(_: *Handler, ev: dnd.DropEvent) void {
            events.append(testing.allocator, ev) catch unreachable;
            const list = switch (ev) {
                .registration => |r| r.mimes,
                .acceptance => |a| a.mimes,
                .concluded => |op| {
                    operation = op;
                    return;
                },
                .data_request => return,
            };
            mimes.clearRetainingCapacity();
            var it = list.iterator();
            while (it.next()) |m| {
                mimes.appendSlice(testing.allocator, m) catch unreachable;
                mimes.append(testing.allocator, ',') catch unreachable;
            }
        }
    };
    S.clear();
    defer S.clear();

    var t: Terminal = try .init(testing.io, testing.allocator, .{ .cols = 80, .rows = 24 });
    defer t.deinit(testing.allocator);

    var handler: Handler = .init(&t);
    handler.effects.drop = &S.drop;
    var s: Stream = .init(.{ .allocator = testing.allocator, .handler = handler });
    defer s.deinit();

    // Registration with a MIME list.
    s.nextSlice("\x1B]72;t=a;image/png text/plain\x1B\\");
    try testing.expectEqual(@as(usize, 1), S.events.items.len);
    try testing.expect(S.events.items[0] == .registration);
    try testing.expectEqualStrings("image/png,text/plain,", S.mimes.items);

    // A native drag and the client's answer.
    {
        var aw: std.Io.Writer.Allocating = .init(testing.allocator);
        defer aw.deinit();
        _ = try t.kitty_dnd.?.drop.dragDrop(testing.allocator, &aw.writer, .{
            .cell_x = 0,
            .cell_y = 0,
            .pixel_x = 0,
            .pixel_y = 0,
            .operations = .{ .copy = true },
        }, &.{"text/plain"});
    }
    s.nextSlice("\x1B]72;t=m:o=2;text/plain\x1B\\");
    try testing.expectEqual(@as(usize, 2), S.events.items.len);
    try testing.expect(S.events.items[1] == .acceptance);
    try testing.expectEqualStrings("text/plain,", S.mimes.items);

    // Conclusion carries the performed operation.
    s.nextSlice("\x1B]72;t=r:o=2\x1B\\");
    try testing.expectEqual(@as(usize, 3), S.events.items.len);
    try testing.expect(S.events.items[2] == .concluded);
    try testing.expectEqual(dnd.Operation.move, S.operation);

    // Unregistration reports with no MIME types.
    s.nextSlice("\x1B]72;t=A\x1B\\");
    try testing.expectEqual(@as(usize, 4), S.events.items.len);
    try testing.expect(S.events.items[3] == .registration);
    try testing.expect(t.kitty_dnd == null);
    try testing.expectEqualStrings("", S.mimes.items);
}

/// A drag effect for tests that only need OSC 72 processed.
fn testIgnoreDrag(_: *Handler, _: dnd.DragEvent) void {}

test "kitty dnd: drag offers refused without drag effect" {
    const S = struct {
        var pty: std.ArrayList(u8) = .empty;
        fn writePty(_: *Handler, data: []const u8) void {
            pty.appendSlice(testing.allocator, data) catch unreachable;
        }
    };
    S.pty = .empty;
    defer S.pty.deinit(testing.allocator);

    var t: Terminal = try .init(testing.io, testing.allocator, .{ .cols = 80, .rows = 24 });
    defer t.deinit(testing.allocator);

    var handler: Handler = .init(&t);
    handler.effects.write_pty = &S.writePty;
    handler.effects.drop = &testIgnoreDrop;
    var s: Stream = .init(.{ .allocator = testing.allocator, .handler = handler });
    defer s.deinit();

    s.nextSlice("\x1B]72;t=o:x=1\x1B\\");
    try testing.expect(t.kitty_dnd == null);
    s.nextSlice("\x1B]72;t=P:x=-1\x1B\\");
    try testing.expectEqualStrings(
        "\x1b]72;t=E:m=0;EPERM:drag out is not supported by this terminal\x1b\\",
        S.pty.items,
    );
}

test "kitty dnd: drops ignored without drop effect" {
    const S = struct {
        var pty: std.ArrayList(u8) = .empty;
        fn writePty(_: *Handler, data: []const u8) void {
            pty.appendSlice(testing.allocator, data) catch unreachable;
        }
    };
    S.pty = .empty;
    defer S.pty.deinit(testing.allocator);

    var t: Terminal = try .init(testing.io, testing.allocator, .{ .cols = 80, .rows = 24 });
    defer t.deinit(testing.allocator);

    var handler: Handler = .init(&t);
    handler.effects.write_pty = &S.writePty;
    handler.effects.drag = &testIgnoreDrag;
    var s: Stream = .init(.{ .allocator = testing.allocator, .handler = handler });
    defer s.deinit();

    // Drags work, so queries are answered, but registering for drops
    // does nothing.
    s.nextSlice("\x1B]72;t=a;text/plain\x1B\\");
    try testing.expect(t.kitty_dnd == null);
    s.nextSlice("\x1B]72;t=q\x1B\\");
    try testing.expectEqualStrings("\x1b]72;t=q\x1b\\", S.pty.items);
}

test "kitty dnd: effect reports drag start and data" {
    const S = struct {
        var events: std.ArrayList(std.meta.Tag(dnd.DragEvent)) = .empty;
        var bytes: std.ArrayList(u8) = .empty;
        var status: dnd.DragEvent.Data.Status = .pending;

        fn clear() void {
            events.deinit(testing.allocator);
            events = .empty;
            bytes.deinit(testing.allocator);
            bytes = .empty;
        }

        fn drag(_: *Handler, ev: dnd.DragEvent) void {
            events.append(testing.allocator, ev) catch unreachable;
            switch (ev) {
                .offers => |enabled| testing.expect(enabled) catch unreachable,
                .start => |offer| {
                    testing.expect(offer.operations.copy) catch unreachable;
                    testing.expect(!offer.operations.move) catch unreachable;
                    testing.expectEqual(@as(usize, 2), offer.items.len) catch unreachable;
                    testing.expectEqualStrings("text/plain", offer.items[0].mime) catch unreachable;
                    testing.expectEqualStrings("hello", offer.items[0].pre_sent.?) catch unreachable;
                    testing.expectEqualStrings("text/html", offer.items[1].mime) catch unreachable;
                    testing.expect(offer.items[1].pre_sent == null) catch unreachable;
                    testing.expectEqual(@as(usize, 0), offer.images.len) catch unreachable;
                },
                .data => |data| {
                    testing.expectEqual(@as(u32, 1), data.index) catch unreachable;
                    bytes.appendSlice(testing.allocator, data.bytes) catch unreachable;
                    status = data.status;
                },
                .image, .cancel => {},
            }
        }
    };
    S.clear();
    defer S.clear();

    var t: Terminal = try .init(testing.io, testing.allocator, .{ .cols = 80, .rows = 24 });
    defer t.deinit(testing.allocator);

    var handler: Handler = .init(&t);
    handler.effects.drag = &S.drag;
    var s: Stream = .init(.{ .allocator = testing.allocator, .handler = handler });
    defer s.deinit();

    // The program offers a drag with pre-sent data and starts it.
    s.nextSlice("\x1B]72;t=o:x=1\x1B\\");
    s.nextSlice("\x1B]72;t=o:o=1;text/plain text/html\x1B\\");
    s.nextSlice("\x1B]72;t=p:x=0;aGVsbG8=\x1B\\");
    s.nextSlice("\x1B]72;t=P:x=-1\x1B\\");
    try testing.expectEqual(@as(usize, 2), S.events.items.len);
    try testing.expect(S.events.items[1] == .start);

    // The native drag started and a drop target wants the HTML, which
    // the program sends in pieces.
    var aw: std.Io.Writer.Allocating = .init(testing.allocator);
    defer aw.deinit();
    try t.kitty_dnd.?.drag.startResult(testing.allocator, &aw.writer, null);
    try t.kitty_dnd.?.drag.requestData(&aw.writer, 1);
    s.nextSlice("\x1B]72;t=e:y=1:m=1;PGh0\x1B\\");
    s.nextSlice("\x1B]72;t=e:y=1:m=1;bWw+\x1B\\");
    try testing.expectEqual(dnd.DragEvent.Data.Status.pending, S.status);
    s.nextSlice("\x1B]72;t=e:y=1:m=0\x1B\\");
    try testing.expectEqualStrings("<html>", S.bytes.items);
    try testing.expectEqual(dnd.DragEvent.Data.Status.complete, S.status);
    try testing.expectEqual(@as(usize, 5), S.events.items.len);

    // The program cancels the drag.
    s.nextSlice("\x1B]72;t=E:y=-1\x1B\\");
    try testing.expect(S.events.items[S.events.items.len - 1] == .cancel);
}

/// Capture state for the Handler.paste tests below: every pty write and
/// the clipboard reads the program makes afterwards.
const PasteCapture = struct {
    var written: std.ArrayList(u8) = .empty;
    var write_count: usize = 0;
    var read_count: usize = 0;
    var read_granted_count: usize = 0;
    var last_read_granted: bool = false;
    var last_read_name: [64]u8 = undefined;
    var last_read_name_len: usize = 0;

    fn reset() void {
        written.clearRetainingCapacity();
        write_count = 0;
        read_count = 0;
        read_granted_count = 0;
        last_read_granted = false;
        last_read_name_len = 0;
    }

    fn deinit() void {
        written.deinit(testing.allocator);
        written = .empty;
    }

    fn writePty(_: *Handler, data: []const u8) void {
        written.appendSlice(testing.allocator, data) catch @panic("OOM");
        write_count += 1;
    }

    fn clipboardRead(_: *Handler, read: clipboard.Read) void {
        read_count += 1;
        last_read_granted = read.granted;
        if (read.granted) read_granted_count += 1;
        last_read_name_len = read.name.len;
        @memcpy(last_read_name[0..read.name.len], read.name);
        read.reply(.{ .success = .{ .contents = &.{.{
            .mime = "text/plain",
            .data = "Ghostty",
        }} } });
    }

    fn readName() []const u8 {
        return last_read_name[0..last_read_name_len];
    }
};

test "paste: no write_pty effect is an error" {
    var t: Terminal = try .init(testing.io, testing.allocator, .{ .cols = 80, .rows = 24 });
    defer t.deinit(testing.allocator);

    var handler: Handler = .init(&t);
    defer handler.deinit();
    try testing.expectError(error.NoWritePty, handler.paste(.{
        .contents = .{ .memory = &.{.{ .mime = "text/plain", .data = "hello" }} },
    }));
}

test "paste: plain text converts newlines and strips unsafe bytes" {
    var t: Terminal = try .init(testing.io, testing.allocator, .{ .cols = 80, .rows = 24 });
    defer t.deinit(testing.allocator);

    const S = PasteCapture;
    S.reset();
    defer S.deinit();

    var handler: Handler = .init(&t);
    defer handler.deinit();
    handler.effects.write_pty = &S.writePty;

    // Newlines are unsafe unbracketed; the embedder confirmed.
    try testing.expect(try handler.paste(.{
        .contents = .{ .memory = &.{.{ .mime = "text/plain", .data = "hel\x1blo\nwor\x00ld" }} },
        .allow_unsafe = true,
    }));
    try testing.expectEqualStrings("hel lo\rwor ld", S.written.items);
    try testing.expectEqual(@as(usize, 1), S.write_count);

    // The first text representation is used; others are ignored.
    S.reset();
    try testing.expect(try handler.paste(.{
        .contents = .{ .memory = &.{
            .{ .mime = "image/png", .data = "\x89PNG" },
            .{ .mime = "UTF8_STRING", .data = "hi" },
            .{ .mime = "text/plain", .data = "ignored" },
        } },
    }));
    try testing.expectEqualStrings("hi", S.written.items);
    try testing.expectEqual(@as(usize, 1), S.write_count);
}

test "paste: unsafe text is refused unless allowed" {
    var t: Terminal = try .init(testing.io, testing.allocator, .{ .cols = 80, .rows = 24 });
    defer t.deinit(testing.allocator);

    const S = PasteCapture;
    S.reset();
    defer S.deinit();

    var handler: Handler = .init(&t);
    defer handler.deinit();
    handler.effects.write_pty = &S.writePty;

    try testing.expectError(error.UnsafePaste, handler.paste(.{
        .contents = .{ .memory = &.{.{ .mime = "text/plain", .data = "rm -rf /\n" }} },
    }));
    try testing.expectEqual(@as(usize, 0), S.write_count);

    try testing.expect(try handler.paste(.{
        .contents = .{ .memory = &.{.{ .mime = "text/plain", .data = "rm -rf /\n" }} },
        .allow_unsafe = true,
    }));
    try testing.expectEqualStrings("rm -rf /\r", S.written.items);

    // A carriage return is the Enter key on the input stream, so it
    // is refused exactly like a newline.
    S.reset();
    try testing.expectError(error.UnsafePaste, handler.paste(.{
        .contents = .{ .memory = &.{.{ .mime = "text/plain", .data = "rm -rf /\r" }} },
    }));
    try testing.expectEqual(@as(usize, 0), S.write_count);

    try testing.expect(try handler.paste(.{
        .contents = .{ .memory = &.{.{ .mime = "text/plain", .data = "rm -rf /\r" }} },
        .allow_unsafe = true,
    }));
    try testing.expectEqualStrings("rm -rf /\r", S.written.items);
}

test "paste: bracketed paste frames the text" {
    var t: Terminal = try .init(testing.io, testing.allocator, .{ .cols = 80, .rows = 24 });
    defer t.deinit(testing.allocator);

    const S = PasteCapture;
    S.reset();
    defer S.deinit();

    var handler: Handler = .init(&t);
    defer handler.deinit();
    handler.effects.write_pty = &S.writePty;
    t.modes.set(.bracketed_paste, true);

    // Line terminators are safe inside the frame and are preserved.
    try testing.expect(try handler.paste(.{
        .contents = .{ .memory = &.{.{ .mime = "text/plain", .data = "hello\nworld" }} },
    }));
    try testing.expectEqualStrings("\x1b[200~hello\nworld\x1b[201~", S.written.items);
    try testing.expectEqual(@as(usize, 1), S.write_count);

    S.reset();
    try testing.expect(try handler.paste(.{
        .contents = .{ .memory = &.{.{ .mime = "text/plain", .data = "hello\r\nworld" }} },
    }));
    try testing.expectEqualStrings("\x1b[200~hello\r\nworld\x1b[201~", S.written.items);

    // The frame terminator is not.
    S.reset();
    try testing.expectError(error.UnsafePaste, handler.paste(.{
        .contents = .{ .memory = &.{.{ .mime = "text/plain", .data = "he\x1b[201~llo" }} },
    }));
    try testing.expectEqual(@as(usize, 0), S.write_count);

    // Allowed, the stripper still defuses it: ESC becomes a space.
    try testing.expect(try handler.paste(.{
        .contents = .{ .memory = &.{.{ .mime = "text/plain", .data = "he\x1b[201~llo" }} },
        .allow_unsafe = true,
    }));
    try testing.expectEqualStrings("\x1b[200~he [201~llo\x1b[201~", S.written.items);
}

test "paste: no text representation writes nothing" {
    var t: Terminal = try .init(testing.io, testing.allocator, .{ .cols = 80, .rows = 24 });
    defer t.deinit(testing.allocator);

    const S = PasteCapture;
    S.reset();
    defer S.deinit();

    var handler: Handler = .init(&t);
    defer handler.deinit();
    handler.effects.write_pty = &S.writePty;

    try testing.expect(!try handler.paste(.{
        .contents = .{ .memory = &.{.{ .mime = "image/png", .data = "\x89PNG" }} },
    }));
    try testing.expect(!try handler.paste(.{
        .contents = .{ .memory = &.{} },
    }));
    try testing.expect(!try handler.paste(.{
        .contents = .{ .memory = &.{.{ .mime = "text/plain", .data = "" }} },
    }));
    try testing.expectEqual(@as(usize, 0), S.write_count);
}

test "paste: large text streams to the pty in chunks" {
    var t: Terminal = try .init(testing.io, testing.allocator, .{ .cols = 80, .rows = 24 });
    defer t.deinit(testing.allocator);

    const S = PasteCapture;
    S.reset();
    defer S.deinit();

    var handler: Handler = .init(&t);
    defer handler.deinit();
    handler.effects.write_pty = &S.writePty;
    t.modes.set(.bracketed_paste, true);

    // Two full chunks and a partial one with the frame, never the
    // whole thing at once.
    const data: [10_000]u8 = @splat('x');
    try testing.expect(try handler.paste(.{
        .contents = .{ .memory = &.{.{ .mime = "text/plain", .data = &data }} },
    }));
    const total = data.len + "\x1b[200~\x1b[201~".len;
    try testing.expectEqual(
        @as(usize, (total + Handler.paste_chunk_size - 1) / Handler.paste_chunk_size),
        S.write_count,
    );
    try testing.expectEqual(total, S.written.items.len);
    try testing.expect(std.mem.startsWith(u8, S.written.items, "\x1b[200~xxx"));
    try testing.expect(std.mem.endsWith(u8, S.written.items, "xxx\x1b[201~"));
}

/// A paste contents reader for the tests: serves fixed data per MIME
/// type in pieces, counting the reads of each representation.
const PasteReader = struct {
    mimes: []const []const u8,
    data: []const []const u8,
    piece: usize = 3,
    reads: [4]usize = @splat(0),
    /// Fail after this many bytes of a read.
    fail_after: ?usize = null,

    fn contents(self: *PasteReader) paste_pkg.Contents {
        return .{ .reader = .{
            .mimes = self.mimes,
            .read = .{ .ctx = self, .read_fn = &read },
        } };
    }

    fn read(ctx: ?*anyopaque, mime: []const u8, sink: *std.Io.Writer) clipboard.MimeReader.Error!void {
        const self: *PasteReader = @ptrCast(@alignCast(ctx.?));
        const index: usize = for (self.mimes, 0..) |m, i| {
            if (std.mem.eql(u8, m, mime)) break i;
        } else return error.ReadFailed;
        self.reads[index] += 1;
        const data = self.data[index];
        var offset: usize = 0;
        while (offset < data.len) {
            if (self.fail_after) |limit| if (offset >= limit) return error.ReadFailed;
            const n = @min(self.piece, data.len - offset);
            try sink.writeAll(data[offset..][0..n]);
            offset += n;
        }
    }
};

test "paste: reader contents are read on demand" {
    var t: Terminal = try .init(testing.io, testing.allocator, .{ .cols = 80, .rows = 24 });
    defer t.deinit(testing.allocator);

    const S = PasteCapture;
    S.reset();
    defer S.deinit();

    var handler: Handler = .init(&t);
    defer handler.deinit();
    handler.effects.write_pty = &S.writePty;
    handler.effects.clipboard_read = &S.clipboardRead;

    // Unsafe text is refused from one read with nothing written; the
    // image is never read.
    var reader: PasteReader = .{
        .mimes = &.{ "image/png", "text/plain" },
        .data = &.{ "\x89PNG", "echo hi\nrm -rf /\n" },
    };
    try testing.expectError(error.UnsafePaste, handler.paste(.{
        .contents = reader.contents(),
    }));
    try testing.expectEqual(@as(usize, 0), S.write_count);
    try testing.expectEqual(@as(usize, 0), reader.reads[0]);
    try testing.expectEqual(@as(usize, 1), reader.reads[1]);

    // Allowed, the text is read once, encoded.
    reader.reads = @splat(0);
    try testing.expect(try handler.paste(.{
        .contents = reader.contents(),
        .allow_unsafe = true,
    }));
    try testing.expectEqualStrings("echo hi\rrm -rf /\r", S.written.items);
    try testing.expectEqual(@as(usize, 0), reader.reads[0]);
    try testing.expectEqual(@as(usize, 1), reader.reads[1]);

    // Safe text is read once too: buffered for the check, then written.
    S.reset();
    reader = .{
        .mimes = &.{"text/plain"},
        .data = &.{"hello world"},
    };
    try testing.expect(try handler.paste(.{ .contents = reader.contents() }));
    try testing.expectEqualStrings("hello world", S.written.items);
    try testing.expectEqual(@as(usize, 1), reader.reads[0]);

    // Empty text is nothing to paste, found on the one read.
    S.reset();
    reader = .{
        .mimes = &.{"text/plain"},
        .data = &.{""},
    };
    try testing.expect(!try handler.paste(.{ .contents = reader.contents() }));
    try testing.expectEqual(@as(usize, 0), S.write_count);
    try testing.expectEqual(@as(usize, 1), reader.reads[0]);

    // A paste event lists the types and reads nothing at all.
    S.reset();
    t.modes.set(.kitty_paste_events, true);
    reader = .{
        .mimes = &.{ "text/plain", "image/png" },
        .data = &.{ "secret", "\x89PNG" },
    };
    try testing.expect(try handler.paste(.{ .contents = reader.contents() }));
    try testing.expect(std.mem.indexOf(u8, S.written.items, ";dGV4dC9wbGFpbiBpbWFnZS9wbmcK\x1b\\") != null);
    try testing.expect(std.mem.indexOf(u8, S.written.items, "secret") == null);
    try testing.expectEqual(@as(usize, 0), reader.reads[0]);
    try testing.expectEqual(@as(usize, 0), reader.reads[1]);
}

test "paste: reader failure writes nothing" {
    var t: Terminal = try .init(testing.io, testing.allocator, .{ .cols = 80, .rows = 24 });
    defer t.deinit(testing.allocator);

    const S = PasteCapture;
    S.reset();
    defer S.deinit();

    var handler: Handler = .init(&t);
    defer handler.deinit();
    handler.effects.write_pty = &S.writePty;
    t.modes.set(.bracketed_paste, true);

    // The read is buffered whole before anything is written, so a
    // mid-read failure discards the buffer, checked or not.
    var reader: PasteReader = .{
        .mimes = &.{"text/plain"},
        .data = &.{"hello world"},
        .fail_after = 6,
    };
    try testing.expectError(error.ReadFailed, handler.paste(.{
        .contents = reader.contents(),
    }));
    try testing.expectEqual(@as(usize, 0), S.write_count);

    try testing.expectError(error.ReadFailed, handler.paste(.{
        .contents = reader.contents(),
        .allow_unsafe = true,
    }));
    try testing.expectEqual(@as(usize, 0), S.write_count);
}

test "paste: mode 5522 sends an event the program can read with" {
    var t: Terminal = try .init(testing.io, testing.allocator, .{ .cols = 80, .rows = 24 });
    defer t.deinit(testing.allocator);

    const S = PasteCapture;
    S.reset();
    defer S.deinit();

    var handler: Handler = .init(&t);
    handler.effects.write_pty = &S.writePty;
    handler.effects.clipboard_read = &S.clipboardRead;
    var s: Stream = .init(.{ .allocator = testing.allocator, .handler = handler });
    defer s.deinit();
    t.modes.set(.kitty_paste_events, true);
    t.modes.set(.bracketed_paste, true);

    // Every representation is listed, the data is never written, and
    // the one-time password rides on every packet.
    try testing.expect(try s.handler.paste(.{
        .contents = .{ .memory = &.{
            .{ .mime = "text/plain", .data = "secret" },
            .{ .mime = "image/png", .data = "" },
        } },
    }));
    try testing.expectEqual(@as(usize, 1), S.write_count);
    try testing.expectEqual(@as(usize, 3), std.mem.count(u8, S.written.items, "\x1b]5522;"));
    try testing.expect(std.mem.indexOf(u8, S.written.items, "secret") == null);
    try testing.expect(std.mem.indexOf(u8, S.written.items, "\x1b[200~") == null);

    // OK packet: parse the (base64) password out.
    const ok_prefix = "\x1b]5522;type=read:status=OK:pw=";
    try testing.expect(std.mem.startsWith(u8, S.written.items, ok_prefix));
    const pw_end = std.mem.indexOfPos(u8, S.written.items, ok_prefix.len, "\x1b\\").?;
    // Copied out since the capture buffer is reused below.
    var pw_buf: [64]u8 = undefined;
    const pw_b64 = pw_buf[0 .. pw_end - ok_prefix.len];
    @memcpy(pw_b64, S.written.items[ok_prefix.len..pw_end]);
    try testing.expectEqual(
        std.base64.standard.Encoder.calcSize(kitty_clipboard.otp_len),
        pw_b64.len,
    );

    // Listing packet: base64 of "text/plain image/png\n".
    var expected_buf: [256]u8 = undefined;
    const expected = try std.mem.print(
        &expected_buf,
        "\x1b]5522;type=read:status=OK:pw={s}\x1b\\" ++
            "\x1b]5522;type=read:status=DATA:mime=Lg==:pw={s};dGV4dC9wbGFpbiBpbWFnZS9wbmcK\x1b\\" ++
            "\x1b]5522;type=read:status=DONE:pw={s}\x1b\\",
        .{ pw_b64, pw_b64, pw_b64 },
    );
    try testing.expectEqualStrings(expected, S.written.items);

    // The program reads with the password and the name "Paste event":
    // the read arrives granted, exactly once.
    var read_buf: [256]u8 = undefined;
    const read = try std.mem.print(
        &read_buf,
        "\x1b]5522;type=read:pw={s}:name=UGFzdGUgZXZlbnQ=;dGV4dC9wbGFpbg==\x1b\\",
        .{pw_b64},
    );
    S.reset();
    s.nextSlice(read);
    try testing.expectEqual(@as(usize, 1), S.read_count);
    try testing.expect(S.last_read_granted);
    try testing.expectEqualStrings("Paste event", S.readName());
    try testing.expectEqualStrings(
        "\x1b]5522;type=read:status=OK\x1b\\" ++
            "\x1b]5522;type=read:status=DATA:mime=dGV4dC9wbGFpbg==;R2hvc3R0eQ==\x1b\\" ++
            "\x1b]5522;type=read:status=DONE\x1b\\",
        S.written.items,
    );

    // The password was one-time: a second read is not granted.
    S.reset();
    s.nextSlice(read);
    try testing.expectEqual(@as(usize, 1), S.read_count);
    try testing.expect(!S.last_read_granted);
    try testing.expectEqual(@as(usize, 0), S.read_granted_count);

    // Every event mints a fresh password.
    S.reset();
    try testing.expect(try s.handler.paste(.{
        .contents = .{ .memory = &.{.{ .mime = "text/plain", .data = "secret" }} },
    }));
    try testing.expect(std.mem.indexOf(u8, S.written.items, pw_b64) == null);
}

test "paste: mode 5522 reports the selection as primary" {
    var t: Terminal = try .init(testing.io, testing.allocator, .{ .cols = 80, .rows = 24 });
    defer t.deinit(testing.allocator);

    const S = PasteCapture;
    S.reset();
    defer S.deinit();

    var handler: Handler = .init(&t);
    defer handler.deinit();
    handler.effects.write_pty = &S.writePty;
    handler.effects.clipboard_read = &S.clipboardRead;
    t.modes.set(.kitty_paste_events, true);

    for ([_]clipboard.Location{ .primary, .selection }) |location| {
        S.reset();
        try testing.expect(try handler.paste(.{
            .source = .{ .clipboard = location },
            .contents = .{ .memory = &.{.{ .mime = "text/plain", .data = "x" }} },
        }));
        try testing.expect(std.mem.startsWith(
            u8,
            S.written.items,
            "\x1b]5522;type=read:status=OK:loc=primary:pw=",
        ));
        // Only on the OK packet.
        try testing.expectEqual(@as(usize, 1), std.mem.count(u8, S.written.items, "loc=primary"));
    }

    S.reset();
    try testing.expect(try handler.paste(.{
        .source = .{ .clipboard = .standard },
        .contents = .{ .memory = &.{.{ .mime = "text/plain", .data = "x" }} },
    }));
    try testing.expect(std.mem.indexOf(u8, S.written.items, "loc=") == null);
}

test "paste: mode 5522 without clipboard_read pastes text" {
    var t: Terminal = try .init(testing.io, testing.allocator, .{ .cols = 80, .rows = 24 });
    defer t.deinit(testing.allocator);

    const S = PasteCapture;
    S.reset();
    defer S.deinit();

    var handler: Handler = .init(&t);
    defer handler.deinit();
    handler.effects.write_pty = &S.writePty;
    t.modes.set(.kitty_paste_events, true);

    try testing.expect(try handler.paste(.{
        .contents = .{ .memory = &.{.{ .mime = "text/plain", .data = "hello" }} },
    }));
    try testing.expectEqualStrings("hello", S.written.items);
    try testing.expectEqual(@as(usize, 0), handler.kitty_clipboard_grants.entries.items.len);
}

test "paste: kitty_clipboard_read off leaves mode 5522 off" {
    var t: Terminal = try .init(testing.io, testing.allocator, .{ .cols = 80, .rows = 24 });
    defer t.deinit(testing.allocator);

    const S = PasteCapture;
    S.reset();
    defer S.deinit();

    var handler: Handler = .init(&t);
    handler.effects.write_pty = &S.writePty;
    handler.effects.clipboard_read = &S.clipboardRead;
    handler.effects.kitty_clipboard_read = false;
    var s: Stream = .init(.{ .allocator = testing.allocator, .handler = handler });
    defer s.deinit();

    // The mode isn't advertised.
    s.nextSlice("\x1B[?5522$p");
    try testing.expectEqualStrings("\x1B[?5522;0$y", S.written.items);

    // OSC 5522 reads are refused without reaching the callback.
    S.reset();
    s.nextSlice("\x1B]5522;type=read:id=1;dGV4dC9wbGFpbg==\x1B\\");
    try testing.expectEqualStrings(
        "\x1B]5522;type=read:status=EPERM:id=1\x1B\\",
        S.written.items,
    );
    try testing.expectEqual(0, S.read_count);

    // A paste stays text even if the program sets the mode.
    S.reset();
    t.modes.set(.kitty_paste_events, true);
    try testing.expect(try s.handler.paste(.{
        .contents = .{ .memory = &.{.{ .mime = "text/plain", .data = "hello" }} },
    }));
    try testing.expectEqualStrings("hello", S.written.items);
    try testing.expectEqual(@as(usize, 0), s.handler.kitty_clipboard_grants.entries.items.len);

    // OSC 52 reads are still served.
    S.reset();
    s.nextSlice("\x1B]52;c;?\x1B\\");
    try testing.expectEqual(1, S.read_count);
    try testing.expectEqualStrings("\x1B]52;c;R2hvc3R0eQ==\x1B\\", S.written.items);
}

test "paste: text source never becomes an event" {
    var t: Terminal = try .init(testing.io, testing.allocator, .{ .cols = 80, .rows = 24 });
    defer t.deinit(testing.allocator);

    const S = PasteCapture;
    S.reset();
    defer S.deinit();

    var handler: Handler = .init(&t);
    defer handler.deinit();
    handler.effects.write_pty = &S.writePty;
    handler.effects.clipboard_read = &S.clipboardRead;
    t.modes.set(.kitty_paste_events, true);

    try testing.expect(try handler.paste(.{
        .source = .text,
        .contents = .{ .memory = &.{.{ .mime = "text/plain", .data = "committed" }} },
    }));
    try testing.expectEqualStrings("committed", S.written.items);
    try testing.expectEqual(@as(usize, 0), handler.kitty_clipboard_grants.entries.items.len);
}

test "paste: mode 5522 without entropy fails and records no grant" {
    var t: Terminal = try .init(std.Io.failing, testing.allocator, .{ .cols = 80, .rows = 24 });
    defer t.deinit(testing.allocator);

    const S = PasteCapture;
    S.reset();
    defer S.deinit();

    var handler: Handler = .init(&t);
    defer handler.deinit();
    handler.effects.write_pty = &S.writePty;
    handler.effects.clipboard_read = &S.clipboardRead;
    t.modes.set(.kitty_paste_events, true);

    try testing.expectError(error.EntropyUnavailable, handler.paste(.{
        .contents = .{ .memory = &.{.{ .mime = "text/plain", .data = "secret" }} },
    }));
    try testing.expectEqual(@as(usize, 0), S.write_count);
    try testing.expectEqual(@as(usize, 0), handler.kitty_clipboard_grants.entries.items.len);

    // Text pastes need no entropy and still work.
    try testing.expect(try handler.paste(.{
        .source = .text,
        .contents = .{ .memory = &.{.{ .mime = "text/plain", .data = "hello" }} },
    }));
    try testing.expectEqualStrings("hello", S.written.items);
}

test "paste: mode 5522 DECRQM requires clipboard read effect" {
    if (comptime build_options.artifact != .lib) return error.SkipZigTest;

    var t: Terminal = try .init(testing.io, testing.allocator, .{ .cols = 80, .rows = 24 });
    defer t.deinit(testing.allocator);

    const S = PasteCapture;
    S.reset();
    defer S.deinit();

    var handler: Handler = .init(&t);
    handler.effects.write_pty = &S.writePty;
    var s: Stream = .init(.{ .allocator = testing.allocator, .handler = handler });
    defer s.deinit();

    // A paste event is unusable if its follow-up read can't be served, so
    // the mode isn't advertised without a clipboard read effect.
    s.nextSlice("\x1B[?5522$p");
    try testing.expectEqualStrings("\x1B[?5522;0$y", S.written.items);

    S.reset();
    s.nextSlice("\x1B[?5522h");
    try testing.expect(t.modes.get(.kitty_paste_events));
    s.nextSlice("\x1B[?5522$p");
    try testing.expectEqualStrings("\x1B[?5522;0$y", S.written.items);

    // Installing the effect makes the current mode state reportable.
    S.reset();
    s.handler.effects.clipboard_read = &S.clipboardRead;
    s.nextSlice("\x1B[?5522$p");
    try testing.expectEqualStrings("\x1B[?5522;1$y", S.written.items);

    S.reset();
    s.nextSlice("\x1B[?5522l");
    try testing.expect(!t.modes.get(.kitty_paste_events));
    s.nextSlice("\x1B[?5522$p");
    try testing.expectEqualStrings("\x1B[?5522;2$y", S.written.items);

    // Removing the effect stops advertising the capability again.
    S.reset();
    s.handler.effects.clipboard_read = null;
    s.nextSlice("\x1B[?5522$p");
    try testing.expectEqualStrings("\x1B[?5522;0$y", S.written.items);
}

test "full reset drops kitty clipboard grants" {
    var t: Terminal = try .init(testing.io, testing.allocator, .{ .cols = 80, .rows = 24 });
    defer t.deinit(testing.allocator);

    const S = PasteCapture;
    S.reset();
    defer S.deinit();

    var handler: Handler = .init(&t);
    handler.effects.write_pty = &S.writePty;
    handler.effects.clipboard_read = &S.clipboardRead;
    var s: Stream = .init(.{ .allocator = testing.allocator, .handler = handler });
    defer s.deinit();

    try s.handler.kitty_clipboard_grants.grant(testing.allocator, "pw", .read, false);
    try testing.expectEqual(@as(usize, 1), s.handler.kitty_clipboard_grants.entries.items.len);

    s.nextSlice("\x1Bc");
    try testing.expectEqual(@as(usize, 0), s.handler.kitty_clipboard_grants.entries.items.len);

    // A read with the old password is no longer granted, and the
    // handler keeps working (grants can be recorded again).
    S.reset();
    s.nextSlice("\x1b]5522;type=read:pw=cHc=:name=YXBw;dGV4dC9wbGFpbg==\x1b\\");
    try testing.expectEqual(@as(usize, 1), S.read_count);
    try testing.expect(!S.last_read_granted);
    try s.handler.kitty_clipboard_grants.grant(testing.allocator, "pw", .read, false);
}
