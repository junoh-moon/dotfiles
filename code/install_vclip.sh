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
stage=
trap 'rm -rf "$dir"; rm -f "$stage"' EXIT
cd "$dir"
for file in "$asset" SHA256SUMS; do
	curl -fsSL --retry 2 "$base/$file" >"$file"
done
grep "  $asset\$" SHA256SUMS | sha256sum -c -
bin=$HOME/.local/bin
mkdir -p "$bin"
stage=$(mktemp "$bin/.vclip.XXXXXXXX")
install -m755 "$asset" "$stage"
mv -fT "$stage" "$bin/vclip"
