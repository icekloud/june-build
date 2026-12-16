#!/usr/bin/env bash
# Memory watcher for the june-build workflow (PUB-69).
# Prints one line every INTERVAL seconds (default 30) until it gets TERM/INT:
#   mem [JOB ]HH:MM:SS avail_mb=N swap_used_mb=N load1=N.NN java_rss_mb=N
# PUB-379: JOB (2nd argument, e.g. tests or apk) heads the numbers when given; a value that is not a short lowercase
# word is left out.
# Only numbers: no command lines, paths or environment values, so the lines may go to the public log.
# java_rss_mb is the RSS of the largest process named "java" (0 when none).
# PUB-1363: when the kernel has pressure stall information, " psi_mem_full=N.NN psi_io_full=N.NN" follow (the
# "full avg10" of /proc/pressure/memory and /proc/pressure/io), so the last record before a runner stops tells swap
# thrashing (high memory/io stall) from a stop without memory pressure.
# MEMWATCH_PROC overrides /proc (tests use a fake tree).
#
# PUB-964: off-runner copy. When MEMWATCH_STATUS_URL (the commit status API URL), MEMWATCH_STATUS_CONTEXT
# (memlog/<run id>/<job>) and MEMWATCH_TOKEN are set, every line (without "mem ") is also sent as a commit status
# (state pending), so the last numbers survive a runner that stops answering (its job log is then lost). TERM sends
# the last line once more with state success (normal end). The token goes to curl on stdin, never on the command
# line; a send runs in the background with a hard limit (MEMWATCH_POST_TIMEOUT, default 10 s), a send still running
# is not doubled, and any failure is ignored: the lines and their cadence never depend on the API.
set -u

INTERVAL="${1:-30}"
JOB="${2:-}"
[[ "$JOB" =~ ^[a-z][a-z0-9]{0,15}$ ]] || JOB=
PROC="${MEMWATCH_PROC:-/proc}"

POST_URL="${MEMWATCH_STATUS_URL:-}"
POST_CTX="${MEMWATCH_STATUS_CONTEXT:-}"
POST_LIMIT="${MEMWATCH_POST_TIMEOUT:-10}"
[[ "$POST_LIMIT" =~ ^[0-9]{1,2}$ ]] || POST_LIMIT=10
[[ "$POST_URL" =~ ^https://[A-Za-z0-9.:-]+(/[A-Za-z0-9._-]+)*/statuses/[0-9a-f]{40}$ ]] || POST_URL=
[[ "$POST_CTX" =~ ^memlog/[0-9]{1,20}/[a-z][a-z0-9]{0,15}$ ]] || POST_CTX=
[ -n "${MEMWATCH_TOKEN:-}" ] || POST_URL=
DESC_RE='^([a-z][a-z0-9]{0,15} )?[0-9]{2}:[0-9]{2}:[0-9]{2}( [a-z0-9_]+=[0-9]+(\.[0-9]+)?)+$'
LAST=
POST_PID=

# post STATE DESCRIPTION: one commit status; numbers-only descriptions of at most 140 characters only
post() {
  [ -n "$POST_URL" ] && [ -n "$POST_CTX" ] || return 0
  [[ "$2" =~ $DESC_RE ]] && [ "${#2}" -le 140 ] || return 0
  printf 'header = "Authorization: Bearer %s"\n' "$MEMWATCH_TOKEN" |
    timeout "$(( POST_LIMIT + 5 ))" curl -K - -sS -o /dev/null --max-time "$POST_LIMIT" -X POST \
      -H 'Accept: application/vnd.github+json' \
      --data "{\"state\":\"$1\",\"context\":\"$POST_CTX\",\"description\":\"$2\"}" "$POST_URL" \
      >/dev/null 2>&1 || true
}

stop() {
  [ -n "$SLEEP_PID" ] && kill "$SLEEP_PID" 2>/dev/null
  # let a send still running finish first (it has its own limit), so the success status is the newest one
  [ -n "$POST_PID" ] && wait "$POST_PID" 2>/dev/null
  [ -n "$LAST" ] && post success "$LAST"
  exit 0
}

SLEEP_PID=
trap stop TERM INT

sample() {
  local avail swap_total swap_free load best rss name d
  avail=$(awk '/^MemAvailable:/ {print int($2 / 1024)}' "$PROC/meminfo" 2>/dev/null)
  swap_total=$(awk '/^SwapTotal:/ {print int($2 / 1024)}' "$PROC/meminfo" 2>/dev/null)
  swap_free=$(awk '/^SwapFree:/ {print int($2 / 1024)}' "$PROC/meminfo" 2>/dev/null)
  load=$(awk '{printf "%.2f", $1}' "$PROC/loadavg" 2>/dev/null)
  best=0
  for d in "$PROC"/[0-9]*; do
    name=$(cat "$d/comm" 2>/dev/null) || continue
    [ "$name" = "java" ] || continue
    rss=$(awk '/^VmRSS:/ {print int($2 / 1024)}' "$d/status" 2>/dev/null)
    [ -n "$rss" ] && [ "$rss" -gt "$best" ] && best=$rss
  done
  printf 'mem %s%s avail_mb=%d swap_used_mb=%d load1=%s java_rss_mb=%d%s\n' \
    "${JOB:+$JOB }" "$(date +%H:%M:%S)" "${avail:-0}" "$(( ${swap_total:-0} - ${swap_free:-0} ))" "${load:-0.00}" "$best" \
    "$(psi memory psi_mem_full)$(psi io psi_io_full)"
}

# PUB-1363: " KEY=N.NN" = the "full avg10" stall share (percent of the last 10 s in which every task waited) of
# PROC/pressure/RESOURCE; nothing when the file or the field is missing (older kernels, the tests' fake /proc).
psi() {
  local v
  v=$(awk '/^full / {for (i = 2; i <= NF; i++) if ($i ~ /^avg10=[0-9.]+$/) {sub(/^avg10=/, "", $i); printf "%.2f", $i}}' \
    "$PROC/pressure/$1" 2>/dev/null)
  [[ "$v" =~ ^[0-9]{1,3}\.[0-9]{2}$ ]] && printf ' %s=%s' "$2" "$v"
  return 0
}

while :; do
  line=$(sample)
  printf '%s\n' "$line"
  LAST=${line#mem }
  if [ -n "$POST_URL" ] && { [ -z "$POST_PID" ] || ! kill -0 "$POST_PID" 2>/dev/null; }; then
    post pending "$LAST" &
    POST_PID=$!
  fi
  # sleep in the background so TERM is handled at once instead of after the sleep
  sleep "$INTERVAL" &
  SLEEP_PID=$!
  wait "$SLEEP_PID"
done
