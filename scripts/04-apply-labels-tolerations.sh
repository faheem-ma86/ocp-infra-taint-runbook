#!/usr/bin/env bash
# =============================================================================
# 04-apply-labels-tolerations.sh — Step 1 of Change
# Apply infra labels and patch component tolerations BEFORE tainting
#
# OCP 4.21 | platform: none | infra1, infra2, infra3
#
# IMPORTANT: Run this BEFORE 05-apply-taint.sh
#            Tolerations must be in place before the taint is applied.
#
# USAGE:
#   bash scripts/04-apply-labels-tolerations.sh 2>&1 | tee apply-tolerations-$(date +%Y%m%d-%H%M).txt
# =============================================================================

set -euo pipefail

INFRA_NODES="${INFRA_NODES:-infra1 infra2 infra3}"
ODF_NS="${ODF_NS:-openshift-storage}"
TAINT_KEY="node-role.kubernetes.io/infra"
PATCHES_DIR="$(dirname "$0")/../patches"

header() { echo; echo "========== $* =========="; echo; }
ok()     { echo "[OK] $*"; }
warn()   { echo "[WARN] $*"; }
fail()   { echo "[FAIL] $*" >&2; exit 1; }

# ---------------------------------------------------------------------------
header "PREFLIGHT: Cluster Operator Health"
DEGRADED=$(oc get clusteroperators -o json | \
  jq -r '.items[] | select(.status.conditions[] | select(.type=="Degraded" and .status=="True")) | .metadata.name' 2>/dev/null || true)
if [ -n "$DEGRADED" ]; then
  fail "Degraded ClusterOperators found: $DEGRADED — resolve before proceeding"
fi
ok "All ClusterOperators healthy"

# ---------------------------------------------------------------------------
header "PREFLIGHT: Ceph Health"
TOOLS_POD=$(oc -n "$ODF_NS" get pod -l app=rook-ceph-tools -o name 2>/dev/null | head -1)
if [ -n "$TOOLS_POD" ]; then
  CEPH_STATUS=$(oc -n "$ODF_NS" rsh "$TOOLS_POD" ceph status 2>/dev/null)
  echo "$CEPH_STATUS"
  if echo "$CEPH_STATUS" | grep -q "HEALTH_OK"; then
    ok "Ceph HEALTH_OK"
  else
    fail "Ceph is NOT HEALTH_OK — resolve before proceeding"
  fi
else
  warn "rook-ceph-tools pod not found — skipping Ceph health gate. Verify manually before proceeding."
fi

# ---------------------------------------------------------------------------
header "STEP 1: Apply/Confirm Infra Node Labels"
for n in $INFRA_NODES; do
  oc label node "$n" "${TAINT_KEY}=" --overwrite
  ok "Label applied: $n → ${TAINT_KEY}="
done
echo
oc get nodes -l "${TAINT_KEY}=" -o name

# ---------------------------------------------------------------------------
header "STEP 2: Patch ODF StorageCluster Tolerations"
echo "Applying patch from patches/storagecluster-tolerations-patch.yaml ..."
echo

STORAGECLUSTER_NAME=$(oc get storagecluster -n "$ODF_NS" -o jsonpath='{.items[0].metadata.name}' 2>/dev/null || true)
if [ -z "$STORAGECLUSTER_NAME" ]; then
  fail "No StorageCluster found in $ODF_NS — verify ODF is installed"
fi
ok "Found StorageCluster: $STORAGECLUSTER_NAME"

# Check existing placement tolerations before patching
EXISTING_TOLERATION=$(oc get storagecluster "$STORAGECLUSTER_NAME" -n "$ODF_NS" -o json | \
  jq -r '.spec.placement.all.tolerations[]? | select(.key=="node-role.kubernetes.io/infra") | .key' 2>/dev/null || true)

if [ -n "$EXISTING_TOLERATION" ]; then
  ok "StorageCluster already has infra toleration — no patch needed"
else
  oc patch storagecluster "$STORAGECLUSTER_NAME" -n "$ODF_NS" \
    --type=merge \
    --patch "$(cat ${PATCHES_DIR}/storagecluster-tolerations-patch.yaml)"
  ok "StorageCluster patched with infra toleration"
  echo "Waiting 30s for Rook reconcile to begin ..."
  sleep 30
fi

# ---------------------------------------------------------------------------
header "STEP 3: Patch Monitoring (if ConfigMap exists)"
if oc get cm cluster-monitoring-config -n openshift-monitoring &>/dev/null; then
  echo "cluster-monitoring-config exists — verifying tolerations ..."
  EXISTING_MON_TOL=$(oc get cm cluster-monitoring-config -n openshift-monitoring -o json | \
    jq -r '.. | objects | .tolerations[]? | select(.key=="node-role.kubernetes.io/infra") | .key' 2>/dev/null | head -1 || true)
  if [ -n "$EXISTING_MON_TOL" ]; then
    ok "Monitoring ConfigMap already has infra toleration"
  else
    warn "Monitoring ConfigMap found but infra toleration NOT detected."
    warn "Review patches/monitoring-config-patch.yaml and apply manually if monitoring is pinned to infra:"
    warn "  oc apply -f patches/monitoring-config-patch.yaml"
  fi
else
  warn "cluster-monitoring-config not found — monitoring using defaults (not pinned to infra, skip)"
fi

# ---------------------------------------------------------------------------
header "STEP 4: Patch Image Registry (if pinned to infra)"
REGISTRY_NS="openshift-image-registry"
REGISTRY_TOL=$(oc get configs.imageregistry.operator.openshift.io cluster -o json | \
  jq -r '.spec.tolerations[]? | select(.key=="node-role.kubernetes.io/infra") | .key' 2>/dev/null || true)
if [ -n "$REGISTRY_TOL" ]; then
  ok "Image registry already has infra toleration"
else
  REGISTRY_SELECTOR=$(oc get configs.imageregistry.operator.openshift.io cluster -o json | \
    jq -r '.spec.nodeSelector // {} | keys[]' 2>/dev/null | grep infra || true)
  if [ -n "$REGISTRY_SELECTOR" ]; then
    warn "Image registry is pinned to infra via nodeSelector but LACKS infra toleration."
    warn "Apply patches/registry-tolerations-patch.yaml:"
    warn "  oc patch configs.imageregistry.operator.openshift.io cluster --type=merge --patch-file patches/registry-tolerations-patch.yaml"
  else
    ok "Image registry not pinned to infra (no infra nodeSelector) — skip"
  fi
fi

# ---------------------------------------------------------------------------
header "STEP 5: Patch IngressController (if pinned to infra)"
INGRESS_TOL=$(oc get ingresscontroller default -n openshift-ingress-operator -o json | \
  jq -r '.spec.nodePlacement.tolerations[]? | select(.key=="node-role.kubernetes.io/infra") | .key' 2>/dev/null || true)
if [ -n "$INGRESS_TOL" ]; then
  ok "IngressController already has infra toleration"
else
  INGRESS_SELECTOR=$(oc get ingresscontroller default -n openshift-ingress-operator -o json | \
    jq -r '.spec.nodePlacement.nodeSelector.matchLabels // {} | keys[]' 2>/dev/null | grep infra || true)
  if [ -n "$INGRESS_SELECTOR" ]; then
    warn "IngressController is pinned to infra but LACKS infra toleration."
    warn "Apply patches/ingresscontroller-tolerations-patch.yaml:"
    warn "  oc patch ingresscontroller default -n openshift-ingress-operator --type=merge --patch-file patches/ingresscontroller-tolerations-patch.yaml"
  else
    ok "IngressController not pinned to infra (no infra nodeSelector) — skip"
  fi
fi

# ---------------------------------------------------------------------------
header "STEP 6: Check ClusterLogging (if deployed)"
if oc get clusterlogging -A &>/dev/null 2>&1; then
  warn "ClusterLogging is deployed. Verify tolerations in ClusterLogging CR manually:"
  warn "  oc get clusterlogging -A -o yaml | grep -iA5 toleration"
else
  ok "ClusterLogging not deployed — skip"
fi

# ---------------------------------------------------------------------------
header "STEP 7: Post-patch Non-Tolerating Pod Audit"
echo "Pods STILL not tolerating ${TAINT_KEY} on infra nodes after patches:"
echo "(DaemonSets with operator: Exists are safe even if they don't appear here)"
echo
for n in $INFRA_NODES; do
  echo "----- Node: $n -----"
  oc get pods -A --field-selector "spec.nodeName=${n}" -o json | \
    jq -r --arg key "$TAINT_KEY" '
      .items[] |
      select(
        ((.spec.tolerations // []) | any(.key == $key or .operator == "Exists")) | not
      ) |
      "\(.metadata.namespace)/\(.metadata.name)  [phase=\(.status.phase)]"
    ' 2>/dev/null || echo "  (jq not available — review manually)"
  echo
done

# ---------------------------------------------------------------------------
header "STEP 8: Verify Ceph Still Healthy After Patches"
if [ -n "$TOOLS_POD" ]; then
  CEPH_STATUS_POST=$(oc -n "$ODF_NS" rsh "$TOOLS_POD" ceph status 2>/dev/null)
  echo "$CEPH_STATUS_POST"
  if echo "$CEPH_STATUS_POST" | grep -q "HEALTH_OK"; then
    ok "Ceph HEALTH_OK after toleration patches"
  else
    fail "Ceph degraded after patching — DO NOT PROCEED to tainting. Investigate immediately."
  fi
else
  warn "Cannot verify Ceph health — rook-ceph-tools not available"
fi

# ---------------------------------------------------------------------------
header "LABELS AND TOLERATIONS COMPLETE"
echo
echo "Review the non-tolerating pod list above."
echo "Resolve any unresolved critical pods before proceeding."
echo
echo "Recommended next step: scripts/05-apply-taint.sh"
