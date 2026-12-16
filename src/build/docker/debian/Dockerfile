ARG DISTRO_VERSION="13"
FROM docker.io/library/debian:${DISTRO_VERSION}

# Install Dependencies
RUN DEBIAN_FRONTEND="noninteractive" apt-get -qq update && \
    apt-get -qq -y --no-install-recommends install \
    # Build Tools
    blueprint-compiler \
    build-essential \
    curl \
    libbz2-dev \
    libonig-dev \
    libxml2-utils \
    lintian \
    lsb-release \
    minisign \
    libxml2-utils \
    pandoc \
    # Ghostty Dependencies
    libadwaita-1-dev \
    libgtk-4-dev \
    libgtk4-layer-shell-dev && \
    # Clean up for better caching
    rm -rf /var/lib/apt/lists/*

WORKDIR /src

COPY ./.github/scripts/download-zig.sh /usr/local/bin/

# Install zig from the community mirrors
# https://ziglang.org/download/community-mirrors/

# Keep in sync with the Zig used by flake.nix, snap/snapcraft.yaml and
# flatpak/dependencies.yml. This may be newer than minimum_zig_version in
# build.zig.zon, which is the oldest Zig that can build Ghostty rather than
# the one we build with.
ARG ZIG_VERSION="0.17.1"

RUN download-zig.sh "$ZIG_VERSION" /tmp/zig.tar.xz && \
    tar -xf /tmp/zig.tar.xz -C /opt && \
    rm /tmp/zig.tar.xz && \
    ln -s "/opt/zig-$(uname -m)-linux-$ZIG_VERSION/zig" /usr/local/bin/zig

COPY . /src

RUN zig build \
    -Doptimize=Debug \
    -Dcpu=baseline

RUN ./zig-out/bin/ghostty +version
