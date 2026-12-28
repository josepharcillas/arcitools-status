#!/usr/bin/env bash
# Assertions are single-quoted on purpose (check evals them), and $rc is read inside them.
# shellcheck disable=SC2016,SC2034
# Tests check.sh against a local HTTP server. Run: bash check.test.sh
# The server answers /code/<n> with status n, /flaky/<id> with 503 the first time and 200 after,
# /slow with a 200 after 5 seconds, and /hits/<id> with how often /flaky/<id> was asked for.
set -uo pipefail
cd "$(dirname "$0")" || exit 2

tmp=$(mktemp -d)
cleanup() {
  [ -n "${server_pid:-}" ] && kill "$server_pid" 2>/dev/null
  rm -rf "$tmp"
}
trap cleanup EXIT

cat >"$tmp/server.py" <<'EOF'
import http.server, sys, time
hits = {}
class H(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        parts = self.path.strip("/").split("/")
        code = 404
        if parts[0] == "code":
            code = int(parts[1])
        elif parts[0] == "flaky":
            hits[parts[1]] = hits.get(parts[1], 0) + 1
            code = 503 if hits[parts[1]] == 1 else 200
        elif parts[0] == "slow":
            time.sleep(5)
            code = 200
        elif parts[0] == "hits":
            body = str(hits.get(parts[1], 0)).encode()
            self.send_response(200); self.end_headers(); self.wfile.write(body); return
        self.send_response(code)
        self.send_header("Content-Length", "0")
        self.end_headers()
    def log_message(self, *a): pass
s = http.server.ThreadingHTTPServer(("127.0.0.1", 0), H)
print(s.server_address[1], flush=True)
s.serve_forever()
EOF
python3 -I "$tmp/server.py" >"$tmp/port" &
server_pid=$!
for _ in $(seq 50); do [ -s "$tmp/port" ] && break; sleep 0.1; done
port=$(cat "$tmp/port")
base="http://127.0.0.1:$port"
# A port nothing listens on: bind one, then close it.
dead_port=$(python3 -I -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1",0)); print(s.getsockname()[1])')

pass=0 fail=0
ok() { pass=$((pass + 1)); echo "ok    $1"; }
bad() { fail=$((fail + 1)); echo "FAIL  $1"; }
check() { if eval "$2"; then ok "$1"; else bad "$1"; fi; }

# run <targets>: runs check.sh on them; sets $rc, $out (stdout+stderr) and $summary.
run() {
  printf '%s\n' "$1" >"$tmp/targets"
  : >"$tmp/summary"
  out=$(CHECK_MAX_TIME=2 CHECK_RETRY_DELAY=1 GITHUB_STEP_SUMMARY="$tmp/summary" \
    GITHUB_ACTIONS="${GH:-}" bash ./check.sh "$tmp/targets" 2>&1)
  rc=$?
  summary=$(cat "$tmp/summary")
  printf '%s\n' "$out" >>"$tmp/all-output"
}
# Lines of output that show the server address, other than ::add-mask:: lines.
leaks() { printf '%s\n%s\n' "$out" "$summary" | grep -v '^::add-mask::' | grep -E "127\.0\.0\.1|:$port|:$dead_port"; }

echo "# all up"
run "a $base/code/200 200
b $base/code/302 301,302
c $base/code/401 401"
check "exits 0" '[ $rc -eq 0 ]'
check "says 0 of 3 down" '[[ $out == *"0 of 3 down"* ]]'
check "lists each as up" '[ $(grep -c "^up " <<<"$out") -eq 3 ]'
check "summary has a row per target" '[ $(grep -c "^| [abc] | up |" <<<"$summary") -eq 3 ]'

echo "# one down"
GH=true run "good $base/code/200 200
broken $base/code/503 200"
check "exits 1" '[ $rc -eq 1 ]'
check "names the down target with its code" 'grep -q "^DOWN  broken  *503" <<<"$out"'
check "annotation has only name, code and time" \
  'grep -qE "^::error title=broken is down::broken returned 503 at [0-9-]+T[0-9:]+Z$" <<<"$out"'
check "masks the URL and the host" 'grep -qx "::add-mask::$base/code/503" <<<"$out" && grep -qx "::add-mask::127.0.0.1:$port" <<<"$out"'
check "retried before counting it down" '[[ $out == *"Retrying 1 target(s)"* ]]'
check "summary marks it DOWN" 'grep -q "^| broken | DOWN | 503 (after a retry) |" <<<"$summary"'
check "no address outside the mask lines" '! leaks'

echo "# wrong code"
run "moved $base/code/302 301
missing $base/code/404 200"
check "exits 1" '[ $rc -eq 1 ]'
check "302 when 301 expected is down" 'grep -q "^DOWN  moved  *302" <<<"$out"'
check "404 when 200 expected is down" 'grep -q "^DOWN  missing  *404" <<<"$out"'

echo "# a blip passes on the retry"
run "blip $base/flaky/one 200"
check "exits 0" '[ $rc -eq 0 ]'
check "says it was up after a retry" 'grep -q "^up    blip  *200 (after a retry)" <<<"$out"'
check "asked the server twice" '[ "$(curl -s "$base/hits/one")" = 2 ]'

echo "# no answer"
run "gone http://127.0.0.1:$dead_port/ 200
slow $base/slow 200"
check "exits 1" '[ $rc -eq 1 ]'
check "refused connection is down with 000" 'grep -q "^DOWN  gone  *000 (connection refused)" <<<"$out"'
check "timeout is down with 000" 'grep -q "^DOWN  slow  *000 (timed out)" <<<"$out"'
check "no address in the output" '! leaks'

echo "# bad targets"
run "oops $base/code/200"
check "missing codes exits 2" '[ $rc -eq 2 ]'
check "error does not echo the line" '! leaks && [[ $out == *"line 1 is not"* ]]'
run "ok $base/code/200 200
noanswer http://127.0.0.1:$dead_port/ 200,000"
check "000 as an expected code exits 2" '[ $rc -eq 2 ] && [[ $out == *"line 2 is not"* ]]'
check "and does not echo the line" '! leaks'
run "# only a comment"
check "no targets exits 2" '[ $rc -eq 2 ]'
run "x $base/code/200 200
x $base/code/200 200"
check "duplicate name exits 2" '[ $rc -eq 2 ]'
out=$(env -u CHECK_TARGETS bash ./check.sh 2>&1); rc=$?
check "no file and no CHECK_TARGETS exits 2" '[ $rc -eq 2 ]'

echo "# targets from CHECK_TARGETS"
out=$(CHECK_TARGETS="env $base/code/200 200" CHECK_RETRY_DELAY=1 bash ./check.sh 2>&1); rc=$?
check "reads the variable" '[ $rc -eq 0 ] && grep -q "^up    env " <<<"$out"'

echo "# the full URL never appears without masking"
check "not in any run's stdout or stderr" '! grep -v "^::add-mask::" "$tmp/all-output" | grep -q "127\.0\.0\.1"'

echo
echo "$pass passed, $fail failed"
[ "$fail" -eq 0 ]
