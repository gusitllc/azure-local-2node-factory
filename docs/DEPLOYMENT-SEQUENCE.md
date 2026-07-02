# Deployment sequence — grounded in Microsoft docs (azloc-2606) + Dell

This maps the **official Azure Local 23H2 deployment sequence** (Microsoft Learn, moniker
`azloc-2606`, June 2026) to this tool's stages, with the Dell PowerEdge specifics for our hardware.

## Official Microsoft sequence → this tool's stages

| Microsoft step (azloc-2606) | This tool |
|---|---|
| Select validated network topology (**2 machines – no switch for storage** = switchless, supported in portal **and** ARM template; crossover cables) | spec / `config.env` (`switchless=true`, `STORAGE_NICS`) |
| Prerequisites + checklist | `stages/10-preflight.sh` + this doc |
| **Step 1** – Prepare Active Directory (`New-HciAdObjectsPreCreation`: OU + deployment user) | manual prereq (see deploy/README.md) |
| **Step 2** – Download the OS (Azure portal, or Dell golden image) | `stages/05-download-images.sh` |
| **Step 3A** – Install OS via ISO (**iDRAC virtual media on PowerEdge** — Dell-endorsed) | `stages/20-idrac-bootstrap.sh` |
| **Step 3B** – *Simplified machine provisioning (preview)* installs OS **and** registers in one step | future: a `20b` variant (more automation) |
| **Step 4** – Set up subscription permissions + register RPs (`Microsoft.AzureStackHCI`) | `config` prereq + `az provider register` |
| **Step 5** – Register machines with Azure Arc (with/without Arc gateway) | `stages/40-arc-register.sh` |
| **Step 6** – Deploy the instance: **Azure portal** or **ARM template** | `stages/50-cluster-deploy.sh` (ARM-backed `az stack-hci`) |
| (auto) Arc resource bridge VM deployed during setup | — happens automatically |
| AKS-Arc workload cluster | `stages/60-aks.sh` |

## OS image — the reality (both sources are gated)

- **Generic ISO**: Azure portal → search **Azure Local** → **Get started** → **Download software** →
  **Download** (60-day trial). Requires `Microsoft.AzureStackHCI` RP registered + ≥Reader on the sub.
  **No CLI / static URL** — portal-gated.
- **Dell golden image**: ONLY for **Dell AX appliance nodes** (the validated Azure Local SKU). It bakes
  in Arc extensions + LCM + registration modules + Dell AX drivers. **Do NOT use it on general-purpose
  PowerEdge (e.g. plain R640) — those are NOT AX nodes**; use the generic Azure portal ISO instead.
  (Source: Dell support matrix; confirmed in practice — golden image targets AX, not arbitrary PowerEdge.)

Because both are gated, full curl-automation of the *download* isn't possible. The workflow:
**obtain the gated link once → put it in `AZL_ISO_SOURCE` → `stages/05` downloads it, verifies, and
serves it over HTTP so iDRAC virtual media mounts it** (Dell's documented PowerEdge method).

## 2-node switchless specifics (supported, validated)

"Two machines – no switch for storage" is a **validated** topology (Microsoft) with a dedicated Dell
**Switchless Storage Networking** deployment guide. Storage uses **crossover cables** directly between
the two nodes' storage NICs; a **witness** (cloud or file share) provides quorum.

## Sources

- Microsoft Learn — [Azure Local deployment overview (azloc-2606)](https://learn.microsoft.com/en-us/azure/azure-local/deploy/deployment-introduction?view=azloc-2606)
- Microsoft Learn — [Download the OS (azloc-2606)](https://learn.microsoft.com/en-us/azure/azure-local/deploy/download-23h2-software?view=azloc-2606)
- Dell — [Azure Local Golden Images (2512)](https://dell.github.io/azurestack-docs/docs/hci/supportmatrix/2512/goldenimages/)
- Dell — [AX/PowerEdge Switchless Storage deployment guide](https://www.dell.com/support/manuals/en-us/ax-760/ashci_pb_switchless_dep_guide/manual-operating-system-deployment-using-dell-golden-image-iso)
