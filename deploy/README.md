# deploy/ — Azure Local 23H2 deployment settings

Stage 50 (`stages/50-cluster-deploy.sh`) deploys the cluster from an ARM **deployment-settings**
document. That document is environment-specific and **not** committed (it references your AD, network,
and Key Vault). Render `deployment-settings.json` here from `config.env` before running stage 50.

## What the 23H2 cloud deployment needs first (one-time prep)

1. **Azure**: resource group, a **Key Vault** + a **storage account** (deployment secrets + cloud witness).
2. **Active Directory**: a dedicated **OU** and a **deployment user**, prepared with the Azure Local
   AD-prep module (`New-HciAdObjectsPreCreation`).
3. **Arc**: both nodes Arc-connected (stage 40).

## Switchless network intent (the key bit)

A 2-node switchless cluster uses a **dedicated `Storage` intent** over the **cross-cabled** NICs
(`$STORAGE_NICS`) with **no switch**, plus a `Management`+`Compute` intent on the host NIC. In the
deployment settings this looks like two `networkIntents`: one for management/compute (switched) and one
for storage marked `storageConnectivitySwitchless: true`.

## Witness

- `cloud`: the storage account above (set in `observability`/`cloudWitness`).
- `fileshare`: an SMB path reachable from both nodes.

## Render

Use Microsoft's current `deployment-settings.json` schema for ASHCI 23H2 (it evolves; pin to the version
your `az stack-hci` extension targets) and substitute the `config.env` values. Keep the rendered file
out of git — it carries identity + network detail. `*.local.json` is gitignored.

## What actually worked — 2x-t4-fl build, 2026-06-30 (read this before the next build)

The first real end-to-end Validate+Deploy taught us five things; the scripts now encode all of them.

1. **Drive via ARM REST, not the CLI.** The installed `stack-hci` extension (1.1.0, the newest offered
   on the deployer) has **no `az stack-hci cluster deployment-setting` verb**. The deploymentSettings
   resource is created with a raw `az rest --method PUT` to
   `.../Microsoft.AzureStackHCI/clusters/<CL>/deploymentSettings/default?api-version=2026-04-30`.
   `stages/50-cluster-deploy.sh` now does exactly this (Validate → poll → Deploy → poll). The body is
   `{ "properties": { arcNodeResourceIds, deploymentMode, deploymentConfiguration } }`; the rendered
   template **is** that `properties` block — only `deploymentMode` and `arcNodeResourceIds` are set per call.

2. **api-version `2026-04-30`** (newest stable) — `2024-04-01` is too old for the current schema. All
   scripts now default `ARM_API_VERSION` to `2026-04-30`.

3. **Disks must be SYMMETRIC across nodes (OS view, not iDRAC).** Validate's **Hardware** step compares
   each node's *pool-eligible* disks (`Get-PhysicalDisk | ? CanPool`). A node with foreign/offline disks
   reports a short count and fails. Fix is OS-level: `Get-Disk | ? {-not $_.IsBoot -and -not $_.IsSystem}
   | Clear-Disk -RemoveData -RemoveOEM` on the deficient node, then re-Validate. The **iDRAC inventory is
   not authoritative** — Windows is.

4. **RDMA belongs on the Storage intent ONLY.** The Management/Compute intent must NOT enable
   NetworkDirect/RoCE — those adapters go through a switch with no DCB/PFC, so RDMA can't be operational
   and `AzStackHci_Network_Test_NetAdapter_RDMA_Operational` fails. `lib/build-deployment-settings.js` now
   renders the mgmt intent with `networkDirect: "Disabled"`. Storage stays `Enabled` (switchless RoCE is
   point-to-point and works without a switch).

5. **Pin the subscription on every call.** `az` can resolve a stale per-extension default subscription
   (here it silently fell back to "Landing Zone" and 404'd). Stage 50 runs `az account set --subscription
   $AZ_SUBSCRIPTION` and passes `--subscription` on reads.

Live progress publishes to **livedeployment.azurestack.nyc** via `lib/publish-status.sh` (run it in a loop
during Validate/Deploy; it reads `validationStatus`/`deploymentStatus` and `wrangler pages deploy`s it).
