#!/usr/bin/env bash
# Checks each target once (in parallel), retries the failures once after a pause, and exits 1 if any is
# still down.
#
# Targets come from the file given as $1, or else the CHECK_TARGETS variable: one per line,
#   name url expected-codes        e.g.  sulit https://sulit.example.com/healthz 200
# where expected-codes is comma-separated (200,302); 000 (no answer) is never accepted. Blank lines and lines starting with # are skipped.
#
# Output names targets only by their short name: URLs and hosts never reach stdout or stderr (in
# GitHub Actions they are also masked with ::add-mask::, so nothing else in the log shows them either).
#
# Environment: CHECK_MAX_TIME (seconds per request, default 15), CHECK_RETRY_DELAY (seconds before the
# retry, default 30), GITHUB_ACTIONS and GITHUB_STEP_SUMMARY (set by GitHub).
# Exit codes: 0 all up, 1 something is down, 2 bad or missing targets.
set -uo pipefail

max_time=${CHECK_MAX_TIME:-15}
retry_delay=${CHECK_RETRY_DELAY:-30}

if [ $# -gt 0 ]; then
  targets=$(cat -- "$1") || exit 2
elif [ -n "${CHECK_TARGETS:-}" ]; then
  targets=$CHECK_TARGETS
else
  echo "check.sh: no targets (pass a file, or set CHECK_TARGETS)" >&2
  exit 2
fi

in_actions() { [ "${GITHUB_ACTIONS:-}" = true ]; }

names=() urls=() wants=()
lineno=0
while IFS= read -r line || [ -n "$line" ]; do
  lineno=$((lineno + 1))
  line=${line%$'\r'}
  [[ -z ${line//[[:space:]]/} || $line =~ ^[[:space:]]*# ]] && continue
  read -r name url want extra <<<"$line"
  # Never echo a bad line back: it holds the URL.
  if [[ ! $name =~ ^[A-Za-z0-9._-]+$ || ! $url =~ ^https?://[^[:space:]]+$ || ! $want =~ ^[0-9]{3}(,[0-9]{3})*$ || ,$want, == *,000,* || -n $extra ]]; then
    echo "check.sh: target line $lineno is not 'name url expected-codes'" >&2
    exit 2
  fi
  for n in "${names[@]}"; do
    if [ "$n" = "$name" ]; then
      echo "check.sh: target name $name is used twice" >&2
      exit 2
    fi
  done
  if in_actions; then
    host=${url#*://}
    host=${host%%/*}
    host=${host##*@}
    echo "::add-mask::$url"
    echo "::add-mask::$host"
    echo "::add-mask::${host%%:*}"
  fi
  names+=("$name") urls+=("$url") wants+=("$want")
done <<<"$targets"

if [ ${#names[@]} -eq 0 ]; then
  echo "check.sh: no targets" >&2
  exit 2
fi

tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT

# Writes "<http code> <curl exit code>" to $tmp/<i>. -q skips ~/.curlrc; no -S or -v, as curl's own
# error messages name the host.
probe() {
  local i=$1 code rc
  code=$(curl -q -s -o /dev/null -w '%{http_code}' --max-time "$max_time" --proto =http,https \
    -A arcitools-status -- "${urls[i]}" 2>/dev/null)
  rc=$?
  echo "${code:-000} $rc" >"$tmp/$i"
}

probe_all() {
  local i
  for i in "$@"; do probe "$i" & done
  wait
}

is_up() {
  local i=$1 code
  read -r code _ <"$tmp/$i"
  [[ ,${wants[i]}, == *",$code,"* ]]
}

all=("${!names[@]}")
probe_all "${all[@]}"

failed=()
for i in "${all[@]}"; do is_up "$i" || failed+=("$i"); done

declare -A retried=()
if [ ${#failed[@]} -gt 0 ]; then
  echo "Retrying ${#failed[@]} target(s) in ${retry_delay}s"
  sleep "$retry_delay"
  probe_all "${failed[@]}"
  for i in "${failed[@]}"; do retried[$i]=1; done
fi

checked_at=$(date -u +%Y-%m-%dT%H:%M:%SZ)
reason() {
  case $1 in
    0) ;;
    6) echo " (DNS lookup failed)" ;;
    7) echo " (connection refused)" ;;
    28) echo " (timed out)" ;;
    35 | 60) echo " (TLS error)" ;;
    *) echo " (curl error $1)" ;;
  esac
}

down=0
rows=()
echo "Checked at $checked_at"
for i in "${all[@]}"; do
  read -r code rc <"$tmp/$i"
  note=$(reason "$rc")
  [ -n "${retried[$i]:-}" ] && note+=" (after a retry)"
  if is_up "$i"; then
    status=up
  else
    status=DOWN
    down=$((down + 1))
    if in_actions; then
      echo "::error title=${names[i]} is down::${names[i]} returned $code$(reason "$rc") at $checked_at"
    fi
  fi
  printf '%-4s  %-16s %s%s\n' "$status" "${names[i]}" "$code" "$note"
  rows+=("| ${names[i]} | $status | $code$note |")
done
echo "$down of ${#all[@]} down"

if [ -n "${GITHUB_STEP_SUMMARY:-}" ]; then
  {
    echo "### Site check, $checked_at: $down of ${#all[@]} down"
    echo
    echo "| Site | Status | Code |"
    echo "|---|---|---|"
    printf '%s\n' "${rows[@]}"
  } >>"$GITHUB_STEP_SUMMARY"
fi

[ "$down" -eq 0 ]
