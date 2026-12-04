#!/usr/bin/env bash
set -euo pipefail
config_dir="${XDG_CONFIG_HOME:-$HOME/.config}"

systemctl --user disable --now rog-helper-restore-keyboard.service 2>/dev/null || true
rm -f "$config_dir/systemd/user/rog-helper-restore-keyboard.service"
systemctl --user daemon-reload 2>/dev/null || true

sudo rm -f \
  /usr/local/libexec/rog-helper-write-unlock-lighting \
  /etc/initcpio/hooks/rog-z13-keyboard \
  /etc/initcpio/install/rog-z13-keyboard \
  /etc/mkinitcpio.conf.d/zz-rog-z13-keyboard.conf \
  /etc/rog-helper/unlock-lighting \
  /etc/systemd/system/z13-login-keyboard-light.service.d/10-rog-helper.conf
sudo rmdir /etc/rog-helper /etc/systemd/system/z13-login-keyboard-light.service.d 2>/dev/null || true
sudo systemctl daemon-reload 2>/dev/null || true

if command -v omarchy-boot-rebuild >/dev/null; then
  sudo /usr/bin/omarchy-boot-rebuild linux-omarchy
fi
echo 'Disk-unlock keyboard lighting helper removed.'
