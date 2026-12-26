#!/usr/bin/env python3
"""Bounce many sprites around using the Kitty graphics protocol.

The same animation can be drawn in two ways:

  sheet     Every sprite is a crop of one shared image. The renderer can
            draw all of them with a few instanced draw calls.
  separate  Every sprite has an image of its own, so each one needs its
            own draw call.

Switch between them while watching the terminal's CPU usage at the top of
the screen. Both modes send nearly the same amount of data per frame, so
most of the difference is the cost of drawing.

Keys: space switches mode, + and - change the number of sprites, q quits.

Use --bench to run each mode for a while and print a comparison.

The CPU usage includes software rendering, which hides the difference, so
run this with a real GPU.
"""

import argparse
import base64
import math
import os
import random
import re
import select
import shutil
import subprocess
import sys
import termios
import time
import tty
import zlib

SIZE = 24  # Width and height of a sprite in pixels.
FRAMES = 8  # Animation frames per sprite, laid out left to right.
COLORS = [
    (239, 83, 80),
    (255, 167, 38),
    (255, 238, 88),
    (102, 187, 106),
    (38, 198, 218),
    (66, 165, 245),
    (171, 71, 188),
    (236, 236, 236),
]
SHEET_ID = 1  # The shared image, with one row per color.
SEPARATE_ID = 1000  # The first of the images used by a single sprite.
MAX_SPRITES = 5000
HEADER_ROWS = 2


def draw_strip(color):
    """Return the RGBA rows of a striped ball rolling through FRAMES frames."""
    rows = []
    radius = SIZE / 2 - 1
    for y in range(SIZE):
        row = bytearray()
        for frame in range(FRAMES):
            angle = math.pi * frame / FRAMES
            for x in range(SIZE):
                dx = (x + 0.5 - SIZE / 2) / radius
                dy = (y + 0.5 - SIZE / 2) / radius
                dist = math.hypot(dx, dy)
                stripe = abs(dx * math.sin(angle) + dy * math.cos(angle)) < 0.22
                light = max(0.35, 1.1 - math.hypot(dx + 0.35, dy + 0.35) * 0.6)
                base = (40, 40, 48) if stripe else color
                row += bytes(min(255, int(c * light)) for c in base)
                # Fade out over the last pixel for a smooth edge.
                row.append(int(255 * min(1, max(0, (1 - dist) * radius + 0.5))))
        rows.append(bytes(row))
    return b"".join(rows)


class Terminal:
    """Raw mode terminal I/O."""

    def __init__(self):
        self.fd = sys.stdin.fileno()
        self.out = sys.stdout.buffer
        self.keys = ""

    def __enter__(self):
        self.saved = termios.tcgetattr(self.fd)
        tty.setraw(self.fd)
        self.out.write(b"\x1b[?1049h\x1b[?25l\x1b[2J")
        return self

    def __exit__(self, *_):
        self.out.write(b"\x1b[?2026l\x1b[?25h\x1b[?1049l")
        self.out.flush()
        termios.tcsetattr(self.fd, termios.TCSAFLUSH, self.saved)

    def request(self, query, pattern, timeout=5):
        """Send a query and return the match for its reply.

        Anything else that was read is kept as key presses.
        """
        self.out.write(query)
        self.out.flush()
        data = ""
        deadline = time.monotonic() + timeout
        while (left := deadline - time.monotonic()) > 0:
            if not select.select([self.fd], [], [], left)[0]:
                break
            data += os.read(self.fd, 4096).decode("latin-1")
            if match := re.search(pattern, data):
                self.keys += data[: match.start()] + data[match.end() :]
                return match
        return None

    def take_keys(self):
        keys, self.keys = self.keys, ""
        return keys

    def graphics(self, control, payload=b""):
        self.out.write(b"\x1b_Gq=2,%s;%s\x1b\\" % (control.encode(), payload))

    def upload(self, image_id, width, height, rgba):
        data = base64.b64encode(zlib.compress(rgba))
        control = f"a=t,f=32,o=z,s={width},v={height},i={image_id},"
        for start in range(0, len(data), 4096):
            more = int(start + 4096 < len(data))
            self.graphics(f"{control}m={more}", data[start : start + 4096])
            control = ""


class CpuMeter:
    """Measures the CPU time of the terminal that is running this script."""

    def __init__(self):
        self.pid = self.find_terminal()

    @staticmethod
    def ps(pid, field):
        result = subprocess.run(
            ["ps", "-o", f"{field}=", "-p", str(pid)],
            capture_output=True,
            text=True,
        )
        return result.stdout.strip()

    def find_terminal(self):
        """Return the closest ancestor process that looks like Ghostty."""
        pid = os.getppid()
        while pid > 1:
            try:
                if "ghostty" in os.path.basename(self.ps(pid, "comm")).lower():
                    return pid
                pid = int(self.ps(pid, "ppid"))
            except (OSError, ValueError):
                return None
        return None

    def seconds(self):
        """Return the CPU time used so far, or None if it isn't known."""
        if self.pid is None:
            return None
        try:
            if sys.platform == "linux":
                with open(f"/proc/{self.pid}/stat") as f:
                    # The name can contain spaces, so skip past it.
                    fields = f.read().rpartition(")")[2].split()
                ticks = int(fields[11]) + int(fields[12])
                return ticks / os.sysconf("SC_CLK_TCK")
            # [[days-]hours:]minutes:seconds
            total = 0.0
            for part in re.split("[-:]", self.ps(self.pid, "time")):
                total = total * 60 + float(part)
            return total
        except (OSError, ValueError):
            return None


class Demo:
    def __init__(self, term, count, fps):
        self.term = term
        self.count = count
        self.fps = fps
        self.shared = True
        self.sprites = []
        self.strips = [draw_strip(c) for c in COLORS]
        self.random = random.Random(1)
        self.meter = CpuMeter()
        self.frame = 0
        self.status = ""

        reply = term.request(b"\x1b[16t", r"\x1b\[6;(\d+);(\d+)t")
        if reply is None or "0" in reply.groups():
            raise RuntimeError("the terminal didn't report its cell size")
        self.cell_h, self.cell_w = map(int, reply.groups())

        term.upload(
            SHEET_ID,
            SIZE * FRAMES,
            SIZE * len(COLORS),
            b"".join(self.strips),
        )
        self.resize_sprites(count)

    def resize_sprites(self, count):
        self.count = max(1, min(MAX_SPRITES, count))
        while len(self.sprites) < self.count:
            index = len(self.sprites)
            angle = self.random.uniform(0, math.tau)
            speed = self.random.uniform(60, 240)
            self.sprites.append(
                [
                    self.random.random() * 2000,
                    self.random.random() * 2000,
                    math.cos(angle) * speed,
                    math.sin(angle) * speed,
                ]
            )
            self.term.upload(
                SEPARATE_ID + index,
                SIZE * FRAMES,
                SIZE,
                self.strips[index % len(COLORS)],
            )
        self.clear()

    def set_shared(self, shared):
        self.shared = shared
        self.clear()

    def clear(self):
        """Remove every placement, but keep the images."""
        self.term.graphics("a=d,d=a")

    def cleanup(self):
        self.term.graphics(f"a=d,d=I,i={SHEET_ID}")
        for index in range(len(self.sprites)):
            self.term.graphics(f"a=d,d=I,i={SEPARATE_ID + index}")

    def draw(self, dt):
        cols, rows = shutil.get_terminal_size()
        top = HEADER_ROWS * self.cell_h
        max_x = max(1, cols * self.cell_w - SIZE)
        max_y = max(top + 1, rows * self.cell_h - SIZE)

        write = self.term.out.write
        write(b"\x1b[?2026h")
        mode = "one shared sheet" if self.shared else "separate images"
        write(
            f"\x1b[H\x1b[1m{self.count} sprites, {mode}\x1b[0m  {self.status}"
            "\x1b[K\r\n\x1b[2mspace: switch  +/-: sprites  q: quit\x1b[0m\x1b[K".encode()
        )

        for index in range(self.count):
            sprite = self.sprites[index]
            x, y, vx, vy = sprite
            x += vx * dt
            y += vy * dt
            if not 0 <= x <= max_x:
                x = min(max(x, 0), max_x)
                vx = math.copysign(vx, 1 if x == 0 else -1)
            if not top <= y <= max_y:
                y = min(max(y, top), max_y)
                vy = math.copysign(vy, 1 if y == top else -1)
            sprite[:] = x, y, vx, vy

            col, off_x = divmod(int(x), self.cell_w)
            row, off_y = divmod(int(y), self.cell_h)
            if self.shared:
                image, src_y = SHEET_ID, index % len(COLORS) * SIZE
            else:
                image, src_y = SEPARATE_ID + index, 0
            src_x = (self.frame // 4 + index) % FRAMES * SIZE

            # Using the same image and placement IDs moves the placement.
            # Without a size in cells the crop is drawn at its native size.
            write(
                b"\x1b[%d;%dH\x1b_Gq=2,a=p,C=1,i=%d,p=%d,"
                b"x=%d,y=%d,w=%d,h=%d,X=%d,Y=%d\x1b\\"
                % (
                    row + 1,
                    col + 1,
                    image,
                    index + 1,
                    src_x,
                    src_y,
                    SIZE,
                    SIZE,
                    off_x,
                    off_y,
                )
            )
        write(b"\x1b[?2026l")
        self.frame += 1

        # Wait for the terminal to catch up, so frames can't pile up.
        if self.term.request(b"\x1b[5n", r"\x1b\[0n") is None:
            raise RuntimeError("the terminal stopped responding")

    def run(self, duration=None):
        """Animate until a key quits, or for a fixed number of seconds.

        Returns the frame rate and the CPU time per second for a fixed run,
        or None if a key ended it.
        """
        start = last = mark = time.monotonic()
        frames = mark_frames = 0
        start_cpu = mark_cpu = self.meter.seconds()

        while True:
            now = time.monotonic()
            self.draw(min(now - last, 0.1))
            last = now
            frames += 1

            for key in self.term.take_keys():
                if key in "q\x03":
                    return None
                if duration is None:
                    if key == " ":
                        self.set_shared(not self.shared)
                    elif key in "+=":
                        self.resize_sprites(self.count + 250)
                    elif key in "-_":
                        self.resize_sprites(self.count - 250)

            now = time.monotonic()
            if now - mark >= 1:
                cpu = self.meter.seconds()
                self.status = f"{(frames - mark_frames) / (now - mark):.0f} fps"
                if cpu is not None and mark_cpu is not None:
                    percent = 100 * (cpu - mark_cpu) / (now - mark)
                    self.status += f", terminal CPU {percent:.0f}%"
                mark, mark_frames, mark_cpu = now, frames, cpu

            if duration is not None and now - start >= duration:
                cpu = self.meter.seconds()
                used = None
                if cpu is not None and start_cpu is not None:
                    used = (cpu - start_cpu) / (now - start)
                return frames / (now - start), used

            time.sleep(max(0, last + 1 / self.fps - time.monotonic()))


def main():
    parser = argparse.ArgumentParser(
        description=__doc__,
        formatter_class=argparse.RawDescriptionHelpFormatter,
    )
    parser.add_argument("-n", "--sprites", type=int, default=1000)
    parser.add_argument("--fps", type=float, default=60, help="frame rate limit")
    parser.add_argument(
        "--bench",
        type=float,
        metavar="SECONDS",
        help="run each mode for this long, then print a comparison",
    )
    args = parser.parse_args()
    if args.fps <= 0 or (args.bench is not None and args.bench <= 0):
        parser.error("--fps and --bench must be greater than zero")
    if not (sys.stdin.isatty() and sys.stdout.isatty()):
        parser.error("this must be run in a terminal")

    results = []
    try:
        with Terminal() as term:
            demo = Demo(term, args.sprites, args.fps)
            try:
                if args.bench is None:
                    demo.run()
                else:
                    for name, shared in (("sheet", True), ("separate", False)):
                        demo.set_shared(shared)
                        # Let uploads and the mode switch settle first.
                        if demo.run(1) is None:
                            break
                        result = demo.run(args.bench)
                        if result is None:
                            break
                        results.append((name, *result))
            finally:
                demo.cleanup()
    except RuntimeError as err:
        sys.exit(f"error: {err}")

    if results:
        print(f"{demo.count} sprites")
        print(f"{'mode':<10}{'fps':>6}{'terminal CPU':>14}{'CPU per frame':>15}")
        for name, fps, cpu in results:
            usage = "unknown" if cpu is None else f"{cpu * 100:.0f}%"
            each = "unknown" if cpu is None else f"{cpu / fps * 1000:.2f} ms"
            print(f"{name:<10}{fps:>6.0f}{usage:>14}{each:>15}")


if __name__ == "__main__":
    main()
