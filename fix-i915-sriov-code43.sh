#!/usr/bin/env bash
#
# fix-i915-sriov-code43.sh
#
# One-shot fixer for Windows guest "Code 43" on Proxmox VE with
# i915-sriov-dkms Intel iGPU SR-IOV passthrough.
#
# Steps:
#   B. Add the Intel GOP option ROM (romfile=...) to the VM's Intel VGA hostpci entry.
#   A. Extract the Intel GOP EFI driver from the host SPI BIOS and install it under
#      /usr/share/kvm/ (or use a supplied --rom-file).
#   C. Enable experimental CCS on the host (i915.xelp_enable_ccs=1) and blacklist the
#      unused xe module, then update GRUB/initramfs (host reboot required).
#
# Tested on Proxmox VE 9.2.18, kernel 7.0.14-31-pve, i915-sriov-dkms 2026.11.26,
# Windows 11 guest with Intel UHD Graphics (Alder Lake-N).

set -euo pipefail

SCRIPT_VERSION="1.0.0"
DEFAULT_ROM_NAME="Intelgopdriver_desktop.efi"
DEFAULT_ROM_DIR="/usr/share/kvm"
DEFAULT_BIOS_DEV="/dev/mtd0"
BACKUP_ROOT="/root/pve-i915-sriov-fixer-backups"
UEFIEXTRACT_VERSION="0.40.0"
UEFIEXTRACT_URL="https://github.com/LongSoft/UEFITool/releases/download/${UEFIEXTRACT_VERSION}/UEFIExtract_${UEFIEXTRACT_VERSION}_x64_linux.zip"

VMID=""
DRY_RUN=0
ASSUME_YES=0
NO_REBOOT=0
NO_CCS=0
NO_BLACKLIST_XE=0
VERIFY_ONLY=0
KEEP_TEMP=0
ROM_FILE=""
ROM_NAME="$DEFAULT_ROM_NAME"
ROM_DIR="$DEFAULT_ROM_DIR"
BIOS_DEV="$DEFAULT_BIOS_DEV"
HOSTPCI_KEY=""
HOSTPCI_VALUE=""
TARGET_PCI=""
TEMP_DIR=""
BACKUP_DIR=""
VERIFY_FAILS=0

VM_CFG_CHANGED=0
ROM_INSTALLED=0
KERNEL_CFG_CHANGED=0
CCS_ENABLED=0

info() { printf '[*] %s\n' "$*"; }
ok()   { printf '[+] %s\n' "$*"; }
warn() { printf '[!] %s\n' "$*" >&2; }
die()  { printf '[ERROR] %s\n' "$*" >&2; exit 1; }

cleanup() {
  if [[ -n "$TEMP_DIR" && -d "$TEMP_DIR" && "$KEEP_TEMP" -eq 0 ]]; then
    rm -rf -- "$TEMP_DIR"
  fi
}
trap cleanup EXIT

usage() {
  cat <<'EOF'
Usage: fix-i915-sriov-code43.sh <VMID> [options]

Fix Windows "Code 43" for an Intel iGPU SR-IOV VF passed through to a Proxmox VE VM.
Runs on the Proxmox VE host as root.

Options:
  <VMID>                   Target VM ID (positional argument)
  -n, --dry-run            Show planned changes without applying them
  -y, --yes                Assume yes; reboot/restart without prompting
      --no-reboot          Apply changes but do not reboot the host
      --no-ccs             Skip the host kernel CCS parameter step
      --no-blacklist-xe    Do not add module_blacklist=xe to the kernel cmdline
      --hostpci <entry>    Select a hostpci entry if multiple are present
                           (e.g. hostpci0)
      --rom-file <path>    Use an existing Intel GOP EFI file instead of
                           extracting it from the host BIOS
      --rom-name <name>    ROM file name passed to romfile= (default:
                           Intelgopdriver_desktop.efi)
      --bios-device <dev>  SPI BIOS character device (default: /dev/mtd0)
      --verify             Read-only verification of host, VM and Windows guest
      --keep-temp          Keep temporary extraction files in /tmp
  -h, --help               Show this help
  -V, --version            Show script version

Typical usage:
  sudo ./fix-i915-sriov-code43.sh 101 --dry-run
  sudo ./fix-i915-sriov-code43.sh 101
  sudo ./fix-i915-sriov-code43.sh 101 --yes
  sudo ./fix-i915-sriov-code43.sh 101 --verify

Note:
  Rebooting the host interrupts the network if another VM is the router. Make sure
  you have direct access to the PVE host, and ensure the target VM has onboot=1 or
  start it manually after the reboot.
EOF
}

need_arg() {
  [[ $# -ge 2 ]] || die "Option $1 requires a value"
}

parse_args() {
  while [[ $# -gt 0 ]]; do
    case "$1" in
      -h|--help) usage; exit 0 ;;
      -V|--version) echo "$SCRIPT_VERSION"; exit 0 ;;
      -n|--dry-run) DRY_RUN=1; shift ;;
      -y|--yes) ASSUME_YES=1; shift ;;
      --no-reboot) NO_REBOOT=1; shift ;;
      --no-ccs) NO_CCS=1; shift ;;
      --no-blacklist-xe) NO_BLACKLIST_XE=1; shift ;;
      --verify) VERIFY_ONLY=1; shift ;;
      --keep-temp) KEEP_TEMP=1; shift ;;
      --hostpci) need_arg "$@"; HOSTPCI_KEY="$2"; shift 2 ;;
      --rom-file) need_arg "$@"; ROM_FILE="$2"; shift 2 ;;
      --rom-name) need_arg "$@"; ROM_NAME="$2"; shift 2 ;;
      --bios-device) need_arg "$@"; BIOS_DEV="$2"; shift 2 ;;
      -*) die "Unknown option: $1 (use --help)" ;;
      *)
        if [[ -z "$VMID" && "$1" =~ ^[0-9]+$ ]]; then
          VMID="$1"; shift
        else
          die "Unexpected argument: $1 (use --help)"
        fi
        ;;
    esac
  done
  [[ -n "$VMID" ]] || die "VMID is required (e.g. $0 101)"
  [[ "$VMID" =~ ^[0-9]+$ ]] || die "VMID must be numeric: $VMID"
  [[ -n "$ROM_NAME" && "$ROM_NAME" != */* ]] || die "--rom-name must be a plain file name without '/'"
  if [[ -n "$HOSTPCI_KEY" && ! "$HOSTPCI_KEY" =~ ^hostpci[0-9]+$ ]]; then
    die "--hostpci must look like hostpci0"
  fi
  if [[ -n "$ROM_FILE" ]]; then
    [[ -f "$ROM_FILE" ]] || die "ROM file not found: $ROM_FILE"
    [[ -r "$ROM_FILE" ]] || die "ROM file not readable: $ROM_FILE"
  fi
}

require_root_and_tools() {
  [[ "$(id -u)" -eq 0 ]] || die "Run this script as root on the Proxmox VE host."
  local t
  for t in qm lspci python3; do
    command -v "$t" >/dev/null 2>&1 || die "Required command not found: $t"
  done
}

backup_file() {
  local src="$1"
  [[ -e "$src" ]] || return 0
  if (( DRY_RUN )); then
    return 0
  fi
  if [[ -z "$BACKUP_DIR" ]]; then
    BACKUP_DIR="$BACKUP_ROOT/$(date +%Y%m%d-%H%M%S)"
    mkdir -p -- "$BACKUP_DIR"
  fi
  cp -a -- "$src" "$BACKUP_DIR/$(basename "$src")"
}

hostpci_pci_address() {
  local val="$1" addr full
  addr="${val%%,*}"
  if [[ ! "$addr" =~ ^([0-9a-fA-F]{4}:)?[0-9a-fA-F]{2}:[0-9a-fA-F]{2}\.[0-9a-fA-F]$ ]]; then
    return 1
  fi
  if [[ "$addr" == *:*:* ]]; then
    full="$addr"
  else
    full="0000:$addr"
  fi
  printf '%s\n' "$full" | tr 'A-F' 'a-f'
}

hostpci_is_intel_vga() {
  local val="$1" full dev vendor class
  full="$(hostpci_pci_address "$val")" || return 1
  dev="/sys/bus/pci/devices/$full"
  [[ -d "$dev" ]] || return 1
  vendor="$(cat "$dev/vendor" 2>/dev/null || true)"
  class="$(cat "$dev/class" 2>/dev/null || true)"
  [[ "$vendor" == "0x8086" && "$class" == "0x030000" ]]
}

detect_target_hostpci() {
  local conf line key val matches="" count=0
  conf="$(qm config "$VMID")"
  if [[ -n "$HOSTPCI_KEY" ]]; then
    line="$(printf '%s\n' "$conf" | grep -E "^${HOSTPCI_KEY}:" | head -n1 || true)"
    [[ -n "$line" ]] || die "VM $VMID has no $HOSTPCI_KEY entry"
    val="${line#*:}"
    val="${val#"${val%%[![:space:]]*}"}"
    HOSTPCI_VALUE="$val"
    TARGET_PCI="$(hostpci_pci_address "$val")" || die "Cannot parse PCI address from $HOSTPCI_KEY: $val"
    hostpci_is_intel_vga "$val" || die "$HOSTPCI_KEY ($TARGET_PCI) is not an Intel VGA device (vendor 0x8086, class 0x030000)."
    return 0
  fi
  while IFS= read -r line; do
    if [[ "$line" =~ ^(hostpci[0-9]+):[[:space:]]*(.+)$ ]]; then
      key="${BASH_REMATCH[1]}"
      val="${BASH_REMATCH[2]}"
      if hostpci_is_intel_vga "$val"; then
        count=$((count + 1))
        if (( count == 1 )); then
          HOSTPCI_KEY="$key"
          HOSTPCI_VALUE="$val"
        fi
        matches+="$key=$val"$'\n'
      fi
    fi
  done <<< "$conf"
  if (( count == 0 )); then
    die "No Intel VGA passthrough (hostpci*) found for VM $VMID. Expected an Intel VGA PCI device (8086, class 0x030000)."
  fi
  if (( count > 1 )); then
    die "Multiple Intel VGA passthrough entries found for VM $VMID:
${matches}Use --hostpci <hostpciN> to choose one."
  fi
  TARGET_PCI="$(hostpci_pci_address "$HOSTPCI_VALUE")" || die "Cannot parse PCI address from $HOSTPCI_KEY: $HOSTPCI_VALUE"
}

validate_gop_efi() {
  local f="$1"
  [[ -f "$f" ]] || return 1
  python3 - "$f" <<'PY'
import struct, sys
p = sys.argv[1]
try:
    d = open(p, 'rb').read()
except Exception:
    sys.exit(1)
if len(d) < 0x100 or d[:2] != b'MZ':
    sys.exit(1)
e = struct.unpack_from('<I', d, 0x3c)[0]
if e + 24 > len(d) or d[e:e+4] != b'PE\0\0':
    sys.exit(1)
machine = struct.unpack_from('<H', d, e + 4)[0]
if machine not in (0x8664, 0x014c):
    sys.exit(1)
opt = e + 24
if opt + 70 > len(d):
    sys.exit(1)
magic = struct.unpack_from('<H', d, opt)[0]
if magic not in (0x10b, 0x20b):
    sys.exit(1)
subsystem = struct.unpack_from('<H', d, opt + 68)[0]
if subsystem != 11:
    sys.exit(1)
if 'Intel(R) GOP Driver'.encode('utf-16le') not in d:
    sys.exit(1)
sys.exit(0)
PY
}

configure_romfile() {
  local key="$1" val="$2" newval
  newval="$(python3 - "$val" "$ROM_NAME" <<'PY'
import sys
val, romname = sys.argv[1], sys.argv[2]
parts = val.split(',')
out = []
replaced = False
for p in parts:
    if p.startswith('romfile='):
        out.append('romfile=' + romname)
        replaced = True
    else:
        out.append(p)
if not replaced:
    out.append('romfile=' + romname)
sys.stdout.write(','.join(out))
PY
)"
  if [[ "$newval" == "$val" ]]; then
    ok "VM $VMID $HOSTPCI_KEY already has romfile=$ROM_NAME"
    return 0
  fi
  info "VM $VMID $HOSTPCI_KEY: setting romfile=$ROM_NAME"
  info "  old: $val"
  info "  new: $newval"
  if (( DRY_RUN )); then
    info "[dry-run] qm set $VMID --$key '$newval'"
    VM_CFG_CHANGED=1
    return 0
  fi
  backup_file "/etc/pve/qemu-server/${VMID}.conf"
  qm set "$VMID" "--$key" "$newval" >/dev/null
  VM_CFG_CHANGED=1
  ok "Updated VM $VMID $key (backup: $BACKUP_DIR)"
}

install_gop_rom() {
  local dest="$ROM_DIR/$ROM_NAME"
  if [[ -n "$ROM_FILE" ]]; then
    validate_gop_efi "$ROM_FILE" || die "ROM file is not a valid Intel GOP EFI driver: $ROM_FILE"
    info "Using provided GOP ROM: $ROM_FILE"
    if (( DRY_RUN )); then
      info "[dry-run] install $ROM_FILE -> $dest"
    else
      install -d -- "$ROM_DIR"
      install -o root -g root -m 0644 -- "$ROM_FILE" "$dest"
      ok "Installed GOP ROM: $dest"
    fi
    ROM_INSTALLED=1
    return 0
  fi
  if [[ -f "$dest" ]]; then
    if validate_gop_efi "$dest"; then
      ok "GOP ROM already installed: $dest"
      return 0
    else
      warn "Existing $dest is not a valid Intel GOP EFI driver; it will be replaced"
    fi
  fi
  [[ "$(uname -m)" == "x86_64" ]] || die "Automatic BIOS extraction supports x86_64 only; use --rom-file on other architectures."
  [[ -r "$BIOS_DEV" ]] || die "Cannot read BIOS device $BIOS_DEV. Use --rom-file /path/to/IntelGOP.efi or --bios-device /dev/mtdX."
  TEMP_DIR="$(mktemp -d /tmp/pve-i915-sriov-fixer.XXXXXX)"
  local bios="$TEMP_DIR/bios.bin"
  info "Dumping SPI BIOS from $BIOS_DEV ..."
  dd if="$BIOS_DEV" of="$bios" bs=1M status=none || die "Failed to dump BIOS device $BIOS_DEV"
  info "BIOS dump size: $(stat -c%s "$bios") bytes"
  local extractor=""
  if command -v uefiextract >/dev/null 2>&1; then
    extractor="$(command -v uefiextract)"
  else
    command -v curl >/dev/null 2>&1 || die "curl is required to download UEFIExtract; install curl or place a 'uefiextract' binary in PATH."
    info "Downloading UEFIExtract $UEFIEXTRACT_VERSION ..."
    local zip="$TEMP_DIR/uefiextract.zip"
    if ! curl -fsSL --retry 3 --max-time 120 -o "$zip" "$UEFIEXTRACT_URL"; then
      die "Failed to download UEFIExtract. Check network access or place a 'uefiextract' binary in PATH."
    fi
    mkdir -p -- "$TEMP_DIR/uefitool"
    python3 -m zipfile -e "$zip" "$TEMP_DIR/uefitool" || die "Failed to extract UEFIExtract archive"
    chmod +x -- "$TEMP_DIR/uefitool/uefiextract" || die "uefiextract binary not found in archive"
    extractor="$TEMP_DIR/uefitool/uefiextract"
  fi
  info "Parsing BIOS and extracting Intel GOP driver ..."
  "$extractor" "$bios" >/dev/null 2>&1 || true
  local dumpdir="$bios.dump"
  [[ -d "$dumpdir" ]] || die "UEFIExtract did not produce a dump directory ($dumpdir)"
  local candidate="$TEMP_DIR/gop.efi"
  if ! python3 - "$dumpdir" "$candidate" <<'PY'
import os, sys
root, out = sys.argv[1], sys.argv[2]
pat = 'Intel(R) GOP Driver'.encode('utf-16le')
for dp, dn, fn in os.walk(root):
    for name in fn:
        p = os.path.join(dp, name)
        try:
            d = open(p, 'rb').read()
        except Exception:
            continue
        if len(d) < 0x100 or d[:2] != b'MZ' or pat not in d:
            continue
        e = int.from_bytes(d[0x3c:0x40], 'little')
        if e + 24 > len(d) or d[e:e+4] != b'PE\0\0':
            continue
        if int.from_bytes(d[e+4:e+6], 'little') not in (0x8664, 0x014c):
            continue
        opt = e + 24
        if int.from_bytes(d[opt:opt+2], 'little') not in (0x10b, 0x20b):
            continue
        if int.from_bytes(d[opt+68:opt+70], 'little') != 11:
            continue
        with open(out, 'wb') as f:
            f.write(d)
        sys.exit(0)
sys.exit(1)
PY
  then
    die "Could not find a valid Intel GOP EFI driver in the BIOS image"
  fi
  validate_gop_efi "$candidate" || die "Extracted GOP candidate failed validation"
  local sha
  sha="$(sha256sum "$candidate" | awk '{print $1}')"
  info "Extracted Intel GOP driver: $(stat -c%s "$candidate") bytes, sha256 $sha"
  if (( DRY_RUN )); then
    info "[dry-run] install $candidate -> $dest"
  else
    install -d -- "$ROM_DIR"
    install -o root -g root -m 0644 -- "$candidate" "$dest"
    ok "Installed GOP ROM: $dest"
  fi
  ROM_INSTALLED=1
}

ensure_cmdline_file() {
  local mode="$1" file="$2"
  shift 2
  local out
  if ! out="$(python3 - "$mode" "$file" "$DRY_RUN" "$@" <<'PY'
import re, sys
mode, path, dry = sys.argv[1], sys.argv[2], sys.argv[3] == '1'
params = sys.argv[4:]

def update_tokens(tokens, params):
    tokens = list(tokens)
    for p in params:
        key = p.split('=', 1)[0]
        idx = None
        for i, t in enumerate(tokens):
            if t.split('=', 1)[0] == key:
                idx = i
                break
        if idx is None:
            tokens.append(p)
        elif tokens[idx] != p:
            if key == 'module_blacklist':
                items = tokens[idx].split('=', 1)[1].split(',')
                val = p.split('=', 1)[1]
                if val not in items:
                    items.append(val)
                tokens[idx] = key + '=' + ','.join(items)
            else:
                tokens[idx] = p
    return tokens

s = open(path).read()
if mode == 'grub':
    found = False
    changed = False
    out = []
    for line in s.splitlines(keepends=True):
        raw = line.rstrip('\r\n')
        nl = line[len(raw):]
        m = re.match(r'^(GRUB_CMDLINE_LINUX_DEFAULT=")(.*)(")$', raw)
        if m:
            found = True
            old = m.group(2).split()
            new = update_tokens(old, params)
            if new != old:
                changed = True
            out.append(m.group(1) + ' '.join(new) + m.group(3) + nl)
        else:
            out.append(line)
    if not found:
        sys.stderr.write('GRUB_CMDLINE_LINUX_DEFAULT not found\n')
        sys.exit(2)
    if changed and not dry:
        open(path, 'w').write(''.join(out))
    print('changed' if changed else 'unchanged')
else:
    lines = s.split()
    new = update_tokens(lines, params)
    if new == lines:
        print('unchanged')
    else:
        if not dry:
            open(path, 'w').write(' '.join(new) + '\n')
        print('changed')
PY
)"; then
    die "Failed to update kernel command line in $file"
  fi
  if [[ "$out" == "changed" ]]; then
    KERNEL_CFG_CHANGED=1
    info "Kernel command line updated in $file"
  else
    info "Kernel command line already has the required parameters in $file"
  fi
}

configure_host_kernel() {
  if (( NO_CCS )); then
    info "Skipping host kernel CCS step (--no-ccs)"
    return 0
  fi
  if [[ ! -e /sys/module/i915/parameters/xelp_enable_ccs ]]; then
    warn "i915 does not expose xelp_enable_ccs; skipping host kernel CCS step."
    return 0
  fi
  CCS_ENABLED=1
  local params=("i915.xelp_enable_ccs=1")
  if (( ! NO_BLACKLIST_XE )); then
    params+=("module_blacklist=xe")
  fi
  if [[ -f /etc/kernel/cmdline ]]; then
    backup_file /etc/kernel/cmdline
    ensure_cmdline_file plain /etc/kernel/cmdline "${params[@]}"
    if (( ! DRY_RUN )) && (( KERNEL_CFG_CHANGED )); then
      if command -v proxmox-boot-tool >/dev/null 2>&1; then
        info "Refreshing systemd-boot entries ..."
        proxmox-boot-tool refresh >/dev/null || die "proxmox-boot-tool refresh failed"
      else
        warn "proxmox-boot-tool not found; refresh your bootloader manually."
      fi
    elif (( DRY_RUN )) && (( KERNEL_CFG_CHANGED )); then
      info "[dry-run] proxmox-boot-tool refresh"
    fi
  elif [[ -f /etc/default/grub ]]; then
    backup_file /etc/default/grub
    ensure_cmdline_file grub /etc/default/grub "${params[@]}"
    if (( ! DRY_RUN )); then
      info "Running update-grub ..."
      update-grub >/dev/null || die "update-grub failed"
      local kver
      kver="$(uname -r)"
      info "Updating initramfs for kernel $kver ..."
      update-initramfs -u -k "$kver" >/dev/null || die "update-initramfs failed"
    else
      if (( KERNEL_CFG_CHANGED )); then
        info "[dry-run] update-grub && update-initramfs -u -k $(uname -r)"
      else
        info "[dry-run] bootloader update not needed"
      fi
    fi
  else
    die "Unsupported bootloader: neither /etc/kernel/cmdline nor /etc/default/grub exists."
  fi
}

running_has_param() {
  tr ' ' '\n' < /proc/cmdline | grep -Fxq "$1"
}

xe_loaded_now() {
  lsmod | awk 'NR>1 {print $1}' | grep -Fxq xe
}

vm_is_running() {
  [[ "$(qm status "$VMID" 2>/dev/null || true)" == "status: running" ]]
}

vm_qemu_has_romfile() {
  local pid
  pid="$(cat "/var/run/qemu-server/${VMID}.pid" 2>/dev/null || true)"
  [[ -n "$pid" && -r "/proc/$pid/cmdline" ]] || return 1
  tr '\0' '\n' < "/proc/$pid/cmdline" | grep -Fq "romfile=$ROM_DIR/$ROM_NAME"
}

restart_vm() {
  info "Restarting VM $VMID ..."
  qm shutdown "$VMID" --timeout 60 --forceStop 1 >/dev/null 2>&1 || true
  local i
  for i in $(seq 1 30); do
    if [[ "$(qm status "$VMID" 2>/dev/null || true)" == "status: stopped" ]]; then
      break
    fi
    sleep 1
  done
  if [[ "$(qm status "$VMID" 2>/dev/null || true)" != "status: stopped" ]]; then
    qm stop "$VMID" >/dev/null 2>&1 || true
    sleep 2
  fi
  qm start "$VMID" >/dev/null || die "Failed to start VM $VMID"
  sleep 3
  ok "VM $VMID restarted: $(qm status "$VMID" 2>/dev/null || true)"
}

vpass() { printf '  [PASS] %s\n' "$*"; }
vfail() { printf '  [FAIL] %s\n' "$*"; VERIFY_FAILS=$((VERIFY_FAILS + 1)); }
vwarn() { printf '  [WARN] %s\n' "$*"; }

verify_guest_gpu() {
  if ! qm guest cmd "$VMID" get-osinfo 2>/dev/null | grep -q 'mswindows'; then
    vwarn "Guest agent not available or guest is not Windows; skipping in-guest GPU check."
    return 0
  fi
  if [[ ! -S "/var/run/qemu-server/${VMID}.qga" ]]; then
    vwarn "QGA socket not found; skipping in-guest GPU check."
    return 0
  fi
  local ps enc
  ps="$(cat <<'PS'
$ErrorActionPreference='SilentlyContinue'
$v = Get-CimInstance Win32_VideoController | Where-Object { $_.PNPDeviceID -like 'PCI\VEN_8086*' } | Select-Object -First 1
$svc = Get-Service igfxn -ErrorAction SilentlyContinue
$lines = New-Object System.Collections.ArrayList
if ($v) {
  [void]$lines.Add('FOUND=1')
  [void]$lines.Add('NAME=' + $v.Name)
  [void]$lines.Add('STATUS=' + $v.Status)
  [void]$lines.Add('CONFIG_ERROR=' + $v.ConfigManagerErrorCode)
  [void]$lines.Add('DRIVER=' + $v.DriverVersion)
} else {
  [void]$lines.Add('FOUND=0')
}
if ($svc) { [void]$lines.Add('SERVICE_STATUS=' + [string]$svc.Status) } else { [void]$lines.Add('SERVICE_STATUS=N/A') }
[IO.File]::WriteAllText('C:\Windows\Temp\pve_i915_verify.txt', ($lines -join [string][char]10), (New-Object System.Text.UTF8Encoding($false)))
PS
)"
  enc="$(printf '%s' "$ps" | python3 -c 'import sys, base64; data = sys.stdin.buffer.read().decode("utf-8").encode("utf-16le"); print(base64.b64encode(data).decode())')"
  qm guest exec "$VMID" --timeout 100 -- powershell.exe -NoProfile -NonInteractive -EncodedCommand "$enc" >/dev/null 2>&1 || true
  local result=""
  if ! result="$(python3 - "$VMID" <<'PY'
import base64, json, socket, sys, time
vmid = sys.argv[1]
path = r'C:\Windows\Temp\pve_i915_verify.txt'
s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
s.settimeout(10)
s.connect(f'/var/run/qemu-server/{vmid}.qga')
f = s.makefile('rwb')
def call(cmd, args=None):
    o = {'execute': cmd}
    if args is not None:
        o['arguments'] = args
    f.write((json.dumps(o) + '\n').encode())
    f.flush()
    while True:
        line = f.readline()
        if not line:
            raise EOFError('QGA socket closed')
        line = line.strip(b'\xff').strip()
        if not line:
            continue
        try:
            r = json.loads(line.decode())
        except Exception:
            continue
        if 'return' in r or 'error' in r:
            return r
call('guest-sync-delimited', {'id': 4242})
last = None
for _ in range(30):
    r = call('guest-file-open', {'path': path, 'mode': 'r'})
    if 'return' in r:
        h = r['return']
        data = b''
        while True:
            rr = call('guest-file-read', {'handle': h, 'count': 1048576})
            res = rr.get('return')
            if not res:
                break
            data += base64.b64decode(res['buf-b64'])
            if res.get('eof'):
                break
        call('guest-file-close', {'handle': h})
        sys.stdout.buffer.write(data)
        sys.exit(0)
    last = r
    time.sleep(0.5)
sys.stderr.write('guest-file-open failed: %r\n' % (last,))
sys.exit(1)
PY
)"; then
    vwarn "Could not read verification file from the Windows guest (guest agent unavailable?)"
    return 0
  fi
  local found="" name="" status="" cfg="" drv="" svc="" key val
  while IFS='=' read -r key val; do
    case "$key" in
      FOUND) found="$val" ;;
      NAME) name="$val" ;;
      STATUS) status="$val" ;;
      CONFIG_ERROR) cfg="$val" ;;
      DRIVER) drv="$val" ;;
      SERVICE_STATUS) svc="$val" ;;
    esac
  done <<< "$result"
  if [[ "$found" != "1" ]]; then
    vfail "No Intel PCI video controller found in the Windows guest"
  elif [[ "$cfg" == "0" && "$status" == "OK" ]]; then
    vpass "Windows guest GPU OK: $name (driver $drv, service $svc)"
  else
    vfail "Windows guest GPU still reports a problem: $name status=$status config_error=$cfg service=$svc"
  fi
  qm guest exec "$VMID" --timeout 20 -- cmd.exe /c del 'C:\Windows\Temp\pve_i915_verify.txt' >/dev/null 2>&1 || true
}

run_verify() {
  VERIFY_FAILS=0
  info "Verifying VM $VMID (target $HOSTPCI_KEY = $TARGET_PCI, ROM $ROM_NAME)"
  if [[ -f "$ROM_DIR/$ROM_NAME" ]] && validate_gop_efi "$ROM_DIR/$ROM_NAME"; then
    vpass "GOP ROM installed and valid: $ROM_DIR/$ROM_NAME"
  else
    vfail "GOP ROM missing or invalid: $ROM_DIR/$ROM_NAME"
  fi
  if [[ ",$HOSTPCI_VALUE," == *",romfile=$ROM_NAME,"* ]]; then
    vpass "VM config $HOSTPCI_KEY has romfile=$ROM_NAME"
  else
    vfail "VM config $HOSTPCI_KEY lacks romfile=$ROM_NAME (current: $HOSTPCI_VALUE)"
  fi
  if (( NO_CCS )); then
    vwarn "Host kernel CCS checks skipped (--no-ccs)"
  elif [[ -e /sys/module/i915/parameters/xelp_enable_ccs ]]; then
    if [[ "$(cat /sys/module/i915/parameters/xelp_enable_ccs 2>/dev/null || true)" == "1" ]]; then
      vpass "i915 xelp_enable_ccs=1"
    else
      vfail "i915 xelp_enable_ccs is not 1 (host reboot required?)"
    fi
    if running_has_param "i915.xelp_enable_ccs=1"; then
      vpass "Running kernel cmdline contains i915.xelp_enable_ccs=1"
    else
      vfail "Running kernel cmdline lacks i915.xelp_enable_ccs=1"
    fi
    if running_has_param "module_blacklist=xe"; then
      vpass "Running kernel cmdline contains module_blacklist=xe"
    else
      vfail "Running kernel cmdline lacks module_blacklist=xe"
    fi
    if xe_loaded_now; then
      vfail "xe kernel module is loaded (module_blacklist=xe is not effective)"
    else
      vpass "xe kernel module is not loaded"
    fi
  else
    vwarn "i915 does not expose xelp_enable_ccs; skipping host kernel CCS checks"
  fi
  if vm_is_running; then
    vpass "VM $VMID is running"
    if vm_qemu_has_romfile; then
      vpass "QEMU process uses romfile=$ROM_DIR/$ROM_NAME"
    else
      vfail "QEMU process does not use romfile=$ROM_DIR/$ROM_NAME (VM may need a restart)"
    fi
    local drv
    drv="$(basename "$(readlink -f "/sys/bus/pci/devices/$TARGET_PCI/driver" 2>/dev/null || echo none)")"
    if [[ "$drv" == "vfio-pci" ]]; then
      vpass "VF $TARGET_PCI is bound to vfio-pci"
    else
      vfail "VF $TARGET_PCI is bound to ${drv:-nothing}, expected vfio-pci"
    fi
    verify_guest_gpu
  else
    vfail "VM $VMID is not running"
  fi
  echo
  if (( VERIFY_FAILS > 0 )); then
    printf '[FAIL] %d check(s) failed.\n' "$VERIFY_FAILS"
    return 1
  fi
  printf '[PASS] All checks passed.\n'
  return 0
}

main() {
  parse_args "$@"
  require_root_and_tools
  qm config "$VMID" >/dev/null 2>&1 || die "VM $VMID not found on this PVE host."
  detect_target_hostpci
  local i915ver=""
  i915ver="$(modinfo -F version i915 2>/dev/null || true)"
  if [[ "$i915ver" == *sriov* ]]; then
    info "Host i915 driver: $i915ver"
  else
    warn "Host i915 module version is '${i915ver:-unknown}', not an i915-sriov-dkms build; continuing anyway."
  fi
  info "Target VM: $VMID, Intel VGA passthrough: $HOSTPCI_KEY ($TARGET_PCI)"

  if (( VERIFY_ONLY )); then
    if run_verify; then
      exit 0
    else
      exit 1
    fi
  fi

  info "Step B: ensure VM $VMID $HOSTPCI_KEY references romfile=$ROM_NAME"
  configure_romfile "$HOSTPCI_KEY" "$HOSTPCI_VALUE"

  info "Step A: ensure Intel GOP ROM is installed as $ROM_DIR/$ROM_NAME"
  install_gop_rom

  info "Step C: ensure host kernel has i915.xelp_enable_ccs=1 (and module_blacklist=xe)"
  configure_host_kernel

  local need_host_reboot=0 need_vm_restart=0
  if (( CCS_ENABLED )); then
    if (( KERNEL_CFG_CHANGED )); then
      need_host_reboot=1
    fi
    if [[ "$(cat /sys/module/i915/parameters/xelp_enable_ccs 2>/dev/null || true)" != "1" ]]; then
      need_host_reboot=1
    fi
    if ! running_has_param "i915.xelp_enable_ccs=1"; then
      need_host_reboot=1
    fi
    if (( ! NO_BLACKLIST_XE )); then
      if ! running_has_param "module_blacklist=xe"; then
        need_host_reboot=1
      fi
      if xe_loaded_now; then
        need_host_reboot=1
      fi
    fi
  fi
  if (( need_host_reboot == 0 )); then
    if (( VM_CFG_CHANGED || ROM_INSTALLED )); then
      need_vm_restart=1
    fi
    if vm_is_running && ! vm_qemu_has_romfile; then
      need_vm_restart=1
    fi
  fi

  if (( DRY_RUN )); then
    local rb="no" vmr="no"
    if (( need_host_reboot )); then rb="yes"; fi
    if (( need_vm_restart )); then vmr="yes"; fi
    echo
    info "Dry run complete. No changes were made."
    info "Host reboot needed: $rb"
    info "VM restart needed (when no host reboot): $vmr"
    exit 0
  fi

  local onboot=""
  onboot="$(qm config "$VMID" | awk -F': ' '/^onboot:/{print $2}' | head -n1 || true)"
  if (( need_host_reboot )) && [[ "$onboot" != "1" ]]; then
    warn "VM $VMID does not have onboot=1; it will not start automatically after the host reboot."
  fi

  if (( need_host_reboot )); then
    warn "A host reboot is required to activate the new kernel parameters and GPU ROM configuration."
    if (( NO_REBOOT )); then
      info "Reboot skipped (--no-reboot). Reboot the host manually, then run: $0 $VMID --verify"
      exit 0
    fi
    if (( ! ASSUME_YES )); then
      if [[ ! -t 0 ]]; then
        die "Host reboot required. Re-run with --yes to reboot automatically, or --no-reboot to skip."
      fi
      local ans=""
      read -r -p "Reboot the PVE host now? [y/N] " ans
      if [[ ! "$ans" =~ ^[Yy]$ ]]; then
        info "Skipped reboot. Reboot manually, then run: $0 $VMID --verify"
        exit 0
      fi
    fi
    info "Rebooting PVE host now ..."
    sync
    systemctl reboot
    exit 0
  fi

  if (( need_vm_restart )); then
    info "VM $VMID needs a restart to apply the GPU configuration."
    if (( ! ASSUME_YES )); then
      if [[ ! -t 0 ]]; then
        die "VM restart required. Re-run with --yes to restart VM $VMID automatically."
      fi
      local ans2=""
      read -r -p "Restart VM $VMID now? [y/N] " ans2
      if [[ ! "$ans2" =~ ^[Yy]$ ]]; then
        info "Skipped VM restart. Restart VM $VMID manually, then run: $0 $VMID --verify"
        exit 0
      fi
    fi
    restart_vm
    if run_verify; then
      exit 0
    else
      exit 1
    fi
  fi

  ok "No reboot or VM restart is required."
  info "Run '$0 $VMID --verify' to verify the fix."
  if [[ -n "$BACKUP_DIR" ]]; then
    info "Backups saved under: $BACKUP_DIR"
  fi
}

main "$@"
