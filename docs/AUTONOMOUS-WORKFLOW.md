# Autonomous, self-healing deploy — design

`deploy-autopilot.sh` runs the Azure Local build **end-to-end and tries to fix itself**. Every phase is a
**detect → act → verify → (on failure) self-heal → retry → escalate** loop. It only stops for a human when
a failure is genuinely outside software remediation.

```
        ┌─────────────────────────────────────────────────────────────┐
        │  for each PHASE:                                              │
        │    verify() ──ok──▶ next phase                                │
        │      │fail                                                    │
        │    work()  (idempotent; skipped if already done)             │
        │    verify() ──ok──▶ next phase                                │
        │      │fail                                                    │
        │    heal(attempt)  ── detect symptom → recover.sh <helper>     │
        │      │              (retry up to MAX; patience waits inline)  │
        │      └─▶ verify() … ─── after MAX ─▶ ESCALATE (log + stop)    │
        └─────────────────────────────────────────────────────────────┘
```

Run it: `source config.env && IDRAC_PASS=… OS_ADMIN_PASS=… SIBLING_TEMPLATE=… ./deploy-autopilot.sh`
Resume a phase: `./deploy-autopilot.sh --from arc`. Idempotent — each `verify()` re-checks live state first.

## Phase → verify → self-heal map

| Phase | verify (green when…) | Auto-heal on failure (recover.sh) | Escalate when |
|------|----------------------|-----------------------------------|---------------|
| **firmware** | `fw-compare` shows both nodes' firmware identical | flag drift; flash older node to baseline (`fw-flash-nic` + `fw-job` + `cold-cycle`) — DUP url is the one manual input | nodes can't reach a matching firmware |
| **os-reachable** | WinRM up on both mgmt IPs | per node: OS-running + NIC LinkUp but no IP → `stage-drivers` (mount drivers.iso → install mgmt-NIC driver); OS not running → `unstick`+`cold-cycle`; NIC down → `cold-cycle` | a node has no OS after re-image, or no LinkUp (cabling) |
| **net-enforce** | both mgmt IPs ping | `net-enforce` (one IP, DHCP+IPv6 off, single default route) | mgmt NIC on wrong VLAN/switch port |
| **arc-onboard** | both Connected + ≥4 extensions Succeeded | `arc-onboard` (clean) + **wait 20-30 min** for extension/LCM sync (lesson #15); after repeated waits, corrupt bootstrap → **re-image** (lesson #17); a churned/poisoned name → re-onboard under a fresh name (lesson #19) | bootstrap corrupt → node needs re-image |
| **perms** | the Arc SP has `Azure Stack HCI Administrator` | `deploy-perms` — assign RBAC + Key Vault roles to the SP + node MIs + user (lesson #20); wait ~4 min for propagation | roles can't be assigned (no Owner/UAA on the sub) |
| **validate** | deploymentSettings `provisioningState=Succeeded` | `build-payload`+`cluster-validate`; on "extensions []" **wait 20-30 min** then retry (lesson #15); AD/DNS/KV/S2D faults → matching `recover.sh` | a real config/hardware fault the helpers can't fix |

After all phases are green, deploy: `recover.sh cluster-deploy` (~2.5-3 h), then `stages/60-aks.sh`.

## Two ways to drive it

- **Script-easy**: `./deploy-autopilot.sh` — the loop self-heals the 40+ known failure modes.
- **AI-agent-assisted**: an agent runs the same phases and, on any symptom in [FAILURE-MODES.md](FAILURE-MODES.md),
  invokes the same `recover.sh` helper. The agent adds judgement for the *escalate* cases (e.g. deciding a
  corrupt-bootstrap node needs a re-image vs. one more patience wait).

## The hard-won "be patient" rule

Azure Arc onboarding, extension install, the node LCM's registration with the cluster, and deploymentSettings
validation are **eventually-consistent over 20-30 minutes**. A fast/instant precheck failure (e.g. validation
reporting a node's extensions as `[]` seconds after they install) is often *not-yet-converged*, **not** a hard
failure. Autopilot bakes inline waits into the `arc` and `validate` heals so it doesn't thrash or re-image
prematurely. See lesson #15.
