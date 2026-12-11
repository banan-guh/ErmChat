#!/bin/bash
# Serialized flutter test: one test invocation at a time, machine-wide.
# Usage: tool/serialized_test.sh [--timeout SEC] -- <flutter test args...>
# Agents must call this instead of `flutter test` directly. The lock file
# serializes runs across all worktrees so the PC never oversubscribes.
set -u
LOCK=/tmp/opencode/test.lock
TIMEOUT=600
if [ "${1:-}" = "--timeout" ]; then
  TIMEOUT="$2"
  shift 2
fi
if [ "${1:-}" = "--" ]; then shift; fi
mkdir -p /tmp/opencode
exec flock -w "$TIMEOUT" "$LOCK" flutter test --concurrency=1 "$@"
