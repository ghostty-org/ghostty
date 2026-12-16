# Hostty

A small, self-contained Catppuccin Mocha configuration for Ghostty.

## Install

Ghostty reads configuration from `~/.config/ghostty/config`. Back up any
existing file, then copy this configuration into place:

```sh
mkdir -p ~/.config/ghostty
cp -n hostty/config ~/.config/ghostty/config
```

`-n` leaves an existing configuration untouched. To replace it after backing
it up, omit `-n`.

## Reload

Open the Ghostty command palette and choose **Reload Config**, or use
`Command + Shift + ,` on macOS and `Control + Shift + ,` on Linux and BSD.
