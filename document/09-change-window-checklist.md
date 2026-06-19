# 09 — Production Change Window Checklist

**Change:** Apply `node-role.kubernetes.io/infra=:NoSchedule` taint to infra1, infra2, infra3
**Cluster:** OCP 4.21, platform: none
**Nodes:** infra1, infra2, infra3

---

## Pre-Window (Complete Before Maintenance Window Opens)

### Change Management
- [ ] Change ticket created and approved
- [ ] Rollback procedure (`scripts/08-rollback.sh`) reviewed and attached to ticket
- [ ] Maintenance window scheduled with stakeholders notified
- [ ] On-call engineer available for the duration

### Cluster Baseline
- [ ] `oc adm upgrade` — cluster NOT mid-upgrade
- [ ] `oc get clusteroperators` — ALL `Available=True, Progressing=False, Degraded=False`
- [ ] `oc get mcp` — ALL `UPDATED=True, UPDATING=False, DEGRADED=False`
- [ ] `oc get nodes` — all nodes `Ready`, none `NotReady` or `SchedulingDisabled`
- [ ] No ongoing node drains or maintenance activities

### ODF/Ceph Baseline
- [ ] `ceph status` = `HEALTH_OK` (via tools pod — see `scripts/03-discovery.sh`)
- [ ] 3 MONs in quorum
- [ ] All OSDs up and in
- [ ] No recovery, backfill, or rebalancing in progress
- [ ] MDS active+standby both running
- [ ] `oc get cephcluster -n openshift-storage` → phase `Ready`

### Discovery Completed
- [ ] `scripts/03-discovery.sh` output captured and saved as baseline artifact
- [ ] "NON-tolerating pods on infra" audit list reviewed
- [ ] Every critical Deployment/StatefulSet on infra identified with a toleration plan

### Backup
- [ ] etcd backup taken (standard pre-change requirement for any prod cluster change)
  ```bash
  # On a control plane node:
  /usr/local/bin/cluster-backup.sh /home/core/assets/backup
  ```

---

## In-Window Execution (Follow in Order)

### Phase 1 — Apply Labels and Tolerations (BEFORE taint)
- [ ] `scripts/04-apply-labels-tolerations.sh` — confirms infra label on all 3 nodes
- [ ] `patches/storagecluster-tolerations-patch.yaml` applied
- [ ] `patches/monitoring-config-patch.yaml` applied (if monitoring pinned to infra)
- [ ] `patches/registry-tolerations-patch.yaml` applied (if registry on infra)
- [ ] `patches/ingresscontroller-tolerations-patch.yaml` applied (if router on infra)
- [ ] ClusterLogging CR patched (if logging deployed on infra)
- [ ] Waited for ODF/Rook reconcile to complete; `ceph status = HEALTH_OK` confirmed
- [ ] **Non-tolerating pod audit re-run** — list clear of critical pods

### Phase 2 — Apply Taint
- [ ] `scripts/05-apply-taint.sh` — all gates pass (ClusterOperators, Ceph)
- [ ] Taint confirmed on all 3 nodes: `oc describe node infra1 | grep Taint`
- [ ] No ClusterOperator immediately degraded

### Phase 3 — Validation
- [ ] `scripts/06-validation.sh` — all checks green
- [ ] `scripts/07-negative-test.sh` — throwaway pod correctly blocked (Pending + untolerated taint)
- [ ] ODF still `HEALTH_OK`, all pods Running
- [ ] No unexpected Evicted events: `oc get events -A --field-selector reason=Evicted`
- [ ] No unexpected Pending pods: `oc get pods -A --field-selector status.phase=Pending -o wide`
- [ ] `*.apps` ingress reachable via F5 VIP
- [ ] Image registry functional (test pull/push if possible)
- [ ] Monitoring dashboards live

---

## Post-Window

- [ ] Change ticket closed with outcome documented
- [ ] Baseline output and post-change output archived
- [ ] Node rebuild runbook updated: "After registering an infra node, re-apply taint and label" (required on `platform: none`)
- [ ] Monitoring alert confirmed for any future `NoSchedule` / `Pending` regressions

---

## Go / No-Go Decision Criteria

### GO — proceed only if ALL true:
- Cluster NOT mid-upgrade
- All ClusterOperators `Available=True, Degraded=False, Progressing=False`
- All MCPs `UPDATED=True, DEGRADED=False`
- `ceph status = HEALTH_OK`, 3 mons in quorum, all OSDs up/in, no recovery in progress
- StorageCluster `spec.placement` includes infra taint toleration (VERIFIED in CR, not assumed)
- All infra-pinned Deployments/StatefulSets (monitoring, registry, ingress, logging) have verified toleration patches applied
- Non-tolerating pod audit shows no unresolved critical workloads
- etcd backup taken
- On-call available

### NO-GO — STOP if ANY true:
- Ceph NOT `HEALTH_OK` or rebalancing/recovery in progress
- Any ClusterOperator degraded
- Cluster mid-upgrade or MCPs not updated
- StorageCluster tolerations NOT yet confirmed in the CR
- Non-tolerating pod audit has unresolved critical Deployments
- Any node `NotReady`
- You intend to use `NoExecute` or `infra=reserved` taint — see docs/01-architecture-assessment.md
