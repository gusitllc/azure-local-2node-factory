# Re-image lessons (hard-won 2026-07-01)

Re-imaging **nodes that already have an OS on Disk 0** (vs. factory-fresh nodes) exposed several traps.
All fixes are now in the scripts; this is the "why".

## 1. `serve-iso.js` must get a Windows-style root — NOT `/e/apps/iso`

Git-Bash/MSYS passes the ISO dir as `/e/apps/iso`. `node.exe` resolves a leading `/<drive>/` as
**drive-relative** → `E:\e\apps\iso` (wrong), so `fs.stat` **404s every file** and the iDRAC virtual-media
mount silently fails → **the nodes never boot the installer** (serve-state `bytes=0`).

- **Fix:** `lib/serve-iso.js` now normalises a leading `/<x>/` → `<x>:/` and `path.resolve`s it.
- Belt-and-suspenders: start it with a Windows path, e.g. `ISO_DIR=E:/apps/iso` for stage 20.
- **Verify:** `curl -r 0-1023 http://<deployer>:8080/combined-<node>.iso` must return **HTTP 206**, not 404.

## 2. Let Windows Setup run HANDS-OFF — do not eject/ForceRestart mid-install

Setup applies `install.wim`, then **reboots itself** across passes (windowsPE → specialize → oobe →
SetupComplete). With the boot order disk-first (the norm) and a **one-time** VCD boot, those self-reboots
land on the freshly-applied disk — **no eject is needed**. Every attempt that ejected + ForceRestarted on
a read-activity/time heuristic **interrupted the apply** and left Disk 0 wiped-but-not-bootable
("Boot Failed: Windows Boot Manager"). `stages/25-eject-after-copy.sh` is only for the case where the
persistent boot order puts the VCD *ahead* of the disk; if the node boots disk-first, skip stage 25.

## 3. The "upgrade or clean install?" dialog = Disk 0 already has an OS

If Disk 0 holds a prior/partial Windows, setup shows an **interactive** dialog:
> "It looks like you started an upgrade and booted from installation media … click **No** for a clean install."

The autounattend does **not** suppress this — it only auto-runs when Disk 0 is **empty**. And it **cannot be
clicked remotely**: the iDRAC only offers `KVMIP` (interactive console) — there is **no Redfish keystroke**.

- **Fix:** make Disk 0 empty before imaging. `rf_system_erase <idrac>` (iDRAC `SystemErase` /
  `CryptographicErasePD`) crypto-wipes all PDs to RAW (preserves iDRAC/BIOS/LC config). Then setup does an
  unattended clean install with no prompt.
- Deleting `C:\$Windows.~BT` + `C:\Windows.old` from the *running* old OS clears the "upgrade-in-progress"
  variant of the dialog, but a **partial install** re-creates the trigger — a full disk wipe is the reliable fix.
- Last resort (no ISE disks): ~60 s of console — iDRAC KVM → click **No**.

## 4. iDRAC screenshots are the only eyes into WinPE/Setup

WinPE and Windows Setup have **no WinRM**, so a stalled install is invisible to ping/WinRM polling.
`rf_screenshot <idrac> out.png` (iDRAC `ExportServerScreenShot`) captures the live console — this is what
finally revealed the dialog above. Use it liberally when a re-image "hangs".

## 5. Verify a re-image by OS BUILD, not just WinRM

A re-image can **false-pass** `stages/30-os-wait.sh` because the **old OS** (never wiped) answers WinRM.
Set `EXPECTED_OS_BUILD` (e.g. `26100.32995` for the 2606 image) so stage 30 gates on the actual
`CurrentBuild.UBR` — proving a fresh install, not the pre-existing one.

## Reliable re-image recipe (existing-OS nodes)

```bash
source config.env
# 1. wipe Disk 0 so setup won't prompt   (rf_system_erase = iDRAC crypto-erase)
source lib/redfish.sh; rf_system_erase "$NODE1_IDRAC"; rf_system_erase "$NODE2_IDRAC"   # wait for power Off
# 2. serve on a Windows path + boot the installer, then HANDS-OFF
ISO_DIR=E:/apps/iso ACK_WIPE=yes ./stages/20-idrac-bootstrap.sh
# 3. wait, gated on the real build (no eject, no ForceRestart)
EXPECTED_OS_BUILD=26100.32995 OS_WAIT_TIMEOUT_MIN=45 ./stages/30-os-wait.sh
# observe anytime:  rf_screenshot "$NODE1_IDRAC" /e/tmp/app02.png
```

## 6. On HBA330 non-ISE disks, `CryptographicErasePD` is a SILENT NO-OP — use `OverwritePD` (it's fast)

**Measured on both R640 nodes (2026-07-01), superseding the earlier crypto-first advice:**

- **`CryptographicErasePD` did NOT wipe anything.** The SystemErase job is accepted and "completes",
  but the drives behind the HBA330 pass-through are **not ISE/SED-capable**, so nothing is sanitized —
  Disk 0 keeps its OS and Setup shows the dialog again. Three attempts, three no-ops. Crypto-erase is
  only valid where ISE/SED support is *verified*.
- **`OverwritePD` is the erase that actually works — and it's fast: ~65 min/node** for all 8 drives
  including the 1.2 TB SAS HDDs (the "1–2 h per HDD, most of a day" fear was wrong; the LC erase is
  far faster in practice). Watch it live via `rf_screenshot` — "Automated Task Application / Physical
  Disk Erase Task N of M ... Tasks are running normally". Node powers OFF when done.
- The erase only runs after a **boot into the LC** — force it (`rf_power ForceRestart`) with the
  **VCD ejected first**, so the boot can't detour into the installer.

`stages/17-wipe-disks.sh` now defaults to `OverwritePD` and verifies each trigger was accepted.

## 7. An interrupted SystemErase leaves a STALE "wipe already running" flag — iDRAC reboot clears it

The app02 saga: after an earlier erase attempt got interrupted, **every** new SystemErase returned
HTTP 400 — *"An instance of Lifecycle Controller system configuration wipe is already running"* — while
the node just booted the old disk (no wipe was actually running, LC job count 0). The flag is stale
state inside the iDRAC, and no amount of re-triggering or host reboots clears it.

**The fix that worked** (now `rf_erase_unstick` in `lib/redfish.sh`, auto-invoked by stage 17):

1. `DellJobService.DeleteJobQueue` `JID_CLEARALL_FORCE` (clear the LC job queue)
2. **`Manager.Reset` GracefulRestart — reboot the iDRAC itself** (this is what drops the stale flag; ~2 min)
3. Eject the VCD, re-trigger `SystemErase` → expect **HTTP 202 accepted**
4. `ForceRestart` the host into the LC to run the erase

Morals: **always check the SystemErase HTTP response per node** (app02 silently 400'd for an hour while
its sibling erased fine), and when an iDRAC behaves impossibly, reboot the iDRAC — it's stateful.

Stage 17 also gained `WIPE_WAIT_ONLY=yes` (re-attach to an in-flight erase after an orchestrator
restart: skip triggering, just wait for all nodes to power off).

## 8. winpeshl LaunchApps + setup.exe: NEVER let your script exit — the stub returns early

Baking a pre-setup step into boot.wim via `winpeshl.ini -> wipe0.cmd` works, BUT `X:\setup.exe` is a
STUB that spawns the real installer and returns almost immediately. If your cmd script then exits,
winpeshl thinks the shell app is done and **reboots WinPE mid-apply** — the half-applied Disk 0 then
boots to *"The computer restarted unexpectedly or encountered an unexpected error"* (hit on BOTH
nodes, 2026-07-01). Fix: park the script forever after launching setup — Windows Setup owns the
reboot at the end of its phase 1:

```bat
%SYSTEMDRIVE%\setup.exe
:wait
ping -n 60 127.0.0.1 >nul
goto wait
```

(`ping`, not `timeout` — timeout.exe is not present in WinPE.) A bonus: if setup dies, the node sits
in PE where `rf_screenshot` shows the real error, instead of rebooting into a broken half-install.

## 9. The 0x01 corruption class: `\1` written through an escape-interpreting layer

Multiple repo scripts carried `sed -E 's#^/([a-zA-Z])/#<0x01>:/#'` — a literal **0x01 control byte**
where `\1` belonged, so `HEREW` lost the drive letter (`:/apps/...`) and every consumer of it broke
(gen-autounattend never ran; `powershell -File` no-op'd). Root cause: writing `\1` through a layer
that interprets escapes (JSON string decode, `echo -e`, printf %b) turns it into **octal 0x01**.
When programmatically writing sed back-refs, build the bytes explicitly (`bytes([92]) + b'1'`) and
**verify by od/hexdump + a live eval** — the corrupted and correct forms look IDENTICAL in most
terminal output. Same class: `perl -pe 's/x/\1/'` in single quotes makes `\1` a (empty) backref.
Grep the repo: `grep -rlP '\x01' .` after any bulk script-writing session.
