#!/usr/bin/env bash
# Runs in a throwaway container (needs network, no GPU).
#   resolve.sh plan DRIVER DOCA   resolve every package against the real repositories
#   resolve.sh offline DIR        resolve the packages in DIR, with no network
set -euo pipefail
cd "$(dirname "$0")/.."
eval "$(sed '$d' nvidia-stack.sh)"   # load the functions, not the final main call
detect_os
EXECUTE=yes
if [[ $1 == offline ]]; then
  MODE=offline; DIR=$2; load_offline; validate; verify_offline; offline_repo
else
  MODE=download; DRIVER=$2; DOCA=$3; HGX=yes; validate
  # The container shares the runner's kernel, so take the distribution's own.
  if [[ $OS == ubuntu2404 ]]; then KERNEL=generic; else KERNEL='*'; fi
fi
if [[ $MODE == download ]]; then
  components
else
  installed_driver() { echo "$DRIVER.x"; }
  PKGS=(doca-ofed); [[ $DOCA == none ]] && PKGS=()
  if [[ $OS == ubuntu2404 ]]; then PKGS+=(nvidia-fabricmanager nvidia-persistenced nvlsm)
  else PKGS+=(nvidia-driver-cuda kmod-nvidia-open-dkms nvidia-fabricmanager-direct nvlsm); fi
fi
if [[ $OS == ubuntu2404 ]]; then
  o=(); [[ $MODE == offline ]] && o=("${APT_OFFLINE[@]}")
  apt-get "${o[@]}" install -s "${PKGS[@]}" > /tmp/out
  grep -E '^Inst (nvidia|libnv|nvlsm|doca-ofed|cuda-toolkit|datacenter)' /tmp/out
  grep -qE "^Inst nvidia-persistenced \(([0-9]+:)?$DRIVER\." /tmp/out
else
  o=(); [[ $MODE == offline ]] && o=("${EL_OFFLINE[@]}")
  dnf install --assumeno "${o[@]}" "${PKGS[@]}" > /tmp/out || true
  grep -E '^ (nvidia|kmod-nv|libnv|nvlsm|doca-ofed|cuda-toolkit|datacenter)' /tmp/out || { cat /tmp/out; exit 1; }
  grep -q '^Transaction Summary' /tmp/out
  grep -qE "^ nvidia-driver-cuda +x86_64 +([0-9]+:)?$DRIVER\." /tmp/out
fi
echo "Resolved: $OS driver $DRIVER, DOCA $DOCA ($1)"
