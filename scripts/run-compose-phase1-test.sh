#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# Copyright (c) 2026 Mesha Community Infrastructure Project
# Licensed under the MIT License; see LICENSE file for details.
# scripts/run-compose-phase1-test.sh
#
# Phase 1 isolated onboarding smoke test using docker-compose.onboarding-test.yml.

set -euo pipefail

REPO_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
COMPOSE_FILE="$REPO_ROOT/docker-compose.onboarding-test.yml"
FIXTURE_INVENTORY_DIR="$REPO_ROOT/docker/onboarding-test/fixtures/inventories"
KEEP_WORKSPACE=false
WORK_DIR=""
PROJECT_NAME="mesha-phase1-${RANDOM}"

usage() {
  cat <<EOF
Usage: $0 [--keep-workspace]

Options:
  --keep-workspace  Preserve the temporary workspace copy after the test
  -h, --help        Show this help
EOF
  exit 0
}

for arg in "$@"; do
  case "$arg" in
  --keep-workspace)
    KEEP_WORKSPACE=true
    ;;
  -h | --help)
    usage
    ;;
  *)
    echo "Unknown option: $arg" >&2
    exit 1
    ;;
  esac
done

require_cmd() {
  if ! command -v "$1" >/dev/null 2>&1; then
    echo "Missing required command: $1" >&2
    exit 1
  fi
}

require_cmd docker
require_cmd git
require_cmd ssh-keygen
require_cmd python3
require_cmd tar

if ! docker compose version >/dev/null 2>&1; then
  echo "Missing required Docker Compose plugin: 'docker compose'" >&2
  exit 1
fi

cleanup() {
  if [[ -n ${WORK_DIR:-} ]]; then
    MESHA_TEST_WORKSPACE_DIR="$WORK_DIR/workspace" \
      MESHA_TEST_KEYS_DIR="$WORK_DIR/keys" \
      docker compose -f "$COMPOSE_FILE" -p "$PROJECT_NAME" down -v --remove-orphans >/dev/null 2>&1 || true
    if [[ $KEEP_WORKSPACE == false ]]; then
      rm -rf "$WORK_DIR"
    fi
  fi
}
trap cleanup EXIT

WORK_DIR="$(mktemp -d)"
mkdir -p "$WORK_DIR/workspace" "$WORK_DIR/keys"
echo "Phase 1 test workspace: $WORK_DIR/workspace"

git -C "$REPO_ROOT" ls-files -z \
  --cached \
  --modified \
  -- ':!:.openclaw/**' \
  ':!:exports/**' \
  ':!:logs/**' \
  ':!:secrets/**' \
  ':!:IDENTITY.md' \
  ':!:USER.md' >"$WORK_DIR/workspace-files.zlist"

(cd "$REPO_ROOT" && tar --null -T "$WORK_DIR/workspace-files.zlist" -cf -) |
  (cd "$WORK_DIR/workspace" && tar -xf -)

git -C "$WORK_DIR/workspace" init -q

cp "$FIXTURE_INVENTORY_DIR/mesh-nodes.yaml" "$WORK_DIR/workspace/inventories/mesh-nodes.yaml"
cp "$FIXTURE_INVENTORY_DIR/gateways.yaml" "$WORK_DIR/workspace/inventories/gateways.yaml"
cp "$FIXTURE_INVENTORY_DIR/sites.yaml" "$WORK_DIR/workspace/inventories/sites.yaml"

ssh-keygen -q -t ed25519 -N "" -f "$WORK_DIR/keys/id_ed25519" >/dev/null

export MESHA_TEST_WORKSPACE_DIR="$WORK_DIR/workspace"
export MESHA_TEST_KEYS_DIR="$WORK_DIR/keys"

docker compose -f "$COMPOSE_FILE" -p "$PROJECT_NAME" down -v --remove-orphans >/dev/null 2>&1 || true
compose_rc=0
if ! docker compose -f "$COMPOSE_FILE" -p "$PROJECT_NAME" up --build --abort-on-container-exit --exit-code-from phase1-test phase1-test; then
  compose_rc=$?
  docker compose -f "$COMPOSE_FILE" -p "$PROJECT_NAME" logs --no-color phase1-test fake-thisnode fake-gateway >&2 || true
  exit "$compose_rc"
fi

python3 - "$WORK_DIR/workspace" <<'PYEOF'
import json
import pathlib
import sys

workspace = pathlib.Path(sys.argv[1])

discovery = json.loads((workspace / "exports" / "discovery" / "latest.json").read_text(encoding="utf-8"))
mesh = json.loads((workspace / "exports" / "mesh" / "latest.json").read_text(encoding="utf-8"))

if discovery.get("inferred", {}).get("observed_hostname") != "thisnode-fixture":
    raise SystemExit("Discovery observed hostname mismatch")
if "10.13.0.10" not in discovery.get("inferred", {}).get("ipv4_candidates", []):
    raise SystemExit("Discovery IPv4 candidate mismatch")
if mesh.get("mode") != "live":
    raise SystemExit("Heartbeat latest.json is not live")
if mesh.get("topology", {}).get("gateway_hostname") != "gateway-fixture":
    raise SystemExit("Topology gateway hostname mismatch")
PYEOF

echo "Phase 1 isolated onboarding test passed."

# ─── Server adapter validation ──────────────────────────────────────────────────
echo ""
echo "Server adapter validation..."

# collect-health.sh runs locally (no SSH needed) and outputs JSON.
HEALTH_OUTPUT=$(bash "$REPO_ROOT/adapters/server/collect-health.sh" 2>&1)
_health_rc=$?
if [ ${_health_rc} -ne 0 ]; then
    echo "  collect-health.sh: FAIL (exit code ${_health_rc}, output: ${HEALTH_OUTPUT:0:200})" >&2
    exit 1
fi
if [ -n "$HEALTH_OUTPUT" ] && echo "$HEALTH_OUTPUT" | python3 -c "
import sys, json
data = json.load(sys.stdin)
assert 'hostname' in data, 'missing hostname'
assert 'uptime_seconds' in data, 'missing uptime_seconds'
assert 'load_average' in data, 'missing load_average'
assert 'memory' in data, 'missing memory'
assert 'disk' in data, 'missing disk'
" 2>&1; then
    echo "  collect-health.sh: PASS"
else
    echo "  collect-health.sh: FAIL (invalid JSON or missing fields: ${HEALTH_OUTPUT:0:200})" >&2
    exit 1
fi

# collect-services.sh needs an inventory file — use the fixture.
SERVICES_OUTPUT=$(bash "$REPO_ROOT/adapters/server/collect-services.sh" \
    --inventory "$FIXTURE_INVENTORY_DIR/local-services.yaml" 2>&1)
_services_rc=$?
if [ ${_services_rc} -ne 0 ]; then
    echo "  collect-services.sh: FAIL (exit code ${_services_rc}, output: ${SERVICES_OUTPUT:0:200})" >&2
    exit 1
fi
if [ -n "$SERVICES_OUTPUT" ] && echo "$SERVICES_OUTPUT" | python3 -c "
import sys, json
data = json.load(sys.stdin)
assert isinstance(data, list), 'expected a list'
" 2>&1; then
    echo "  collect-services.sh: PASS"
else
    echo "  collect-services.sh: FAIL (invalid JSON: ${SERVICES_OUTPUT:0:200})" >&2
    exit 1
fi

echo ""
echo "Workspace copy: $WORK_DIR/workspace"
