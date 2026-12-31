{
  mkShell,
  lib,
  stdenv,
  bashInteractive,
  doxygen,
  nushell,
  appstream,
  flatpak-builder,
  gdb,
  cmake,
  #, glxinfo # unused
  ncurses,
  nodejs,
  prettier,
  oniguruma,
  parallel,
  pkg-config,
  python3,
  qemu,
  # snapcraft,
  valgrind,
  #, vulkan-loader # unused
  vttest,
  wasm-tools,
  binaryen,
  twiggy,
  wizer,
  wraptest,
  zig,
  zip,
  aflplusplus,
  llvmPackages_22,
  bzip2,
  expat,
  fontconfig,
  freetype,
  glib,
  glslang,
  gtk4,
  gtk4-layer-shell,
  gobject-introspection,
  gst_all_1,
  graphene,
  libabigail,
  libadwaita,
  blueprint-compiler,
  gettext,
  adwaita-icon-theme,
  hicolor-icon-theme,
  harfbuzz,
  libglvnd,
  libpng,
  libxkbcommon,
  libX11,
  libXcursor,
  libXext,
  libXi,
  libXinerama,
  libXrandr,
  libxml2,
  spirv-cross,
  simdutf,
  zlib,
  alejandra,
  jq,
  kaitai-struct-compiler,
  minisign,
  pandoc,
  pinact,
  hyperfine,
  poop,
  typos,
  shellcheck,
  swiftlint,
  uv,
  wayland,
  wayland-scanner,
  wayland-protocols,
  zon2nix,
  pkgs,
  # needed by GTK for loading SVG icons while running from within the
  # developer shell
  glycin-loaders,
  librsvg,
  runCommandLocal,
  withAfl ? false,
}: let
  # See package.nix. Keep in sync.
  ld_library_path = import ./build-support/ld-library-path.nix {
    inherit pkgs lib stdenv;
  };
  # Every library the test binaries link, including the propagated ones
  # (see ld-library-path.nix). Only the test runs use it; see
  # LD_LIBRARY_PATH below for why it isn't that.
  test_library_path = import ./build-support/ld-library-path.nix {
    inherit pkgs lib stdenv;
    propagated = true;
  };
  gi_typelib_path = import ./build-support/gi-typelib-path.nix {
    inherit pkgs lib stdenv;
  };
  gir_path = import ./build-support/gir-path.nix {
    inherit pkgs lib stdenv;
  };
  python = python3.withPackages (python-pkgs: [
    python-pkgs.jsonschema
    python-pkgs.kaitaistruct
    python-pkgs.ucs-detect
    python-pkgs.wasmtime
  ]);

  # FIXME: Zig 0.17's pkg-config parser is much stricter than before
  # and rejects any C flags it does not recognize.
  patchedPkgConfig = runCommandLocal "patched-pkg-config" {} ''
    mkdir $out
    substitute ${graphene.dev}/lib/pkgconfig/graphene-1.0.pc $out/graphene-1.0.pc \
      --replace-quiet '-mfpmath=sse -msse -msse2' ""
    substitute ${glib.dev}/lib/pkgconfig/gmodule-2.0.pc $out/gmodule-2.0.pc \
      --replace-quiet '-Wl,--export-dynamic' ""
  '';
in
  mkShell {
    name = "ghostty";
    packages =
      [
        # For builds
        cmake
        doxygen
        jq
        minisign
        ncurses
        pandoc
        pkg-config
        zig
        zip
        zon2nix.packages.${stdenv.hostPlatform.system}.zon2nix

        # For web and wasm stuff
        nodejs

        # Linting
        prettier
        alejandra
        pinact
        typos
        shellcheck

        # Testing
        parallel
        python
        vttest
        hyperfine
        kaitai-struct-compiler

        # wasm
        binaryen
        twiggy
        wasm-tools
        wizer

        # Localization
        gettext

        # CI
        uv

        # Scripting
        nushell
      ]
      ++ lib.optionals stdenv.hostPlatform.isLinux [
        # My nix shell environment installs the non-interactive version
        # by default so we have to include this.
        bashInteractive

        # Used for testing SIMD codegen. This is Linux only because the macOS
        # build only has the qemu-system files.
        qemu

        appstream
        flatpak-builder
        gdb
        # snapcraft
        valgrind
        wraptest

        bzip2
        expat
        fontconfig
        freetype
        harfbuzz
        libpng
        libxml2
        oniguruma
        simdutf
        zlib

        glslang
        spirv-cross

        libglvnd
        libxkbcommon
        libX11
        libXcursor
        libXext
        libXi
        libXinerama
        libXrandr

        # Only needed for GTK builds
        blueprint-compiler
        # xsltproc, which zig-gobject's translate-gir runs to fix GIR files
        pkgs.libxslt
        libadwaita
        gtk4
        gtk4-layer-shell
        glib
        gobject-introspection
        wayland
        wayland-scanner
        wayland-protocols
        gst_all_1.gstreamer
        gst_all_1.gst-plugins-base
        gst_all_1.gst-plugins-good

        # needed by GTK for loading SVG icons while running from within the
        # developer shell
        glycin-loaders
        librsvg

        # for benchmarking
        poop

        # libghostty-vt ABI checks (test/abi/check.sh)
        libabigail

        # llvm-readobj lists the DLLs a Windows DLL needs. The libghostty-vt
        # release checks the DLLs in its Windows zips with it
        # (release-lib-vt.yml).
        llvmPackages_22.llvm
      ]
      ++ lib.optionals (stdenv.hostPlatform.isLinux && withAfl) [
        (aflplusplus.override {
          clang = llvmPackages_22.clang;
          llvm = llvmPackages_22.llvm;
          llvmPackages = llvmPackages_22;
        })
      ]
      ++ lib.optionals stdenv.hostPlatform.isDarwin [
        swiftlint
      ];

    # This should be set onto the rpath of the ghostty binary if you want
    # it to be "portable" across the system.
    #
    # Every program in the shell sees this, including system programs such
    # as the curl, ssh and rsync that vm.sh uses on CI runners. A library
    # from here that needs a glibc library the program hasn't loaded yet
    # pulls in the Nix one next to a system libc and the program dies, so
    # keep this to the direct inputs. The test runs, which need the
    # propagated libraries as well, get them through GHOSTTY_TEST_LIBRARY_PATH
    # (see Config.addLoaderArgs).
    LD_LIBRARY_PATH = ld_library_path;
    GHOSTTY_TEST_LIBRARY_PATH = test_library_path;
    GI_TYPELIB_PATH = gi_typelib_path;
    # Where src/build/GObjectBindings.zig finds the GIR files to generate
    # the GObject bindings from.
    GIR_PATH = gir_path;

    shellHook =
      (lib.optionalString stdenv.hostPlatform.isLinux ''
        # On Linux we need to setup the environment so that all GTK data
        # is available (namely icons).

        # Minimal subset of env set by wrapGAppsHook4 for icons and global settings
        export XDG_DATA_DIRS=$XDG_DATA_DIRS:${hicolor-icon-theme}/share:${adwaita-icon-theme}/share
        export XDG_DATA_DIRS=$XDG_DATA_DIRS:$GSETTINGS_SCHEMAS_PATH # from glib setup hook

        export PKG_CONFIG_PATH=${patchedPkgConfig}:$PKG_CONFIG_PATH
      '')
      + (lib.optionalString stdenv.hostPlatform.isDarwin ''
        # On macOS, we unset the macOS SDK env vars that Nix sets up because
        # we rely on a system installation. Nix only provides a macOS SDK.
        unset SDKROOT
        unset DEVELOPER_DIR

        # AFL++ needs to use the Homebrew/system Apple toolchain directly.
        # The Nix compiler wrapper variables leak a Nix linker into afl-cc,
        # which breaks even trivial fuzz harness links on macOS.
        unset NIX_CC
        unset NIX_CFLAGS_COMPILE
        unset NIX_LDFLAGS
        unset LD
        unset CC
        unset CXX
        unset CFLAGS
        unset CPPFLAGS
        unset LDFLAGS

        # We need to remove "xcrun" from the PATH. It is injected by
        # some dependency but we need to rely on system Xcode tools
        export PATH=$(echo "$PATH" | awk -v RS=: -v ORS=: '$0 !~ /xcrun/ || $0 == "/usr/bin" {print}' | sed 's/:$//')
        # Keep the project's Zig ahead of Homebrew's independently updated Zig.
        export PATH="${zig}/bin:${python}/bin:/opt/homebrew/opt/llvm/bin:/opt/homebrew/bin:/usr/local/opt/llvm/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin:$PATH"
      '');
  }
