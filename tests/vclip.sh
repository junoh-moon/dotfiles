#!/usr/bin/env bash
# shellcheck disable=SC2016 # The child shells expand their own arguments.
set -eu

if [[ ! -t 0 || ! -t 1 ]]; then
	exec env -i PATH=/usr/bin:/bin SHELL=/bin/bash TEST_FILE="$0" \
		TMPDIR="${TMPDIR:-/tmp}" script -qec 'bash "$TEST_FILE"' /dev/null
fi

root=$(cd "$(dirname "$0")/.." && pwd)
home=$(mktemp -d)
env -i SSH_CONNECTION='127.0.0.1 12345 127.0.0.1 22' /bin/sleep 60 &
ssh_pid=$!
env -i SSH_CONNECTION='127.0.0.1 12346 127.0.0.1 22' /bin/sleep 60 &
other_pid=$!
env -i /bin/sleep 60 &
local_pid=$!
trap 'kill "$ssh_pid" "$other_pid" "$local_pid"; wait; rm -rf "$home"' EXIT
cd "$home"
touch .shinit
mkdir bin 'a directory' run
cp "$root/.common.shrc" .

cat >bin/uname <<'EOF'
#!/bin/sh
case "$1" in
	-s) echo "$TEST_OS" ;;
	-m) echo "$TEST_ARCH" ;;
	*) exec /usr/bin/uname "$@" ;;
esac
EOF
cat >bin/curl <<'EOF'
#!/bin/bash
url=${!#}
case "$url" in
	https://github.com/junoh-moon/vclip/releases/latest/download/*) cat "$HOME/assets/${url##*/}" ;;
	*) exit 2 ;;
esac
EOF
cat >bin/tmux <<'EOF'
#!/bin/sh
[ "$1" = list-clients ] && printf '%s\n' "$CLIENTS"
EOF
cat >bin/opencode <<'EOF'
#!/bin/bash
[[ $PWD == "$HOME" && $XAUTHORITY == original ]] || exit 99
case "$*" in
	'service get disabled')
		echo "get $DISPLAY" >>calls
		echo "$DISABLED"
		exit 0 ;;
	'service start')
		echo "start $DISPLAY" >>calls
		exit "$START_STATUS" ;;
esac
echo "app $DISPLAY" >>calls
printf '%s\0' "$@" >args
exit 37
EOF
cat >bin/vclip <<'EOF'
#!/bin/bash
[[ $1 == "$HOME/bin/opencode" && $DISPLAY == original ]] || exit 98
export DISPLAY=private
exec "$@"
EOF
chmod +x bin/*

check() {
	local mode=$1 rc=0
	shift
	: >calls
	printf '%s\0' "$@" >expected
	# A real pseudo-terminal distinguishes interactive launches from pipes.
	env -i HOME="$home" PATH="$home/bin:/usr/bin:/bin" SHELL=/bin/bash \
		TMUX="${socket-test}" TMUX_PANE=%1 OPENCODE="${nested-}" \
		TEST_OS="${os-Linux}" CLIENTS="${clients-$ssh_client}" SSH_CONNECTION="${stale-}" \
		VCLIP_ACTIVE="${active-}" OPENCODE_SESSION_ID="${session-}" \
		DISPLAY=original XAUTHORITY=original DISABLED="${disabled-false}" \
		START_STATUS="${start-0}" "$shell" "${opts[@]}" "${interactive--i}" \
		-c 'source "$HOME/.common.shrc"; opencode "$@"' test "$@" || rc=$?
	if [[ $rc != 37 || $(<calls) != "$mode" ]] || ! cmp expected args; then
		printf '%s %s: expected status 37, %s; got %s, %s\n' \
			"$shell" "$*" "$mode" "$rc" "$(<calls)" >&2
		exit 1
	fi
}

shared=$'get original\nstart original\napp private'
direct='app original'
ssh_client="$ssh_pid %1 0 attached,focused"
for shell in bash zsh; do
	opts=(--noprofile --norc)
	[[ $shell == bash ]] || opts=(-f)
	check "$shared"
	os=Darwin check "$direct"
	clients="$local_pid %1 0 attached" stale='127.0.0.1 54321 127.0.0.1 22' check "$direct"
	clients='' check "$direct"
	clients="$ssh_pid %2 0 attached" check "$direct"
	clients="$ssh_pid %1 1 attached,read-only" check "$direct"
	clients="$ssh_pid %1 0 attached,active-pane" check "$direct"
	clients="$ssh_client"$'\n'"$other_pid %1 0 attached,focused" check "$shared"
	check "$shared" --continue
	check "$shared" --session 'session id'
	check "$shared" 'a directory'
	check "$shared" -c --prompt 'run'
	check 'app private' --standalone
	check 'app private' --server http://localhost:4096
	check 'app private' --session abc --server=http://localhost:4096
	disabled=true check $'get original\napp private'
	disabled=unknown check $'get original\napp original'
	start=1 check $'get original\nstart original\napp original'
	check "$direct" run 'a b' '*' ''
	check "$direct" --version
	check "$direct" service status
	check "$direct" --log-level info run
	check "$direct" --help
	check "$direct" foo
	socket='' check "$direct"
	nested=1 check "$direct"
	active=1 check "$direct"
	session=ses_test check "$direct"
	interactive=+i check "$direct"
	check "$direct" </dev/null
	check "$direct" >/dev/null
	mv bin/vclip bin/saved
	check "$direct"
	mv bin/saved bin/vclip
	echo "$shell: OK"
done

install_for() {
	env -i HOME="$home" PATH="$home/bin:/usr/bin:/bin" TEST_OS="$1" TEST_ARCH="$2" \
		bash "$root/code/install_vclip.sh"
}
mkdir assets
printf 'amd64' >assets/vclip-linux-amd64
printf 'arm64' >assets/vclip-linux-arm64
(cd assets && sha256sum vclip-linux-* >SHA256SUMS)
binary=$home/.local/bin/vclip
install_for Darwin arm64
install_for Linux unknown
[[ ! -e $binary ]]
install_for Linux x86_64
[[ -x $binary && $(<"$binary") == amd64 ]]
install_for Linux aarch64
install_for Linux arm64
[[ -x $binary && $(<"$binary") == arm64 ]]
# Simulate an interrupted copy after the destination has been truncated.
cat >bin/install <<'EOF'
#!/bin/bash
printf 'partial' >"${!#}"
exit 1
EOF
chmod +x bin/install
if install_for Linux x86_64 >/dev/null 2>&1; then exit 1; fi
[[ $(<"$binary") == arm64 ]] || { echo 'interrupted update damaged vclip' >&2; exit 1; }
rm bin/install
printf 'corrupted' >assets/vclip-linux-amd64
if install_for Linux x86_64 >/dev/null 2>&1; then exit 1; fi
[[ $(<"$binary") == arm64 ]]
rm assets/SHA256SUMS
if install_for Linux x86_64 >/dev/null 2>&1; then exit 1; fi
[[ $(<"$binary") == arm64 ]]
echo 'release installation: OK'
