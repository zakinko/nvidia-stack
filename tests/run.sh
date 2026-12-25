#!/usr/bin/env bash
# Checks the plans without touching the system. No root or GPU needed.
set -uo pipefail
cd "$(dirname "$0")/.." || exit 1
T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
printf 'ID=rocky\nID_LIKE="rhel centos fedora"\nVERSION_ID="9.8"\n' > "$T/el9"
printf 'ID=rhel\nID_LIKE="fedora"\nVERSION_ID="10.2"\n' > "$T/el10"
printf 'ID=ubuntu\nID_LIKE=debian\nVERSION_ID="24.04"\n' > "$T/ubuntu"
printf 'ID=debian\nVERSION_ID="13"\n' > "$T/debian"
pass=0; fail=0
nv() { local os=$1; shift; NVSTACK_OS_RELEASE="$T/$os" NVSTACK_SYSROOT="$T/root" bash nvidia-stack.sh "$@" 2>&1; }
ok() { pass=$((pass+1)); }
ng() { fail=$((fail+1)); printf 'FAIL: %s\n' "$1"; }
has() { local n=$1 want=$2 out=$3; if grep -qF -- "$want" <<<"$out"; then ok; else ng "$n: missing '$want'"; fi; }
hasnt() { local n=$1 no=$2 out=$3; if grep -qF -- "$no" <<<"$out"; then ng "$n: unexpected '$no'"; else ok; fi; }
rejects() { local n=$1; shift; if nv "$@" >/dev/null; then ng "$n: accepted"; else ok; fi; }

o=$(nv el9 plan --hgx yes)
has el9 'nvidia-driver:620-open' "$o"; has el9 'latest-3.6-LTS/rhel9' "$o"; has el9 'config-manager --set-enabled crb' "$o"
has el9 'nvidia-fabricmanager-direct' "$o"; has el9 'RPM-GPG-KEY-doca' "$o"
o=$(nv el9 plan --driver 580 --hgx yes); has el9-580 'nvidia-driver:580-open' "$o"; hasnt el9-580 'fabricmanager-direct' "$o"
o=$(nv el10 plan --hgx yes)
has el10 'priority=10' "$o"; has el10 'versionlock' "$o"; hasnt el10 'dnf module' "$o"; has el10 'codeready-builder-for-rhel-10' "$o"; has el10 'nvidia-fabricmanager-direct' "$o"
o=$(nv ubuntu plan --hgx yes)
has ubuntu 'origin linux.mellanox.com' "$o"; has ubuntu 'nvidia-driver-pinning-620' "$o"; has ubuntu 'nvidia-headless-open' "$o"; has ubuntu 'doca_keyring.gpg' "$o"
o=$(nv ubuntu plan --driver 580 --doca 3.2-lts --cuda 13.4)
has ubuntu-580 'nvidia-headless-580-open' "$o"; has ubuntu-580 'GPG-KEY-Mellanox.pub' "$o"; has ubuntu-580 'cuda-toolkit-13-4' "$o"
# DOCA must come before the driver.
for os in el9 el10 ubuntu; do
  o=$(nv $os plan); d=$(grep -n '^# DOCA' <<<"$o" | cut -d: -f1); g=$(grep -n '^# Driver' <<<"$o" | cut -d: -f1)
  if ((d < g)); then ok; else ng "$os: DOCA after driver"; fi
done
o=$(nv el9 plan --doca none --cuda none --dcgm no --hgx no)
hasnt none 'doca' "$(grep '^  ' <<<"$o")"; hasnt none 'cuda-toolkit' "$o"; hasnt none 'datacenter-gpu' "$o"; hasnt none 'fabricmanager' "$o"
# Every valid combination must produce a plan.
for os in el9 el10 ubuntu; do for d in 620 580 595; do for k in 3.6-lts 3.2-lts latest none; do
  if nv $os plan --driver $d --doca $k --hgx yes >/dev/null; then ok; else ng "$os $d $k"; fi
done; done; done
rejects 'CUDA 12 on EL10' el10 plan --cuda 12-9
rejects 'CUDA 14' el9 plan --cuda 14-0
rejects 'driver 570' el9 plan --driver 570
rejects 'Debian' debian plan
rejects 'missing value' el9 plan --driver
rejects 'no command' el9
if [[ -e $T/root ]]; then ng 'plan wrote files'; else ok; fi
o=$(printf '580\n\nbad\n13-4\n\nno\n' | nv el9 menu); has menu 'install --driver 580 --doca 3.6-lts --cuda 13-4 --dcgm yes --hgx no' "$o"

# NIC firmware: OEM cards must be refused. Uses a fake mlxfwmanager and id.
mkdir "$T/bin"; printf '#!/bin/sh\necho 0\n' > "$T/bin/id"
fake() { printf '#!/bin/sh\ncat <<X\n  PSID:             %s\n  PCI Device Name:  0000:18:00.0\nX\n' "$1" > "$T/bin/mlxfwmanager"; chmod +x "$T/bin/"*; }
fake DEL0000000033; o=$(PATH="$T/bin:$PATH" nv el9 nic-fw --yes); has nic-oem 'OEM card found' "$o"; hasnt nic-oem 'dnf install' "$o"
fake MT_0000000838; o=$(PATH="$T/bin:$PATH" nv el9 nic-fw </dev/null); has nic-nv 'Use --yes' "$o"; hasnt nic-nv 'dnf install' "$o"

# Offline: choices come from the directory, and nothing but it may be used.
mkoff() { mkdir -p "$T/$1/packages" "$T/$1/keys"; : > "$T/$1/keys/a.pub"; printf '%s\n' "os=$2" kernel=K1 driver=580 doca=3.2-lts cuda=13-4 dcgm=no hgx=yes > "$T/$1/choices"; }
mkoff off9 el9; mkoff off10 el10; mkoff offu ubuntu2404
o=$(nv el9 plan --offline "$T/off9" --kernel K1)
has off9 'driver:' "${o/Driver  : 580/driver:}"; has off9 'module_hotfixes=1' "$o"; has off9 'cuda-toolkit-13-4' "$o"; has off9 'kernel-devel-K1' "$o"
hasnt off9 'https://' "$o"; hasnt off9 'dnf module' "$o"; hasnt off9 'datacenter-gpu' "$o"
if grep -E '^  dnf install' <<<"$o" | grep -qv -- '--disablerepo'; then ng 'off9: uses other repos'; else ok; fi
o=$(nv el10 plan --offline "$T/off10" --kernel K1); has off10 'enablerepo=nvidia-stack-offline versionlock' "$o"; hasnt off10 'https://' "$o"
o=$(nv ubuntu plan --offline "$T/offu" --kernel K1); has offu "file:" "$o"; hasnt offu 'https://' "$o"
if grep -E 'apt-get' <<<"$o" | grep -qv 'sourceparts=/dev/null'; then ng 'offu: uses other sources'; else ok; fi
rejects 'offline: other OS' el10 plan --offline "$T/off9" --kernel K1
rejects 'offline: other kernel' el9 plan --offline "$T/off9" --kernel K2
rejects 'offline: not a download' el9 plan --offline "$T/bin" --kernel K1
rejects 'offline: check' el9 check --offline "$T/off9" --kernel K1
printf '#!/bin/sh\necho 0\n' > "$T/id0"; mkdir -p "$T/root0"; cp "$T/id0" "$T/root0/id"; chmod +x "$T/root0/id"
o=$(PATH="$T/root0:$PATH" nv el9 download --dir "$T/new" --yes); has download 'Give --hgx yes or --hgx no' "$o"
o=$(PATH="$T/root0:$PATH" nv el9 download --dir "$T/off9" --hgx yes --yes); has download 'is not empty' "$o"
(cd "$T/off9" && sha256sum choices > SHA256SUMS && echo x >> choices)
printf '#!/bin/sh\necho x86_64\n' > "$T/root0/uname"; chmod +x "$T/root0/uname"
o=$(PATH="$T/root0:$PATH" nv el9 install --offline "$T/off9" --kernel K1 --yes); has damaged 'damaged or incomplete' "$o"; hasnt damaged 'dnf install' "$o"

printf '%d passed, %d failed\n' "$pass" "$fail"; ((fail == 0))
