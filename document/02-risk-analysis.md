# 02 — Risk Analysis

## General Behavior: Taints on a Running Cluster

1. **`NoSchedule` does NOT evict running pods.** It only prevents *future* scheduling of non-tolerating pods. Existing pods are untouched until they restart.
2. **`NoExecute` DOES evict** currently-running non-tolerating pods. This is dangerous and not used here.
3. **`PreferNoSchedule`** is soft — the scheduler avoids the node but places pods there if no better option exists. It does not give a hard guarantee.

---

## ODF / Ceph Components (Highest Blast Radius)

The ODF risk is not immediate — it surfaces the **next time any ODF pod restarts** (rolling update, node drain, resource pressure, etc.) if tolerations are not in place.

| Component | Failure Mode if Untolerated | Tolerated by Default? | Action |
|---|---|---|---|
| **MON** (3x, Ceph quorum) | Lose 1 → degraded but functional. Lose 2 → **Ceph read-only or cluster down** | **No** — driven by `StorageCluster` placement | **VERIFY + PATCH** `StorageCluster` |
| **MDS** (CephFS metadata, active+standby) | Lose active + standby → **CephFS I/O stall** | No — same as MON | **VERIFY + PATCH** |
| **RGW** (S3/object, NooBaa backing) | S3 endpoints down → ObjectBucketClaims fail | No — same as MON | **VERIFY + PATCH** |
| **MGR** (Ceph manager) | Dashboard + metrics loss; prolonged absence degrades cluster | No | **VERIFY + PATCH** |
| **OSD** | OSDs pinned to disks via LocalVolume; `NoSchedule` won't move a running OSD, but **restart fails to reschedule** | No | **VERIFY + PATCH** |
| **CSI provisioner** (rbdplugin-provisioner, cephfsplugin-provisioner — Deployments) | New PVC provisioning/attachment fails | No | **VERIFY + PATCH** |
| **CSI node plugins** (DaemonSets) | Typically tolerate-all via `operator: Exists` — safe | Usually yes | **VERIFY** DaemonSet tolerations |

**ODF Mitigation:** Patch `StorageCluster.spec.placement.all.tolerations` BEFORE tainting (see `patches/storagecluster-tolerations-patch.yaml`). Rook reconciles all mon/mds/rgw/osd/mgr/CSI pods from this spec.

---

## OpenShift Platform Components

### Safe by Design (DaemonSets — tolerate all nodes)

These run on every node and carry broad tolerations by design. They are **not at risk.**

| Component | Namespace | Type | Notes |
|---|---|---|---|
| OVN-Kubernetes (`ovnkube-node`) | `openshift-ovn-kubernetes` | DaemonSet | Must run on all nodes including infra |
| DNS (`dns-default`) | `openshift-dns` | DaemonSet | Must run on all nodes |
| Machine Config Daemon | `openshift-machine-config-operator` | DaemonSet | Must run on all nodes |
| Node exporter | `openshift-monitoring` | DaemonSet | Runs everywhere |
| Multus | `openshift-multus` | DaemonSet | Network attachment |
| SR-IOV (if present) | `openshift-sriov-network-operator` | DaemonSet | Tolerate-all |

**Verify all of these once** with: `oc get ds -A -o json | jq -r '.items[] | select(.spec.template.spec.tolerations != null) | .metadata.namespace + "/" + .metadata.name'`

### Requires Verification (Deployments / StatefulSets pinned to infra)

| Component | Namespace | Risk | Toleration source | VERIFY |
|---|---|---|---|---|
| **Ingress Router** | `openshift-ingress` | `*.apps` F5 VIP down | `IngressController.spec.nodePlacement.tolerations` | `oc get ingresscontroller default -n openshift-ingress-operator -o yaml` |
| **Image Registry** | `openshift-image-registry` | Image pull/push failure | `configs.imageregistry/.../cluster spec.tolerations` | `oc get configs.imageregistry.operator.openshift.io cluster -o yaml` |
| **Prometheus** | `openshift-monitoring` | Monitoring blackout | `cluster-monitoring-config` CM | `oc get cm cluster-monitoring-config -n openshift-monitoring -o yaml` |
| **Alertmanager** | `openshift-monitoring` | No alerts firing | Same ConfigMap | Same |
| **Thanos Ruler / Querier** | `openshift-monitoring` | Metrics missing | Same ConfigMap | Same |
| **Logging** (if present) | `openshift-logging` | Log collection gap | `ClusterLogging` CR tolerations | `oc get clusterlogging -A -o yaml` |

### Safe — On Control Plane, Not Infra

These run on masters, not infra. A correctly-scoped infra taint does not touch them. **Verify none are accidentally on infra nodes** using `oc get pods -A -o wide` output.

- OAuth / Authentication
- Console
- Machine API
- etcd
- kube-apiserver / kube-controller-manager / kube-scheduler

---

## The #1 Outage Scenario

```
Admin applies taint → forgets ODF tolerations → all OK for hours/days →
ODF StorageCluster rolls out (upgrade, operator reconcile) →
mon/mds pod evicted → new pod unschedulable (untolerated taint) →
mon count drops below quorum → Ceph read-only → PVC I/O stalls across cluster
```

**Mitigation:** Patch `StorageCluster` tolerations BEFORE tainting. Gate on `ceph status = HEALTH_OK` at every step.

---

## Risk Summary Table

| Risk Level | Components | Mitigation |
|---|---|---|
| CRITICAL | ODF MON quorum, Ceph OSD restart | Patch StorageCluster; gate on HEALTH_OK |
| HIGH | Ingress router (`*.apps` VIP outage) | Patch IngressController nodePlacement |
| HIGH | ODF MDS (CephFS I/O stall) | Patch StorageCluster |
| MEDIUM | Image registry (pull/push failure) | Patch registry tolerations |
| MEDIUM | Prometheus/Alertmanager (monitoring blackout) | Patch cluster-monitoring-config |
| LOW | Logging (log gap) | Patch ClusterLogging CR |
| SAFE | All DaemonSet-based components | Verify tolerate-all, no action expected |
| N/A | Console, OAuth, etcd, Machine API | On control plane, not infra |
