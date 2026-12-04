#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""Resolve the toolchains a mempool source tree asks for into download URLs and SHA-256.

    toolchain.py <source-dir> <deb-arch>

Prints shell assignments:
  Node.js: the version in .nvmrc, the official build from nodejs.org, its SHA-256 from that
           release's SHASUMS256.txt.
  Rust:    the channel in rust/gbt/rust-toolchain (e.g. 1.84 = newest 1.84.x), the rustc,
           cargo and rust-std components and their SHA-256 from static.rust-lang.org's
           channel manifest.
Also checks that the Dockerfiles use the same Node.js and Rust versions (a warning only).
"""
import re
import shlex
import sys
import time
import tomllib
import urllib.request

src, arch = sys.argv[1], sys.argv[2]
NODE_ARCH = {"amd64": "x64", "arm64": "arm64"}[arch]
RUST_TRIPLE = {"amd64": "x86_64-unknown-linux-gnu", "arm64": "aarch64-unknown-linux-gnu"}[arch]


def get(url):
    for attempt in range(4):
        try:
            with urllib.request.urlopen(url, timeout=60) as r:
                return r.read()
        except OSError as e:
            if attempt == 3:
                sys.exit(f"cannot fetch {url}: {e}")
            time.sleep(5 * (attempt + 1))


def out(name, value):
    print(f"{name}={shlex.quote(str(value))}")


# ---------------------------------------------------------------- Node.js
nvmrc = open(f"{src}/.nvmrc").read().strip()
m = re.fullmatch(r"v?(\d+\.\d+\.\d+)", nvmrc)
if not m:
    sys.exit(f".nvmrc does not name an exact Node.js version: {nvmrc!r}")
node = m.group(1)
name = f"node-v{node}-linux-{NODE_ARCH}.tar.xz"
base = f"https://nodejs.org/dist/v{node}"
sums = get(f"{base}/SHASUMS256.txt").decode()
sha = next((l.split()[0] for l in sums.splitlines() if l.endswith("  " + name)), None)
if not sha or not re.fullmatch(r"[0-9a-f]{64}", sha):
    sys.exit(f"{name} not listed in {base}/SHASUMS256.txt")
out("NODE_VERSION", node)
out("NODE_URL", f"{base}/{name}")
out("NODE_SHA256", sha)

# ---------------------------------------------------------------- Rust
channel = open(f"{src}/rust/gbt/rust-toolchain").read().strip()
if not re.fullmatch(r"\d+\.\d+(\.\d+)?", channel):
    sys.exit(f"rust/gbt/rust-toolchain names an unsupported channel: {channel!r}")
manifest = tomllib.loads(get(f"https://static.rust-lang.org/dist/channel-rust-{channel}.toml").decode())
pkgs = manifest["pkg"]
rust_version = pkgs["rustc"]["version"].split()[0]
out("RUST_CHANNEL", channel)
out("RUST_VERSION", rust_version)
for comp, var in (("rustc", "RUSTC"), ("cargo", "CARGO"), ("rust-std", "RUST_STD")):
    t = pkgs[comp]["target"].get(RUST_TRIPLE)
    if not t or not t.get("available"):
        sys.exit(f"Rust {rust_version}: no {comp} for {RUST_TRIPLE}")
    out(f"{var}_URL", t["xz_url"])
    out(f"{var}_SHA256", t["xz_hash"])
out("RUST_TRIPLE", RUST_TRIPLE)

# ---------------------------------------------------------------- consistency with Docker
warn = []
try:
    df = open(f"{src}/docker/backend/Dockerfile").read()
    m = re.search(r"nodejs=(\d+\.\d+\.\d+)", df)
    if m and m.group(1) != node:
        warn.append(f"docker/backend/Dockerfile installs Node.js {m.group(1)}, .nvmrc says {node}")
    m = re.search(r"FROM rust:(\d+\.\d+(?:\.\d+)?)", df)
    if m and not rust_version.startswith(m.group(1)):
        warn.append(f"docker/backend/Dockerfile uses Rust {m.group(1)}, rust-toolchain says {channel}")
except OSError:
    pass
for w in warn:
    print(f"warning: {w}", file=sys.stderr)
