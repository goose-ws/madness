#!/usr/bin/env bash
set -euo pipefail

# Map host architecture to Deno's release target names
case "$(uname -m)" in
  x86_64|amd64)  target="x86_64-unknown-linux-gnu" ;;
  aarch64|arm64) target="aarch64-unknown-linux-gnu" ;;
  *) echo "Unsupported architecture: $(uname -m)" >&2; exit 1 ;;
esac

url="https://github.com/denoland/deno/releases/latest/download/deno-${target}.zip"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT

echo "Downloading $url"
curl -fsSL "$url" -o "$tmp/deno.zip"
unzip -q "$tmp/deno.zip" -d "$tmp"
install -m 755 "$tmp/deno" /usr/local/bin/deno

# Fails the build if the glibc binary can't run on this image
deno --version
