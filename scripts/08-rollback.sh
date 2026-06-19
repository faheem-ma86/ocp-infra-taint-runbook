#!/usr/bin/env bash
# =============================================================================
# 08-rollback.sh — Full Taint Rollback Procedure
# OCP 4.21 | platform: none | infra1, infra2, infra3
#
# WHAT THIS DOES:
#   - Removes the NoSchedule taint from infra1, infra2, infra3
#   - Restores unrestricted scheduling behavior on infra nodes
#   - Validates cluster and ODF/Ceph recovery
#
# WHAT THIS DOES NOT DO:
#   - Remove toleration patches (they are additive/harmless — leave them)
#   - Remove infra node labels (leave — they are standard infra designation)
#   - Change any application workloads
#
# USAGE:
#   bash scripts/08-rollback.sh 2>&1 | tee rollback-$(date +%Y%m%d-%H%M).txt
# =============================================================================

set -euo pipefail

INFRA_NODES="${INFRA_NODES:-infra1 infra2 infra3}"
ODF_NS="${ODF_NS:-openshift-storage}"
TAINT_KEY="node-role.kubernetes.io/infra"

header() { echo; echo "========== $* =========="; echo; }
ok()     { echo "[OK] $*"; }
warn()   { echo "[WARN] $*"; }
fail()   { echo "[FAIL] $*" >&2; exit 1; }

echo "=========================================="
echo "  OCP INFRA NODE TAINT ROLLBACK"
echo "  Removing: ${TAINT_KEY}:NoSchedule"
echo "  Nodes:    $INFRA_NODES"
echo "=========================================="
echo
read -r -p "Type 'ROLLBACK' to confirm and proceed: " CONFIRM
[ "$CONFIRM" = "ROLLBACK" ] || { echo "Aborted."; exit 0; }

# ---------------------------------------------------------------------------
header "PRE-ROLLBACK: Current Taint State"
for n in $INFRA_NODES; do
  echo "----- $n -----"
  oc describe node "$n" | grep -A3 "^Taints:" || true
done

# ---------------------------------------------------------------------------
header "STEP 1: Remove NoSchedule Taint"
# The trailing '-' removes the taint. --overwrite is not valid for removal — omit it.
# shellcheck disable=SC2086
oc adm taint nodes $INFRA_NODES "${TAINT_KEY}:NoSchedule-" 2>&1 || \
  warn "Taint removal may have partially failed — verify manually below"
ok "Taint removal command executed"

# Remove PreferNoSchedule variant if it was applied during pre-staging
# shellcheck disable=SC2086
oc adm taint nodes $INFRA_NODES "${TAINT_KEY}:PreferNoSchedule-" 2>/dev/null || true

# ---------------------------------------------------------------------------
header "STEP 2: Verify Taints Removed"
ALL_CLEAR=true
for n in $INFRA_NODES; do
  echo "----- $n -----"
  REMAINING=$(oc get node "$n" -o json | \
    jq -r '.spec.taints[]? | select(.key=="node-role.kubernetes.io/infra") | "\(.key):\(.effect)"' 2>/dev/null || true)
  if [ -n "$REMAINING" ]; then
    warn "Node $n still has infra taint(s): $REMAINING"
    ALL_CLEAR=false
  else
    ok "Node $n: infra taint removed"
  fi
done

if [ "$ALL_CLEAR" = false ]; then
  fail "Some taints were not removed — check above and remove manually with: oc adm taint node <name> ${TAINT_KEY}:NoSchedule-"
fi

# ---------------------------------------------------------------------------
header "STEP 3: Verify Nodes Still Ready"
oc get nodes -o wide
for n in $INFRA_NODES; do
  STATUS=$(oc get node "$n" -o jsonpath='{.status.conditions[-1].type}' 2>/dev/null || true)
  if [ "$STATUS" = "Ready" ]; then
    ok "Node $n: Ready"
  else
    warn "Node $n: status=$STATUS (expected Ready)"
  fi
done

# ---------------------------------------------------------------------------
header "STEP 4: Verify ClusterOperators"
sleep 15
oc get clusteroperators
DEGRADED=$(oc get clusteroperators -o json | \
  jq -r '.items[] | select(.status.conditions[] | select(.type=="Degraded" and .status=="True")) | .metadata.name' 2>/dev/null || true)
if [ -n "$DEGRADED" ]; then
  warn "Degraded operators after rollback: $DEGRADED (may need time to recover)"
else
  ok "All ClusterOperators healthy after rollback"
fi

# ---------------------------------------------------------------------------
header "STEP 5: Verify ODF / Ceph Recovery"
TOOLS_POD=$(oc -n "$ODF_NS" get pod -l app=rook-ceph-tools -o name 2>/dev/null | head -1)
if [ -n "$TOOLS_POD" ]; then
  echo "Waiting 30s for any ODF pod restarts to settle ..."
  sleep 30
  CEPH_STATUS=$(oc -n "$ODF_NS" rsh "$TOOLS_POD" ceph status 2>/dev/null)
  echo "$CEPH_STATUS"
  if echo "$CEPH_STATUS" | grep -q "HEALTH_OK"; then
    ok "Ceph HEALTH_OK after rollback"
  else
    warn "Ceph NOT HEALTH_OK — give it more time and re-check:"
    warn "  oc -n openshift-storage rsh \$(oc -n openshift-storage get pod -l app=rook-ceph-tools -o name | head -1) ceph status"
  fi
else
  warn "rook-ceph-tools not available — verify Ceph manually"
fi

echo
echo "--- ODF pods ---"
oc get pods -n "$ODF_NS" -o wide

# ---------------------------------------------------------------------------
header "STEP 6: Verify No Stuck Pods"
PENDING=$(oc get pods -A --field-selector status.phase=Pending -o wide 2>/dev/null || true)
if [ -n "$PENDING" ]; then
  warn "Pending pods after rollback (may be unrelated):"
  echo "$PENDING"
else
  ok "No Pending pods"
fi

# ---------------------------------------------------------------------------
header "ROLLBACK COMPLETE"
echo
echo "Taint ${TAINT_KEY}:NoSchedule has been removed from: $INFRA_NODES"
echo
echo "NOTE: Toleration patches (StorageCluster, monitoring, registry, ingress) were LEFT in place."
echo "      These are additive and harmless. Do not remove them unless there is a specific reason."
echo
echo "Scheduling on infra nodes is now unrestricted."
echo "Close your change ticket with rollback outcome documented."
