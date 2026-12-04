#!/usr/bin/env bash
# How the emulator is invoked: "-port <port> host[=tlsname]" (the x3270 form), never two
# positionals - "host=name" must reach it as one argument or the TLS name is lost.
set -uo pipefail
HERE=$(cd "$(dirname "$0")/.." && pwd)
PASS=0; FAIL=0
ok()   { PASS=$((PASS+1)); printf '  ok   %s\n' "$1"; }
bad()  { FAIL=$((FAIL+1)); printf '  FAIL %s\n' "$1"; }
check(){ if eval "$2"; then ok "$1"; else bad "$1"; fi; }

run_case() { # <MVS_HOST> <MVS_PORT> <MVS_TLS_NAME> -> prints the fake emulator's argv
  local tmp; tmp=$(mktemp -d)
  mkdir -p "$tmp/bin"
  printf '#!/usr/bin/env bash\nprintf "%%s\\n" "$*" > "$FAKE_ARGS"\nexit 0\n' > "$tmp/bin/s3270"
  chmod +x "$tmp/bin/s3270"
  ( cd "$tmp" && PATH="$tmp/bin:$PATH" FAKE_ARGS="$tmp/args" MVS_CACHE="$tmp/cache" \
      MVS_HOST="$1" MVS_PORT="$2" MVS_TLS_NAME="$3" MVS_HTTP_CHECK=off \
      bash -c '. '"$HERE"'/lib/session.sh; session_start >/dev/null 2>&1 || true' )
  cat "$tmp/args" 2>/dev/null
  rm -rf "$tmp"
}

echo "== plain connection"
args=$(run_case 10.0.0.5 3270 "")
check "port goes in -port"            'printf "%s" "$args" | grep -q -- "-port 3270"'
check "the host is one positional"    'printf "%s" "$args" | grep -qE " 10\.0\.0\.5$"'
check "no bare port positional"       '! printf "%s" "$args" | grep -qE " 10\.0\.0\.5 3270"'

echo "== tls_name adds host=name"
args=$(run_case 10.0.0.5 992 "vendor.example")
check "port 992 goes in -port"        'printf "%s" "$args" | grep -q -- "-port 992"'
check "host carries the tls name"     'printf "%s" "$args" | grep -qE " 10\.0\.0\.5=vendor\.example$"'
check "still one positional"          '! printf "%s" "$args" | grep -qE "10\.0\.0\.5 992"'

echo "== host = ip=name is split into host + tls_name"
args=$(run_case "10.0.0.5=vendor.example" 992 "")
check "same argument as tls_name"     'printf "%s" "$args" | grep -qE " 10\.0\.0\.5=vendor\.example$"'

echo
printf '%s passed, %s failed\n' "$PASS" "$FAIL"
[ "$FAIL" = 0 ]
