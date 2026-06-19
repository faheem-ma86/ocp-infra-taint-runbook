#!/usr/bin/env bash
# =============================================================================
# 05-apply-taint.sh — Step 2 of Change: Apply the NoSchedule Taint
# OCP 4.21 | platform: none | infra1, infra2, infra3
#
# PREREQUISITE: scripts/04-apply-labels-tolerations.sh must have run first.
#               All component tolerations must be in place.
#
# TAINT APPLIED: node-role.kubernetes.io/infra=:NoSchedule
#   - Blocks new non-tolerating pods from scheduling on infra nodes
#   - Does NOT evict currently running pods
#
# USAGE:
#   bash scripts/05-apply-taint.sh 2>&1 | tee apply-taint-$(date +%Y%m%d-%H%M).txt
# =============================================================================

set -euo pipefail

INFRA_NODES="${INFRA_NODES:-infra1 infra2 infra3}"
ODF_NS="${ODF_NS:-openshift-storage}"
TAINT_KEY="node-role.kubernetes.io/infra"
TAINT_EFFECT="NoSchedule"
FULL_TAINT="${TAINT_KEY}=:${TAINT_EFFECT}"

header() { echo; echo "========== $* =========="; echo; }
ok()     { echo "[OK] $*"; }
warn()   { echo "[WARN] $*"; }
fail()   { echo "[FAIL] $*" >&2; exit 1; }

# ---------------------------------------------------------------------------
header "GATE 1: Cluster Operator Health"
DEGRADED=$(oc get clusteroperators -o json | \
  jq -r '.items[] | select(.status.conditions[] | select(.type=="Degraded" and .status=="True")) | .metadata.name' 2>/dev/null || true)
if [ -n "$DEGRADED" ]; then
  fail "Degraded ClusterOperators: $DEGRADED — resolve before tainting"
fi
ok "All ClusterOperators healthy"

PROGRESSING=$(oc get clusteroperators -o json | \
  jq -r '.items[] | select(.status.conditions[] | select(.type=="Progressing" and .status=="True")) | .metadata.name' 2>/dev/null || true)
if [ -n "$PROGRESSING" ]; then
  warn "Progressing ClusterOperators: $PROGRESSING — consider waiting for them to settle"
fi

# ---------------------------------------------------------------------------
header "GATE 2: Machine Config Pool Health"
MCP_DEGRADED=$(oc get mcp -o json | \
  jq -r '.items[] | select(.status.degradedMachineCount > 0) | .metadata.name' 2>/dev/null || true)
if [ -n "$MCP_DEGRADED" ]; then
  fail "Degraded MCPs: $MCP_DEGRADED — resolve before tainting"
fi
ok "All MCPs healthy"

# ---------------------------------------------------------------------------
header "GATE 3: Ceph Health"
TOOLS_POD=$(oc -n "$ODF_NS" get pod -l app=rook-ceph-tools -o name 2>/dev/null | head -1)
if [ -n "$TOOLS_POD" ]; then
  CEPH_STATUS=$(oc -n "$ODF_NS" rsh "$TOOLS_POD" ceph status 2>/dev/null)
  echo "$CEPH_STATUS"
  if echo "$CEPH_STATUS" | grep -q "HEALTH_OK"; then
    ok "Ceph HEALTH_OK"
  else
    fail "Ceph is NOT HEALTH_OK — DO NOT TAINT. Investigate and resolve first."
  fi
else
  warn "rook-ceph-tools pod not found — cannot gate on Ceph health."
  warn "Manually verify ceph status before proceeding."
  read -r -p "Type 'CONFIRMED' if you have manually verified HEALTH_OK: " CONFIRM
  [ "$CONFIRM" = "CONFIRMED" ] || fail "Aborting: Ceph health not confirmed"
fi

# ---------------------------------------------------------------------------
header "GATE 4: StorageCluster Toleration Verification"
STORAGECLUSTER_NAME=$(oc get storagecluster -n "$ODF_NS" -o jsonpath='{.items[0].metadata.name}' 2>/dev/null || true)
if [ -z "$STORAGECLUSTER_NAME" ]; then
  fail "No StorageCluster found in $ODF_NS"
fi

SC_TOL=$(oc get storagecluster "$STORAGECLUSTER_NAME" -n "$ODF_NS" -o json | \
  jq -r '.spec.placement.all.tolerations[]? | select(.key=="node-role.kubernetes.io/infra") | .key' 2>/dev/null || true)
if [ -z "$SC_TOL" ]; then
  fail "StorageCluster ${STORAGECLUSTER_NAME} does NOT have infra toleration in spec.placement.all.tolerations — run 04-apply-labels-tolerations.sh first"
fi
ok "StorageCluster has infra toleration"

# ---------------------------------------------------------------------------
header "GATE 5: Non-Tolerating Critical Pod Check"
echo "Checking for critical (non-DaemonSet) pods on infra nodes that lack infra toleration..."
RISK_PODS=""
for n in $INFRA_NODES; do
  RISK=$(oc get pods -A --field-selector "spec.nodeName=${n}" -o json | \
    jq -r --arg key "$TAINT_KEY" '
      .items[] |
      select(
        .metadata.ownerReferences[]?.kind != "DaemonSet" and
        ((.spec.tolerations // []) | any(.key == $key or .operator == "Exists")) | not
      ) |
      "\(.metadata.namespace)/\(.metadata.name)"
    ' 2>/dev/null || true)
  if [ -n "$RISK" ]; then
    RISK_PODS="${RISK_PODS}\n  Node ${n}:\n${RISK}"
  fi
done

if [ -n "$RISK_PODS" ]; then
  warn "The following non-DaemonSet pods on infra nodes lack the infra toleration:"
  echo -e "$RISK_PODS"
  warn "These pods are safe NOW (NoSchedule does not evict), but WILL BE UNSCHEDULABLE on their next restart."
  warn "You should resolve these before proceeding."
  read -r -p "Type 'ACCEPT-RISK' to proceed anyway, or Ctrl+C to abort: " CONFIRM
  [ "$CONFIRM" = "ACCEPT-RISK" ] || fail "Aborting: unresolved at-risk pods"
else
  ok "No unresolved at-risk non-DaemonSet pods on infra nodes"
fi

# ---------------------------------------------------------------------------
header "APPLYING TAINT: ${FULL_TAINT}"
echo "Nodes: $INFRA_NODES"
echo

# shellcheck disable=SC2086
oc adm taint nodes $INFRA_NODES "${FULL_TAINT}" --overwrite
ok "Taint applied: ${FULL_TAINT}"

# ---------------------------------------------------------------------------
header "VERIFY TAINTS APPLIED"
for n in $INFRA_NODES; do
  echo "----- $n -----"
  oc describe node "$n" | grep -A3 "^Taints:"
done

# ---------------------------------------------------------------------------
header "IMMEDIATE POST-TAINT: Cluster Operator Spot-Check"
sleep 10
oc get clusteroperators
echo
DEGRADED_POST=$(oc get clusteroperators -o json | \
  jq -r '.items[] | select(.status.conditions[] | select(.type=="Degraded" and .status=="True")) | .metadata.name' 2>/dev/null || true)
if [ -n "$DEGRADED_POST" ]; then
  warn "ClusterOperators degraded after taint: $DEGRADED_POST"
  warn "Investigate immediately or run scripts/08-rollback.sh if critical"
else
  ok "All ClusterOperators still healthy after taint application"
fi

# ---------------------------------------------------------------------------
header "IMMEDIATE POST-TAINT: ODF Pod Check"
oc get pods -n "$ODF_NS" -o wide
echo
PENDING_ODF=$(oc get pods -n "$ODF_NS" --field-selector status.phase=Pending -o name 2>/dev/null || true)
if [ -n "$PENDING_ODF" ]; then
  warn "Pending ODF pods detected — investigate immediately:"
  echo "$PENDING_ODF"
else
  ok "No Pending ODF pods"
fi

# ---------------------------------------------------------------------------
header "TAINT APPLICATION COMPLETE"
echo
echo "Taint: ${FULL_TAINT}"
echo "Nodes: $INFRA_NODES"
echo
echo "Recommended next steps:"
echo "  1. scripts/06-validation.sh  — full validation"
echo "  2. scripts/07-negative-test.sh — confirm apps are blocked"
echo
echo "Rollback if needed: scripts/08-rollback.sh"
