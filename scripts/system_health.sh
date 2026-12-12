#!/usr/bin/env bash
#
# system_health.sh - collect basic Linux host health, log it, and exit with a
# monitoring-friendly status code.
#
# Exit codes: 0 healthy, 1 warning, 2 critical, 3 unknown (bad usage or a
# metric could not be read). Same convention as Nagios/Icinga checks.
#
# Requires Linux (/proc), GNU coreutils df and procps ps.

set -euo pipefail

readonly SCRIPT_NAME="${0##*/}"
readonly EXIT_OK=0 EXIT_WARN=1 EXIT_CRIT=2 EXIT_UNKNOWN=3

# Defaults: warning and critical thresholds in percent.
cpu_warn=90  cpu_crit=98
mem_warn=85  mem_crit=95
disk_warn=80 disk_crit=90
json=false
log_file="${HEALTH_LOG_FILE:-$(dirname -- "$(readlink -f -- "$0")")/health_log.txt}"
max_log_bytes=$((1024 * 1024))
keep_logs=5
webhook_url="${HEALTH_WEBHOOK_URL:-}"

usage() {
  cat <<EOF
Usage: $SCRIPT_NAME [options]

Collect CPU, memory, disk (all mounted filesystems), load average and the top 5
processes by memory. Append a timestamped entry to the log file and print it.

Options:
  --cpu N          CPU usage warning threshold in percent      (default $cpu_warn)
  --mem N          Memory usage warning threshold in percent   (default $mem_warn)
  --disk N         Disk usage warning threshold in percent     (default $disk_warn)
  --cpu-crit N     CPU usage critical threshold in percent     (default $cpu_crit)
  --mem-crit N     Memory usage critical threshold in percent  (default $mem_crit)
  --disk-crit N    Disk usage critical threshold in percent    (default $disk_crit)
  --json           Print and log the entry as one JSON object per line
  --log-file PATH  Log file (default: health_log.txt next to the script,
                   or \$HEALTH_LOG_FILE)
  --max-size BYTES Rotate the log when it grows past this size (default $max_log_bytes)
  --keep N         Rotated log files to keep (default $keep_logs)
  -h, --help       Show this help

Environment:
  HEALTH_LOG_FILE      Default log file path
  HEALTH_WEBHOOK_URL   Slack or Discord incoming webhook; when set, a message is
                       sent on every warning or critical result

Exit codes: 0 healthy, 1 warning, 2 critical, 3 unknown/usage error.
EOF
}

die() {
  echo "$SCRIPT_NAME: $*" >&2
  exit "$EXIT_UNKNOWN"
}

is_uint() { [[ "$1" =~ ^[0-9]+$ ]]; }

need_value() {
  [[ $# -ge 2 && -n "$2" ]] || die "option $1 needs a value (see --help)"
}

percent_arg() {
  need_value "$@"
  if ! is_uint "$2" || ((10#$2 < 1 || 10#$2 > 100)); then
    die "option $1 expects a percentage 1-100, got '$2'"
  fi
  echo "$((10#$2))"
}

parse_args() {
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --cpu) cpu_warn=$(percent_arg "$@"); shift 2 ;;
      --mem) mem_warn=$(percent_arg "$@"); shift 2 ;;
      --disk) disk_warn=$(percent_arg "$@"); shift 2 ;;
      --cpu-crit) cpu_crit=$(percent_arg "$@"); shift 2 ;;
      --mem-crit) mem_crit=$(percent_arg "$@"); shift 2 ;;
      --disk-crit) disk_crit=$(percent_arg "$@"); shift 2 ;;
      --json) json=true; shift ;;
      --log-file) need_value "$@"; log_file="$2"; shift 2 ;;
      --max-size) need_value "$@"; is_uint "$2" || die "--max-size expects bytes"; max_log_bytes="$2"; shift 2 ;;
      --keep)
        need_value "$@"
        if ! is_uint "$2" || ((10#$2 < 1)); then die "--keep expects a number >= 1"; fi
        keep_logs="$2"; shift 2 ;;
      -h | --help) usage; exit "$EXIT_OK" ;;
      *) die "unknown option '$1' (see --help)" ;;
    esac
  done
  ((cpu_warn <= cpu_crit && mem_warn <= mem_crit && disk_warn <= disk_crit)) \
    || die "each warning threshold must be <= its critical threshold"
}

# ---- collectors ---------------------------------------------------------

# CPU busy percent over a 1 second sample of /proc/stat.
cpu_usage() {
  local _cpu user nice system idle iowait irq softirq steal rest
  local total1 idle1 total2 idle2
  read -r _cpu user nice system idle iowait irq softirq steal rest </proc/stat
  total1=$((user + nice + system + idle + iowait + irq + softirq + steal))
  idle1=$((idle + iowait))
  sleep 1
  read -r _cpu user nice system idle iowait irq softirq steal rest </proc/stat
  total2=$((user + nice + system + idle + iowait + irq + softirq + steal))
  idle2=$((idle + iowait))
  local dt=$((total2 - total1))
  ((dt > 0)) || { echo 0; return; }
  echo $(((100 * (dt - (idle2 - idle1)) + dt / 2) / dt))
}

# Memory used percent, counting reclaimable cache as free (MemAvailable).
mem_usage() {
  awk '/^MemTotal:/ {t=$2} /^MemAvailable:/ {a=$2}
       END { if (t > 0) printf "%d\n", (t - a) * 100 / t + 0.5; else exit 1 }' /proc/meminfo
}

# "mountpoint percent" per real filesystem; pseudo filesystems are skipped.
# shortcut: mount points containing spaces are cut at the first space; switch to
# `df --output=pcent,target` parsing if such mounts ever appear on our hosts.
disk_usage() {
  df -P -x tmpfs -x devtmpfs -x squashfs -x overlay -x efivarfs 2>/dev/null \
    | awk 'NR > 1 && $5 ~ /%$/ { sub(/%/, "", $5); print $6, $5 }'
}

load_average() {
  local one five fifteen _rest
  read -r one five fifteen _rest </proc/loadavg
  echo "$one $five $fifteen"
}

# "pid rss_kb mem_percent command" for the 5 largest processes by memory.
top_processes() {
  ps -eo pid=,rss=,pmem=,comm= --sort=-rss | head -n 5
}

# ---- helpers ------------------------------------------------------------

json_escape() {
  local s=$1
  s=${s//\\/\\\\}
  s=${s//\"/\\\"}
  s=${s//$'\t'/ }
  s=${s//$'\n'/ }
  printf '%s' "$s"
}

# Rotate log -> log.1 -> log.2 ... keeping at most $keep_logs old files.
rotate_log() {
  [[ -f "$log_file" ]] || return 0
  local size
  size=$(wc -c <"$log_file")
  ((size >= max_log_bytes)) || return 0
  rm -f -- "$log_file.$keep_logs"
  local i
  for ((i = keep_logs - 1; i >= 1; i--)); do
    [[ -f "$log_file.$i" ]] && mv -f -- "$log_file.$i" "$log_file.$((i + 1))"
  done
  mv -f -- "$log_file" "$log_file.1"
}

send_webhook() {
  [[ -n "$webhook_url" ]] || return 0
  command -v curl >/dev/null || { echo "[WARNING] curl not found, webhook skipped" >&2; return 0; }
  local text payload
  text=$(json_escape "$1")
  # "content" is read by Discord, "text" by Slack; each ignores the other.
  payload=$(printf '{"content":"%s","text":"%s"}' "$text" "$text")
  curl -fsS -m 10 -H 'Content-Type: application/json' -d "$payload" "$webhook_url" >/dev/null \
    || echo "[WARNING] webhook delivery failed" >&2
}

# ---- main ---------------------------------------------------------------

status=$EXIT_OK
warnings=()

# check NAME VALUE WARN CRIT: record a [WARNING] message; the exit code carries the severity.
check() {
  local name=$1 value=$2 warn=$3 crit=$4
  if ((value >= crit)); then
    warnings+=("[WARNING] $name usage ${value}% >= ${crit}% (critical)")
    status=$EXIT_CRIT
  elif ((value >= warn)); then
    warnings+=("[WARNING] $name usage ${value}% >= ${warn}%")
    ((status == EXIT_CRIT)) || status=$EXIT_WARN
  fi
}

main() {
  parse_args "$@"
  [[ -r /proc/stat && -r /proc/meminfo ]] || die "this script needs Linux /proc"

  local timestamp hostname_ cpu mem load disks procs
  timestamp=$(date -u +%Y-%m-%dT%H:%M:%SZ)
  hostname_=$(hostname)
  cpu=$(cpu_usage) || die "could not read CPU usage"
  mem=$(mem_usage) || die "could not read memory usage"
  load=$(load_average) || die "could not read load average"
  disks=$(disk_usage) || die "could not read disk usage"
  procs=$(top_processes) || die "could not list processes"
  [[ -n "$disks" ]] || die "no filesystems found"

  check CPU "$cpu" "$cpu_warn" "$cpu_crit"
  check Memory "$mem" "$mem_warn" "$mem_crit"
  local mount pct
  while read -r mount pct; do
    check "Disk $mount" "$pct" "$disk_warn" "$disk_crit"
  done <<<"$disks"

  local state
  case $status in
    "$EXIT_OK") state=healthy ;;
    "$EXIT_WARN") state=warning ;;
    *) state=critical ;;
  esac

  local entry
  if [[ "$json" == true ]]; then
    local disks_json="" procs_json="" warn_json="" sep="" pid rss pmem cmd w l1 l5 l15
    while read -r mount pct; do
      disks_json+="$sep{\"mount\":\"$(json_escape "$mount")\",\"used_percent\":$pct}"; sep=,
    done <<<"$disks"
    sep=""
    while read -r pid rss pmem cmd; do
      procs_json+="$sep{\"pid\":$pid,\"rss_kb\":$rss,\"mem_percent\":$pmem,\"command\":\"$(json_escape "$cmd")\"}"; sep=,
    done <<<"$procs"
    sep=""
    for w in "${warnings[@]}"; do
      warn_json+="$sep\"$(json_escape "$w")\""; sep=,
    done
    read -r l1 l5 l15 <<<"$load"
    entry=$(printf '{"timestamp":"%s","host":"%s","status":"%s","exit_code":%d,"cpu_percent":%d,"memory_percent":%d,"load_average":{"1m":%s,"5m":%s,"15m":%s},"disks":[%s],"top_processes":[%s],"warnings":[%s]}' \
      "$timestamp" "$(json_escape "$hostname_")" "$state" "$status" "$cpu" "$mem" "$l1" "$l5" "$l15" \
      "$disks_json" "$procs_json" "$warn_json")
  else
    entry=$(
      echo "=== $timestamp $hostname_ status=$state ==="
      echo "CPU usage:    ${cpu}% (warn ${cpu_warn}%, crit ${cpu_crit}%)"
      echo "Memory usage: ${mem}% (warn ${mem_warn}%, crit ${mem_crit}%)"
      echo "Load average: $load (1m 5m 15m)"
      echo "Disk usage (warn ${disk_warn}%, crit ${disk_crit}%):"
      while read -r mount pct; do printf '  %-30s %3d%%\n' "$mount" "$pct"; done <<<"$disks"
      echo "Top 5 processes by memory:"
      printf '  %-8s %-10s %-6s %s\n' PID RSS_KB MEM% COMMAND
      while read -r pid rss pmem cmd; do printf '  %-8s %-10s %-6s %s\n' "$pid" "$rss" "$pmem" "$cmd"; done <<<"$procs"
      for w in "${warnings[@]}"; do echo "$w"; done
    )
  fi

  mkdir -p -- "$(dirname -- "$log_file")"
  rotate_log
  printf '%s\n' "$entry" >>"$log_file"
  printf '%s\n' "$entry"

  # Warnings also go to stderr so cron mail and journald surface them.
  for w in "${warnings[@]}"; do echo "$w" >&2; done
  if ((status != EXIT_OK)); then
    send_webhook "$hostname_ health $state: $(IFS='; '; echo "${warnings[*]}")"
  fi
  return "$status"
}

main "$@"
