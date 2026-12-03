
# Currenty autocompletion is not stable
#autocomp="${HOME}/.local/share/zsh/vendor-completions"
#mkdir -p  "${autocomp}"
#curl -sfL -o "${autocomp}/_transcrypt" https://raw.githubusercontent.com/elasticdog/transcrypt/refs/heads/main/contrib/zsh/_transcrypt

manpath="${HOME}/.local/man/man1"
mkdir -p "${manpath}"
curl -sfL -o "${manpath}/transcrypt.1" https://raw.githubusercontent.com/elasticdog/transcrypt/refs/heads/main/man/transcrypt.1

binpath="$HOME/.local/bin"
mkdir -p "$binpath"
tmp=$(mktemp)
# OpenSSL 3이 암호화할 때마다 내는 키 유도 경고(transcrypt #203)만 걸러 낸다. 다른 오류는 그대로 출력된다.
curl -sfL -o "$tmp" https://raw.githubusercontent.com/elasticdog/transcrypt/refs/heads/main/transcrypt &&
	sed '/enc -e .*-md MD5/s/$/ 2> >(grep -v -e "deprecated key derivation" -e "Using -iter or -pbkdf2" >\&2)/' "$tmp" >"$binpath/transcrypt"
rm -f "$tmp"
chmod +x "$binpath/transcrypt"
