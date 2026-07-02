# Add a node to an existing Azure Local cluster

Authoritative procedure: MS Learn `manage/add-server?view=azloc-2606`. Each new node must **closely match**
existing nodes in CPU, memory, and **number + type + size of drives**. Max 16 nodes; one at a time.

Worked example: **add `NODE-B` → `fl-small-gpu`** (RG `rg-avd-1node-gpu`, 1-node → 2-node, AVD/GPU).

## iDRAC map (OOB <oob-subnet>.x, root / <IDRAC_PASS>)
| node | iDRAC | role |
|---|---|---|
| **NODE-A** | **<idrac-ip-existing>** | fl-small-gpu existing node |
| **NODE-B** | **<idrac-ip-new>** | node to add (reimage target) |
| ADV02 / ADV03 | .5 / .6 | fl-1xa2-2node |
| R640-LCM | .8 | (other) |
| APP02 / APP01A | .2 / .3 | 2x-t4-fl |
| DEVELOPERS | .10 | T4 dev box (k3s) |

## Hardware gate (Redfish, done)
| drive | NODE-A (existing) | NODE-B (joining) | verdict |
|---|---|---|---|
| HDD 800 GB (S2D data) | 7 | 7 | ✓ **data-drive count matches → add not blocked on this** |
| SSD 240 GB (boot / cache) | 1 | **0** | ✗ **NODE-B missing** — needs an OS/boot SSD; if NODE-A's SSD is an S2D **cache** disk, NODE-B must have one too |

**Action before add:** put a **240 GB SSD in NODE-B** to mirror NODE-A (OS/boot on SSD, 7× 800 GB HDD for S2D).
Then reimage. CPU (80c) + RAM (256 GiB) already match (CPU/mem mismatches are warnings, not blockers; drives are blocking).

## Procedure

### 1. Reimage NODE-B with the matching SOLUTION VERSION
- fl-small-gpu's running solution version is **`12.2603.1002.15`** (confirmed via the cluster `updates` API;
  12.2604 is *available* but not yet applied). Per the doc, the new node's OS image must MATCH the running
  version → use **`AzureLocal24H2.26100.1742.LCM.12.2603.0.3012.x64.en-us`** (in `/e/apps/iso`, served at
  `http://<DEPLOYER_IP>:8080/...`). Do **NOT** use the 12.2606 ISO (that 2x-t4-fl deploy ISO is ahead of this
  cluster and add-validation would reject it). Alternative path: apply 12.2604 to the cluster first, then add a 12.2604 node.
- Build a combined ISO for NODE-B (`build/gen-autounattend.js` + `build/build-combined-iso.ps1`) with NODE-B's hostname +
  mgmt IP + node-prep, then VCD-boot NODE-B via iDRAC **<idrac-ip-new>** (same flow as deployment stages 18→25).

### 2. Register NODE-B with Arc — SAME params as NODE-A
Resource Group `rg-avd-1node-gpu`, same Region (eastus), Subscription, Tenant. Install the 4 mandatory AzureEdge
extensions at the cluster's required versions (`recover.sh ext-sync`). NODE-B currently has **0/4**.

### 3. Permissions on NODE-B's Arc identity
- **Azure Stack HCI Device Management Role**
- **Key Vault Secrets User**

### 4. Single-node → two-node prerequisites
- **Quorum witness** (cloud witness already exists on fl-small-gpu — confirm it's set as the cluster witness).
- **Storage intent** if not already set:
  `Set-StorageNetworkIntent -Name "StorageNet" -StorageIntentAdapters "Ethernet1,Ethernet2" -Switchless $false -VLANID "877,888"`
  (match fl-small-gpu's actual adapters/VLANs; **switchless vs switch** must match the topology).

### 5. Add the node — run ON NODE-A as AzureStackLCMUser
```powershell
$HostIpv4 = "<NODE-B mgmt IPv4>"
$Cred = Get-Credential          # LOCAL admin of NODE-B
Add-Server -Name "NODE-B" -HostIpv4 $HostIpv4 -LocalAdminCredential $Cred
# note the operation ID, then:
Start-MonitoringActionplanInstanceToComplete -actionPlanInstanceID "<op id>"
```
Validation runs first (CPU/mem warn, **drives block**); then join; then **storage pool rebalances** (low-priority,
can run for days). Resiliency becomes **two-way mirror** (2-node). Force portal refresh: `Sync-AzureStackHCI`.
On failure: `Add-Server -Rerun`; logs: `Get-ActionPlanInstance -ActionPlanInstanceID $ID | out-file log.txt`.

## Blockers / inputs needed
1. **240 GB SSD in NODE-B** (boot/cache parity) — physical.
2. **AzureStackLCMUser creds** + WinRM/PS access to **NODE-A** to run `Add-Server`.
3. **Confirm** the canonical ISO solution version == fl-small-gpu's running solution version.
4. NODE-B **local admin** credential (for `-LocalAdminCredential`).