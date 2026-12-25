#!/usr/bin/env bash
# nvidia-stack.sh - install NVIDIA driver, CUDA, DOCA, DCGM and Fabric Manager
# on EL9, EL10 and Ubuntu 24.04 (x86_64). Prints a plan unless told to install.
# SPDX-License-Identifier: MIT
set -euo pipefail

VERSION=0.2.1
CUDA_REPO=https://developer.download.nvidia.com/compute/cuda/repos
DOCA_REPO=https://linux.mellanox.com/public/repo/doca

# Defaults: the newest LTS of each component. CUDA has no LTS, so the newest is used.
DRIVER=620
DOCA=3.6-lts
CUDA=latest
DCGM=yes
HGX=auto
ASSUME_YES=no
EXECUTE=no
COMMAND=''
DIR=''
KERNEL=$(uname -r)
MODE=online   # online, download (collect packages) or offline (install from DIR)
PKGS=()

# Test hooks: a different os-release file or root directory.
OS_RELEASE=${NVSTACK_OS_RELEASE:-/etc/os-release}
SYSROOT=${NVSTACK_SYSROOT:-}

usage() {
  cat <<'USAGE'
Usage: nvidia-stack.sh COMMAND [options]

Commands
  menu      choose versions interactively, then show the plan
  plan      print the commands that install would run (changes nothing)
  install   run the plan (needs root)
  download  collect the packages and all dependencies in --dir (needs root and
            the same OS as the target; use a throwaway VM or container)
  check     show installed versions, GPU/NIC firmware and service state
  list      show the versions you can choose on this OS
  nic-fw    update NVIDIA-branded NIC firmware (refuses OEM cards)

Options
  --driver 620|580|595        driver branch             (default 620, LTS)
  --doca 3.6-lts|3.2-lts|latest|none                    (default 3.6-lts)
  --cuda latest|none|13-5|... CUDA toolkit version      (default latest)
  --dcgm yes|no                                         (default yes)
  --hgx auto|yes|no           Fabric Manager and NVLSM  (default auto)
  --offline DIR               install from a directory made by 'download'
  --dir DIR                   where 'download' puts the packages
  --kernel VERSION            kernel of the target, for 'download'
                              (default: the running kernel)
  -y, --yes                   do not ask before running
  -h, --help / --version

GPU firmware is only reported. Get GPU, HGX and OEM NIC firmware from the
server vendor.
USAGE
}

say()  { printf '%s\n' "$*"; }
warn() { printf 'WARNING: %s\n' "$*" >&2; }
die()  { printf 'ERROR: %s\n' "$*" >&2; exit 1; }
have() { command -v "$1" >/dev/null 2>&1; }

# Print a command, and run it when installing.
run() {
  printf '  '; printf '%q ' "$@"; printf '\n'
  if [[ $EXECUTE == yes ]]; then "$@"; fi
}

# Write stdin to a file, or show what would be written.
write_file() {
  local path=$1 body
  body=$(cat)
  say "  # write $path"
  printf '%s\n' "$body" | sed 's/^/  |  /'
  if [[ $EXECUTE == yes ]]; then
    mkdir -p "$(dirname "$path")"
    printf '%s\n' "$body" > "$path"
  fi
}

confirm() {
  [[ $ASSUME_YES == yes ]] && return 0
  [[ -t 0 ]] || die "No terminal to confirm on. Use --yes."
  local a; read -r -p "$1 [y/N] " a
  [[ $a == [yY] || $a == [yY][eE][sS] ]]
}

detect_os() {
  [[ -r $OS_RELEASE ]] || die "Cannot read $OS_RELEASE"
  local id like ver
  id=$(. "$OS_RELEASE"; echo "${ID:-}")
  like=$(. "$OS_RELEASE"; echo "${ID_LIKE:-}")
  ver=$(. "$OS_RELEASE"; echo "${VERSION_ID:-}")
  OS_ID=$id
  case "$id:$ver" in
    ubuntu:24.04) OS=ubuntu2404; return ;;
  esac
  if [[ $id =~ ^(rhel|rocky|almalinux)$ || " $like " == *" rhel "* ]]; then
    case "${ver%%.*}" in
      9)  OS=el9;  return ;;
      10) OS=el10; return ;;
    esac
  fi
  die "Unsupported OS: $id $ver (supported: EL9, EL10, Ubuntu 24.04)"
}

# Toolkit versions published in NVIDIA's repository for each OS (Dec 2026).
cuda_choices() {
  local v13="13-5 13-4 13-3 13-2 13-1 13-0"
  if [[ $OS == el10 ]]; then echo "$v13"; else echo "$v13 12-9 12-8 12-6 12-5"; fi
}

in_list() { local x=$1; shift; local i; for i in "$@"; do [[ $i == "$x" ]] && return 0; done; return 1; }

validate() {
  in_list "$DRIVER" 620 580 595 || die "--driver must be 620, 580 or 595"
  in_list "$DOCA" 3.6-lts 3.2-lts latest none || die "--doca must be 3.6-lts, 3.2-lts, latest or none"
  in_list "$DCGM" yes no || die "--dcgm must be yes or no"
  in_list "$HGX" auto yes no || die "--hgx must be auto, yes or no"
  CUDA=${CUDA//./-}
  local -a ok; read -r -a ok <<<"$(cuda_choices)"
  in_list "$CUDA" latest none "${ok[@]}" ||
    die "CUDA $CUDA is not available for $OS with driver $DRIVER. Choose: latest none ${ok[*]}"
}

# NVSwitch on the PCI bus, or (NVLink 5) an 8-GPU SXM board seen by nvidia-smi.
detect_hgx() {
  [[ $HGX != auto ]] && return
  HGX=no
  if have lspci && lspci -d 10de: 2>/dev/null | grep -qi 'nvswitch'; then HGX=yes; return; fi
  if have nvidia-smi && nvidia-smi --query-gpu=name --format=csv,noheader 2>/dev/null | grep -qiE 'B200|B300'; then HGX=yes; return; fi
  if have dmidecode && dmidecode -s system-product-name 2>/dev/null | grep -qiE 'XE9680|XE978[05]|DGX|HGX'; then HGX=yes; fi
}

doca_path() {
  case $DOCA in
    3.6-lts) echo latest-3.6-LTS ;;
    3.2-lts) echo latest-3.2-LTS ;;
    latest)  echo latest ;;
  esac
}

show_choice() {
  say "OS      : $OS ($OS_ID)"
  say "Driver  : $DRIVER (open kernel modules, compute only)"
  say "DOCA    : $DOCA"
  say "CUDA    : $CUDA"
  say "DCGM    : $DCGM"
  say "HGX     : $HGX (Fabric Manager, NVLSM)"
}

installed_driver() {
  if [[ $OS == ubuntu2404 ]]; then
    dpkg-query -W -f='${Status}|${Version}\n' 'libnvidia-compute*' 2>/dev/null |
      sed -nE 's/^install ok installed\|([0-9]+:)?([0-9.]+).*/\2/p' | head -n1
  else
    rpm -q --qf '%{VERSION}\n' nvidia-driver-cuda 2>/dev/null | grep -E '^[0-9]' | head -n1
  fi
}

# Driver version to match: the installed one, or the one that would be downloaded.
driver_version() {
  if [[ $EXECUTE != yes ]]; then echo "VERSION"; return; fi
  local v
  if [[ $MODE != download ]]; then v=$(installed_driver)
  elif [[ $OS == ubuntu2404 ]]; then v=$(apt-cache policy nvidia-persistenced | sed -nE 's/^ *Candidate: ([0-9]+:)?([0-9.]+).*/\2/p')
  else v=$(dnf -q repoquery --latest-limit 1 --qf '%{version}\n' "nvidia-driver-cuda-$DRIVER.*" | grep . | tail -n1)
  fi
  [[ ${v%%.*} == "$DRIVER" ]] || die "Expected driver $DRIVER but found '${v:-none}'"
  echo "$v"
}

EL_OFFLINE=(--disablerepo='*' --enablerepo=nvidia-stack-offline)
APT_OFFLINE=(-o Dir::Etc::sourcelist=/etc/apt/nvidia-stack-offline.list -o Dir::Etc::sourceparts=/dev/null)

# Install packages, or collect their names in download mode.
pkg() {
  if [[ $MODE == download ]]; then PKGS+=("$@"); printf '  # add'; printf ' %s' "$@"; printf '\n'; return; fi
  if [[ $OS == ubuntu2404 ]]; then
    local -a o=(); [[ $MODE == offline ]] && o=("${APT_OFFLINE[@]}")
    run env DEBIAN_FRONTEND=noninteractive apt-get "${o[@]}" install -y "$@"
  else
    local -a o=(); [[ $MODE == offline ]] && o=("${EL_OFFLINE[@]}")
    run dnf install -y "${o[@]}" "$@"
  fi
}

preflight() {
  [[ $(id -u) -eq 0 ]] || die "install needs root"
  [[ $(uname -m) == x86_64 ]] || die "Only x86_64 is supported"
  local cur; cur=$(installed_driver || true)
  if [[ -n $cur && ${cur%%.*} != "$DRIVER" ]]; then
    die "Driver $cur is already installed. This script does not switch branches; remove it first."
  fi
  if [[ $DOCA != none ]] && have ofed_info; then
    warn "An OFED/DOCA install already exists. NVIDIA asks you to remove an old one before changing versions."
  fi
  if have mokutil && mokutil --sb-state 2>/dev/null | grep -qi 'enabled'; then
    warn "Secure Boot is on. DKMS modules will not load until their key is enrolled:"
    warn "  mokutil --import /var/lib/dkms/mok.pub   (then reboot and enroll it)"
  fi
}

# ---------- EL9 / EL10 ----------

el_prepare() {
  local v=${OS#el}
  say; say "# Repositories and build tools"
  if [[ $MODE == offline ]]; then offline_repo; el_tools; return; fi
  run dnf install -y dnf-plugins-core "https://dl.fedoraproject.org/pub/epel/epel-release-latest-$v.noarch.rpm"
  if [[ $OS_ID == rhel ]]; then
    run subscription-manager repos "--enable=codeready-builder-for-rhel-$v-x86_64-rpms"
  else
    run dnf config-manager --set-enabled crb
  fi
  run dnf config-manager --add-repo "$CUDA_REPO/rhel$v/x86_64/cuda-rhel$v.repo"
  el_tools
}

el_tools() { pkg "kernel-devel-$KERNEL" kernel-headers gcc make pciutils; }

el_doca() {
  local v=${OS#el} base key=RPM-GPG-KEY-doca
  base="$DOCA_REPO/$(doca_path)/rhel$v/x86_64"
  [[ $DOCA == 3.2-lts ]] && key=GPG-KEY-Mellanox.pub
  say; say "# DOCA (before the driver, so nvidia-peermem can build against it)"
  if [[ $MODE == offline ]]; then pkg doca-ofed; return; fi
  write_file "$SYSROOT/etc/yum.repos.d/doca.repo" <<REPO
[doca]
name=NVIDIA DOCA $DOCA
baseurl=$base/
enabled=1
gpgcheck=1
gpgkey=$base/$key
# Prefer these over the distribution's RDMA packages, which have a higher epoch.
priority=10
REPO
  run dnf makecache -y
  pkg doca-ofed
}

el_driver() {
  say; say "# Driver $DRIVER, held on its branch"
  if [[ $MODE == offline ]]; then
    pkg python3-dnf-plugin-versionlock
    run dnf "${EL_OFFLINE[@]}" versionlock "*nvidia*$DRIVER*"
  elif [[ $OS == el9 ]]; then
    run dnf module reset -y nvidia-driver
    run dnf module enable -y "nvidia-driver:$DRIVER-open"
  else
    run dnf install -y python3-dnf-plugin-versionlock
    run dnf versionlock "*nvidia*$DRIVER*"
  fi
  if [[ $MODE == download ]]; then pkg python3-dnf-plugin-versionlock; fi
  pkg nvidia-driver-cuda kmod-nvidia-open-dkms
}

el_fabric() {
  say; say "# Fabric Manager and NVLSM (HGX)"
  if ((DRIVER >= 620)); then
    # From 620 Fabric Manager has its own version number.
    pkg nvidia-fabricmanager-direct nvidia-imex-direct libnvidia-nscq libnvsdm nvlsm infiniband-diags
  else
    # Up to 615 it must have exactly the same version as the driver.
    local v; v=$(driver_version)
    pkg "nvidia-fabricmanager-$v" "nvidia-imex-$v" "libnvidia-nscq-$v" "libnvsdm-$v" nvlsm infiniband-diags
  fi
}

el_cuda() { say; say "# CUDA toolkit (does not pull in a driver)"; pkg "$(cuda_pkg)"; }
el_dcgm() { say; say "# DCGM"; pkg datacenter-gpu-manager-4-cuda13; }

# ---------- Ubuntu 24.04 ----------

ubuntu_prepare() {
  local deb=cuda-keyring_1.1-1_all.deb tmp=/tmp/nvidia-stack
  say; say "# Repositories and build tools"
  if [[ $MODE == offline ]]; then offline_repo; pkg pciutils "linux-headers-$KERNEL"; return; fi
  run apt-get update
  run apt-get install -y ca-certificates curl gnupg
  pkg pciutils "linux-headers-$KERNEL"
  [[ $EXECUTE == yes ]] && tmp=$(mktemp -d)
  run curl -fsSL -o "$tmp/$deb" "$CUDA_REPO/ubuntu2404/x86_64/$deb"
  run dpkg -i "$tmp/$deb"
  run apt-get update
}

ubuntu_doca() {
  local base key=doca_keyring.gpg ring=/usr/share/keyrings/doca.gpg
  base="$DOCA_REPO/$(doca_path)/ubuntu24.04/x86_64"
  say; say "# DOCA (before the driver, so nvidia-peermem can build against it)"
  if [[ $MODE == offline ]]; then pkg doca-ofed; return; fi
  if [[ $DOCA == 3.2-lts ]]; then
    key=GPG-KEY-Mellanox.pub; ring=/usr/share/keyrings/doca.asc
  fi
  run curl -fsSL -o "$SYSROOT$ring" "$base/$key"
  write_file "$SYSROOT/etc/apt/sources.list.d/doca.list" <<LIST
deb [signed-by=$ring] $base ./
LIST
  # NVIDIA's CUDA repository is pinned at 600 and has an older mft that DOCA cannot use.
  write_file "$SYSROOT/etc/apt/preferences.d/nvidia-stack-doca" <<'PIN'
Package: *
Pin: origin linux.mellanox.com
Pin-Priority: 900
PIN
  run apt-get update
  pkg doca-ofed
}

ubuntu_driver() {
  say; say "# Driver $DRIVER, held on its branch"
  # The pin must be active on the downloading machine as well.
  if [[ $MODE == download ]]; then run apt-get install -y "nvidia-driver-pinning-$DRIVER"; fi
  pkg "nvidia-driver-pinning-$DRIVER"
  if ((DRIVER >= 590)); then
    pkg nvidia-headless-open nvidia-persistenced
  else
    # Package names carried the branch number up to 580.
    pkg "nvidia-headless-$DRIVER-open" "nvidia-utils-$DRIVER" nvidia-persistenced
  fi
}

ubuntu_fabric() {
  say; say "# Fabric Manager and NVLSM (HGX)"
  if ((DRIVER >= 620)); then
    pkg nvidia-fabricmanager nvidia-imex libnvidia-nscq libnvsdm nvlsm libibumad3 infiniband-diags
  else
    local v; v=$(driver_version)
    pkg "nvidia-fabricmanager=$v*" "nvidia-imex=$v*" "libnvidia-nscq=$v*" "libnvsdm=$v*" nvlsm libibumad3 infiniband-diags
  fi
}

ubuntu_cuda() { say; say "# CUDA toolkit (does not pull in a driver)"; pkg "$(cuda_pkg)"; }
ubuntu_dcgm() { say; say "# DCGM"; pkg datacenter-gpu-manager-4-cuda13; }

# ---------- offline ----------

# Point the package manager at DIR only.
offline_repo() {
  if [[ $OS == ubuntu2404 ]]; then
    # 'download' got these through apt's signature check; SHA256SUMS covers the copy.
    write_file "$SYSROOT/etc/apt/nvidia-stack-offline.list" <<<"deb [trusted=yes] file:$DIR/packages ./"
    run apt-get "${APT_OFFLINE[@]}" update
  else
    local k keys=''
    for k in "$DIR"/keys/*; do keys+="file://$k "; done
    # module_hotfixes: the EL9 driver packages are modular, and this copy has no module data.
    write_file "$SYSROOT/etc/yum.repos.d/nvidia-stack-offline.repo" <<REPO
[nvidia-stack-offline]
name=nvidia-stack offline packages
baseurl=file://$DIR/packages
enabled=0
gpgcheck=1
gpgkey=$keys
module_hotfixes=1
REPO
  fi
}

# Take the choices from the directory, so that they match the packages in it.
load_offline() {
  [[ -d $DIR ]] || die "No such directory: $DIR"
  DIR=$(cd "$DIR" && pwd)
  [[ $DIR != *[[:space:]]* ]] || die "The path must not contain spaces: $DIR"
  [[ -r $DIR/choices ]] || die "$DIR was not made by 'download'"
  local k v os='' kernel=''
  while IFS='=' read -r k v; do
    case $k in
      os) os=$v ;; kernel) kernel=$v ;; driver) DRIVER=$v ;; doca) DOCA=$v ;;
      cuda) CUDA=$v ;; dcgm) DCGM=$v ;; hgx) HGX=$v ;;
    esac
  done < "$DIR/choices"
  [[ $os == "$OS" ]] || die "The packages are for $os, but this is $OS"
  [[ $kernel == "$KERNEL" ]] || die "The packages are for kernel $kernel, but this is $KERNEL"
}

verify_offline() {
  say "Checking the copied files..."
  (cd "$DIR" && sha256sum --quiet -c SHA256SUMS) || die "The files in $DIR are damaged or incomplete"
}

cmd_download() {
  [[ $(id -u) -eq 0 ]] || die "download needs root (it adds repositories)"
  [[ -n $DIR ]] || die "download needs --dir"
  [[ ! -e $DIR || -z $(ls -A "$DIR") ]] || die "$DIR is not empty"
  [[ $HGX != auto ]] || die "Give --hgx yes or --hgx no: the target cannot be detected from here"
  show_choice; say "Kernel  : $KERNEL"; say "To      : $DIR"
  confirm "This adds repositories to this machine and downloads several GB. Go on?" || die "Cancelled"
  mkdir -p "$DIR/packages" "$DIR/keys"; DIR=$(cd "$DIR" && pwd)
  EXECUTE=yes; MODE=download
  components
  say; say "# Download with all dependencies"
  if [[ $OS == ubuntu2404 ]]; then
    local tmp; tmp=$(mktemp -d); : > "$tmp/status"; mkdir "$DIR/packages/partial"
    run apt-get install -y dpkg-dev
    # An empty status file makes apt fetch everything, not only what is missing here.
    run apt-get install -y --download-only -o "Dir::State::status=$tmp/status" \
      -o "Dir::Cache::archives=$DIR/packages/" -o APT::Sandbox::User=root "${PKGS[@]}"
    rm -rf "$DIR/packages/partial" "$DIR/packages/lock" "$tmp"
    (cd "$DIR/packages" && dpkg-scanpackages --multiversion . > Packages)
  else
    run dnf install -y createrepo_c
    run dnf download --resolve --alldeps --destdir "$DIR/packages" "${PKGS[@]}"
    cp /etc/pki/rpm-gpg/RPM-GPG-KEY-* "$DIR/keys/"
    local u
    for u in $(sed -n 's/^gpgkey=\(https:.*\)/\1/p' /etc/yum.repos.d/doca.repo /etc/yum.repos.d/cuda-*.repo 2>/dev/null); do
      curl -fsSL -o "$DIR/keys/$(echo "$u" | cksum | cut -d' ' -f1).pub" "$u"
    done
    run createrepo_c -q "$DIR/packages"
  fi
  printf '%s\n' "os=$OS" "kernel=$KERNEL" "driver=$DRIVER" "doca=$DOCA" "cuda=$CUDA" "dcgm=$DCGM" "hgx=$HGX" > "$DIR/choices"
  cp "$0" "$DIR/nvidia-stack.sh"
  (cd "$DIR" && find . -type f ! -name SHA256SUMS -print0 | sort -z | xargs -0 sha256sum > SHA256SUMS)
  say; du -sh "$DIR"
  say "Copy $DIR to the target, then run there: bash nvidia-stack.sh install --offline DIR"
}

# ---------- common ----------

cuda_pkg() { if [[ $CUDA == latest ]]; then echo cuda-toolkit; else echo "cuda-toolkit-$CUDA"; fi; }

services() {
  say; say "# Services (they start after the reboot)"
  run systemctl enable nvidia-persistenced
  if [[ $DCGM == yes ]]; then run systemctl enable nvidia-dcgm; fi
  if [[ $HGX == yes ]]; then
    # NVLSM talks to the NVSwitches through ib_umad.
    write_file "$SYSROOT/etc/modules-load.d/nvidia-stack.conf" <<<"ib_umad"
    if [[ $EXECUTE == yes ]] && ! modinfo ib_umad >/dev/null 2>&1; then
      warn "No ib_umad module for kernel $(uname -r). Fabric Manager will fail to start on B200/B300."
    fi
    run systemctl enable nvidia-fabricmanager
  fi
}

components() {
  local f=el; [[ $OS == ubuntu2404 ]] && f=ubuntu
  "${f}_prepare"
  if [[ $DOCA != none ]]; then "${f}_doca"; fi
  "${f}_driver"
  if [[ $HGX == yes ]]; then "${f}_fabric"; fi
  if [[ $CUDA != none ]]; then "${f}_cuda"; fi
  if [[ $DCGM == yes ]]; then "${f}_dcgm"; fi
}

apply() { components; services; }

cmd_plan() {
  detect_hgx; show_choice; apply
  say; say "Nothing was changed. Run 'install' with the same options to apply this."
}

cmd_install() {
  preflight; detect_hgx; show_choice
  if [[ $MODE == offline ]]; then verify_offline; fi
  confirm "Install this?" || die "Cancelled"
  EXECUTE=yes
  apply
  say; say "Done. Reboot, then run: $0 check"
}

cmd_list() {
  say "OS: $OS"
  say "  --driver  620 (LTS, to Sep 2029, default) | 580 (LTS, to Jun 2028) | 595 (production, to Mar 2027)"
  say "  --doca    3.6-lts (default) | 3.2-lts | latest | none"
  say "  --cuda    latest (default) | none | $(cuda_choices | sed 's/ / | /g')"
  say "Every CUDA version listed runs on every driver branch listed."
}

pick() { # prompt, default, choices...
  local prompt=$1 def=$2 a; shift 2
  while :; do
    read -r -p "$prompt ($*) [$def]: " a || die "No input"
    a=${a:-$def}
    if in_list "$a" "$@"; then PICKED=$a; return; fi
    say "Choose one of: $*"
  done
}

cmd_menu() {
  local -a c; read -r -a c <<<"$(cuda_choices)"
  pick "Driver branch" "$DRIVER" 620 580 595;            DRIVER=$PICKED
  pick "DOCA" "$DOCA" 3.6-lts 3.2-lts latest none;       DOCA=$PICKED
  pick "CUDA toolkit" "$CUDA" latest none "${c[@]}";     CUDA=$PICKED
  pick "DCGM" "$DCGM" yes no;                            DCGM=$PICKED
  pick "HGX (Fabric Manager)" "$HGX" auto yes no;        HGX=$PICKED
  say; cmd_plan
  say "Command: $0 install --driver $DRIVER --doca $DOCA --cuda $CUDA --dcgm $DCGM --hgx $HGX"
}

# Print "device psid" for each NIC that mlxfwmanager can see.
nic_psids() {
  mlxfwmanager --query 2>/dev/null |
    awk '/PSID:/{p=$2} /PCI Device Name:/{d=$NF; if (p != "") print d, p; p=""}'
}

cmd_check() {
  local bad=0 s
  say "== Kernel"; uname -r
  say "== GPU"
  if have nvidia-smi && nvidia-smi --query-gpu=index,name,driver_version,vbios_version --format=csv; then
    nvidia-smi -q | grep -E 'CUDA Version|GSP Firmware' | sort | uniq -c || true
  else
    warn "nvidia-smi does not work. Not rebooted yet, Secure Boot, or a failed DKMS build?"; bad=1
  fi
  say "== CUDA toolkit"
  local nvcc; nvcc=$(command -v nvcc || true); [[ -z $nvcc && -x /usr/local/cuda/bin/nvcc ]] && nvcc=/usr/local/cuda/bin/nvcc
  if [[ -n $nvcc ]]; then "$nvcc" --version | tail -n 2; else say "not installed"; fi
  say "== DOCA / OFED"
  if have ofed_info; then ofed_info -s; else say "not installed"; fi
  say "== NIC firmware"
  if have mlxfwmanager; then mlxfwmanager --query || warn "mlxfwmanager failed (run as root?)"; else say "mlxfwmanager not installed"; fi
  say "== Services"
  for s in nvidia-persistenced nvidia-fabricmanager nvidia-dcgm; do
    if systemctl cat "$s" >/dev/null 2>&1; then
      printf '%-24s %s\n' "$s" "$(systemctl is-active "$s" || true)"
      systemctl is-active --quiet "$s" || bad=1
    fi
  done
  say
  say "Compare the firmware versions with the ones your server vendor specifies."
  return "$bad"
}

cmd_nic_fw() {
  [[ $(id -u) -eq 0 ]] || die "nic-fw needs root"
  have mlxfwmanager || die "mlxfwmanager not found. Install DOCA first."
  local list oem
  list=$(nic_psids || true)
  [[ -n $list ]] || die "No NVIDIA NIC found"
  say "$list"
  # NVIDIA's own cards have a PSID that starts with MT_. Others are OEM cards.
  oem=$(awk '$2 !~ /^MT_/' <<<"$list")
  [[ -z $oem ]] || die "OEM card found (PSID is not MT_*). Use the server vendor's firmware instead."
  say "This installs mlnx-fw-updater, which flashes the NIC firmware in the DOCA release."
  confirm "Update the NIC firmware?" || die "Cancelled"
  EXECUTE=yes
  pkg mlnx-fw-updater
  say "Reboot to load the new firmware, then run: $0 check"
}

main() {
  while (($#)); do
    case $1 in
      menu|plan|install|download|check|list|nic-fw) [[ -z $COMMAND ]] || die "Give one command"; COMMAND=$1; shift ;;
      --driver|--doca|--cuda|--dcgm|--hgx|--dir|--offline|--kernel)
        (($# >= 2)) || die "$1 needs a value"
        case $1 in
          --driver) DRIVER=$2 ;; --doca) DOCA=$2 ;; --cuda) CUDA=$2 ;;
          --dcgm) DCGM=$2 ;; --hgx) HGX=$2 ;; --dir) DIR=$2 ;; --kernel) KERNEL=$2 ;;
          --offline) DIR=$2; MODE=offline ;;
        esac; shift 2 ;;
      -y|--yes) ASSUME_YES=yes; shift ;;
      -h|--help) usage; exit 0 ;;
      --version) say "$VERSION"; exit 0 ;;
      *) die "Unknown argument: $1 (see --help)" ;;
    esac
  done
  [[ -n $COMMAND ]] || { usage; exit 1; }
  detect_os
  if [[ $MODE == offline ]]; then
    in_list "$COMMAND" plan install || die "--offline works with plan and install"
    load_offline
  fi
  validate
  "cmd_${COMMAND//-/_}"
}

main "$@"
