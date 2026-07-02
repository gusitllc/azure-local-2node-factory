# iDRAC → Day-2 — lifecycle coverage & gaps

A frank map of the full Azure Local lifecycle: what the deployer **covers today**, and **what's still missing**
for a turnkey "bare iDRAC → running day-2 services" offering. ✅ done · 🟡 partial · ❌ gap.

## Stage 0 — bare hardware / iDRAC
| Step | State | Notes |
|---|---|---|
| iDRAC reachable + creds | ✅ | assumed reachable; preflight checks it |
| iDRAC network/NTP config (brand-new box) | ❌ | no step to SET the iDRAC IP/DNS/NTP on a factory server (assumes it's addressed) |
| BIOS → Azure Local baseline (UEFI, SecureBoot, TPM2.0, power=Perf, HT, VT-d, SR-IOV) | 🟡 | preflight **checks** UEFI/SecureBoot/TPM; does **not SET/enforce** them → need a `bios-baseline` step (Redfish PATCH + config job) |
| Firmware to support matrix (BIOS/iDRAC/NIC/HBA/disks) | ✅ | `fw-compare` / `fw-plan` / `fw-flash-nic` / `fw-update-all`, stage 15 |

## Stage 1 — OS install
| Step | State | Notes |
|---|---|---|
| Combined bootable ISO (OS + per-node autounattend + baked vendor drivers) | ✅ | stage 18 + `make-data-iso` + `-DriversDir` |
| VCD-DVD boot, eject-after-copy | ✅ | stages 20/25 |
| Self-healing node-prep (drivers→mgmt IP→DHCP/IPv6 off→time→WinRM, boot-task retry) | ✅ | gen-autounattend node-prep — validated hands-off |

## Stage 2 — pre-Azure prerequisites
| Step | State | Notes |
|---|---|---|
| Register RPs, create RG | ✅ | stage 00 |
| **Active Directory OU + LCM user + delegation** (MS "Prepare AD") | ❌ | deployer **assumes** the OU + `lcmuserusa` exist. Need an `ad-prep` step (run `AsHciADArtifactsPreCreationTool` / create OU + LCM user + delegate) |
| **DNS** — cluster A records / reverse | ❌ | assumed; not created |
| **Cloud witness storage account** | 🟡 | referenced in config; creation not in a stage |
| **Key Vault + the 3 secrets** (LocalAdmin / LCMUser / WitnessStorageKey, correct format) | 🟡 | created manually this session — needs a `kv-bootstrap` step |
| Arc onboarding SP + **ARB deployment SP** (`arbDeploymentAppId`) | 🟡 | Arc SP via stage 00; the separate ARB SP for the ARM template not wired |

## Stage 3 — Arc onboarding
| Step | State | Notes |
|---|---|---|
| Register node to Arc (clean bootstrap) | ✅ | `arc-onboard`; fresh-name escape for poisoned RP identity (lesson #19) |
| 4 AzureEdge extensions at the **required (moving-target) versions** | ✅ | `ext-sync` discovers + pins from the validator (lesson #18) |
| **Deployment RBAC + KV permissions** (SP + node MIs + user) | ✅ | `deploy-perms` (lesson #20) |

## Stage 4–5 — Validate & Deploy
| Step | State | Notes |
|---|---|---|
| `deploymentSettings` payload (clone sibling, our values, adapter map) | ✅ | `build-deployment-settings` |
| Validate (raw ARM) + live tracker | ✅ | `cluster-validate` + `track` |
| Deploy (~2.5-3 h) + live tracker | ✅ | `cluster-deploy` + `track` (auto-switches to the ~55-step deploy view) |
| Post-deploy cluster health (S2D pool, Network ATC, witness, registration) | ❌ | no post-deploy health-verify step |

## Stage 6 — Day-2 services  ← **biggest gap area**
| Service | State | Notes |
|---|---|---|
| AKS-Arc cluster create | 🟡 | stage 60 (untested end-to-end) |
| **AKS workloads** (deploy apps, node pools, GPU pools) | ❌ | only the cluster; no workload pipeline |
| **GPU T4 — relocate + DDA passthrough + host mitigation driver** | ❌ | called out but not implemented (partition GPU, dismount from host, assign to VM) |
| **Arc VM provisioning** (VM image gallery, logical networks, VM create) | ❌ | not built |
| **AVD on Azure Local** (session hosts) | ❌ | not built — pillar of azurestack.nyc |
| **Workload mobility** (Azure ⇄ Local, replicate-then-cut-over) | ❌ | azurestack.nyc pillar #2 — not built |
| **CAF landing zones** (Azure + Azure Local) | ❌ | azurestack.nyc pillar #3 — not built |
| **Monitoring / Insights / alerts** | ❌ | `Microsoft.Insights` RP needed; no monitoring wiring |
| **Backup / DR** (Azure Backup, ASR) | ❌ | not built |
| **Solution updates / LCM patching** (keep the cluster current) | ❌ | not built |

## Priority to close (turnkey order)
1. **`bios-baseline`** (Redfish) + **`ad-prep`** + **`kv-bootstrap`** — the three pre-reqs still done by hand.
2. **post-deploy `cluster-health`** verify.
3. **GPU T4 DDA** automation (this cluster needs it).
4. Day-2 building blocks: **Arc VM provisioning** → **AKS workloads** → **AVD** → **workload mobility** → **CAF landing zones**.
5. **Monitoring + updates** for ongoing operations.

The autopilot pipeline is `firmware → os → net → arc → perms → validate → deploy → aks`; the gaps above
slot in as `bios-baseline`/`ad-prep`/`kv-bootstrap` (before arc), `cluster-health` (after deploy), and a new
`day2` phase group. The dashboard's 6 tabs already mirror this and surface each as it comes online.