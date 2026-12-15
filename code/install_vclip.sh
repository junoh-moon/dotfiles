#!/usr/bin/env bash
set -euo pipefail

[[ $(uname -s) == Linux ]] || exit 0
case $(uname -m) in
	x86_64|amd64) asset=vclip-linux-amd64 ;;
	aarch64|arm64) asset=vclip-linux-arm64 ;;
	*) exit 0 ;;
esac

base=https://github.com/junoh-moon/vclip/releases/latest/download
dir=$(mktemp -d /tmp/vclip-install.XXXXXXXX)
trap 'rm -rf "$dir"' EXIT
cd "$dir"
for file in "$asset" SHA256SUMS; do
	curl -fsSL --retry 2 "$base/$file" >"$file"
done
grep "  $asset\$" SHA256SUMS | sha256sum -c -
install -DCm755 "$asset" "$HOME/.local/bin/vclip"
