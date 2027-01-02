#!/usr/bin/env bash
# Checks each target once (in parallel), retries the failures once after a pause, and exits 1 if any is
# still down.
#
# Targets come from the file given as $1, or else the CHECK_TARGETS variable: one per line,
#   name url expected-codes        e.g.  sulit https://sulit.example.com/healthz 200
# where expected-codes is comma-separated (200,302); 000 (no answer) is never accepted. Blank lines and lines starting with # are skipped.
#
# An optional fourth column, max-age (a number then s, m, h or d, e.g. 26h), makes it a freshness check
# for a heartbeat that a job on the server publishes (such as the time of the last good off-site
# backup): the body must also start with a Unix time in seconds, no older than max-age and no more than
# 5 minutes ahead. A missing, garbled or stale time is down. Such a URL gets a `_=<now>` query string,
# so no cache can answer in the server's place.
#
# Output names targets only by their short name: URLs and hosts never reach stdout or stderr (in
# GitHub Actions they are also masked with ::add-mask::, so nothing else in the log shows them either).
#
# Environment: CHECK_MAX_TIME (seconds per request, default 15), CHECK_RETRY_DELAY (seconds before the
# retry, default 30), CHECK_NOW (the Unix time freshness is judged at, for the tests; default now),
# GITHUB_ACTIONS and GITHUB_STEP_SUMMARY (set by GitHub).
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

names=() urls=() wants=() ages=()
lineno=0
while IFS= read -r line || [ -n "$line" ]; do
  lineno=$((lineno + 1))
  line=${line%$'\r'}
  [[ -z ${line//[[:space:]]/} || $line =~ ^[[:space:]]*# ]] && continue
  read -r name url want max_age extra <<<"$line"
  # Never echo a bad line back: it holds the URL.
  if [[ ! $name =~ ^[A-Za-z0-9._-]+$ || ! $url =~ ^https?://[^[:space:]]+$ || ! $want =~ ^[0-9]{3}(,[0-9]{3})*$ || ,$want, == *,000,* || -n $extra ]] ||
    [[ -n $max_age && ! $max_age =~ ^[1-9][0-9]{0,5}[smhd]$ ]]; then
    echo "check.sh: target line $lineno is not 'name url expected-codes [max-age]'" >&2
    exit 2
  fi
  age_s=
  if [ -n "$max_age" ]; then
    case ${max_age: -1} in s) unit=1 ;; m) unit=60 ;; h) unit=3600 ;; d) unit=86400 ;; esac
    age_s=$((${max_age%?} * unit))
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
  names+=("$name") urls+=("$url") wants+=("$want") ages+=("$age_s")
done <<<"$targets"

if [ ${#names[@]} -eq 0 ]; then
  echo "check.sh: no targets" >&2
  exit 2
fi

tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT

# Writes "<http code> <curl exit code>" to $tmp/<i>, and for a freshness check the body to $tmp/<i>.body.
# -q skips ~/.curlrc; no -S or -v, as curl's own error messages name the host.
probe() {
  local i=$1 code rc url=${urls[i]} body=/dev/null
  if [ -n "${ages[i]}" ]; then
    body=$tmp/$i.body
    if [[ $url == *\?* ]]; then url+="&_=$(date +%s)"; else url+="?_=$(date +%s)"; fi
  fi
  code=$(curl -q -s -o "$body" -w '%{http_code}' --max-time "$max_time" --proto =http,https \
    -A arcitools-status -- "$url" 2>/dev/null)
  rc=$?
  echo "${code:-000} $rc" >"$tmp/$i"
}

# For a freshness check, sets $fresh_note to the heartbeat's age or what is wrong with it, and returns 1
# if it is missing, garbled or too old. Other targets always pass, with no note.
check_fresh() {
  local i=$1 stamp age now=${CHECK_NOW:-$(date +%s)}
  fresh_note=
  [ -z "${ages[i]}" ] && return 0
  stamp=$(head -c 64 "$tmp/$i.body" 2>/dev/null | head -n 1 | tr -d '[:space:]')
  if [[ ! $stamp =~ ^[0-9]{9,11}$ ]]; then
    fresh_note=" (no timestamp)"
    return 1
  fi
  age=$((now - 10#$stamp))
  if [ "$age" -lt -300 ]; then
    fresh_note=" (timestamp in the future)"
    return 1
  fi
  [ "$age" -lt 0 ] && age=0
  fresh_note=$(printf '%dh%02dm old' $((age / 3600)) $((age % 3600 / 60)))
  if [ "$age" -gt "${ages[i]}" ]; then
    fresh_note=" (stale: $fresh_note)"
    return 1
  fi
  fresh_note=" ($fresh_note)"
}

probe_all() {
  local i
  for i in "$@"; do probe "$i" & done
  wait
}

fresh_note=
is_up() {
  local i=$1 code
  fresh_note=
  read -r code _ <"$tmp/$i"
  [[ ,${wants[i]}, == *",$code,"* ]] && check_fresh "$i"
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
  if is_up "$i"; then
    status=up
  else
    status=DOWN
    down=$((down + 1))
    if in_actions; then
      echo "::error title=${names[i]} is down::${names[i]} returned $code$note$fresh_note at $checked_at"
    fi
  fi
  note+=$fresh_note
  [ -n "${retried[$i]:-}" ] && note+=" (after a retry)"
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
