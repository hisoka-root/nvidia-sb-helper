#!/usr/bin/env bash
# nvidia-sb-helper — install/update Nvidia drivers and handle Secure Boot signing
# Supports: Fedora (RPM Fusion + akmods), Debian, Ubuntu, Arch (+derivatives), openSUSE
#
# Usage: sudo ./nvidia-sb-helper.sh <command> [--auto]
#   setup          Install the Nvidia driver and set up Secure Boot signing
#   update         Full system update + rebuild/sign Nvidia modules for all kernels
#   sign           Sign any unsigned Nvidia modules for all installed kernels
#   enroll         Create (if needed) and enroll the signing key via MOK
#   status         Show driver, Secure Boot and key status
#   install-hook   Install weekly auto-update timer + kernel-install signing hooks
#
# --version prints the version.
# --auto = non-interactive (for timers); never prompts, never reboots.
# Env: NVIDIA_ARCH_PKG=nvidia-open-dkms  (Arch: pick a different driver package)

set -Eeuo pipefail

VERSION="1.0.1"
KEY_DIR=/var/lib/nvidia-sb
KEY_PRIV=$KEY_DIR/MOK.priv
KEY_DER=$KEY_DIR/MOK.der
FEDORA_DER=/etc/pki/akmods/certs/public_key.der
LOG=/var/log/nvidia-sb-helper.log
SELF_INSTALL=/usr/local/sbin/nvidia-sb-helper
AUTO=0
REBOOT_NEEDED=0

log()  { printf '[%s] %s\n' "$(date '+%F %T')" "$*" | tee -a "$LOG" 2>/dev/null || true; }
warn() { log "WARN: $*"; }
die()  { log "ERROR: $*"; exit 1; }
have() { command -v "$1" >/dev/null 2>&1; }

require_root() { [ "$(id -u)" -eq 0 ] || die "Run as root (sudo)."; }

# ---------- detection ----------
detect_distro() {
  [ -r /etc/os-release ] || die "/etc/os-release not found"
  # shellcheck disable=SC1091
  . /etc/os-release
  local ids=" ${ID:-} ${ID_LIKE:-} "
  case "$ids" in
    *" rhel "*|*" centos "*|*" rocky "*|*" almalinux "*) die "RHEL-family distros (${PRETTY_NAME:-$ID}) are not supported." ;;
    *" fedora "*)                 FAMILY=fedora ;;
    *" arch "*)                   FAMILY=arch ;;
    *" ubuntu "*)                 FAMILY=ubuntu ;;
    *" debian "*)                 FAMILY=debian ;;
    *" suse "*|*" opensuse "*)    FAMILY=suse ;;
    *) die "Unsupported distro: ${PRETTY_NAME:-unknown}" ;;
  esac
}

sb_enabled() { have mokutil && mokutil --sb-state 2>/dev/null | grep -qi 'SecureBoot enabled'; }
sb_state()   { have mokutil && mokutil --sb-state 2>/dev/null | head -1 || echo "unknown (mokutil missing)"; }
installed_kernels() {
  local d
  for d in /lib/modules/*/; do
    [ -f "${d}modules.dep" ] && basename "$d"
  done
  return 0
}
key_enrolled() { have mokutil && mokutil --test-key "$1" 2>/dev/null | grep -qi 'already enrolled'; }

# ---------- key management (non-Fedora / generic) ----------
gen_key() {
  have openssl || die "openssl is required"
  if [ -s "$KEY_PRIV" ] && [ -s "$KEY_DER" ]; then
    local cert_pub key_pub
    cert_pub=$(openssl x509 -in "$KEY_DER" -pubkey -noout 2>/dev/null || true)
    key_pub=$(openssl pkey -in "$KEY_PRIV" -pubout 2>/dev/null || true)
    [ -n "$cert_pub" ] && [ "$cert_pub" = "$key_pub" ] && return 0
  fi
  mkdir -p "$KEY_DIR"; chmod 700 "$KEY_DIR"
  log "Generating module signing key in $KEY_DIR"
  openssl req -new -x509 -newkey rsa:2048 -sha256 -nodes -days 36500 \
    -outform DER -keyout "$KEY_PRIV" -out "$KEY_DER" \
    -subj "/CN=$(hostname) Nvidia Module Signing/" \
    -addext "keyUsage=digitalSignature" \
    -addext "extendedKeyUsage=codeSigning" \
    -addext "basicConstraints=critical,CA:FALSE" 2>/dev/null
  chmod 600 "$KEY_PRIV"; chmod 644 "$KEY_DER"
}

enroll_key() {  # $1 = DER cert path
  local der=$1
  sb_enabled || { log "Secure Boot is off; no enrollment needed."; return 0; }
  have mokutil || die "mokutil is required"
  if key_enrolled "$der"; then log "Key already enrolled."; return 0; fi
  if [ "$AUTO" -eq 1 ]; then
    warn "Key not enrolled; run '$0 enroll' interactively."; return 0
  fi
  log "Enrolling key. You'll be asked for a ONE-TIME password."
  log "On next reboot: blue MOK screen -> Enroll MOK -> Continue -> Yes -> enter that password."
  mokutil --import "$der" || die "mokutil --import failed for $der"
  REBOOT_NEEDED=1
}

# DKMS (Debian/Arch/etc.) signs automatically if pointed at our key
configure_dkms_signing() {
  [ -d /etc/dkms ] || return 0
  mkdir -p /etc/dkms/framework.conf.d
  cat > /etc/dkms/framework.conf.d/nvidia-sb.conf <<EOF
mok_signing_key="$KEY_PRIV"
mok_certificate="$KEY_DER"
EOF
  log "Configured DKMS to sign with $KEY_DER"
}

# ---------- generic module signer ----------
SIGN_TMP=()
cleanup_sign_tmp() {
  if [ "${#SIGN_TMP[@]}" -gt 0 ]; then
    rm -f "${SIGN_TMP[@]}"
  fi
}
trap cleanup_sign_tmp EXIT

find_sign_file() {
  local k=$1 c
  for c in \
    "/usr/src/kernels/$k/scripts/sign-file" \
    "/usr/lib/modules/$k/build/scripts/sign-file" \
    "/usr/src/linux-headers-$k/scripts/sign-file" \
    /usr/lib/linux-kbuild-*/scripts/sign-file \
    /usr/src/linux-*/scripts/sign-file; do
    [ -x "$c" ] && { echo "$c"; return 0; }
  done
  command -v kmodsign 2>/dev/null || return 1
}

sign_one() {  # $1 module file, $2 sign tool, $3 our signer (CN)
  local f=$1 tool=$2 our_signer=${3:-} comp="" tmp out cur
  case "$f" in *.xz) comp=xz;; *.zst) comp=zst;; *.gz) comp=gz;; esac
  tmp=$(mktemp); out=$(mktemp)
  SIGN_TMP=("$tmp" "$out")
  cur=$(modinfo -F signer "$f" 2>/dev/null || true)
  if [ -n "$cur" ] && [ -n "$our_signer" ] && [ "$cur" = "$our_signer" ]; then
    rm -f "$tmp" "$out"; SIGN_TMP=(); return 0   # already signed with our key
  fi
  case "$comp" in
    xz)  xz -dc "$f" >"$tmp" ;;
    zst) zstd -dcq "$f" >"$tmp" ;;
    gz)  gzip -dc "$f" >"$tmp" ;;
    *)   cp "$f" "$tmp" ;;
  esac
  "$tool" sha256 "$KEY_PRIV" "$KEY_DER" "$tmp"
  case "$comp" in
    xz)  xz -c --check=crc32 "$tmp" >"$out" ;;
    zst) zstd -qc "$tmp" >"$out" ;;
    gz)  gzip -c "$tmp" >"$out" ;;
    *)   cp "$tmp" "$out" ;;
  esac
  cat "$out" >"$f"
  rm -f "$tmp" "$out"; SIGN_TMP=()
  log "Signed $f"
}

cmd_sign() {
  if [ "$FAMILY" = fedora ]; then
    # akmods signs on build; just make sure everything's built
    local k
    for k in $(installed_kernels); do akmods --force --kernels "$k" || warn "akmods failed for $k"; done
    return 0
  fi
  gen_key
  local k tool f n=0 signer
  signer=$(openssl x509 -in "$KEY_DER" -noout -subject -nameopt RFC2253 2>/dev/null | sed -n 's/^subject= *CN=//p' || true)
  for k in $(installed_kernels); do
    mapfile -t mods < <(find "/lib/modules/$k" -type f \( -name 'nvidia*.ko' -o -name 'nvidia*.ko.*' \) 2>/dev/null)
    [ "${#mods[@]}" -gt 0 ] || continue
    tool=$(find_sign_file "$k") || { warn "No sign-file for $k (install kernel headers)"; continue; }
    for f in "${mods[@]}"; do sign_one "$f" "$tool" "$signer"; n=$((n+1)); done
    depmod "$k" || true
  done
  log "Sign pass complete ($n module file(s) checked)."
}

# ---------- Fedora ----------
fedora_setup() {
  local rel; rel=$(rpm -E %fedora)
  if ! rpm -q rpmfusion-nonfree-release >/dev/null 2>&1; then
    log "Enabling RPM Fusion (free + nonfree)"
    dnf -y install \
      "https://mirrors.rpmfusion.org/free/fedora/rpmfusion-free-release-${rel}.noarch.rpm" \
      "https://mirrors.rpmfusion.org/nonfree/fedora/rpmfusion-nonfree-release-${rel}.noarch.rpm"
  fi
  dnf -y install akmods kmodtool mokutil openssl kernel-devel
  if [ ! -f "$FEDORA_DER" ]; then
    log "Generating akmods signing key"
    kmodgenca -a
  fi
  dnf -y install akmod-nvidia xorg-x11-drv-nvidia-cuda
  enroll_key "$FEDORA_DER"
  fedora_build
}

fedora_build() {
  local k
  for k in $(installed_kernels); do
    log "Building/signing Nvidia module for $k (can take a few minutes)"
    akmods --force --kernels "$k" || warn "akmods failed for $k"
    have dracut && dracut -f --kver "$k" || true
  done
}

fedora_update() {
  dnf -y upgrade --refresh
  fedora_build
}

# ---------- Debian / Ubuntu ----------
debian_setup() {
  export DEBIAN_FRONTEND=noninteractive
  apt-get update
  apt-get -y install mokutil openssl dkms
  if [ "$FAMILY" = ubuntu ]; then
    # Ubuntu ships prebuilt modules signed by Canonical (trusted by shim) — no MOK needed.
    have ubuntu-drivers || apt-get -y install ubuntu-drivers-common
    ubuntu-drivers install
  else
    grep -rqs 'non-free' /etc/apt/sources.list /etc/apt/sources.list.d/ \
      || warn "No 'non-free' component in apt sources; add contrib non-free non-free-firmware first."
    gen_key; configure_dkms_signing
    apt-get -y install "linux-headers-$(dpkg --print-architecture)" nvidia-driver nvidia-kernel-dkms firmware-misc-nonfree
    enroll_key "$KEY_DER"
  fi
}

debian_update() {
  export DEBIAN_FRONTEND=noninteractive
  apt-get update
  apt-get -y upgrade
  [ "$FAMILY" = debian ] && cmd_sign
  return 0
}

# ---------- Arch ----------
arch_setup() {
  gen_key; configure_dkms_signing
  pacman -Sy --noconfirm --needed mokutil openssl dkms
  local pkgs=() k
  for k in $(pacman -Qq | grep -E '^linux(-lts|-zen|-hardened)?$' || true); do pkgs+=("$k-headers"); done
  [ "${#pkgs[@]}" -gt 0 ] || pkgs+=(linux-headers)
  pacman -S --noconfirm --needed "${NVIDIA_ARCH_PKG:-nvidia-dkms}" nvidia-utils "${pkgs[@]}"
  enroll_key "$KEY_DER"
}
arch_update() { pacman -Syu --noconfirm; cmd_sign; }

# ---------- openSUSE ----------
suse_setup() {
  zypper --non-interactive install mokutil openssl
  warn "On openSUSE, add the NVIDIA repo first (https://download.nvidia.com/opensuse/), then:"
  warn "  zypper install nvidia-driver-G06-kmp-default   (modules are signed by SUSE's key)"
  suse_enroll_suse_cert
}
suse_enroll_suse_cert() {
  local c
  for c in /etc/uefi/certs/*.crt; do
    [ -f "$c" ] || continue
    openssl x509 -in "$c" -outform DER -out /tmp/suse-nvidia.der 2>/dev/null || continue
    enroll_key /tmp/suse-nvidia.der
  done
}
suse_update() { zypper --non-interactive refresh; zypper --non-interactive update; }

# ---------- commands ----------
cmd_setup() {
  case "$FAMILY" in
    fedora) fedora_setup ;;
    debian|ubuntu) debian_setup ;;
    arch) arch_setup ;;
    suse) suse_setup ;;
  esac
  [ "$REBOOT_NEEDED" -eq 1 ] && log "REBOOT REQUIRED to finish MOK enrollment." || true
}

cmd_update() {
  log "Updating ($PRETTY_NAME)..."
  case "$FAMILY" in
    fedora) fedora_update ;;
    debian|ubuntu) debian_update ;;
    arch) arch_update ;;
    suse) suse_update ;;
  esac
  local run latest
  run=$(uname -r)
  latest=$(installed_kernels | sort -V | tail -1)
  if [ -n "$latest" ] && [ "$run" != "$latest" ]; then
    log "Newer kernel installed ($latest, running $run) — reboot recommended."
  fi
  sb_enabled && ! key_enrolled "$(active_der)" && warn "Signing key not enrolled — new modules won't load under Secure Boot. Run: $0 enroll"
  log "Update done."
}

active_der() { [ "$FAMILY" = fedora ] && echo "$FEDORA_DER" || echo "$KEY_DER"; }

cmd_enroll() {
  if [ "$FAMILY" = fedora ]; then
    [ -f "$FEDORA_DER" ] || kmodgenca -a
    enroll_key "$FEDORA_DER"
  elif [ "$FAMILY" = ubuntu ]; then
    log "Ubuntu's prebuilt Nvidia modules don't need your own key."
    log "If you use DKMS modules, run: sudo update-secureboot-policy --new-key && sudo update-secureboot-policy --enroll-key"
  else
    gen_key; configure_dkms_signing; enroll_key "$KEY_DER"
  fi
  [ "$REBOOT_NEEDED" -eq 1 ] && log "Reboot now and complete the blue MOK screen." || true
}

cmd_status() {
  echo "Distro:        $PRETTY_NAME ($FAMILY)"
  echo "Kernel:        $(uname -r)"
  echo "Secure Boot:   $(sb_state)"
  local der; der=$(active_der)
  if [ -f "$der" ]; then
    key_enrolled "$der" && echo "Signing key:   $der (enrolled)" || echo "Signing key:   $der (NOT enrolled)"
  else
    echo "Signing key:   none yet"
  fi
  echo "Module ver:    $(modinfo -F version nvidia 2>/dev/null || echo 'not built for this kernel')"
  echo "Module signer: $(modinfo -F signer nvidia 2>/dev/null || echo 'n/a')"
  lsmod | grep -q '^nvidia ' && echo "Loaded:        yes" || echo "Loaded:        no"
  have nvidia-smi && nvidia-smi --query-gpu=name,driver_version --format=csv,noheader 2>/dev/null || true
}

cmd_install_hook() {
  install -m 755 "$(readlink -f "$0")" "$SELF_INSTALL"
  cat > /etc/systemd/system/nvidia-sb-update.service <<EOF
[Unit]
Description=Update Nvidia drivers and sign modules for Secure Boot
After=network-online.target
Wants=network-online.target

[Service]
Type=oneshot
ExecStart=$SELF_INSTALL update --auto
EOF
  cat > /etc/systemd/system/nvidia-sb-update.timer <<EOF
[Unit]
Description=Weekly Nvidia driver update

[Timer]
OnCalendar=weekly
RandomizedDelaySec=1h
Persistent=true

[Install]
WantedBy=timers.target
EOF
  case "$FAMILY" in
    arch)
      mkdir -p /etc/pacman.d/hooks
      cat > /etc/pacman.d/hooks/99-nvidia-sb-sign.hook <<EOF
[Trigger]
Operation = Install
Operation = Upgrade
Type = Package
Target = nvidia*
Target = linux*

[Action]
Description = Signing Nvidia modules for Secure Boot
When = PostTransaction
Exec = $SELF_INSTALL sign --auto
EOF
      ;;
    debian)
      mkdir -p /etc/kernel/postinst.d
      printf '#!/bin/sh\nexec %s sign --auto\n' "$SELF_INSTALL" > /etc/kernel/postinst.d/zz-nvidia-sb-sign
      chmod 755 /etc/kernel/postinst.d/zz-nvidia-sb-sign
      ;;
  esac
  systemctl daemon-reload
  systemctl enable --now nvidia-sb-update.timer
  log "Installed weekly timer (nvidia-sb-update.timer) and signing hooks."
}

# ---------- main ----------
main() {
  local cmd=${1:-help}; shift || true
  [ "${1:-}" = "--auto" ] && AUTO=1
  case "$cmd" in
    version|-v|--version) echo "nvidia-sb-helper $VERSION"; exit 0 ;;
    help|-h|--help) sed -n '2,/^$/{/^$/d;s/^# \{0,1\}//;p}' "$0"; exit 0 ;;
  esac
  require_root
  mkdir -p "$(dirname "$LOG")"; touch "$LOG"
  detect_distro
  case "$cmd" in
    setup)        cmd_setup ;;
    update)       cmd_update ;;
    sign)         cmd_sign ;;
    enroll)       cmd_enroll ;;
    status)       cmd_status ;;
    install-hook) cmd_install_hook ;;
    *) die "Unknown command: $cmd (try --help)" ;;
  esac
}

main "$@"
