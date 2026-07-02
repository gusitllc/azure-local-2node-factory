# RUNBOOK — new 2-node switchless Azure Local cluster

End-to-end procedure. Steps 1–4 are physical/manual; 5–8 are scripted (`build/new-2node-cluster.sh`).

## 0. Pre-flight (gate — do not skip)

- [ ] Both nodes inventoried and **healthy** (`./discover/inventory.sh`; iDRAC HealthRollup = OK).
- [ ] Nodes **homogeneous** (same model/CPU/firmware class) — Azure Local wants matching hardware.
- [ ] **No critical data** on either node — forming the cluster **wipes** them. Snapshot/confirm first.
- [ ] A reachable **witness** chosen (cloud storage account, or SMB file share).

## 1–4. Physical / OS (manual)

1. Rack both nodes; connect management (iDRAC) + a routable host NIC.
2. **Cross-cable the storage NICs** node-to-node — two cables on the storage NIC pair (e.g.
   `NIC.Slot.2-1-1` ↔ `NIC.Slot.2-1-1`, `-2-1` ↔ `-2-1`). Confirm both links are up.
3. Image both nodes with the **Azure Local OS** (USB/PXE), set host name + a static host IP.
4. Register both nodes with Azure Arc (the Azure Local deployment wizard / `Install-Module Az.StackHCI`
   + `Register-AzStackHCI`). Confirm both appear `Connected`.

## 5–7. Form the cluster (az, switchless)

5. Create the Azure Local deployment settings with a **storageless/switchless network intent**
   (storage NICs in a dedicated intent, no switch). Fill from your spec.
6. **Validate** the deployment (the Azure Local validator catches cabling/firmware/identity issues).
7. **Deploy** the cluster; set the witness (`cloud` → storage account, or `fileshare`). Confirm the
   2-node cluster is `Succeeded` and storage (S2D) is healthy.

## 8. AKS-Arc workload cluster

8. `build/new-2node-cluster.sh` runs `az aksarc create` on the new custom location. Then
   `get-credentials --admin` and `kubectl get nodes`.

## Gotcha catalog (learned the hard way — bake these in)

- **`ScalingUp` timeout** on worker create = the **host is full**. Free capacity or pick a smaller VM size.
- **`ResourceNotFound` right after a delete** = ARM eventual consistency; **retry the submit**.
- **ACR pull fails** → the registry must be **`--admin-enabled`** and the pull secret present.
- **Pods `CreateContainerConfigError` on runAsNonRoot** → use a **numeric `runAsUser`** (e.g. 1000), not a name.
- **Never `:latest`** → **pin the image tag**; an unpinned tag silently drifts.
- **Polling cluster state** → read **`.properties.provisioningState`**, not the top-level field.
- **Stale custom location / dead arc bridge** → an ARM record can say `Succeeded` while the host is
  offline. Verify with `az stack-hci cluster list` (live `connectivityStatus`) before trusting it.
- **2-node quorum** → a 2-node cluster **must** have a witness; without it a single node failure
  takes the cluster down.

## Validate done

- [ ] `az stack-hci cluster show` → `provisioningState=Succeeded`, both nodes `Connected`.
- [ ] Storage healthy, witness configured.
- [ ] (if AKS-Arc) `kubectl get nodes` → Ready; a smoke workload schedules.
