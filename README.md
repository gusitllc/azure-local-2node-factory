# azure-local-2node-factory

**Stand up a brand-new 2-node *switchless* Azure Local (Azure Stack HCI) cluster — hands-off,
repeatably, from bare Dell servers to a cloud-deployed cluster.**

This repo is a complete, battle-tested deployment factory. It re-images physical nodes over the
network with **zero console interaction** (iDRAC Redfish + a self-wiping WinPE), Arc-onboards them,
prepares every Azure prerequisite (Key Vault, witness, permissions, AD), and drives the cloud
deployment (Validate → Deploy) via REST or the Microsoft ARM quickstart template. Every hard-won
gotcha from real deployments is folded back into the scripts and documented.

> Companion repo: **azlocal-expand-2node-switchless** (grow an *existing* 1-node cluster to 2).

## What "switchless" means here

A 2-node cluster can skip a top-of-rack switch for storage traffic: the two nodes are **directly
cross-cabled** on their storage NIC pair, and quorum is held by a **cloud witness** (a storage
account). Cheap, simple, and perfect for small edge/lab/product clusters.

## Big picture

```mermaid
flowchart LR
    subgraph Deployer["Deployer workstation (Git Bash)"]
        CFG[config.env<br/>single source of truth]
        STAGES[stages/*.sh pipeline]
        SERVE[lib/serve-iso.js<br/>range-capable HTTP :8080]
        REC[recover/recover.sh<br/>surgical re-runs]
    end
    subgraph OOB["Out-of-band (iDRAC 9, Redfish)"]
        VM[Virtual media mount<br/>HTTP ISO]
        BOOT[One-time VCD boot]
        SS[ExportServerScreenShot<br/>console eyes]
    end
    subgraph Nodes["2x Dell servers"]
        PE[Self-wiping WinPE<br/>diskpart clean disk 0]
        OS[Azure Stack HCI OS<br/>unattended install + node-prep]
        ARC[Arc agent + 4 AzureEdge extensions]
    end
    subgraph Azure["Azure (region of choice)"]
        RG[Resource group]
        KV[Key Vault: 3 deployment secrets]
        WIT[Witness storage account]
        CLU[Microsoft.AzureStackHCI/clusters<br/>+ deploymentSettings Validate/Deploy]
    end
    CFG --> STAGES
    STAGES --> SERVE --> VM --> BOOT --> PE --> OS --> ARC --> CLU
    STAGES --> RG --> KV & WIT --> CLU
    SS -.diagnostics.-> Deployer
```

## The stage pipeline

Each stage is idempotent and re-runnable. `config.env` (gitignored — copy `config.example.env`)
carries every name, IP, and credential; **zero hardcoding** anywhere.

```mermaid
flowchart TD
    S00["00-azure-prep.sh<br/>RG, Arc SP, RP registration"] --> S05["05-download-images.sh<br/>fetch + serve OS ISO"]
    S05 --> S10["10-preflight.sh<br/>iDRAC reachability, HW checks"]
    S10 --> S15["15-firmware-baseline.sh<br/>(optional) fw compare/plan"]
    S15 --> S17["17-wipe-disks.sh<br/>(existing-OS nodes) SystemErase"]
    S17 --> S18["18-build-isos.sh<br/>per-node COMBINED ISO:<br/>OS tree + autounattend + $OEM$ scripts<br/>+ self-wiping boot.wim"]
    S18 --> S20["20-idrac-bootstrap.sh<br/>serve ISO, vmedia attach,<br/>one-time VCD boot, power on"]
    S20 --> S30["30-os-wait.sh<br/>ping + WinRM + EXPECTED_OS_BUILD gate"]
    S30 --> S32["32-nic-names.sh<br/>rename NICs -> Port1..Port4"]
    S32 --> S35["35-drivers.sh<br/>(optional) vendor NIC drivers"]
    S35 --> S40["40-arc-register.sh / recover.sh arc-onboard<br/>AzSHCI.ARCInstaller token flow"]
    S40 --> S50["50-cluster-deploy.sh<br/>edge validate, cluster shell,<br/>deploymentSettings Validate -> Deploy"]
    S50 --> S60["60-aks.sh<br/>(optional) AKS-Arc workload cluster"]
```

## Hands-off re-image: the self-wiping WinPE

Re-imaging nodes that already carry an OS is the hardest part to automate: Windows Setup pops an
**un-clickable** "upgrade or clean install?" dialog when Disk 0 holds an old OS, and the iDRAC has
no Redfish keystroke API. The fix (all scripted in stage 18):

```mermaid
sequenceDiagram
    participant D as Deployer
    participant R as iDRAC (Redfish)
    participant N as Node
    D->>D: stage 18: patch boot.wim with wimlib<br/>(winpeshl.ini -> wipe0.cmd, user-mode, no admin)
    D->>D: build per-node combined ISO<br/>(autounattend + $OEM$ SetupComplete/node-prep)
    D->>R: serve ISO over HTTP, attach virtual media
    D->>R: one-time boot -> VCD-DVD, power cycle
    R->>N: boot WinPE from virtual DVD
    N->>N: wipe0.cmd: wpeinit -> diskpart clean disk 0<br/>(instant, data disks untouched)
    N->>N: setup.exe (parked parent, never exits)<br/>unattended clean install, $OEM$ scripts copied
    N->>N: self-reboots through specialize/OOBE<br/>node-prep: drivers, static IP, NTP, WinRM (self-healing boot task)
    D->>N: stage 30: WinRM + registry build check<br/>EXPECTED_OS_BUILD gate (no false-pass on old OS)
    D->>R: rf_screenshot anytime = console eyes
```

Key mechanisms (see [RE-IMAGE-LESSONS.md](RE-IMAGE-LESSONS.md) for the *why* behind each):

| Mechanism | Why |
| --- | --- |
| `diskpart clean` disk 0 in PE | the dialog trigger is Disk-0 state; a partition-table clean is instant and data disks stay untouched |
| wipe0.cmd parks forever after launching setup | `X:\setup.exe` is a stub that returns early — exiting reboots PE mid-apply |
| `$OEM$` folder for SetupComplete/node-prep | newer setup engines **validate** the unattend schema; the old RunSynchronous base64 blob is rejected (`0x80220005`) |
| `EXPECTED_OS_BUILD` gate in stage 30 | the *old* OS answering WinRM false-passes plain reachability checks |
| `rf_screenshot` (iDRAC ExportServerScreenShot) | WinPE/Setup have no WinRM — screenshots are the only remote eyes |
| pycdlib extraction (no `Mount-DiskImage`) | mounting ISOs needs a privilege headless sessions lack |

## Arc onboarding (fresh 24H2 nodes)

`build/onboard-node.ps1` bootstraps everything a fresh node lacks, in the right order — each item
below was a live failure first:

```mermaid
flowchart LR
    A[NuGet provider +<br/>PSGallery trusted] --> B[UNINSTALL Az.StackHCI if present<br/>clobber-blocks the EnvironmentChecker]
    B --> C[AzStackHci.EnvironmentChecker<br/>-AllowClobber]
    C --> D[AzSHCI.ARCInstaller<br/>has Invoke-AzStackHciArcInitialization<br/>Az.StackHCI 3.0 REMOVED it]
    D --> E[Az.Accounts + Az.Resources<br/>installer dies at<br/>Get-AzResourceProvider without]
    E --> F[Invoke-AzStackHciArcInitialization<br/>ArmAccessToken + AccountID SP flow]
    F --> G[azcmagent Connected<br/>+ 4 AzureEdge extensions]
```

## Cloud deployment (Validate → Deploy)

Two equivalent drivers — both need the same prerequisites (KV secrets, witness, permissions,
Arc-connected nodes):

- **`stages/50-cluster-deploy.sh`** — raw REST: edge-device validate action, cluster-shell
  auto-create, `deploymentSettings` PUT (Validate then Deploy), long-poll. Pure `az rest`.
- **ARM quickstart template** (`create-cluster`) — Microsoft's supported path; the article flow is
  scripted end-to-end by `rebuild-cluster.sh` + `build/gen-arm-parameters.py` (generates the full
  parameters JSON from `config.env` + the rendered deployment settings).

```mermaid
flowchart TD
    P1[Arc machines Connected x2<br/>+ 4 extensions Succeeded each] --> P2[lib/assign-deploy-permissions.sh<br/>KV + RG + subscription roles<br/>AFTER onboard, then ~5 min RBAC propagation]
    P2 --> P3[KV secrets: LocalAdminCredential,<br/>AzureStackLCMUserCredential, WitnessStorageKey<br/>each = base64 of user:pass / key]
    P3 --> P4[lib/build-deployment-settings.js<br/>render deploymentSettings from proven template]
    P4 --> V{Validate}
    V -- Succeeded --> DEP[Deploy ~2.5-3h<br/>ECE ~55 steps, track with<br/>lib/track-deployment.sh]
    V -- ext version drift --> HEAL[recover.sh ext-sync<br/>expected first-validate heal] --> V
    V -- Unsupported OS Version --> ISO[node image not on the RP's<br/>new-deployment allow-list:<br/>use a GA release-table build]
    DEP --> DONE([Cluster delivered])
```

> **The "Unsupported Azure Stack HCI OS Version" trap:** the RP validates the node's image against
> the [release table](https://learn.microsoft.com/en-us/azure/azure-local/release-information-23h2)
> allow-list for **new deployments**. Verify the ISO's real wim build before imaging
> (`wimlib-imagex info <tree>/sources/install.wim 1` — **never trust the filename**; a "2606" ISO
> shipped a wim whose build didn't match its own label). Only image with builds listed in the
> table (e.g. 2604 GA = `26100.32690`).

## Full clean rebuild (one command)

`rebuild-cluster.sh` chains the whole factory — used when a cluster must be rebuilt from scratch
under a new name (edit `config.env` first):

```
rg + witness -> extracted ISO tree -> stage18 ISOs -> stage20 boot -> stage30 build-gate
-> stage32 NICs -> Arc onboard x3-retry -> extensions gate -> KV + 3 secrets -> permissions
-> render settings + ARM parameters -> ARM Validate -> auto-Deploy
```

## Repo layout

| Path | What |
| --- | --- |
| `config.example.env` | copy to `config.env` (gitignored) — every name/IP/credential |
| `stages/` | the numbered pipeline (see diagram) |
| `lib/` | shared helpers: `redfish.sh` (iDRAC), `serve-iso.js`, `build-deployment-settings.js`, `track-deployment.sh`, `assign-deploy-permissions.sh` |
| `build/` | per-node artifact builders: `gen-autounattend.js`, `build-combined-iso.ps1`, `onboard-node.ps1`, `gen-arm-parameters.py` |
| `recover/` | `recover.sh` — surgical re-runs (arc-onboard, ext-sync, kv-grant, build-payload…) + `preflight.sh` |
| `rebuild-cluster.sh` | one-command full clean rebuild |
| `deploy-autopilot.sh` | phase-driven autopilot over the same stages |
| `discover/`, `specs/` | host inventory + cluster spec (the original spec-driven entry point) |
| `RUNBOOK.md` | manual/physical steps checklist + gotcha catalog |
| `RE-IMAGE-LESSONS.md` | the 9 hard-won re-image lessons (dialog, stub-park, $OEM$, 0x01 class…) |
| `docs/` | `END-TO-END.md` (20+ lessons), `FAILURE-MODES.md`, `DEPLOYMENT-SEQUENCE.md`, `LIFECYCLE-GAPS.md`, `ADD-NODE.md` |

## The gotcha catalog (deployment-tested)

Every one of these caused a real failure before being scripted away:

1. **MSYS path class** — never hand `/e/...` to `node.exe`/`powershell.exe`; use `HEREW`-style
   `e:/...` conversion. `MSYS_NO_PATHCONV=1` silently kills auto-conversion for callers relying on it.
2. **The 0x01 corruption class** — writing `\1` through an escape-interpreting layer (JSON, `echo -e`)
   yields octal `0x01`; sed back-refs silently break. Verify with `od`, grep the repo for `\x01`.
3. **iDRAC SystemErase** — `CryptographicErasePD` silently no-ops on non-ISE disks behind HBA330;
   an interrupted erase leaves a stale "wipe already running" flag that only an **iDRAC reboot** clears.
4. **Gallery drift** — `Az.StackHCI` 3.0 removed the Arc-init cmdlet; the module chain in
   `onboard-node.ps1` is the currently-working set.
5. **Fail-closed builds** — stage 18 verifies the builder's `DONE:` marker + output freshness;
   silent `| tail -2` pipes once masked a 100% failed build.
6. **Filter for errors too** — a happy-path `grep` on onboarding output swallowed a hard failure
   into exit 0. Every filter includes error signatures.

## Pre-flight requirements (don't skip)

- Both nodes **healthy** (iDRAC HealthRollup OK) and **homogeneous** (same model/firmware class).
- Storage NICs **cross-cabled** node-to-node (two cables) and link-up.
- A reachable **witness** (cloud storage account or SMB file share).
- Neither node carries **critical data** — a new cluster **wipes** them.
- The OS ISO's wim build is on the **release-table allow-list** (see the trap note above).

## Quickstart

```bash
cp config.example.env config.env   # fill in nodes, iDRACs, names, creds
bash stages/10-preflight.sh        # hosts + iDRACs healthy?
bash rebuild-cluster.sh            # everything else, hands-off
```

## Contributing

PRs welcome — community infra tooling (MIT). Never commit secrets, real iDRAC creds, internal IPs,
service tags, or subscription IDs (`config.env`, `*.local.yaml` are gitignored for that reason).
