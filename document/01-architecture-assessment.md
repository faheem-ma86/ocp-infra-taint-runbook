# 01 — Architecture Assessment

## Environment

| Item | Value |
|---|---|
| OCP Version | 4.21 |
| Platform | `platform: none` (UPI / Agent-Based) |
| Load Balancer | F5 (2 VIPs: API + `*.apps`) |
| Storage | Red Hat ODF internal mode |
| Infra nodes | infra1, infra2, infra3 |
| Machine API | Not present (expected on `platform: none`) |

---

## What `platform: none` means for this task

On IPI clusters, MachineSets carry taints and labels — the Machine API re-applies them at node provisioning. **On `platform: none`, there are no MachineSets.** Taints and labels applied here are:

- Durable across normal node reboots (node object persists).
- **NOT** automatically re-applied if a node object is deleted and re-registered.
- Therefore: document the taint in your operational node-rebuild runbook as a manual post-provisioning step.

Verify this before proceeding:

```bash
oc get machinesets -A   # expect: No resources found
oc get machines -A      # expect: No resources found
```

---

## The Two Independent Axes of Infra Scheduling

These are frequently conflated — keep them separate:

| Axis | Mechanism | Effect |
|---|---|---|
| **Attraction** — pull platform workloads *onto* infra | `nodeSelector` + label `node-role.kubernetes.io/infra=""` | Platform components target infra nodes |
| **Repulsion** — keep everything else *off* infra | Taint `node-role.kubernetes.io/infra=:NoSchedule` | Only pods with matching toleration may schedule |

**You need both.** A taint alone keeps apps off but doesn't pull platform components on. A label alone pulls platform components on but doesn't keep apps off. Your objective ("only platform + ODF, nothing else") requires label + taint + verified tolerations on every component pinned to infra.

---

## Taint Key Decision: `node-role.kubernetes.io/infra` vs `infra=reserved`

| Criterion | `node-role.kubernetes.io/infra=:NoSchedule` | `infra=reserved:NoSchedule` |
|---|---|---|
| Recognized by built-in OpenShift operator tolerations | **Yes** | No |
| Recognized by ODF/Rook infra auto-placement | **Yes** (label-driven, verify ODF version) | No |
| Red Hat documented/supported pattern | **Yes** | No |
| Manual toleration edits required | Minimal (mostly already present) | **Extensive** (every component) |
| Risk of missing a component | Low | **High** |

**Decision: use `node-role.kubernetes.io/infra=:NoSchedule`.** The custom `infra=reserved` taint is rejected — it buys nothing and multiplies outage risk because no operator tolerates it by default.

---

## Taint Effect Decision: NoSchedule vs NoExecute vs PreferNoSchedule

| Effect | New non-tolerating pods | Running non-tolerating pods | Guarantee | Use here? |
|---|---|---|---|---|
| `PreferNoSchedule` | Avoided if possible, else allowed | Untouched | Soft (no guarantee) | Optional pre-observation only |
| **`NoSchedule`** | **Blocked** | **Untouched** | Hard | **YES — final state** |
| `NoExecute` | Blocked | **Evicted immediately** | Hard + eviction | **NO** (unless deliberately flushing misplaced pods after verified safe) |

**Use `NoSchedule`.** It satisfies "must be prevented" without evicting running pods. `NoExecute` is dangerous and unnecessary here.

---

## Label: Apply Alongside the Taint

```bash
# Confirm or apply:
oc label node infra1 infra2 infra3 node-role.kubernetes.io/infra="" --overwrite
```

Benefits:
- Drives ODF/Rook auto-placement (in current ODF, when nodes carry infra label, ODF adds toleration awareness).
- Is the `nodeSelector` target for monitoring, registry, and router when pinned to infra.
- Makes the taint key semantically consistent.

**Note on the `worker` role:** Dedicated infra nodes typically keep the `worker` role label unless you have intentionally removed it for subscription/licensing reasons. Do not change node roles in this change window.

---

## Taint Durability on `platform: none`

| Scenario | Taint survives? |
|---|---|
| Node reboot | **Yes** — node object persists |
| `kubelet` restart | **Yes** |
| Node object deleted + re-registered (rare) | **No** — must re-apply manually |
| MachineSet reconcile | N/A — no MachineSets |

**Action:** Add infra taint application to your node build/rebuild runbook as a required post-step.
