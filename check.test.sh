#!/usr/bin/env bash
# Assertions are single-quoted on purpose (check evals them), and $rc is read inside them.
# shellcheck disable=SC2016,SC2034
# Tests check.sh against a local HTTP server. Run: bash check.test.sh
# The server answers /code/<n> with status n, /flaky/<id> with 503 the first time and 200 after,
# /slow with a 200 after 5 seconds, /hits/<id> with how often /flaky/<id> was asked for, /file/<name>
# with the file $tmp/www/<name> (404 if there is none), and /query/<name> with the query string the
# last /file/<name> request had.
set -uo pipefail
cd "$(dirname "$0")" || exit 2

tmp=$(mktemp -d)
cleanup() {
  [ -n "${server_pid:-}" ] && kill "$server_pid" 2>/dev/null
  rm -rf "$tmp"
}
trap cleanup EXIT

cat >"$tmp/server.py" <<'EOF'
import http.server, os, sys, time, urllib.parse
hits = {}
queries = {}
www = sys.argv[1]
class H(http.server.BaseHTTPRequestHandler):
    def reply(self, body):
        self.send_response(200); self.end_headers(); self.wfile.write(body)
    def do_GET(self):
        url = urllib.parse.urlsplit(self.path)
        parts = url.path.strip("/").split("/")
        code = 404
        if parts[0] == "file":
            queries[parts[1]] = url.query
            path = os.path.join(www, parts[1])
            if os.path.isfile(path):
                with open(path, "rb") as f:
                    return self.reply(f.read())
        if parts[0] == "query":
            return self.reply(queries.get(parts[1], "").encode())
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
mkdir "$tmp/www"
python3 -I "$tmp/server.py" "$tmp/www" >"$tmp/port" &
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

now=$(date +%s)
stamp() { echo "$1" >"$tmp/www/$2"; }

echo "# freshness: a recent heartbeat is up"
stamp $((now - 3600)) fresh
run "beat $base/file/fresh 200 26h"
check "exits 0" '[ $rc -eq 0 ]'
check "shows its age" 'grep -q "^up    beat  *200 (1h00m old)$" <<<"$out"'
check "summary shows its age" 'grep -q "^| beat | up | 200 (1h00m old) |" <<<"$summary"'
check "asked with a cache-busting query" '[[ $(curl -s "$base/query/fresh") =~ ^_=[0-9]+$ ]]'
stamp $((now + 120)) ahead
run "beat $base/file/ahead 200 26h"
check "a clock a little ahead is up" '[ $rc -eq 0 ] && grep -q "^up    beat  *200 (0h00m old)$" <<<"$out"'

echo "# freshness: a stale heartbeat is down"
now=$(date +%s)
stamp $((now - 27 * 3600)) stale
GH=true run "beat $base/file/stale 200 26h
site $base/code/200 200"
check "exits 1" '[ $rc -eq 1 ]'
check "says stale and how old" 'grep -q "^DOWN  beat  *200 (stale: 27h00m old) (after a retry)$" <<<"$out"'
check "annotation has only name, code, age and time" \
  'grep -qE "^::error title=beat is down::beat returned 200 \(stale: 27h00m old\) at [0-9-]+T[0-9:]+Z$" <<<"$out"'
check "the other target is still up" 'grep -q "^up    site " <<<"$out"'
check "no address outside the mask lines" '! leaks'
stamp $((now - 26 * 3600 + 60)) edge
run "beat $base/file/edge 200 26h"
check "just under max-age is up" '[ $rc -eq 0 ]'
stamp $((now - 90 * 60)) minutes
run "beat $base/file/minutes 200 1h"
check "max-age in hours, 90 minutes old, is down" '[ $rc -eq 1 ]'
run "beat $base/file/minutes 200 2h"
check "and with 2h is up" '[ $rc -eq 0 ]'
run "beat $base/file/minutes 200 100m"
check "max-age in minutes" '[ $rc -eq 0 ]'
run "beat $base/file/minutes 200 1d"
check "max-age in days" '[ $rc -eq 0 ]'

echo "# freshness: no usable heartbeat is down"
run "beat $base/file/nothing 200 26h"
check "a missing file (404) exits 1" '[ $rc -eq 1 ] && grep -q "^DOWN  beat  *404 " <<<"$out"'
echo "not a time" >"$tmp/www/garbled"
run "beat $base/file/garbled 200 26h"
check "a garbled body exits 1" '[ $rc -eq 1 ] && grep -q "^DOWN  beat  *200 (no timestamp)" <<<"$out"'
: >"$tmp/www/empty"
run "beat $base/file/empty 200 26h"
check "an empty body exits 1" '[ $rc -eq 1 ] && grep -q "^DOWN  beat  *200 (no timestamp)" <<<"$out"'
stamp $((now + 3600)) future
run "beat $base/file/future 200 26h"
check "a time an hour ahead exits 1" '[ $rc -eq 1 ] && grep -q "(timestamp in the future)" <<<"$out"'
run "beat http://127.0.0.1:$dead_port/ 200 26h"
check "no answer exits 1" '[ $rc -eq 1 ] && grep -q "^DOWN  beat  *000 (connection refused)" <<<"$out"'
check "and does not leak the address" '! leaks'

echo "# freshness: bad max-age"
for bad_age in 26 0h 26x -1h 26h5 1234567d; do
  run "beat $base/file/fresh 200 $bad_age"
  check "max-age $bad_age exits 2" '[ $rc -eq 2 ] && [[ $out == *"line 1 is not"* ]]'
done
run "beat $base/file/fresh 200 26h extra"
check "a fifth column exits 2" '[ $rc -eq 2 ]'

echo "# publish-heartbeat.sh feeds the check"
now=$(date +%s)
state=$tmp/state
mkdir "$state"
echo "2027-01-02 13:21:00 sulit-20270102.dump" >"$state/offsite-last-ok"
touch -d @$((now - 2 * 3600)) "$state/offsite-last-ok"
pub() { pub_out=$(bash ./server/publish-heartbeat.sh "$@" 2>&1); pub_rc=$?; }
pub "$state/offsite-last-ok" "$tmp/www/offsite"
check "publishes the ok file's time" '[ $pub_rc -eq 0 ] && [ "$(cat "$tmp/www/offsite")" = $((now - 2 * 3600)) ]'
check "and nothing else from the file" '! grep -q dump "$tmp/www/offsite"'
check "readable by the web server" '[ "$(stat -c %a "$tmp/www/offsite")" = 644 ]'
check "leaves no temp file" '[ "$(ls "$tmp/www" | grep -c offsite)" = 1 ]'
run "offsite $base/file/offsite 200 26h"
check "a 2h-old backup is up" '[ $rc -eq 0 ] && grep -q "^up    offsite  *200 (2h00m old)$" <<<"$out"'

touch -d @$((now - 27 * 3600)) "$state/offsite-last-ok"
pub "$state/offsite-last-ok" "$tmp/www/offsite"
run "offsite $base/file/offsite 200 26h"
check "a 27h-old backup is down" '[ $rc -eq 1 ] && grep -q "^DOWN  offsite  *200 (stale: 27h00m old)" <<<"$out"'

touch -d @$((now - 60)) "$state/offsite-last-ok"
pub "$state/offsite-last-ok" "$tmp/www/offsite"
run "offsite $base/file/offsite 200 26h"
check "a new backup brings it back up" '[ $rc -eq 0 ]'
CHECK_NOW=$((now + 27 * 3600))
out=$(CHECK_NOW=$CHECK_NOW CHECK_RETRY_DELAY=1 CHECK_TARGETS="offsite $base/file/offsite 200 26h" bash ./check.sh 2>&1); rc=$?
unset CHECK_NOW
check "if publishing stops, the last time goes stale" '[ $rc -eq 1 ] && [[ $out == *"(stale: 27h01m old)"* ]]'

rm "$state/offsite-last-ok"
pub "$state/offsite-last-ok" "$tmp/www/offsite"
check "a missing ok file exits 1" '[ $pub_rc -eq 1 ]'
check "and removes the published time" '[ ! -e "$tmp/www/offsite" ]'
run "offsite $base/file/offsite 200 26h"
check "so the check is down at once" '[ $rc -eq 1 ] && grep -q "^DOWN  offsite  *404 " <<<"$out"'

: >"$state/offsite-last-ok"
stamp $now offsite
pub "$state/offsite-last-ok" "$tmp/www/offsite"
check "an empty ok file exits 1 and unpublishes" '[ $pub_rc -eq 1 ] && [ ! -e "$tmp/www/offsite" ]'

echo x >"$state/offsite-last-ok"
chmod 000 "$state/offsite-last-ok"
stamp $now offsite
pub "$state/offsite-last-ok" "$tmp/www/offsite"
if [ "$(id -u)" -eq 0 ]; then
  echo "skip  an unreadable ok file (running as root, which reads it anyway)"
else
  check "an unreadable ok file exits 1 and unpublishes" '[ $pub_rc -eq 1 ] && [ ! -e "$tmp/www/offsite" ]'
fi
chmod 644 "$state/offsite-last-ok"
mkdir "$state/dir"
pub "$state/dir" "$tmp/www/offsite"
check "a directory as the ok file exits 1" '[ $pub_rc -eq 1 ]'
pub "$state/offsite-last-ok" "$tmp/nowhere/offsite"
check "an unwritable destination exits 2" '[ $pub_rc -eq 2 ]'
pub "$state/offsite-last-ok"
check "one argument exits 2" '[ $pub_rc -eq 2 ]'

echo "# the full URL never appears without masking"
check "not in any run's stdout or stderr" '! grep -v "^::add-mask::" "$tmp/all-output" | grep -q "127\.0\.0\.1"'

echo
echo "$pass passed, $fail failed"
[ "$fail" -eq 0 ]
