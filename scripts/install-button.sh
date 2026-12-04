#!/usr/bin/env bash
set -euo pipefail
config_dir="${XDG_CONFIG_HOME:-$HOME/.config}"
plugin_dir="$config_dir/omarchy/plugins/rog-helper"
expected_rule_sha256="aceafa43e42b257a2c8bc9364c1a9bee8d7b246bb98ef705a290d1220c984a63"
[[ -f "$plugin_dir/button_listener.py" ]] || {
  echo 'Install ROG Helper before setting up its button service.' >&2
  exit 1
}
[[ "$(cat /sys/class/dmi/id/product_name 2>/dev/null || true)" == *GZ302EA* ]] || { echo 'Only GZ302EA button mapping has been verified.' >&2; exit 1; }
if [[ -f "$plugin_dir/scripts/70-rog-helper-button.rules" ]]; then
  [[ "$(sha256sum "$plugin_dir/scripts/70-rog-helper-button.rules" | awk '{print $1}')" == "$expected_rule_sha256" ]] || {
    echo 'Installed plugin button udev rule differs from reviewed snapshot.' >&2
    exit 1
  }
fi
# Stage and verify pinned reviewed udev rule bytes inside root-owned staging before installing or reloading.
# No group membership, sudo policy or Hyprland input changes.
sudo bash -euo pipefail -c '
  expected_sha256="$1"
  dest="$2"
  root_tmp="$(mktemp -d /run/rog-helper-udev.XXXXXX)"
  chmod 700 "$root_tmp"
  trap '\''rm -rf -- "$root_tmp"'\'' EXIT
  staged_rule="$root_tmp/70-rog-helper-button.rules"
  cat > "$staged_rule"
  [[ "$(sha256sum "$staged_rule" | awk '\''{print $1}'\'')" == "$expected_sha256" ]] || {
    echo "Root-staged button udev rule checksum mismatch." >&2
    exit 1
  }
  install -Dm 644 "$staged_rule" "$dest"
  udevadm control --reload-rules
  udevadm trigger --subsystem-match=input --action=change
' _ "$expected_rule_sha256" /etc/udev/rules.d/70-rog-helper-button.rules <<'RULES'
# Only the GZ302EA WMI hotkey source, accessible to the active local seat.
ACTION!="remove", SUBSYSTEM=="input", KERNEL=="event*", ATTRS{name}=="Asus WMI hotkeys", ATTR{[dmi/id]product_name}=="*GZ302EA*", TAG+="uaccess"
RULES
mkdir -p "$config_dir/systemd/user"
python3 -B - "$plugin_dir" "$config_dir/systemd/user" <<'PYTHON'
import sys
from pathlib import Path
# Quote systemd arguments; %% protects literal percent in expanded paths.
script=str(Path(sys.argv[1])/'button_listener.py').replace('\\','\\\\').replace('"','\\"').replace('%','%%')
unit='''[Unit]
Description=ROG Helper verified Z13 side-button listener
After=graphical-session.target
PartOf=graphical-session.target

[Service]
ExecStart=/usr/bin/python3 -B "SCRIPT"
Restart=on-failure
RestartSec=5
NoNewPrivileges=yes

[Install]
WantedBy=graphical-session.target
'''.replace('SCRIPT',script)
Path(sys.argv[2]).joinpath('rog-helper-button.service').write_text(unit)
PYTHON
systemctl --user daemon-reload
systemctl --user enable rog-helper-button.service
systemctl --user restart rog-helper-button.service
