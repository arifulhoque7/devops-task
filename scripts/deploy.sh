#!/usr/bin/env bash
#
# deploy.sh - replace the running app container on this host, smoke test it,
# and roll back to the previous image if the new one is not healthy.
#
# Installed on the EC2 instance by Terraform user data and invoked by the CD
# pipeline through AWS SSM Run Command (no SSH).
#
# Usage:
#   deploy.sh IMAGE        deploy IMAGE (registry/name:tag), roll back on failure
#   deploy.sh --rollback   go back to the previously deployed image
#
# Exit codes: 0 deployed and healthy, 1 deploy failed and was rolled back,
#             2 deploy failed and rollback also failed (page someone), 3 usage.
#
# Settings come from /etc/devops-task.env (written by user data); every value
# can be overridden by the environment for local testing.

set -euo pipefail

ENV_FILE="${ENV_FILE:-/etc/devops-task.env}"
if [[ -r "$ENV_FILE" ]]; then
  # shellcheck source=/dev/null
  source "$ENV_FILE"
fi

STATE_DIR="${STATE_DIR:-/opt/devops-task}"
CONTAINER="${CONTAINER:-devops-task}"
HOST_PORT="${HOST_PORT:-80}"
APP_ENV="${APP_ENV:-production}"
LOG_LEVEL="${LOG_LEVEL:-info}"
AWSLOGS_GROUP="${AWSLOGS_GROUP:-}"
AWS_REGION="${AWS_REGION:-}"
SMOKE_HOST="${SMOKE_HOST:-127.0.0.1}"
SMOKE_RETRIES="${SMOKE_RETRIES:-20}"
SMOKE_INTERVAL="${SMOKE_INTERVAL:-3}"

log() { printf '%s deploy: %s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$*"; }

usage() {
  sed -n '3,17p' "$0" | sed 's/^# \{0,1\}//'
  exit 3
}

run_container() {
  local image=$1
  local log_opts=()
  if [[ -n "$AWSLOGS_GROUP" ]]; then
    log_opts=(--log-driver awslogs
      --log-opt "awslogs-region=$AWS_REGION"
      --log-opt "awslogs-group=$AWSLOGS_GROUP"
      --log-opt "awslogs-stream=$CONTAINER-$(date -u +%Y%m%d%H%M%S)")
  fi
  docker run -d --name "$CONTAINER" \
    --restart unless-stopped \
    -p "$HOST_PORT:8080" \
    -e "APP_ENV=$APP_ENV" -e "LOG_LEVEL=$LOG_LEVEL" -e PORT=8080 \
    --read-only --cap-drop ALL --security-opt no-new-privileges \
    --memory 256m --cpus 0.5 \
    --stop-timeout 20 \
    "${log_opts[@]}" \
    "$image" >/dev/null
}

smoke_test() {
  local i
  for ((i = 1; i <= SMOKE_RETRIES; i++)); do
    if curl -fsS -m 2 "http://$SMOKE_HOST:$HOST_PORT/health" >/dev/null 2>&1; then
      log "smoke test passed on attempt $i"
      return 0
    fi
    sleep "$SMOKE_INTERVAL"
  done
  log "smoke test failed after $SMOKE_RETRIES attempts"
  return 1
}

stop_current() {
  docker rm -f "$CONTAINER" >/dev/null 2>&1 || true
}

# switch_to IMAGE: replace the container and report whether it came up healthy.
switch_to() {
  stop_current
  run_container "$1" && smoke_test
}

deploy() {
  local new=$1 previous=""
  [[ -f "$STATE_DIR/current" ]] && previous=$(<"$STATE_DIR/current")

  log "pulling $new"
  # A failed pull leaves the running container untouched.
  docker pull --quiet "$new" >/dev/null

  log "switching ${previous:-<none>} -> $new"
  if switch_to "$new"; then
    [[ -n "$previous" && "$previous" != "$new" ]] && printf '%s\n' "$previous" >"$STATE_DIR/previous"
    printf '%s\n' "$new" >"$STATE_DIR/current"
    docker image prune -f >/dev/null || true
    log "deployed $new"
    return 0
  fi

  log "new container logs (last 20 lines):"
  docker logs --tail 20 "$CONTAINER" 2>&1 || true
  if [[ -z "$previous" ]]; then
    log "no previous image to roll back to"
    return 2
  fi
  log "rolling back to $previous"
  if switch_to "$previous"; then
    log "rolled back to $previous"
    return 1
  fi
  log "rollback to $previous failed too"
  return 2
}

rollback() {
  [[ -f "$STATE_DIR/previous" ]] || { log "no previous image recorded"; return 2; }
  local previous current
  previous=$(<"$STATE_DIR/previous")
  current=$(<"$STATE_DIR/current")
  log "manual rollback $current -> $previous"
  if switch_to "$previous"; then
    printf '%s\n' "$current" >"$STATE_DIR/previous"
    printf '%s\n' "$previous" >"$STATE_DIR/current"
    log "rolled back to $previous"
    return 0
  fi
  return 2
}

main() {
  [[ $# -eq 1 ]] || usage
  mkdir -p "$STATE_DIR"
  # One deploy at a time on this host.
  exec 9>"$STATE_DIR/deploy.lock"
  flock -n 9 || { log "another deploy is running"; exit 3; }

  case "$1" in
    -h | --help) usage ;;
    --rollback) rollback ;;
    # Trust boundary: the argument arrives over SSM, so accept only an image reference.
    *) [[ "$1" =~ ^[a-z0-9.-]+(:[0-9]+)?/[a-z0-9._/-]+(:[A-Za-z0-9._-]+)?(@sha256:[a-f0-9]{64})?$ ]] \
         || { log "invalid image reference: $1"; exit 3; }
       deploy "$1" ;;
  esac
}

main "$@"
