#!/usr/bin/env bash
# Tests server-fw.sh with a fake machine, catalog and packages. Flashes nothing.
set -uo pipefail
cd "$(dirname "$0")/.." || exit 1
T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
pass=0; fail=0
ok() { pass=$((pass+1)); }
ng() { fail=$((fail+1)); printf 'FAIL: %s\n' "$1"; }
has() { if grep -qF -- "$2" <<<"$3"; then ok; else ng "$1: missing '$2'"; fi; }
hasnt() { if grep -qF -- "$2" <<<"$3"; then ng "$1: unexpected '$2'"; else ok; fi; }

mkdir "$T/bin" "$T/www"
bin() { cat > "$T/bin/$1"; chmod +x "$T/bin/$1"; }
machine() { bin dmidecode <<X
#!/bin/sh
case "\$2" in system-manufacturer) echo "$1";; system-product-name) echo "$2";; baseboard-product-name) echo BRD;; system) echo "SKU Number: SKU=$3;ModelName=$2";; esac
X
}
bin id <<<$'#!/bin/sh\necho 0'
# curl that serves packages from $T/www
bin curl <<X
#!/bin/bash
while ((\$#)); do case \$1 in -o) o=\$2; shift 2;; http*) u=\$1; shift;; *) shift;; esac; done
cp "$T/www/\${u##*/}" "\$o"
X
# A package that logs its calls. -c exits with \$2, -q with \$3.
dup() { printf '#!/bin/sh\necho "%s $*" >> "%s/log"\ncase $1 in -c) exit %s;; -q) exit %s;; esac\n' "$1" "$T" "$2" "$3" > "$T/www/$1"; }
item() { # file releaseID version type name
  printf '<SoftwareComponent releaseID="%s" releaseDate="D" vendorVersion="%s" path="F/1/%s" hash="%s" hashAlgorithm="SHA256">\n<Name><Display lang="en"><![CDATA[%s]]></Display></Name><ComponentType value="%s"></ComponentType><Model systemID="0D91" systemIDType="BIOS"><Display lang="en"><![CDATA[XE9780]]></Display></Model></SoftwareComponent>\n' \
    "$2" "$3" "$1" "$(sha256sum < "$T/www/$1" | cut -d' ' -f1)" "$5" "$4"; }
build() { { echo '<Manifest>'
  item BIOS_AAAAA_LN64_1.BIN AAAAA 1.0 BIOS 'Server BIOS'; item BIOS_AAAAA_WN64_1.EXE AAAAA 1.0 BIOS 'Server BIOS'
  item BIOS_GGGGG_LN64_0.BIN GGGGG 0.9 BIOS 'Old BIOS'
  item iDRAC_BBBBB_LN64_2.BIN BBBBB 2.0 FRMW 'iDRAC'; item X_Accelerators_Firmware_CCCCC_WN64_3.EXE CCCCC 3.0 FRMW 'HGX B200'
  item SAS-RAID_Firmware_DDDDD_LN64_4.BIN DDDDD 4.0 FRMW 'PERC'; item Network_Firmware_EEEEE_LN_5.BIN EEEEE 5.0 FRMW 'NIC'
  item Drivers_FFFFF_LN64_6.BIN FFFFF 6.0 APAC 'Driver pack'; echo '</Manifest>'; } | iconv -f UTF-8 -t UTF-16 | gzip > "$T/cat.gz"; }
dup BIOS_AAAAA_LN64_1.BIN 0 2; dup BIOS_AAAAA_WN64_1.EXE 0 0; dup iDRAC_BBBBB_LN64_2.BIN 3 0; dup X_Accelerators_Firmware_CCCCC_WN64_3.EXE 0 0
dup BIOS_GGGGG_LN64_0.BIN 0 2; dup SAS-RAID_Firmware_DDDDD_LN64_4.BIN 0 0; dup Network_Firmware_EEEEE_LN_5.BIN 5 0; dup Drivers_FFFFF_LN64_6.BIN 0 0
build
fw() { PATH="$T/bin:$PATH" SERVERFW_CATALOG="$T/cat.gz" bash server-fw.sh "$@" 2>&1; }

machine 'Dell Inc.' 'PowerEdge XE9780' 0D91
o=$(fw list); has list '(0D91)' "$o"; has list 'Server BIOS' "$o"; has list 'HGX B200  [via iDRAC]' "$o"; hasnt list 'Driver pack' "$o"
if (($(grep -c 'Server BIOS' <<<"$o") == 1)); then ok; else ng 'list: BIOS shown twice'; fi
o=$(fw list --model XE9780 --only bios); has model 'Server BIOS' "$o"; hasnt model 'iDRAC' "$o"
o=$(fw list --model XE1); has nomodel "no model called" "$o"
o=$(fw list --only foo); has group 'Unknown group' "$o"
o=$(fw collect --dir "$T/d" --yes); has collect "All files match Dell's SHA-256" "$o"
rm -f "$T/log"; o=$(fw update --dir "$T/d" --yes)
has update 'apply : Server BIOS' "$o"; has update 'same  : iDRAC' "$o"; has update 'n/a   : NIC' "$o"
has update 'the array state could not be read' "$o"; has update 'Reboot to finish' "$o"; has update 'Upload them in the iDRAC' "$o"
l=$(cat "$T/log"); has oldbios 'older : Old BIOS' "$o"; hasnt oldbios 'BIOS_GGGGG' "$l"; has log 'BIOS_AAAAA_LN64_1.BIN -q' "$l"; hasnt log 'iDRAC_BBBBB_LN64_2.BIN -q' "$l"; hasnt log 'SAS-RAID' "$l"; hasnt log '.EXE' "$l"
bin perccli2 <<<'echo "0/1 RAID1 Dgrd RW"'; rm -f "$T/log"; o=$(fw update --dir "$T/d" --only raid --yes); has degraded 'not optimal' "$o"; if [[ -e $T/log ]]; then ng 'degraded: ran the package'; else ok; fi
bin perccli2 <<<'echo "0/1 RAID1 Optl RW"'; o=$(fw update --dir "$T/d" --only raid --yes); has healthy 'apply : PERC' "$o"
o=$(fw update --dir "$T/d" </dev/null); has noconfirm 'Use --yes' "$o"
machine 'Dell Inc.' 'PowerEdge XE9680' 0B73; o=$(fw update --dir "$T/d" --yes); has othermodel 'These files are for system 0D91' "$o"
machine 'Dell Inc.' 'PowerEdge XE9780' 0D91; echo x >> "$T/d/files/BIOS_AAAAA_LN64_1.BIN"; o=$(fw update --dir "$T/d" --yes 2>&1); has damaged 'damaged or incomplete' "$o"
dup BIOS_AAAAA_LN64_1.BIN 0 1; o=$(fw collect --dir "$T/bad" --yes); has badsum "does not match Dell's SHA-256" "$o"
build; fw collect --dir "$T/f" --only bios,nic --yes >/dev/null; o=$(fw update --dir "$T/f" --yes); has failed 'failed with code 1. Stopped' "$o"
machine Supermicro SYS-A22GA-NBRT 0000; o=$(fw list); has smc 'swdownload' "$o"; o=$(fw update --dir "$T/d" --yes); has smc 'Dell only' "$o"
printf '%d passed, %d failed\n' "$pass" "$fail"; ((fail == 0))
