# The directories holding the GIR files that zig-gobject's translate-gir
# generates Ghostty's GObject bindings from: those of GTK 4, libadwaita and
# everything they include. See src/build/GObjectBindings.zig.
{
  pkgs,
  lib,
  stdenv,
}:
lib.makeSearchPathOutput "dev" "share/gir-1.0" (lib.optionals stdenv.hostPlatform.isLinux [
  pkgs.gdk-pixbuf
  pkgs.glib
  pkgs.gobject-introspection
  pkgs.graphene
  pkgs.gtk4
  pkgs.harfbuzz
  pkgs.libadwaita
  pkgs.pango
])
