#!/usr/bin/env bash
# ssm-run.sh COMMAND: run COMMAND on $INSTANCE_ID through SSM Run Command,
# wait for it, print its output, and exit non-zero unless it succeeded.
set -euo pipefail

: "${INSTANCE_ID:?INSTANCE_ID is not set}"
command=$1

params=$(jq -cn --arg c "$command" '{commands: [$c]}')
command_id=$(aws ssm send-command \
  --instance-ids "$INSTANCE_ID" \
  --document-name AWS-RunShellScript \
  --comment "GitHub Actions run ${GITHUB_RUN_ID:-local}" \
  --timeout-seconds 600 \
  --parameters "$params" \
  --query Command.CommandId --output text)
echo "SSM command $command_id: $command"

status=Pending
for _ in $(seq 1 120); do
  sleep 5
  status=$(aws ssm get-command-invocation --command-id "$command_id" --instance-id "$INSTANCE_ID" \
    --query Status --output text 2>/dev/null || echo Pending)
  case "$status" in
    Pending | InProgress | Delayed) continue ;;
    *) break ;;
  esac
done

aws ssm get-command-invocation --command-id "$command_id" --instance-id "$INSTANCE_ID" \
  --query '[StandardOutputContent, StandardErrorContent]' --output text || true
echo "SSM command status: $status"
[[ "$status" == "Success" ]]
