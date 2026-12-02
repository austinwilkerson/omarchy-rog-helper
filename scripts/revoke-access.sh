#!/usr/bin/env bash
# Called by the optional component removers. Clear cached udev tags and ACLs.
set -euo pipefail
component="${1:-}"
[[ "$component" == button || "$component" == lightbar ]] || exit 2
rule_name="70-rog-helper-${component}.rules"
subsystem=input
[[ "$component" != lightbar ]] || subsystem=hidraw
sudo rm -f "/etc/udev/rules.d/$rule_name"
# udev retains tags in its database. Apply a pinned reviewed subtractive rule once
# from a private temp directory without reading rule bytes from a user-writable checkout.
tmp_dir="$(mktemp -d)"
chmod 700 "$tmp_dir"
trap 'rm -rf "$tmp_dir"' EXIT
cleanup_file="$tmp_dir/$rule_name"
if [[ "$component" == button ]]; then
    expected_cleanup_sha256="d5725cafe93bdc1d85506c7a787c15909f6c88ef65c85e05b58d70d35182831d"
    cat > "$cleanup_file" <<'RULES'
# Only the GZ302EA WMI hotkey source, accessible to the active local seat.
ACTION!="remove", SUBSYSTEM=="input", KERNEL=="event*", ATTRS{name}=="Asus WMI hotkeys", ATTR{[dmi/id]product_name}=="*GZ302EA*", TAG-="uaccess"
RULES
else
    expected_cleanup_sha256="06ac5b9e3969b69c05426f68df1f4fe92a67d05df0ddd3e996f30dcc6ff67ce8"
    cat > "$cleanup_file" <<'RULES'
# Optional z13ctl one-shot access, restricted to GZ302EA rear lightbar HID.
ACTION!="remove", SUBSYSTEM=="hidraw", ATTRS{idVendor}=="0b05", ATTRS{idProduct}=="18c6", ATTR{[dmi/id]product_name}=="*GZ302EA*", TAG-="uaccess"
RULES
fi
[[ "$(sha256sum "$cleanup_file" | awk '{print $1}')" == "$expected_cleanup_sha256" ]] || {
    echo 'Staged cleanup udev rule checksum mismatch.' >&2
    exit 1
}
sudo install -Dm 644 "$cleanup_file" "/run/udev/rules.d/$rule_name"
sudo udevadm control --reload-rules
sudo udevadm trigger --subsystem-match="$subsystem" --action=change
sudo udevadm settle
sudo rm -f "/run/udev/rules.d/$rule_name"
sudo udevadm control --reload-rules
# Removing the tag does not remove an ACL already installed on the device node.
if command -v setfacl >/dev/null; then
    task_user_uid="$(id -u)"
    while IFS= read -r device_node; do
        [[ -n "$device_node" ]] || continue
        sudo setfacl -x "u:$task_user_uid" "$device_node" || true
    done < <(python3 -B - "$component" <<'PYTHON'
import glob, sys
from pathlib import Path
try:
    product = Path('/sys/class/dmi/id/product_name').read_text()
except OSError:
    raise SystemExit(0)
if 'GZ302EA' not in product:
    raise SystemExit(0)
if sys.argv[1] == 'button':
    for name in glob.glob('/sys/class/input/event*/device/name'):
        try:
            if Path(name).read_text().strip() == 'Asus WMI hotkeys':
                print('/dev/input/' + Path(name).parents[1].name)
        except OSError:
            continue
else:
    for node in glob.glob('/sys/class/hidraw/hidraw*'):
        try:
            info = Path(node + '/device/uevent').read_text()
        except OSError:
            continue
        if 'HID_ID=0003:00000B05:000018C6' in info:
            print('/dev/' + Path(node).name)
PYTHON
    )
else:
    echo 'Note: setfacl not found; existing device ACLs will clear on next reboot or replug.' >&2
fi
