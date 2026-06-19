#!/usr/bin/env bash
# =============================================================================
# 03-discovery.sh — Infra Node Taint Precheck / Discovery
# OCP 4.21 | platform: none | infra1, infra2, infra3
#
# PURPOSE: Read-only. Run BEFORE making any changes.
#          Capture all output and save as a baseline artifact.
#          Nothing in this script modifies the cluster.
#
# USAGE:
#   bash scripts/03-discovery.sh 2>&1 | tee discovery-baseline-$(date +%Y%m%d-%H%M).txt
# =============================================================================

set -euo pipefail

INFRA_NODES="${INFRA_NODES:-infra1 infra2 infra3}"
ODF_NS="${ODF_NS:-openshift-storage}"
TAINT_KEY="node-role.kubernetes.io/infra"

header() { echo; echo "========== $* =========="; echo; }

# ---------------------------------------------------------------------------
header "CLUSTER VERSION + UPGRADE STATUS"
oc get clusterversion
echo
oc adm upgrade || true

# ---------------------------------------------------------------------------
header "CLUSTER OPERATORS (all must be Available=True, Degraded=False, Progressing=False)"
oc get clusteroperators

# ---------------------------------------------------------------------------
header "MACHINE CONFIG POOLS"
oc get mcp

# ---------------------------------------------------------------------------
header "MACHINE API (expected empty on platform: none)"
oc get machinesets -A 2>/dev/null || echo "No machinesets found (expected on platform: none)"
oc get machines -A 2>/dev/null || echo "No machines found (expected on platform: none)"

# ---------------------------------------------------------------------------
header "NODES — ROLES, STATUS, LABELS"
oc get nodes -o wide --show-labels

# ---------------------------------------------------------------------------
header "NODES — CURRENT TAINTS ON INFRA NODES"
for n in $INFRA_NODES; do
  echo "----- $n -----"
  oc describe node "$n" | sed -n '/^Taints:/,/^Unschedulable:/p'
done

# ---------------------------------------------------------------------------
header "INFRA LABEL CHECK (are infra nodes already labeled?)"
oc get nodes -l "${TAINT_KEY}=" -o name 2>/dev/null || \
  echo "No nodes labeled ${TAINT_KEY}= (will be added in apply step)"

# ---------------------------------------------------------------------------
header "CURRENT PODS ON INFRA NODES"
for n in $INFRA_NODES; do
  echo "----- Pods on $n -----"
  oc get pods -A -o wide --field-selector "spec.nodeName=${n}"
  echo
done

# ---------------------------------------------------------------------------
header "NON-TOLERATING PODS ON INFRA NODES (AT RISK on next restart)"
echo "Pods that do NOT tolerate ${TAINT_KEY} — must fix before tainting:"
for n in $INFRA_NODES; do
  echo "----- Node: $n -----"
  oc get pods -A --field-selector "spec.nodeName=${n}" -o json | \
    jq -r --arg key "$TAINT_KEY" '
      .items[] |
      select(
        ((.spec.tolerations // []) | any(.key == $key or .operator == "Exists")) | not
      ) |
      "\(.metadata.namespace)/\(.metadata.name)  [phase=\(.status.phase)]"
    ' 2>/dev/null || echo "  (jq not available — review pod list manually)"
  echo
done

# ---------------------------------------------------------------------------
header "ODF / CEPH — CSV AND OPERATOR STATUS"
oc get csv -n "${ODF_NS}"

# ---------------------------------------------------------------------------
header "ODF — STORAGECLUSTER (inspect spec.placement and tolerations)"
oc get storagecluster -n "${ODF_NS}" -o yaml

# ---------------------------------------------------------------------------
header "ODF — CEPHCLUSTER PLACEMENT AND TOLERATIONS"
oc get cephcluster -n "${ODF_NS}" -o yaml | grep -iA10 -E "placement|toleration" || \
  echo "No placement/toleration block found in CephCluster"

# ---------------------------------------------------------------------------
header "ODF — CEPH CLUSTER STATUS (requires rook-ceph-tools pod)"
TOOLS_POD=$(oc -n "${ODF_NS}" get pod -l app=rook-ceph-tools -o name 2>/dev/null | head -1)
if [ -n "$TOOLS_POD" ]; then
  oc -n "${ODF_NS}" rsh "$TOOLS_POD" ceph status
  echo
  oc -n "${ODF_NS}" rsh "$TOOLS_POD" ceph osd tree
  echo
  oc -n "${ODF_NS}" rsh "$TOOLS_POD" ceph df
else
  echo "WARN: rook-ceph-tools pod not found. Deploy it if needed:"
  echo "  oc -n openshift-storage apply -f https://raw.githubusercontent.com/rook/rook/master/deploy/examples/toolbox.yaml"
fi

# ---------------------------------------------------------------------------
header "ODF — ALL PODS PLACEMENT"
oc get pods -n "${ODF_NS}" -o wide

# ---------------------------------------------------------------------------
header "INGRESS CONTROLLER — NODE PLACEMENT AND TOLERATIONS"
oc get ingresscontroller default -n openshift-ingress-operator -o yaml | \
  grep -iA15 nodePlacement || echo "No nodePlacement section found in IngressController"
echo
oc get pods -n openshift-ingress -o wide

# ---------------------------------------------------------------------------
header "IMAGE REGISTRY — NODE SELECTOR AND TOLERATIONS"
oc get configs.imageregistry.operator.openshift.io cluster -o yaml | \
  grep -iA10 -E "nodeSelector|toleration" || echo "No nodeSelector/tolerations in registry config"
echo
oc get pods -n openshift-image-registry -o wide

# ---------------------------------------------------------------------------
header "MONITORING — CLUSTER MONITORING CONFIG"
oc get cm cluster-monitoring-config -n openshift-monitoring -o yaml 2>/dev/null || \
  echo "cluster-monitoring-config ConfigMap not found (monitoring using defaults)"
echo
oc get pods -n openshift-monitoring -o wide

# ---------------------------------------------------------------------------
header "LOGGING (if deployed)"
oc get clusterlogging -A -o yaml 2>/dev/null || echo "ClusterLogging not deployed"
oc get pods -n openshift-logging -o wide 2>/dev/null || echo "(openshift-logging namespace not found)"

# ---------------------------------------------------------------------------
header "PODS THAT ALREADY TOLERATE THE INFRA TAINT (should tolerate after patching)"
oc get pods -A -o json | jq -r --arg key "$TAINT_KEY" '
  .items[] |
  select((.spec.tolerations // []) | any(.key == $key or .operator == "Exists")) |
  "\(.metadata.namespace)/\(.metadata.name)"
' 2>/dev/null | sort -u || echo "(jq not available)"

# ---------------------------------------------------------------------------
header "DAEMONSETS — TOLERATION SUMMARY (should tolerate all nodes)"
oc get ds -A -o json | jq -r '
  .items[] |
  "\(.metadata.namespace)/\(.metadata.name): tolerations=\((.spec.template.spec.tolerations // []) | length)"
' 2>/dev/null | sort || echo "(jq not available)"

# ---------------------------------------------------------------------------
header "ALL DEPLOYMENTS — NODE SELECTORS AND TOLERATIONS (infra-related)"
oc get deploy -A -o json | jq -r '
  .items[] |
  select(
    (.spec.template.spec.nodeSelector != null and (.spec.template.spec.nodeSelector | to_entries[] | .key | test("infra"))) or
    ((.spec.template.spec.tolerations // []) | any(.key | test("infra")))
  ) |
  "\(.metadata.namespace)/\(.metadata.name)"
' 2>/dev/null | sort || echo "(jq not available — review deployments manually)"

# ---------------------------------------------------------------------------
header "DISCOVERY COMPLETE"
echo "Review the output above before proceeding."
echo "Gate: non-tolerating pods list must be resolved before running 05-apply-taint.sh"
echo
echo "Recommended next step: apply tolerations — scripts/04-apply-labels-tolerations.sh"
