#!/usr/bin/env bash
# Shared helpers for the lab verify scripts. Source it; don't run it.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
PASS=0
FAIL=0
PF_PIDS=()

pass() { printf '  \033[32mPASS\033[0m %s\n' "$*"; PASS=$((PASS + 1)); }
fail() { printf '  \033[31mFAIL\033[0m %s\n' "$*"; FAIL=$((FAIL + 1)); }
warn() { printf '  \033[33mWARN\033[0m %s\n' "$*"; }
info() { printf '       %s\n' "$*"; }
step() { printf '\n\033[1m== %s\033[0m\n' "$*"; }

# check "description" command args...  (PASS if the command exits 0)
check() { local d="$1"; shift; if "$@" >/dev/null 2>&1; then pass "$d"; else fail "$d"; fi; }

summary() {
  echo
  if [ "$FAIL" -eq 0 ]; then printf '\033[32mAll %d checks passed.\033[0m\n' "$PASS"
  else printf '\033[31m%d passed, %d failed.\033[0m\n' "$PASS" "$FAIL"; fi
  [ "$FAIL" -eq 0 ]
}

need() { for c in "$@"; do command -v "$c" >/dev/null || { echo "Missing required tool: $c"; exit 2; }; done; }

# Infrastructure lives in the terraform-aws-eks-platform repo (S3 backend).
# Clone it next to this repo, run `terraform init -backend-config=backend.hcl` there once,
# or point PLATFORM_DIR at it. tf_out <name> prints one of its outputs.
PLATFORM_DIR="${PLATFORM_DIR:-$ROOT/../terraform-aws-eks-platform}"
tf_out() {
  local v
  if v=$(terraform -chdir="$PLATFORM_DIR" output -raw "$1" 2>/dev/null) && [ -n "$v" ]; then echo "$v"; return 0; fi
  echo "Terraform output '$1' not found in $PLATFORM_DIR (cloned? 'terraform init -backend-config=backend.hcl' run? applied?)" >&2
  return 1
}

# port_forward <namespace> <service> <local-port> <remote-port>
port_forward() {
  kubectl -n "$1" port-forward "svc/$2" "$3:$4" >/dev/null 2>&1 &
  PF_PIDS+=($!)
  for _ in $(seq 1 20); do curl -s -o /dev/null "http://localhost:$3" && return 0; sleep 0.5; done
}
cleanup() { for p in ${PF_PIDS[@]+"${PF_PIDS[@]}"}; do kill "$p" 2>/dev/null || true; done; }
trap cleanup EXIT

# prom <promql>: prints the first sample value ("" if no result). Needs port_forward ... 19090 9090.
prom() {
  curl -fsS --get "http://localhost:19090/api/v1/query" --data-urlencode "query=$1" |
    python3 -c 'import json,sys; r=json.load(sys.stdin)["data"]["result"]; print(r[0]["value"][1] if r else "")'
}

# is_positive <number-string>
is_positive() { python3 -c 'import sys,math; v=float(sys.argv[1] or "nan"); sys.exit(0 if v>0 and not math.isnan(v) else 1)' "$1" 2>/dev/null; }
is_number()   { python3 -c 'import sys,math; v=float(sys.argv[1]); sys.exit(1 if math.isnan(v) else 0)' "$1" 2>/dev/null; }

# firing_alerts: names of currently firing alerts in Prometheus
firing_alerts() {
  curl -fsS "http://localhost:19090/api/v1/alerts" |
    python3 -c 'import json,sys; print("\n".join(sorted({a["labels"]["alertname"] for a in json.load(sys.stdin)["data"]["alerts"] if a["state"]=="firing"})))'
}
