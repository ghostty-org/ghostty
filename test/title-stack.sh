#!/usr/bin/env bash

# Step through the XTWINOPS window title stack: push (CSI 22 t), pop
# (CSI 23 t), and the indexed slots. Run it in Ghostty:
#
#     ./test/title-stack.sh
#
# then watch the window or tab title and press Enter at each step. Each
# step says what the title should be.
#
# The last steps push the title while none is set, set a title, and pop
# it. The terminal should go back to its default title or the working
# directory, rather than keep the title that was set.
#
# The script runs as one process, so shell integration doesn't set the
# title until it exits.

title() { printf '\e]2;%s\a' "$1"; }
push() { printf '\e[22;2%st' "${1:+;$1}"; }
pop() { printf '\e[23;2%st' "${1:+;$1}"; }
step() { read -rp "$1 [Enter] "; }

title "one"
step "Title is 'one'"
push
title "two"
step "Pushed 'one', title is 'two'"
push
title "three"
step "Pushed 'two', title is 'three'"
pop
step "Popped: title should be 'two'"
pop
step "Popped: title should be 'one'"
pop
step "Popped an empty stack: title should still be 'one'"

title "saved"
push 3
title "other"
step "Saved 'saved' in slot 3, title is 'other'"
pop 3
step "Read slot 3: title should be 'saved'"
title "other"
pop 3
step "Read slot 3 again, which keeps it: title should be 'saved'"

title ""
step "Cleared the title: the default title or the working directory"
push
title "program"
step "Pushed no title, title is 'program'"
pop
step "Popped: back to the default title or the working directory"
