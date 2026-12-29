# pve-i915-sriov-fixer

One-shot shell script for Proxmox VE that fixes Windows guest **Code 43** for an Intel iGPU SR-IOV virtual function (VF) passed through with `i915-sriov-dkms`.

Tested on Proxmox VE 9.2.18, kernel `7.0.14-31-pve`, i915-sriov-dkms `2026.11.26`, Windows 11 guest with Intel UHD Graphics (Alder Lake-N, `8086:46d0`).

## What it does

Pass the target VM ID to apply three steps (B -> A -> C):

- **B. VM config** - adds `romfile=Intelgopdriver_desktop.efi` to the VM's Intel VGA `hostpci*` entry (preserves existing options such as `pcie=1,x-vga=1`).
- **A. GOP ROM** - extracts the `Intel(R) GOP Driver` EFI driver from the host SPI BIOS (`/dev/mtd0` by default) using UEFIExtract, validates it, and installs it to `/usr/share/kvm/Intelgopdriver_desktop.efi`. Use `--rom-file` to supply an already extracted file instead.
- **C. Host kernel params** - adds `i915.xelp_enable_ccs=1 module_blacklist=xe` to GRUB or systemd-boot kernel command line, runs `update-grub` and `update-initramfs` (or `proxmox-boot-tool refresh`), then asks before rebooting the host.

After reboot, run with `--verify` to check host kernel parameters, ROM file, VM config, QEMU process args, VF binding, and in-guest GPU status (via QEMU guest agent on Windows guests).

## Quick start (one-liner)

Run these commands on the Proxmox VE host as root. The second curl uses the ghproxy mirror as a fallback.

Interactive run:

    (curl -Lf --connect-timeout 10 --max-time 60 -o /tmp/fix-i915-sriov-code43.sh https://raw.githubusercontent.com/nd002723/pve-i915-sriov-fixer/main/fix-i915-sriov-code43.sh || curl -Lf --connect-timeout 10 --max-time 60 -o /tmp/fix-i915-sriov-code43.sh https://mirror.ghproxy.com/https://raw.githubusercontent.com/nd002723/pve-i915-sriov-fixer/main/fix-i915-sriov-code43.sh) && chmod +x /tmp/fix-i915-sriov-code43.sh && /tmp/fix-i915-sriov-code43.sh 101

Unattended run (auto-reboot if a host reboot is required):

    (curl -Lf --connect-timeout 10 --max-time 60 -o /tmp/fix-i915-sriov-code43.sh https://raw.githubusercontent.com/nd002723/pve-i915-sriov-fixer/main/fix-i915-sriov-code43.sh || curl -Lf --connect-timeout 10 --max-time 60 -o /tmp/fix-i915-sriov-code43.sh https://mirror.ghproxy.com/https://raw.githubusercontent.com/nd002723/pve-i915-sriov-fixer/main/fix-i915-sriov-code43.sh) && chmod +x /tmp/fix-i915-sriov-code43.sh && /tmp/fix-i915-sriov-code43.sh 101 --yes

Dry-run and verification:

    /tmp/fix-i915-sriov-code43.sh 101 --dry-run
    /tmp/fix-i915-sriov-code43.sh 101 --verify

Or run directly from a local checkout:

    sudo ./fix-i915-sriov-code43.sh 101
    sudo ./fix-i915-sriov-code43.sh 101 --dry-run
    sudo ./fix-i915-sriov-code43.sh 101 --verify

## Options

| Option | Description |
| --- | --- |
| `<VMID>` | Target VM ID (required) |
| `-n`, `--dry-run` | Show planned changes without applying them |
| `-y`, `--yes` | Assume yes; reboot/restart without prompting |
| `--no-reboot` | Apply changes but do not reboot the host |
| `--no-ccs` | Skip the host kernel CCS parameter step |
| `--no-blacklist-xe` | Do not add `module_blacklist=xe` |
| `--hostpci <entry>` | Choose a hostpci entry if multiple are present (e.g. `hostpci0`) |
| `--rom-file <path>` | Use an existing Intel GOP EFI file instead of extracting it from BIOS |
| `--rom-name <name>` | ROM file name used in `romfile=` (default `Intelgopdriver_desktop.efi`) |
| `--bios-device <dev>` | SPI BIOS character device (default `/dev/mtd0`) |
| `--verify` | Read-only verification of host, VM and Windows guest |
| `--keep-temp` | Keep temporary extraction files in `/tmp` |
| `-h`, `--help` | Show help |
| `-V`, `--version` | Show script version |

## Requirements

- Proxmox VE host, run as root.
- The target VM must have an Intel VGA PCI device passed through via `hostpci*` (vendor `0x8086`, class `0x030000`). For iGPU SR-IOV that is a VF such as `0000:00:02.1`.
- `i915-sriov-dkms` installed on the host for the running kernel (the script checks/warns if the i915 module is not an SR-IOV build).
- `qm`, `lspci`, `python3` on the host. `curl` is needed only when UEFIExtract has to be downloaded for BIOS extraction.
- For automatic ROM extraction: readable SPI BIOS device (usually `/dev/mtd0`). Otherwise pass `--rom-file`.
- For the in-guest check: QEMU guest agent enabled and running in the Windows guest, and Windows PowerShell available (`powershell.exe`). If unavailable, the guest check is skipped with a warning instead of failing.

## Behavior and safety

- **Backups**: before changing `/etc/pve/qemu-server/<VMID>.conf`, `/etc/default/grub` or `/etc/kernel/cmdline`, copies are saved under `/root/pve-i915-sriov-fixer-backups/<timestamp>/`.
- **Idempotent**: already-applied changes are detected and skipped; running the script again is safe.
- **No forced changes without permission**: by default the script prompts before rebooting the host or restarting the VM. With `--yes` it proceeds automatically; with `--no-reboot` it applies changes and leaves the reboot to you.
- **Network warning**: if another VM (e.g. a router VM) provides network access, rebooting the host will interrupt the network. Make sure the target VM has `onboot=1` or start it manually afterwards.
- **Detection**: the script picks the unique Intel VGA hostpci entry automatically. If there are several, it stops and asks for `--hostpci <entry>`.

## Exit codes

- `0` - success / verification passed / dry-run completed
- `1` - verification failed or a required operation failed

## References

- [strongtz/i915-sriov-dkms README](https://github.com/strongtz/i915-sriov-dkms)
- [Issue #498: CCS disabled by default on Xe_LP](https://github.com/strongtz/i915-sriov-dkms/issues/498)
- [Windows Guest installation guide (Intel GOP romfile)](https://github.com/strongtz/i915-sriov-dkms/blob/master/docs/install-windows-guest.md)
