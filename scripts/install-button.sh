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
# Stage pinned reviewed udev rule bytes in a private temp directory and verify SHA-256 before root install.
tmp_dir="$(mktemp -d)"
chmod 700 "$tmp_dir"
trap 'rm -rf "$tmp_dir"' EXIT
staged_rule="$tmp_dir/70-rog-helper-button.rules"
cat > "$staged_rule" <<'RULES'
# Only the GZ302EA WMI hotkey source, accessible to the active local seat.
ACTION!="remove", SUBSYSTEM=="input", KERNEL=="event*", ATTRS{name}=="Asus WMI hotkeys", ATTR{[dmi/id]product_name}=="*GZ302EA*", TAG+="uaccess"
RULES
[[ "$(sha256sum "$staged_rule" | awk '{print $1}')" == "$expected_rule_sha256" ]] || {
  echo 'Staged button udev rule checksum mismatch.' >&2
  exit 1
}
if [[ -f "$plugin_dir/scripts/70-rog-helper-button.rules" ]]; then
  [[ "$(sha256sum "$plugin_dir/scripts/70-rog-helper-button.rules" | awk '{print $1}')" == "$expected_rule_sha256" ]] || {
    echo 'Installed plugin button udev rule differs from reviewed snapshot.' >&2
    exit 1
  }
fi
# No group membership, sudo policy or Hyprland input changes.
sudo install -m 644 "$staged_rule" /etc/udev/rules.d/70-rog-helper-button.rules
sudo udevadm control --reload-rules
sudo udevadm trigger --subsystem-match=input --action=change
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
