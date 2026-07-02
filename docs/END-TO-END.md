# Azure Local 2-node switchless deployer — end-to-end guide

Stands up a **2-node switchless Azure Local (Azure Stack HCI 24H2)** cluster on Dell PowerEdge R640s — from a
cold server's **iDRAC** to a running **AKS-Arc** cluster with **GPU** — and is built to repeat across **several
clusters**. Two ways to run it:

- **Script-easy** — fill a config, run `./deploy.sh`. Each stage is idempotent and resumable (`--from N`, `--only N`).
- **Agent-assisted** — an AI agent drives the same stages and, on any symptom, invokes the matching
  `recover/recover.sh` helper (see the [failure-mode matrix](FAILURE-MODES.md)). This is how the pipeline self-heals
  the 40+ known failure modes instead of stalling.

---

## 1. Intake — get a config three ways (`./intake.sh`)

```
scan-existing <cluster> <rg>   discover settings from a RUNNING Azure Local cluster (clone its deploymentSettings)
scan-rebuild  <cluster> <rg>   scan an existing cluster, then REBUILD it from the discovered settings
new <name>                     greenfield: copy config.example.env -> config.<name>.env and fill it in
```

`scan-*` reads the cluster's `Microsoft.AzureStackHCI/.../deploymentSettings` over **raw ARM** (works on any `az`
version) and derives `config.<name>.env` + `deploy/<name>-deployment-settings.json`. iDRAC IPs and secrets aren't in
deploymentSettings — they're emitted as `TODO` for the operator/inventory to fill. `config.env` is **gitignored**;
secrets (`IDRAC_PASS`, `OS_ADMIN_PASS`, SP secret) are supplied via env at runtime, never committed.

---

## 2. The pipeline (step by step)

```mermaid
flowchart TD
  I[intake.sh: scan-existing / scan-rebuild / new] --> C[config.env + deploy/<name>-deployment-settings.json]
  C --> S0[00 azure-prep: RPs + RG + witness SA + Arc SP/roles]
  S0 --> S10[10 preflight + BIOS/UEFI/TPM + HBA + FW matrix + iDRAC time]
  S10 --> S18[18 build-isos: gen autounattend + combined UDF ISO per node]
  S18 --> S20[20 idrac-bootstrap: range HTTP serve + Dell VCD-DVD one-time boot + power]
  S20 --> S25[25 eject-after-copy: eject when install.wim quiet + force-restart to disk]
  S25 --> S30[30 os-wait: static mgmt IP on the Broadcom LAN NIC + WinRM]
  S30 --> S35[35 drivers: vendor NIC + chipset via Azure Arc Run Command from a same-hw ref node]
  S35 --> S40[40 arc-register: Invoke-AzStackHciArcInitialization, SP ARM token]
  S40 --> S50[50 cluster-deploy: raw-ARM PUT deploymentSettings -> Validate -> Deploy ~2-3h]
  S50 --> S60[60 aks: AKS-Arc cluster + relocate/DDA the T4 GPUs]
  S60 --> DONE([cluster live, hosting the AKS workload])

  S10 -. fail .-> R{{recover/recover.sh + preflight}}
  S20 -. gotcha #11 .-> R
  S25 -. premature eject .-> R
  S30 -. wrong NIC / no IP .-> R
  S35 -. driver brick .-> R
  S40 -. token/ext/stale-obj .-> R
  S50 -. AD/DNS/KV/S2D/RDMA .-> R
  S60 -. GPU/DDA/capacity .-> R
  R -. resolved, resume .-> S0
```

## 3. Stage reference — design (why) + practical (command)

| Stage | Design rationale (the *why*) | Practical |
|------|------------------------------|-----------|
| **00 azure-prep** | One idempotent place for cloud prereqs so re-runs are safe; least-priv Arc SP. | `./stages/00-azure-prep.sh` (sets `ARC_SP_*` into config.env) |
| **10 preflight** | Catch hardware/firmware blockers *before* wiping: Azure Local 24H2 needs UEFI+SecureBoot+TPM2.0, disks raw to S2D (HBA, not RAID), firmware at the support matrix, iDRAC time sane. | `./stages/10-preflight.sh`; `recover.sh ensure-uefi-secureboot-tpm`, `ensure-hba-passthrough`, `check-fw-matrix` |
| **15 firmware** | NIC/chipset/BIOS firmware to the matrix (RDMA/S2D); verify jobs *land* + match across nodes (don't fire-and-forget). | `./stages/15-firmware-baseline.sh` |
| **18 build-isos** | One **combined** ISO per node (OS + that node's autounattend) sidesteps the iDRAC single-URI-media limit; **UDF** (install.wim > 4 GB); native IMAPI2. Autounattend picks the mgmt NIC **by vendor description** + sets static IP deterministically. | `./stages/18-build-isos.sh` |
| **20 idrac-bootstrap** | Dell needs the OEM **`VCD-DVD`** one-time boot (generic Redfish "Cd" doesn't select virtual media); range-capable HTTP server (iDRAC needs 206). | `ACK_WIPE=yes ./stages/20-idrac-bootstrap.sh` |
| **25 eject-after-copy** | After install.wim applies, the node reboots; if the media is still attached it re-boots the installer and stalls (gotcha #11). Eject when reads go quiet **+ force-restart** so it lands on disk. Server state must be fresh (stale byte counters cause premature eject). | runs in `deploy.sh`; `recover.sh unstick <idrac>` |
| **30 os-wait** | Success = WinRM reachable at the static mgmt IP. The IP is set on the **Broadcom LAN NIC by description** (not highest-speed → would hit a storage NIC; not DHCP → fails per-node). | `./stages/30-os-wait.sh`; `recover.sh set-static <cur> <new>` |
| **35 drivers** | Vendor NIC + chipset drivers are **mandatory** (in-box are 2015/2016). Inject via **Azure Arc Run Command (SYSTEM)** from a same-hardware reference node — *not* WinRM, because the NIC driver reload drops WinRM mid-install and bricks the node. | `REFERENCE_NODE=... ./stages/35-drivers.sh` |
| **40 arc-register** | Az.StackHCI 3.0 onboards with an **ARM token + AccountID** (mint from the SP via client-credentials); the 4 AzureEdge* extensions are a separate install. | `./stages/40-arc-register.sh`; `recover.sh arc-clean` |
| **50 cluster-deploy** | The `az stack-hci` ext is too old → drive **raw ARM**: PUT the cluster shell, then `deploymentSettings` in `Validate` then `Deploy` mode. Secrets resolve from Key Vault; OU/DNS/NTP/witness/S2D/RDMA must be right first. | `./stages/50-cluster-deploy.sh`; `recover.sh check-ad-ou`, `check-kv-secrets`, `check-s2d-disks` |
| **60 aks** | AKS-Arc on the custom location; relocate the T4s + DDA passthrough with the host mitigation driver staged. | `./stages/60-aks.sh`; `recover.sh check-gpu-passthrough` |

## 4. Recovery (self-healing)

- **`recover/recover.sh <cmd>`** — resolution helpers for scenarios hit in the field (`diagnose`, `unstick`,
  `cold-cycle`, `find-mac`, `set-static`, `iso-server`, `arc-clean`, `kv-grant`, `drivers`).
- **[FAILURE-MODES.md](FAILURE-MODES.md)** — the full **42-scenario** matrix (symptom → proactive detection →
  resolution → helper). This is the agent's playbook: it maps each symptom to the command to invoke.

## 5. Prerequisites

- Deployer host on the **iDRAC mgmt subnet** with `node` + `az` + `wrangler`(n/a) + `kubectl`; serves the ISO over HTTP.
- Azure Local **OS ISO** mounted (generic Azure portal ISO for non-AX hardware), and a **same-hardware reference node**
  (Arc-connected) to pull vendor drivers from.
- AD **OU pre-created** + an **LCM deployment user** with rights on it; outbound 443 from the nodes to Azure.
- Secrets at runtime: `IDRAC_PASS`, `OS_ADMIN_PASS`, and the Arc SP (created by stage 00).

## 6. Hard-won lessons (the little things that bite)

1. Dell **`VCD-DVD`** one-time boot, not generic "Cd". 2. **Combined ISO** (single URI media) + **UDF**.
3. **Eject-after-copy + force-restart** or you re-boot the installer (gotcha #11). 4. Fresh ISO-server byte counters
or you eject early. 5. Pick the mgmt NIC **by vendor description**, set static post-boot — never trust highest-speed or
DHCP on multi-NIC nodes. 6. **No AutoLogon re-run** of SetupComplete (it removes/re-adds the IP and destabilizes it).
7. Inject drivers via **Arc Run Command**, not WinRM (NIC reload drops WinRM → brick). 8. **Delete the stale Arc
object** before re-onboarding a re-imaged node. 9. Az.StackHCI 3.0 = **ArmAccessToken/AccountID**. 10. Drive the
cluster deploy via **raw ARM** (`az rest`), not the old stack-hci ext. 11. Key Vault: **access-policy mode** or secret
set is Forbidden. 12. `MSYS_NO_PATHCONV=1` for `az` scope paths on Git Bash.
13. **NIC firmware must match the NIC driver family.** A too-old NIC firmware makes Windows *not see the
NIC at all* (the newer in-box/vendor driver won't bind) — it looks like a dead/mis-cabled port but
iDRAC shows the link Up. Diff firmware across nodes with `recover/recover.sh fw-compare <idracA> <idracB>`
*before* chasing cabling. Conversely, don't flash a NIC to the newest firmware on a running node without
staging the matching newer driver, or you lose the NIC OS-side. (Field incident: Broadcom NDC 20.08 vs
22.31 — 6 "dead network" re-images that were actually one firmware gap.) 14. **Flash firmware
out-of-band via Redfish `SimpleUpdate`** (a Dell DUP served over HTTP; iDRAC LC applies on reboot, no OS
needed) — the Dell *online master catalog* via `InstallFromRepository` routinely fails with an opaque
"internal error" (catalog too big for the iDRAC). The catalog `.gz` decodes to **UTF-16** — convert to
UTF-8 before parsing. `lib/fw-plan.js` scopes the catalog to devices *actually present* (matched by PCI
identity), so you flash ~12 real DUPs, not 571. Stage 15 wires all of this together.
15. **Azure Arc / Azure Local is eventually-consistent — wait 20-30 min before declaring failure.** Arc
extension install, the node Lifecycle Manager's registration with the cluster, and deploymentSettings
validation all propagate slowly. A node's extensions can read `[]` to the cluster validator for many minutes
*after* they show `Succeeded` in ARM and `ENABLED` on the node. An instant precheck failure is often
not-yet-converged, not a hard failure — `deploy-autopilot.sh` bakes patience waits into the arc/validate
heals. Don't re-image a node over a sync lag. 16. **A fresh OS install can't see the mgmt NIC until its
vendor driver is installed** — the in-box driver may not bind to the current NIC firmware, so the node comes
up with the Broadcom port LinkUp (in iDRAC) but no OS network. Ship the vendor drivers: `recover.sh
ref-drivers <working-node>` (export + build drivers.iso) → `recover.sh stage-drivers <idrac>` (mount via
vmedia) → `pnputil /add-driver D:\*.inf /subdirs /install` at console or via Arc Run Command. Bake drivers
into the install media so future nodes self-serve. 17. **A node whose HCI bootstrap got corrupted mid-onboard
(half-onboarded while its network was dead) will silently SKIP ArcConfiguration on every re-run** — the
bootstrap reports "succeeded" but never registers/installs extensions, and it survives reboots. Don't keep
re-running `Invoke-AzStackHciArcInitialization`; **re-image the node** (firmware persists on the hardware) for
a pristine bootstrap, then onboard clean. `recover.sh arc-onboard` prints this guidance when it detects the skip.
18. **Mandatory Arc extension versions are a MOVING TARGET — discover them, don't hardcode.** The cluster
Validate requires an EXACT version match per mandatory extension (LcmController, DeviceManagementExtension,
TelemetryAndDiagnostics, EdgeRemoteSupport), and Microsoft publishes new ones ~weekly/monthly. Hardcoding or
cloning a reference node DRIFTS (the validator says "installed version X is not equal to required version Y").
The validator itself names the required version in its error — so `recover.sh ext-sync` (lib/ext-version-sync.sh)
fires Validate, parses the required version per extension, and pins exactly that (`enableAutomaticUpgrade=false`
so it can't overshoot to "latest"), looping until they match. Re-pinning the DeviceManagement extension also
refreshes the **EdgeDevice** resource the validator reads (the "create EdgeDevice resource(s) again" hint).
19. **A churned/re-used Arc resource NAME gets poisoned in the RP — re-onboard under a fresh name.** After
repeated delete/recreate/re-image cycles on a node, the AzureStackHCI RP can keep reporting that node's
extensions as `[]` even when ARM + the node both show them installed and identical to a working node. A clean
re-image does NOT clear it (it's RP-side, keyed to the name). The fix that works: `azcmagent disconnect` +
re-onboard under a **new computer/resource name** (e.g. app01 → app01a) for a clean RP identity, then update
deploymentSettings `physicalNodes` + `arcNodeResourceIds` to the new name.
20. **Assign the deployment's RBAC + Key Vault permissions, or Validate fails late downloading settings.**
Onboarding the nodes is not enough — the deployment also needs RBAC roles assigned (MS doc:
deployment-arc-register-server-permissions). Symptom if missing: Validate gets past extensions then fails
"Failed to Execute RP Command ... Failed to download deployment settings file using edge Arm client". The
edge Arm client runs on the NODES under their system-assigned managed identities, so assign to the Arc SP
AND each node MI AND the deploying user: **Azure Stack HCI Administrator** + **Reader** (subscription),
**Storage Account Contributor** + **Key Vault Contributor** (resource group), and Key Vault DATA access —
**Key Vault Secrets User**/**Secrets Officer**/**Data Access Administrator** if the KV is RBAC-mode, or a
**secret get/list access policy** if the KV is access-policy mode. `recover.sh deploy-perms`
(lib/assign-deploy-permissions.sh) does all of this; it's the autopilot's `perms` phase (runs before
validate). Allow ~3-5 min for RBAC propagation before validating.
