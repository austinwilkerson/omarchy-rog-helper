#!/usr/bin/env bash
set -euo pipefail
plugin_dir="$(cd -- "$(dirname -- "$0")/.." && pwd)"
config_dir="${XDG_CONFIG_HOME:-$HOME/.config}"
installed_dir="$config_dir/omarchy/plugins/rog-helper"
[[ "$(cat /sys/class/dmi/id/product_name 2>/dev/null || true)" == *GZ302EA* ]] || {
  echo 'Only GZ302EA disk-unlock lighting has been verified.' >&2
  exit 1
}
command -v z13ctl >/dev/null || { echo 'Install z13ctl first; see README.' >&2; exit 1; }
command -v omarchy-boot-rebuild >/dev/null || { echo 'omarchy-boot-rebuild is required.' >&2; exit 1; }
[[ -f "$installed_dir/backend.py" ]] || installed_dir="$plugin_dir"

tmp_dir="$(mktemp -d)"
chmod 700 "$tmp_dir"
trap 'rm -rf "$tmp_dir"' EXIT

cat > "$tmp_dir/rog-z13-keyboard.hook" <<'HOOK'
run_hook() {
  local accent attempt level color
  accent=$(sed -n 's/^accent=#\([0-9a-fA-F]\{6\}\)$/\1/p' /.extra/global_credentials/omarchy-splash.cred 2>/dev/null | head -n 1)
  accent=${accent:-a8cd76}
  level=medium
  color=logo
  if [ -r /etc/rog-helper/unlock-lighting ]; then
    read -r level color < /etc/rog-helper/unlock-lighting
  fi
  case "$level" in off|low|medium|high) ;; *) level=medium ;; esac
  if ! printf '%s\n' "$color" | sed -n '/^[0-9a-fA-F]\{6\}$/p' | grep -q .; then
    color=$accent
  fi
  set -- apply --mode static --color "$color" --brightness "$level"
  [ "$level" != off ] || set -- off
  for attempt in 1 2 3; do
    if timeout 1 /usr/bin/z13ctl --device keyboard "$@" >/dev/null 2>&1; then
      echo '<6>rog-helper: enabled Z13 keyboard backlight for disk unlock' >/dev/kmsg
      return 0
    fi
    sleep 0.2
  done
  echo '<4>rog-helper: Z13 keyboard unavailable before disk unlock' >/dev/kmsg
  return 0
}
HOOK

cat > "$tmp_dir/rog-z13-keyboard.install" <<'INSTALL'
build() {
  add_module hid_asus
  add_binary /usr/local/bin/z13ctl /usr/bin/z13ctl
  add_binary /usr/bin/timeout
  add_file /etc/rog-helper/unlock-lighting
  add_runscript
}

help() {
  echo 'Light the ROG Flow Z13 keyboard before disk unlock.'
}
INSTALL

cat > "$tmp_dir/zz-rog-z13-keyboard.conf" <<'CONF'
_rog_hooks=()
for _rog_hook in "${HOOKS[@]}"; do
  if [[ $_rog_hook == omarchy-splash || $_rog_hook == plymouth ]]; then
    _rog_hooks+=(rog-z13-keyboard)
  fi
  _rog_hooks+=("$_rog_hook")
done
HOOKS=("${_rog_hooks[@]}")
unset _rog_hooks _rog_hook
CONF

cat > "$tmp_dir/10-rog-helper.conf" <<DROPIN
[Service]
User=$USER
Environment=HOME=$HOME
ExecStart=
ExecStart=/usr/bin/python3 -B $installed_dir/backend.py login-boot
DROPIN

sudo install -d -m 755 /usr/local/libexec /etc/rog-helper /etc/initcpio/hooks /etc/initcpio/install /etc/mkinitcpio.conf.d
sudo install -m 755 "$plugin_dir/scripts/write-unlock-lighting" /usr/local/libexec/rog-helper-write-unlock-lighting
sudo install -m 644 "$tmp_dir/rog-z13-keyboard.hook" /etc/initcpio/hooks/rog-z13-keyboard
sudo install -m 644 "$tmp_dir/rog-z13-keyboard.install" /etc/initcpio/install/rog-z13-keyboard
sudo install -m 644 "$tmp_dir/zz-rog-z13-keyboard.conf" /etc/mkinitcpio.conf.d/zz-rog-z13-keyboard.conf

if [[ ! -f /etc/rog-helper/unlock-lighting ]]; then
  printf 'medium logo\n' > "$tmp_dir/unlock-lighting"
  sudo install -m 644 "$tmp_dir/unlock-lighting" /etc/rog-helper/unlock-lighting
else
  sudo chmod 644 /etc/rog-helper/unlock-lighting
fi

if [[ -f /etc/systemd/system/z13-login-keyboard-light.service ]]; then
  sudo install -d -m 755 /etc/systemd/system/z13-login-keyboard-light.service.d
  sudo install -m 644 "$tmp_dir/10-rog-helper.conf" /etc/systemd/system/z13-login-keyboard-light.service.d/10-rog-helper.conf
  sudo systemctl daemon-reload
fi

mkdir -p "$config_dir/systemd/user"
cat > "$config_dir/systemd/user/rog-helper-restore-keyboard.service" <<'UNIT'
[Unit]
Description=Restore desktop keyboard lighting after login
PartOf=graphical-session.target

[Service]
Type=oneshot
ExecStart=/usr/bin/python3 -B %h/.config/omarchy/plugins/rog-helper/backend.py login-restore

[Install]
WantedBy=graphical-session.target
UNIT
systemctl --user daemon-reload
systemctl --user enable rog-helper-restore-keyboard.service

sudo /usr/bin/omarchy-boot-rebuild linux-omarchy
echo 'Disk-unlock keyboard lighting helper installed and boot image rebuilt.'
