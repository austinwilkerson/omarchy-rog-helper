#!/usr/bin/env bash
set -euo pipefail
plugin_dir="$(cd -- "$(dirname -- "$0")/.." && pwd)"
expected_rule_sha256="f770dfa4bf257d599393660dc4d3d7debbb428cf17ad6bc7fb5eee6b9ca32ded"
[[ "$(cat /sys/class/dmi/id/product_name 2>/dev/null || true)" == *GZ302EA* ]] || { echo 'Only GZ302EA fallback has been verified.' >&2; exit 1; }
command -v z13ctl >/dev/null || { echo 'Install z13ctl first; see README.' >&2; exit 1; }
if [[ -f "$plugin_dir/scripts/70-rog-helper-lightbar.rules" ]]; then
  [[ "$(sha256sum "$plugin_dir/scripts/70-rog-helper-lightbar.rules" | awk '{print $1}')" == "$expected_rule_sha256" ]] || {
    echo 'Installed plugin lightbar udev rule differs from reviewed snapshot.' >&2
    exit 1
  }
fi
# Stage and verify pinned reviewed udev rule bytes inside root-owned staging before installing or reloading.
sudo bash -euo pipefail -c '
  expected_sha256="$1"
  dest="$2"
  root_tmp="$(mktemp -d /run/rog-helper-udev.XXXXXX)"
  chmod 700 "$root_tmp"
  trap '\''rm -rf -- "$root_tmp"'\'' EXIT
  staged_rule="$root_tmp/70-rog-helper-lightbar.rules"
  cat > "$staged_rule"
  [[ "$(sha256sum "$staged_rule" | awk '\''{print $1}'\'')" == "$expected_sha256" ]] || {
    echo "Root-staged lightbar udev rule checksum mismatch." >&2
    exit 1
  }
  install -Dm 644 "$staged_rule" "$dest"
  udevadm control --reload-rules
  udevadm trigger --subsystem-match=hidraw --action=change
' _ "$expected_rule_sha256" /etc/udev/rules.d/70-rog-helper-lightbar.rules <<'RULES'
# Optional z13ctl one-shot access, restricted to GZ302EA rear lightbar HID.
ACTION!="remove", SUBSYSTEM=="hidraw", ATTRS{idVendor}=="0b05", ATTRS{idProduct}=="18c6", ATTR{[dmi/id]product_name}=="*GZ302EA*", TAG+="uaccess"
RULES
