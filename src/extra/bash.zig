const std = @import("std");

const Config = @import("../config/Config.zig");
const completion = @import("completion.zig");
const Action = @import("../cli.zig").ghostty.Action;

/// A bash completions configuration that contains all the available commands
/// and options.
///
/// Notes: bash completion support for --<key>=<value> depends on setting the completion
/// system to _not_ print a space following each successful completion (see -o nospace).
/// This results leading or tailing spaces being necessary to move onto the next match.
///
/// bash completion will read = as it's own completiong word regardless of whether or not
/// it's part of an on going completion like --<key>=. Working around this requires looking
/// backward in the command line args to pretend the = is an empty string
/// see: https://www.gnu.org/software/gnuastro/manual/html_node/Bash-TAB-completion-tutorial.html
///
/// Values are only completed for options that apply to the target `os`.
pub fn completions(comptime os: std.Target.Os.Tag) []const u8 {
    return comptime comptimeGenerateBashCompletions(os);
}

fn comptimeGenerateBashCompletions(comptime os: std.Target.Os.Tag) []const u8 {
    comptime {
        @setEvalBranchQuota(50000);
        var counter: std.Io.Writer.Discarding = .init(&.{});
        try writeBashCompletions(&counter.writer, os);

        var buf: [counter.count]u8 = undefined;
        var writer: std.Io.Writer = .fixed(&buf);
        try writeBashCompletions(&writer, os);
        const final = buf;
        return final[0..writer.end];
    }
}

fn writeBashCompletions(writer: *std.Io.Writer, comptime os: std.Target.Os.Tag) !void {
    const pad1 = "  ";
    const pad2 = pad1 ++ pad1;
    const pad3 = pad2 ++ pad1;
    const pad4 = pad3 ++ pad1;
    const pad5 = pad4 ++ pad1;

    try writer.writeAll(
        \\_ghostty() {
        \\
        \\  # compat: mapfile -t COMPREPLY < <( "$@" )
        \\  _compreply() {
        \\    COMPREPLY=()
        \\    while IFS='' read -r line; do COMPREPLY+=("$line"); done < <( "$@" )
        \\  }
        \\
        \\  # -o nospace requires we add back a space when a completion is finished
        \\  # and not part of a --key= completion
        \\  _add_spaces() {
        \\    for idx in "${!COMPREPLY[@]}"; do
        \\      [ -n "${COMPREPLY[idx]}" ] && COMPREPLY[idx]="${COMPREPLY[idx]} ";
        \\    done
        \\  }
        \\
        \\  _fonts() {
        \\    local IFS=$'\n'
        \\    COMPREPLY=()
        \\    while read -r line; do COMPREPLY+=("$line"); done < <( compgen -P '"' -S '"' -W "$($ghostty +list-fonts | grep '^[A-Z]' )" -- "$cur")
        \\  }
        \\
        \\  _themes() {
        \\    local IFS=$'\n'
        \\    COMPREPLY=()
        \\    while read -r line; do COMPREPLY+=("$line"); done < <( compgen -P '"' -S '"' -W "$($ghostty +list-themes | sed -E 's/^(.*) \(.*$/\1/')" -- "$cur")
        \\  }
        \\
        \\  _files() {
        \\    _compreply compgen -o filenames -f -- "$cur"
        \\    for i in "${!COMPREPLY[@]}"; do
        \\      if [[ -d "${COMPREPLY[i]}" ]]; then
        \\        COMPREPLY[i]="${COMPREPLY[i]}/";
        \\      fi
        \\      if [[ -f "${COMPREPLY[i]}" ]]; then
        \\        COMPREPLY[i]="${COMPREPLY[i]} ";
        \\      fi
        \\    done
        \\  }
        \\
        \\  _dirs() {
        \\    _compreply compgen -o dirnames -d -- "$cur"
        \\    for i in "${!COMPREPLY[@]}"; do
        \\      if [[ -d "${COMPREPLY[i]}" ]]; then
        \\        COMPREPLY[i]="${COMPREPLY[i]}/";
        \\      fi
        \\    done
        \\    if [[ "${#COMPREPLY[@]}" == 0 && -d "$cur" ]]; then
        \\      COMPREPLY=( "$cur " )
        \\    fi
        \\  }
        \\
        \\  _handle_config() {
        \\    local config="--help"
        \\    config+=" --version"
        \\
    );

    inline for (@typeInfo(Config).@"struct".field_names) |field| {
        if (field[0] == '_') continue;
        switch (@FieldType(Config, field)) {
            bool, ?bool => try writer.writeAll(pad2 ++ "config+=\" '--" ++ field ++ " '\"\n"),
            else => try writer.writeAll(pad2 ++ "config+=\" --" ++ field ++ "=\"\n"),
        }
    }

    try writer.writeAll(
        \\
        \\    case "$prev" in
        \\
    );

    inline for (@typeInfo(Config).@"struct".field_names) |field| {
        if (field[0] == '_') continue;
        try writer.writeAll(pad3 ++ "--" ++ field ++ ") ");

        if (std.mem.startsWith(u8, field, "font-family"))
            try writer.writeAll("_fonts ;;")
        else if (std.mem.eql(u8, "theme", field))
            try writer.writeAll("_themes ;;")
        else if (std.mem.eql(u8, "working-directory", field))
            try writer.writeAll("_dirs ;;")
        else if (@FieldType(Config, field) == Config.RepeatablePath)
            try writer.writeAll("_files ;;")
        else {
            const compgenPrefix = "_compreply compgen -W \"";
            const compgenSuffix = "\" -- \"$cur\"; _add_spaces ;;";
            const field_type = @FieldType(Config, field);
            switch (@typeInfo(field_type)) {
                .bool => try writer.writeAll("return ;;"),
                .@"enum" => |info| {
                    try writer.writeAll(compgenPrefix);
                    for (info.field_names, 0..) |f, i| {
                        if (i > 0) try writer.writeAll(" ");
                        try writer.writeAll(f);
                    }
                    try writer.writeAll(compgenSuffix);
                },
                .@"union" => if (completion.unionValues(field_type, os).len > 0) {
                    try writer.writeAll(compgenPrefix);
                    for (completion.unionValues(field_type, os), 0..) |f, i| {
                        if (i > 0) try writer.writeAll(" ");
                        try writer.writeAll(f);
                    }
                    try writer.writeAll(compgenSuffix);
                } else {
                    try writer.writeAll("return ;;");
                },
                .@"struct" => |info| {
                    if (!@hasDecl(field_type, "parseCLI") and info.layout == .@"packed") {
                        try writer.writeAll(compgenPrefix);
                        for (info.field_names, 0..) |f, i| {
                            if (i > 0) try writer.writeAll(" ");
                            try writer.writeAll(f ++ " no-" ++ f);
                        }
                        try writer.writeAll(compgenSuffix);
                    } else {
                        try writer.writeAll("return ;;");
                    }
                },
                else => try writer.writeAll("return ;;"),
            }
        }

        try writer.writeAll("\n");
    }

    try writer.writeAll(
        \\      *) _compreply compgen -W "$config" -- "$cur" ;;
        \\    esac
        \\
        \\    return 0
        \\  }
        \\
        \\  _handle_actions() {
        \\
    );

    inline for (@typeInfo(Action).@"enum".field_names) |field| {
        const options = @field(Action, field).options();
        // assumes options will never be created with only <_name> members
        if (@typeInfo(options).@"struct".field_names.len == 0) continue;

        var buffer: [field.len]u8 = undefined;
        const bashName: []u8 = buffer[0..field.len];
        @memcpy(bashName, field);

        std.mem.replaceScalar(u8, bashName, '-', '_');
        try writer.writeAll(pad2 ++ "local " ++ bashName ++ "=\"");

        {
            var count = 0;
            inline for (@typeInfo(options).@"struct".field_names) |opt| {
                if (opt[0] == '_') continue;
                if (count > 0) try writer.writeAll(" ");
                switch (@FieldType(options, opt)) {
                    bool, ?bool => try writer.writeAll("'--" ++ opt ++ " '"),
                    else => try writer.writeAll("--" ++ opt ++ "="),
                }
                count += 1;
            }
        }
        try writer.writeAll(" --help\"\n");
    }

    try writer.writeAll(
        \\
        \\    case "${COMP_WORDS[1]}" in
        \\
    );

    inline for (@typeInfo(Action).@"enum".field_names) |field| {
        const options = @field(Action, field).options();
        if (@typeInfo(options).@"struct".field_names.len == 0) continue;

        // bash doesn't allow variable names containing '-' so replace them
        var buffer: [field.len]u8 = undefined;
        const bashName: []u8 = buffer[0..field.len];
        _ = std.mem.replace(u8, field, "-", "_", bashName);

        try writer.writeAll(pad3 ++ "+" ++ field ++ ")\n");
        try writer.writeAll(pad4 ++ "case $prev in\n");
        inline for (@typeInfo(options).@"struct".field_names) |opt| {
            if (opt[0] == '_') continue;

            try writer.writeAll(pad5 ++ "--" ++ opt ++ ") ");

            const compgenPrefix = "_compreply compgen -W \"";
            const compgenSuffix = "\" -- \"$cur\"; _add_spaces ;;";
            const opt_type = @FieldType(options, opt);
            switch (@typeInfo(opt_type)) {
                .bool => try writer.writeAll("return ;;"),
                .@"enum" => |info| {
                    try writer.writeAll(compgenPrefix);
                    for (info.field_names, 0..) |f, i| {
                        if (i > 0) try writer.writeAll(" ");
                        try writer.writeAll(f);
                    }
                    try writer.writeAll(compgenSuffix);
                },
                .optional => |optional| {
                    switch (@typeInfo(optional.child)) {
                        .@"enum" => |info| {
                            try writer.writeAll(compgenPrefix);
                            for (info.field_names, 0..) |f, i| {
                                if (i > 0) try writer.writeAll(" ");
                                try writer.writeAll(f);
                            }
                            try writer.writeAll(compgenSuffix);
                        },
                        else => {
                            if (std.mem.eql(u8, "config-file", opt)) {
                                try writer.writeAll("return ;;");
                            } else try writer.writeAll("return;;");
                        },
                    }
                },
                else => {
                    if (std.mem.eql(u8, "config-file", opt)) {
                        try writer.writeAll("_files ;;");
                    } else try writer.writeAll("return;;");
                },
            }
            try writer.writeAll("\n");
        }
        try writer.writeAll(pad5 ++ "*) _compreply compgen -W \"$" ++ bashName ++ "\" -- \"$cur\" ;;\n");
        try writer.writeAll(
            \\        esac
            \\      ;;
            \\
        );
    }

    try writer.writeAll(
        \\      *) _compreply compgen -W "--help" -- "$cur" ;;
        \\    esac
        \\
        \\    return 0
        \\  }
        \\
        \\  # begin main logic
        \\  local topLevel="-e"
        \\  topLevel+=" --help"
        \\  topLevel+=" --version"
        \\
    );

    for (@typeInfo(Action).@"enum".field_names) |field| {
        try writer.writeAll(pad1 ++ "topLevel+=\" +" ++ field ++ "\"\n");
    }

    try writer.writeAll(
        \\
        \\  local cur=""; local prev=""; local prevWasEq=false; COMPREPLY=()
        \\  local ghostty="$1"
        \\
        \\  # script assumes default COMP_WORDBREAKS of roughly $' \t\n"\'><=;|&(:'
        \\  # if = is missing this script will degrade to matching on keys only.
        \\  # eg: --key=
        \\  # this can be improved if needed see: https://github.com/ghostty-org/ghostty/discussions/2994
        \\
        \\  if [ "$2" = "=" ]; then cur=""
        \\  else                    cur="$2"
        \\  fi
        \\
        \\  if [ "$3" = "=" ]; then prev="${COMP_WORDS[COMP_CWORD-2]}"; prevWasEq=true;
        \\  else                    prev="${COMP_WORDS[COMP_CWORD-1]}"
        \\  fi
        \\
        \\  # current completion is double quoted add a space so the cursor progresses
        \\  if [[ "$2" == \"*\" ]]; then
        \\    COMPREPLY=( "$cur " );
        \\    return;
        \\  fi
        \\
        \\  case "$COMP_CWORD" in
        \\    1)
        \\      case "${COMP_WORDS[1]}" in
        \\        -e | --help | --version) return 0 ;;
        \\        --*) _handle_config ;;
        \\        *) _compreply compgen -W "${topLevel}" -- "$cur"; _add_spaces ;;
        \\      esac
        \\      ;;
        \\    *)
        \\      case "$prev" in
        \\        -e | --help | --version) return 0 ;;
        \\        *)
        \\          if [[ "=" != "${COMP_WORDS[COMP_CWORD]}" && $prevWasEq != true ]]; then
        \\            # must be completing with a space after the key eg: '--<key> '
        \\            # clear out prev so we don't run any of the key specific completions
        \\            prev=""
        \\          fi
        \\
        \\          case "${COMP_WORDS[1]}" in
        \\            --*) _handle_config ;;
        \\            +*) _handle_actions ;;
        \\          esac
        \\          ;;
        \\      esac
        \\      ;;
        \\  esac
        \\
        \\  return 0
        \\}
        \\
        \\complete -o nospace -o bashdefault -F _ghostty ghostty
        \\
    );
}

test "macos-icon values are only completed on macOS" {
    const testing = std.testing;
    const values = "--macos-icon) _compreply compgen -W \"official ";
    try testing.expect(std.mem.indexOf(u8, completions(.macos), values) != null);
    try testing.expect(std.mem.indexOf(u8, completions(.linux), values) == null);
    try testing.expect(std.mem.indexOf(u8, completions(.linux), "--macos-icon) return ;;") != null);
}
