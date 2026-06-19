# OCP Infra Node Taint & Toleration Runbook

**Cluster:** OpenShift Container Platform 4.21 — `platform: none` (UPI/Agent-Based, bare-metal/vSphere)
**Scope:** infra1, infra2, infra3
**Goal:** Reserve infra nodes exclusively for OpenShift platform components and ODF storage workloads.
**Taint applied:** `node-role.kubernetes.io/infra=:NoSchedule`

---

## Folder Structure

```
ocp-infra-taint-runbook/
├── README.md                          ← This file (start here)
├── docs/
│   ├── 01-architecture-assessment.md  ← Design decisions and background
│   ├── 02-risk-analysis.md            ← Per-component risk breakdown
│   └── 09-change-window-checklist.md  ← Production change checklist + go/no-go
├── scripts/
│   ├── 03-discovery.sh                ← Precheck commands (run FIRST, read-only)
│   ├── 04-apply-labels-tolerations.sh ← Step 1 of change: labels + toleration patches
│   ├── 05-apply-taint.sh              ← Step 2 of change: taint application with gates
│   ├── 06-validation.sh               ← Post-change validation commands
│   ├── 07-negative-test.sh            ← Confirm apps cannot schedule on infra
│   └── 08-rollback.sh                 ← Full rollback procedure
└── patches/
    ├── storagecluster-tolerations-patch.yaml     ← ODF StorageCluster toleration patch
    ├── monitoring-config-patch.yaml              ← cluster-monitoring-config ConfigMap
    ├── registry-tolerations-patch.yaml           ← Image registry toleration patch
    └── ingresscontroller-tolerations-patch.yaml  ← Default IngressController patch
```

---

## Execution Order (critical — do not skip steps)

```
1. READ   docs/01-architecture-assessment.md
2. READ   docs/02-risk-analysis.md
3. RUN    scripts/03-discovery.sh          ← capture output as baseline
4. APPLY  patches/ manifests               ← tolerations BEFORE tainting
5. RUN    scripts/04-apply-labels-tolerations.sh
6. RUN    scripts/05-apply-taint.sh        ← taint is the LAST action
7. RUN    scripts/06-validation.sh
8. RUN    scripts/07-negative-test.sh
```

---

## Golden Rule

> **Tolerations FIRST, taint LAST.**
> Never apply the taint before every infra-resident component tolerates it.

---

## Rollback

```bash
bash scripts/08-rollback.sh
```

Rollback removes only the taint. Toleration patches added in Step 4 are left in place — they are additive and harmless.

---

## Key Contact / Change Ticket

- **Node names:** infra1, infra2, infra3
- **ODF namespace:** openshift-storage
- **Platform:** OCP 4.21, platform: none, F5 LB, internal ODF mode
- **Taint key:** `node-role.kubernetes.io/infra=:NoSchedule`
- **Label key:** `node-role.kubernetes.io/infra=""`
