#!/usr/bin/env bash
#
# demo-rollout.sh - prove a zero-downtime rolling update and a rollback.
#
# Sends a steady stream of requests through the Ingress while the Deployment
# moves from FROM_TAG to TO_TAG and back with `kubectl rollout undo`, then
# reports how many requests failed. Expects the k3d cluster from the README with
# both image tags imported.
#
# Usage: k8s/demo-rollout.sh [TO_TAG]   (default 1.1.0)

set -euo pipefail

NS=devops-task
DEPLOY=deploy/devops-task
TO_TAG="${1:-1.1.0}"
URL="${URL:-http://devops-task.localhost:8081}"
results=$(mktemp)
trap 'rm -f "$results"; kill "${load_pid:-0}" 2>/dev/null || true' EXIT

step() { printf '\n$ %s\n' "$*"; "$@"; }

# Record one HTTP status per request until stopped.
load() {
  while :; do
    curl -s -o /dev/null -m 2 -w '%{http_code}\n' "$URL/" >>"$results" || echo 000 >>"$results"
    sleep 0.05
  done
}

report() {
  local total failed
  total=$(wc -l <"$results" | tr -d ' ')
  failed=$(grep -cv '^200$' "$results" || true)
  echo "requests during $1: $total, non-200: $failed"
  : >"$results"
}

# A fresh cluster needs a moment before Traefik serves the Ingress.
for _ in $(seq 1 60); do curl -fs -o /dev/null -m 2 "$URL/health" && break; sleep 2; done

step kubectl -n "$NS" get deploy,pods,svc,ingress,hpa -o wide
step curl -s "$URL/"

load &
load_pid=$!

step kubectl -n "$NS" set image "$DEPLOY" "app=devops-task:$TO_TAG"
step kubectl -n "$NS" annotate "$DEPLOY" kubernetes.io/change-cause="set image devops-task:$TO_TAG" --overwrite
step kubectl -n "$NS" rollout status "$DEPLOY" --timeout=180s
sleep 3
report "rolling update to $TO_TAG"
step curl -s "$URL/"
step kubectl -n "$NS" rollout history "$DEPLOY"

step kubectl -n "$NS" rollout undo "$DEPLOY"
step kubectl -n "$NS" rollout status "$DEPLOY" --timeout=180s
sleep 3
report "rollout undo"
step curl -s "$URL/"
step kubectl -n "$NS" rollout history "$DEPLOY"
step kubectl -n "$NS" get pods -o wide
