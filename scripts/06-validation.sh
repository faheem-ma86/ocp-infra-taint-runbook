#!/usr/bin/env bash
# =============================================================================
# 06-validation.sh — Post-Change Validation
# OCP 4.21 | platform: none | infra1, infra2, infra3
#
# Run after 05-apply-taint.sh to confirm the cluster is healthy.
# All checks should pass (see expected outputs in each section).
#
# USAGE:
#   bash scripts/06-validation.sh 2>&1 | tee validation-$(date +%Y%m%d-%H%M).txt
# =============================================================================

set -euo pipefail

INFRA_NODES="${INFRA_NODES:-infra1 infra2 infra3}"
ODF_NS="${ODF_NS:-openshift-storage}"
TAINT_KEY="node-role.kubernetes.io/infra"
PASS=0; FAIL=0; WARN=0

header() { echo; echo "========== $* =========="; echo; }
ok()     { echo "[PASS] $*"; ((PASS++)) || true; }
warn()   { echo "[WARN] $*"; ((WARN++)) || true; }
fail()   { echo "[FAIL] $*"; ((FAIL++)) || true; }

# ---------------------------------------------------------------------------
header "CHECK 1: ClusterOperators"
echo "Expected: Available=True, Progressing=False, Degraded=False for ALL"
oc get clusteroperators
DEGRADED=$(oc get clusteroperators -o json | \
  jq -r '.items[] | select(.status.conditions[] | select(.type=="Degraded" and .status=="True")) | .metadata.name' 2>/dev/null || true)
if [ -n "$DEGRADED" ]; then
  fail "Degraded operators: $DEGRADED"
else
  ok "All ClusterOperators healthy"
fi

# ---------------------------------------------------------------------------
header "CHECK 2: Machine Config Pools"
echo "Expected: UPDATED=True, UPDATING=False, DEGRADED=False for ALL"
oc get mcp
MCP_DEGRADED=$(oc get mcp -o json | \
  jq -r '.items[] | select(.status.degradedMachineCount > 0) | .metadata.name' 2>/dev/null || true)
if [ -n "$MCP_DEGRADED" ]; then
  fail "Degraded MCPs: $MCP_DEGRADED"
else
  ok "All MCPs healthy"
fi

# ---------------------------------------------------------------------------
header "CHECK 3: Node Status"
echo "Expected: all infra nodes Ready, SchedulingDisabled=false (NoSchedule does not cordon)"
oc get nodes -o wide
for n in $INFRA_NODES; do
  STATUS=$(oc get node "$n" -o jsonpath='{.status.conditions[-1].type}' 2>/dev/null || true)
  if [ "$STATUS" = "Ready" ]; then
    ok "Node $n: Ready"
  else
    fail "Node $n: status=$STATUS (expected Ready)"
  fi
done

# ---------------------------------------------------------------------------
header "CHECK 4: Taints Confirmed on Infra Nodes"
echo "Expected: ${TAINT_KEY}:NoSchedule"
for n in $INFRA_NODES; do
  TAINT_FOUND=$(oc get node "$n" -o json | \
    jq -r '.spec.taints[]? | select(.key=="node-role.kubernetes.io/infra" and .effect=="NoSchedule") | .key' 2>/dev/null || true)
  if [ -n "$TAINT_FOUND" ]; then
    ok "Node $n: taint confirmed"
  else
    fail "Node $n: taint NOT found — was it applied?"
  fi
done

# ---------------------------------------------------------------------------
header "CHECK 5: ODF / Ceph Health"
TOOLS_POD=$(oc -n "$ODF_NS" get pod -l app=rook-ceph-tools -o name 2>/dev/null | head -1)
if [ -n "$TOOLS_POD" ]; then
  echo "--- ceph status ---"
  CEPH_STATUS=$(oc -n "$ODF_NS" rsh "$TOOLS_POD" ceph status 2>/dev/null)
  echo "$CEPH_STATUS"
  if echo "$CEPH_STATUS" | grep -q "HEALTH_OK"; then
    ok "Ceph HEALTH_OK"
  else
    fail "Ceph NOT HEALTH_OK — investigate immediately"
  fi

  echo
  echo "--- ceph quorum ---"
  oc -n "$ODF_NS" rsh "$TOOLS_POD" ceph quorum_status 2>/dev/null | \
    jq -r '.quorum_names[]' 2>/dev/null | while read -r mon; do echo "  MON in quorum: $mon"; done || true
else
  warn "rook-ceph-tools pod not available — verify Ceph manually"
fi

# ---------------------------------------------------------------------------
header "CHECK 6: ODF Pod Placement"
echo "Expected: All Running, none Pending, all on infra nodes"
oc get pods -n "$ODF_NS" -o wide
PENDING=$(oc get pods -n "$ODF_NS" --field-selector status.phase=Pending -o name 2>/dev/null || true)
if [ -n "$PENDING" ]; then
  fail "Pending ODF pods: $PENDING"
else
  ok "No Pending ODF pods"
fi

# ---------------------------------------------------------------------------
header "CHECK 7: No Unexpected Evictions"
echo "Expected: no new Evicted events since taint was applied"
EVICTED=$(oc get events -A --field-selector reason=Evicted \
  --sort-by=.lastTimestamp -o json | \
  jq -r '.items[-5:] | .[] | "\(.lastTimestamp) \(.involvedObject.namespace)/\(.involvedObject.name)"' 2>/dev/null || true)
if [ -n "$EVICTED" ]; then
  warn "Recent Evicted events (check timestamps — pre-taint events are OK):"
  echo "$EVICTED"
else
  ok "No Evicted events found"
fi

# ---------------------------------------------------------------------------
header "CHECK 8: No Unexpected Pending Pods"
echo "Expected: no non-test pods stuck Pending due to taint"
PENDING_ALL=$(oc get pods -A --field-selector status.phase=Pending -o wide 2>/dev/null | grep -v "taint-test" || true)
if [ -n "$PENDING_ALL" ]; then
  warn "Pending pods found (investigate if unexpected):"
  echo "$PENDING_ALL"
else
  ok "No unexpected Pending pods"
fi

# ---------------------------------------------------------------------------
header "CHECK 9: Ingress / Router Health"
echo "Expected: router pods Running, *.apps reachable"
oc get pods -n openshift-ingress -o wide
ROUTER_NOT_RUNNING=$(oc get pods -n openshift-ingress -o json | \
  jq -r '.items[] | select(.status.phase != "Running") | .metadata.name' 2>/dev/null || true)
if [ -n "$ROUTER_NOT_RUNNING" ]; then
  fail "Router pods not Running: $ROUTER_NOT_RUNNING"
else
  ok "All router pods Running"
fi

# ---------------------------------------------------------------------------
header "CHECK 10: Image Registry Health"
oc get pods -n openshift-image-registry -o wide
REGISTRY_NOT_RUNNING=$(oc get pods -n openshift-image-registry -o json | \
  jq -r '.items[] | select(.status.phase != "Running") | .metadata.name' 2>/dev/null | grep -v "pruner" || true)
if [ -n "$REGISTRY_NOT_RUNNING" ]; then
  warn "Registry pods not Running: $REGISTRY_NOT_RUNNING"
else
  ok "Registry pods Running"
fi

# ---------------------------------------------------------------------------
header "CHECK 11: Monitoring Health"
oc get pods -n openshift-monitoring -o wide
MON_NOT_RUNNING=$(oc get pods -n openshift-monitoring -o json | \
  jq -r '.items[] | select(.status.phase != "Running" and .status.phase != "Succeeded") | .metadata.name' 2>/dev/null || true)
if [ -n "$MON_NOT_RUNNING" ]; then
  warn "Monitoring pods not Running: $MON_NOT_RUNNING"
else
  ok "Monitoring pods Running"
fi

# ---------------------------------------------------------------------------
header "VALIDATION SUMMARY"
echo
echo "  PASS: $PASS"
echo "  WARN: $WARN"
echo "  FAIL: $FAIL"
echo
if [ "$FAIL" -gt 0 ]; then
  echo "[ACTION REQUIRED] $FAIL check(s) failed. Investigate or run scripts/08-rollback.sh"
  exit 1
elif [ "$WARN" -gt 0 ]; then
  echo "[REVIEW NEEDED] $WARN warning(s). Review before closing the change window."
else
  echo "[ALL CLEAR] All validation checks passed."
  echo "Proceed to scripts/07-negative-test.sh to confirm app scheduling is blocked."
fi
