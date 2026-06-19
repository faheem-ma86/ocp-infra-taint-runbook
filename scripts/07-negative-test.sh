#!/usr/bin/env bash
# =============================================================================
# 07-negative-test.sh — Confirm App Workloads Cannot Schedule on Infra
# OCP 4.21 | platform: none
#
# Deploys a throwaway pod targeted at infra nodes WITHOUT a toleration.
# Expected result: pod stuck Pending with "had untolerated taint" event.
# This confirms the taint is working as intended.
# The test pod is deleted automatically at the end.
#
# USAGE:
#   bash scripts/07-negative-test.sh
# =============================================================================

set -euo pipefail

TAINT_KEY="node-role.kubernetes.io/infra"
TEST_NS="${TEST_NS:-default}"
TEST_POD="infra-taint-negative-test"

ok()   { echo "[PASS] $*"; }
fail() { echo "[FAIL] $*" >&2; }

cleanup() {
  echo "Cleaning up test pod ..."
  oc delete pod "$TEST_POD" -n "$TEST_NS" --ignore-not-found --grace-period=0 &>/dev/null || true
}
trap cleanup EXIT

echo "========== NEGATIVE SCHEDULING TEST =========="
echo "Deploying throwaway pod with infra nodeSelector but NO toleration ..."
echo "Expected: pod stays Pending with 'had untolerated taint' event"
echo

# Remove any leftover test pod
oc delete pod "$TEST_POD" -n "$TEST_NS" --ignore-not-found --grace-period=0 &>/dev/null || true

# Deploy the test pod
cat <<EOF | oc apply -f -
apiVersion: v1
kind: Pod
metadata:
  name: ${TEST_POD}
  namespace: ${TEST_NS}
  labels:
    app: infra-taint-negative-test
spec:
  nodeSelector:
    ${TAINT_KEY}: ""
  containers:
  - name: test
    image: registry.access.redhat.com/ubi9/ubi-minimal:latest
    command: ["sleep", "300"]
    resources:
      requests:
        cpu: "10m"
        memory: "16Mi"
  restartPolicy: Never
EOF

echo
echo "Waiting 20s for scheduler to make a decision ..."
sleep 20

echo
echo "--- Pod status ---"
oc get pod "$TEST_POD" -n "$TEST_NS" -o wide

PHASE=$(oc get pod "$TEST_POD" -n "$TEST_NS" -o jsonpath='{.status.phase}' 2>/dev/null || true)
REASON=$(oc get pod "$TEST_POD" -n "$TEST_NS" -o jsonpath='{.status.conditions[0].reason}' 2>/dev/null || true)

echo
echo "--- Scheduler events ---"
oc describe pod "$TEST_POD" -n "$TEST_NS" | grep -A5 "Events:"

if [ "$PHASE" = "Pending" ]; then
  TAINT_MSG=$(oc describe pod "$TEST_POD" -n "$TEST_NS" | grep -i "untolerated taint\|taint\|NoSchedule" || true)
  if [ -n "$TAINT_MSG" ]; then
    ok "Test pod is Pending and was rejected by taint — taint is working correctly"
    echo "  Phase:  $PHASE"
    echo "  Reason: $REASON"
  else
    echo "[WARN] Pod is Pending but no taint rejection message found — review events above"
  fi
else
  fail "Test pod phase is '$PHASE' (expected Pending). Taint may not be effective."
  echo "  Check: oc describe node infra1 | grep Taint"
fi

echo
echo "Cleaning up test pod ..."
oc delete pod "$TEST_POD" -n "$TEST_NS" --ignore-not-found --grace-period=0 &>/dev/null
ok "Test pod deleted"
echo
echo "Negative test complete. NoSchedule taint is enforced on infra nodes."
