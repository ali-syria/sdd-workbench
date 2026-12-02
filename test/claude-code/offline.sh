#!/usr/bin/env bash
# Claude Code's first install, without the real CLI: a local release server
# hands out a tiny stand-in and cuts every response short, so the download has
# to resume. Checks: `claude` waits while nothing is installed, the download is
# resumed (never restarted), checksums are enforced, and PID 1 reaps.
#
#   test/claude-code/offline.sh [image]    (default: sdd-workbench/base:dev)
#
# Runs on the host, with Docker. No network. The exit code is the failures.
set -u
HERE="$(cd "$(dirname "$0")" && pwd)"
IMAGE="${1:-sdd-workbench/base:dev}"
docker run --rm --network none -e SDD_WORKBENCH_SKIP_INIT=1 \
  -v "$HERE:/tests:ro" "$IMAGE" python3 /tests/offline.py
