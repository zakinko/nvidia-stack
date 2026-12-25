#!/usr/bin/env bash
# server-fw.sh - find, collect and apply server firmware (BIOS, BMC, HGX board,
# RAID, NIC ...) for GPU servers. Dell: automatic. Supermicro: detection and links.
# SPDX-License-Identifier: MIT
set -euo pipefail

DELL=https://downloads.dell.com
CATALOG=${SERVERFW_CATALOG:-}      # test hook: a local Catalog.gz
GROUPS_ALL="bmc bios cpld board hgx raid boss nic disk"
ONLY="bmc bios cpld board hgx raid boss nic"
DIR='' MODEL='' COMMAND='' ASSUME_YES=no

usage() {
  cat <<'USAGE'
Usage: server-fw.sh COMMAND [options]

  detect    show the model and the current BIOS, BMC and RAID/NIC devices
  list      show the vendor's current firmware for this model
  collect   download it to --dir and check it against the vendor's SHA-256
  update    apply the files in --dir (Dell, needs root); asks first

Options
  --dir DIR          directory for collect and update
  --model NAME       Dell model to list or collect for, e.g. XE9780
                     (default: this machine)
  --only a,b,...     bmc bios cpld board hgx raid boss nic disk (default: all but disk)
  -y, --yes          do not ask
USAGE
}

say()  { printf '%s\n' "$*"; }
warn() { printf 'WARNING: %s\n' "$*" >&2; }
die()  { printf 'ERROR: %s\n' "$*" >&2; exit 1; }
have() { command -v "$1" >/dev/null 2>&1; }
wants() { [[ " $ONLY " == *" $1 "* ]]; }

confirm() {
  [[ $ASSUME_YES == yes ]] && return 0
  [[ -t 0 ]] || die "No terminal to confirm on. Use --yes."
  local a; read -r -p "$1 [y/N] " a; [[ $a == [yY] || $a == [yY][eE][sS] ]]
}

dmi() { dmidecode -s "$1" 2>/dev/null | grep -v '^#' | head -n1 || true; }

# Sets VENDOR, PRODUCT, BOARD and, on Dell, SYSID (the 4-digit ID in Dell's catalog).
identify() {
  VENDOR=other PRODUCT='' BOARD='' SYSID=''
  have dmidecode || die "dmidecode is not installed"
  case $(dmi system-manufacturer) in
    Dell*) VENDOR=dell ;;
    Supermicro*|"Super Micro"*) VENDOR=supermicro ;;
  esac
  PRODUCT=$(dmi system-product-name); BOARD=$(dmi baseboard-product-name)
  [[ -n $PRODUCT ]] || die "dmidecode gave no product name (run as root)"
  if [[ $VENDOR == dell ]]; then
    SYSID=$(dmidecode -t system 2>/dev/null | sed -nE 's/.*SKU=([0-9A-Fa-f]{4}).*/\1/p' | head -n1 | tr a-f A-F)
  fi
}

cmd_detect() {
  identify
  say "Vendor  : $VENDOR"
  say "Model   : $PRODUCT${SYSID:+ (Dell system ID $SYSID)}"
  say "Board   : $BOARD"
  say "BIOS    : $(dmi bios-version) ($(dmi bios-release-date))"
  if have ipmitool; then say "BMC     : $(ipmitool mc info 2>/dev/null | sed -n 's/^Firmware Revision *: *//p' || true)"
  else say "BMC     : unknown (install ipmitool)"; fi
  if have lspci; then
    say "Devices :"
    lspci -nn | grep -iE 'raid|sas|nvswitch|mellanox|3d controller|non-volatile.*(boss|marvell)' | sed 's/^/  /' | sort -u || true
  fi
}

# ---------- Dell ----------

get_catalog() {
  if [[ -z $CATALOG ]]; then
    CATALOG=$WORK/Catalog.gz
    curl -fsSL -o "$CATALOG" "$DELL/catalog/Catalog.gz" || die "Cannot download Dell's catalog"
  fi
  # One line per package.
  gzip -dc "$CATALOG" | iconv -f UTF-16 -t UTF-8 | tr -d '\r\n\t' |
    sed -E 's/<SoftwareComponent /\n&/g; s/<\/SoftwareComponent>/\n/g' | grep '^<SoftwareComponent ' > "$WORK/components" ||
    die "Cannot read Dell's catalog"
}

# Resolve the system ID from --model or from this machine.
dell_target() {
  if [[ -n $MODEL ]]; then
    local m=${MODEL#PowerEdge }
    SYSID=$(sed 's/<Model /\n&/g' "$WORK/components" | sed 's/> *</></g' |
      awk -v m="$m" 'index($0, "<![CDATA[" m "]]>") && !done && match($0, /systemID="[^"]*"/) {print substr($0, RSTART+10, RLENGTH-11); done=1}')
    [[ -n $SYSID ]] || die "Dell's catalog has no model called '$m'"
    TARGET=$m
  else
    TARGET=$PRODUCT
    [[ -n $SYSID ]] || die "Cannot read the Dell system ID. Give --model."
  fi
}

# Tab-separated: group, version, date, path, sha256, name.
# Linux packages (.BIN) are used. A Windows package (.EXE) is listed only when
# Dell has no Linux one: iDRAC takes those as well.
dell_packages() {
  grep "systemID=\"$SYSID\"" "$WORK/components" | awk -v only=" $ONLY " '
    function attr(n,   r) { r=" " n "=\"[^\"]*\""; return match($0, r) ? substr($0, RSTART+length(n)+3, RLENGTH-length(n)-4) : "" }
    {
      path=attr("path"); file=path; sub(/.*\//, "", file)
      if (file !~ /\.(BIN|EXE)$/ || $0 !~ /<ComponentType value="(FRMW|BIOS)"/) next
      if (attr("hashAlgorithm") != "SHA256") next
      name=""
      if (match($0, /<Name>.*<\/Name>/)) { name=substr($0, RSTART, RLENGTH); sub(/.*CDATA\[/, "", name); sub(/\]\].*/, "", name) }
      if ((file " " name) ~ /CPLD/) g="cpld"
      else if (file ~ /^BIOS_/) g="bios"
      else if (file ~ /^iDRAC/) g="bmc"
      else if (file ~ /Accelerators_Firmware/) g="hgx"
      else if (file ~ /^SAS-RAID_Firmware/) g="raid"
      else if (file ~ /^BOSS_/) g="boss"
      else if (file ~ /^Network_Firmware/) g="nic"
      else if (file ~ /^(Express-Flash|Serial-ATA|SAS-Drive)/) g="disk"
      else g="board"
      if (!index(only, " " g " ")) next
      id=attr("releaseID"); lin=(file ~ /\.BIN$/)
      if (!(id in row)) order[++n]=id
      if (!(id in row) || (lin && !islin[id])) {
        row[id]=g "\t" attr("vendorVersion") "\t" attr("releaseDate") "\t" path "\t" attr("hash") "\t" name; islin[id]=lin
      }
    }
    END { for (i=1; i<=n; i++) print row[order[i]] }' | sort -t$'\t' -k1,1 -k2,2Vr
}

print_packages() {
  local g v d p h n
  while IFS=$'\t' read -r g v d p h n; do
    printf '%-6s %-20s %-19s %s%s\n' "$g" "$v" "$d" "$n" "$([[ $p == *.EXE ]] && echo '  [via iDRAC]')"
  done
}

supermicro_help() {
  cat <<HELP
Supermicro has no public firmware catalog, so these cannot be fetched for you.
Look for this system: ${PRODUCT:-?} (board ${BOARD:-?})

  BIOS, BMC, CPLD   https://www.supermicro.com/en/support/resources/downloadcenter/swdownload
  HGX GPU board     ask Supermicro support for the package for this system
  SAA               https://www.supermicro.com/en/support/resources/downloadcenter/smsdownload
                    (sign-in and EULA; X13/H13 and older may still need SUM)
  MegaRAID, storcli Broadcom's support site, by the controller's model name

Some SAA functions need a licence key (SFT-OOB-LIC or SFT-DCMS-SINGLE).
HELP
}

# For list and collect: true on Dell, prints help and stops on others.
prepare() {
  WORK=$(mktemp -d); trap 'rm -rf "$WORK"' EXIT
  if [[ -z $MODEL ]]; then
    identify
    case $VENDOR in
      supermicro) supermicro_help; exit 0 ;;
      other) die "Unknown vendor: only Dell and Supermicro are known" ;;
    esac
  fi
  get_catalog; dell_target
}

cmd_list() {
  prepare
  say "$TARGET ($SYSID)"
  dell_packages | print_packages
}

cmd_collect() {
  [[ -n $DIR ]] || die "collect needs --dir"
  [[ ! -e $DIR || -z $(ls -A "$DIR") ]] || die "$DIR is not empty"
  prepare
  mkdir -p "$DIR/files"
  dell_packages > "$DIR/packages.tsv"
  [[ -s $DIR/packages.tsv ]] || die "Nothing to download"
  say "$TARGET ($SYSID)"; print_packages < "$DIR/packages.tsv"
  confirm "Download these?" || die "Cancelled"
  local g v d p h n f
  while IFS=$'\t' read -r g v d p h n; do
    f=${p##*/}; say "$f"
    curl -fsSL --retry 3 -o "$DIR/files/$f" "$DELL/$p" || die "Download failed: $f"
    printf '%s  files/%s\n' "$h" "$f" >> "$DIR/SHA256SUMS"
  done < "$DIR/packages.tsv"
  (cd "$DIR" && sha256sum --quiet -c SHA256SUMS) || die "A file does not match Dell's SHA-256"
  printf '%s\n' "$SYSID" > "$DIR/system-id"
  say; say "All files match Dell's SHA-256: $DIR"
  say "perccli2 (PERC12 and later) and perccli (older) are not in the catalog. Get them from Dell's support page."
}

# Only touch a RAID controller when every array is known to be healthy.
# perccli2 is for PERC12/13, perccli for older cards; each sees only its own.
raid_ok() {
  local c out seen=no
  for c in perccli2 perccli64 perccli storcli2 storcli64 storcli; do
    have "$c" || continue
    out=$("$c" /call/vall show 2>&1) || continue
    if grep -qwE 'OfLn|Pdgd|Dgrd|Rec' <<<"$out"; then
      warn "raid: skipped, $c reports an array that is not optimal"; return 1
    fi
    if grep -qw 'Optl' <<<"$out"; then seen=yes; fi
  done
  [[ $seen == yes ]] || { warn "raid: skipped, the array state could not be read (install perccli2, or perccli for older cards)"; return 1; }
}

cmd_update() {
  [[ $(id -u) -eq 0 ]] || die "update needs root"
  [[ -n $DIR && -r $DIR/packages.tsv && -r $DIR/system-id ]] || die "update needs a --dir made by 'collect'"
  identify
  [[ $VENDOR == dell ]] || die "update supports Dell only"
  [[ $(cat "$DIR/system-id") == "$SYSID" ]] || die "These files are for system $(cat "$DIR/system-id"), but this is $SYSID"
  (cd "$DIR" && sha256sum --quiet -c SHA256SUMS) || die "The files are damaged or incomplete"

  local g v d p h n f rc want one todo=() manual=()
  for want in $GROUPS_ALL; do
    wants "$want" || continue
    one=no
    while IFS=$'\t' read -r g v d p h n <&3; do
      [[ $g == "$want" ]] || continue
      f=$DIR/files/${p##*/}
      if [[ $f == *.EXE ]]; then manual+=("$n $v: ${f##*/}"); continue; fi
      # The newest comes first. Never flash two BIOS or BMC versions in one go.
      if [[ $one == yes ]]; then say "older : $n $v"; continue; fi
      if [[ $g == raid ]] && ! raid_ok; then continue; fi
      # Dell packages check for themselves whether they apply (-c changes nothing).
      rc=0; bash "$f" -c > "$DIR/check.log" 2>&1 || rc=$?
      case $rc in
        0) say "apply : $n $v"; todo+=("$f")
           if [[ $g == bios || $g == bmc ]]; then one=yes; fi ;;
        3) say "same  : $n $v (this version or newer is installed)" ;;
        4|5) say "n/a   : $n" ;;
        *) warn "$n: check failed with code $rc, skipped"; sed 's/^/    /' "$DIR/check.log" >&2 ;;
      esac
    done 3< "$DIR/packages.tsv"
  done
  if ((${#manual[@]})); then
    say; say "Only a Windows package exists for these. Upload them in the iDRAC web page (System Update):"
    printf '  %s\n' "${manual[@]}"
  fi
  if ((${#todo[@]} == 0)); then say "Nothing to apply."; return; fi
  say
  confirm "Apply ${#todo[@]} package(s)? Do not cut the power until they finish." || die "Cancelled"
  local cycle=no reboot=no
  for f in "${todo[@]}"; do
    say "== ${f##*/}"
    rc=0; bash "$f" -q || rc=$?     # -q: no questions. Never -f (downgrade) or -r (reboot).
    case $rc in
      0|13) ;;
      2|14) reboot=yes ;;
      15|16|18|19) cycle=yes ;;
      *) die "${f##*/} failed with code $rc. Stopped; the remaining packages were not applied." ;;
    esac
  done
  if [[ $cycle == yes ]]; then say "Done. Remove AC power and restore it to finish."
  elif [[ $reboot == yes ]]; then say "Done. Reboot to finish."
  else say "Done."; fi
}

main() {
  while (($#)); do
    case $1 in
      detect|list|collect|update) [[ -z $COMMAND ]] || die "Give one command"; COMMAND=$1; shift ;;
      --dir|--model|--only)
        (($# >= 2)) || die "$1 needs a value"
        case $1 in --dir) DIR=$2 ;; --model) MODEL=$2 ;; --only) ONLY=${2//,/ } ;; esac; shift 2 ;;
      -y|--yes) ASSUME_YES=yes; shift ;;
      -h|--help) usage; exit 0 ;;
      *) die "Unknown argument: $1 (see --help)" ;;
    esac
  done
  local g; for g in $ONLY; do [[ " $GROUPS_ALL " == *" $g "* ]] || die "Unknown group: $g (use: $GROUPS_ALL)"; done
  [[ -n $COMMAND ]] || { usage; exit 1; }
  "cmd_$COMMAND"
}
main "$@"
