#!/usr/bin/env bash
set -euo pipefail
plugin_dir="$(cd -- "$(dirname -- "$0")/.." && pwd)"
config_dir="${XDG_CONFIG_HOME:-$HOME/.config}"
installed_dir="$config_dir/omarchy/plugins/rog-helper"

expected_writer_sha256="47bf777bf5e0146051c3c459eb4d1af3d1f74d1b2450f67a89a98681f5109641"
expected_hook_sha256="7e83792a449f238d723df986d90a494ca09351b98d87d0326f231a5d670c9f66"
expected_install_sha256="2d19954cbc760aeb0a94c58949a8847570c0357362e631ce1b67c3981dfb23b9"
expected_conf_sha256="dac489bd55960e1e13d37915304385a0bef4b337499b168a367db49a4e78c474"

[[ "$(cat /sys/class/dmi/id/product_name 2>/dev/null || true)" == *GZ302EA* ]] || {
  echo 'Only GZ302EA disk-unlock lighting has been verified.' >&2
  exit 1
}
command -v z13ctl >/dev/null || { echo 'Install z13ctl first; see README.' >&2; exit 1; }
command -v omarchy-boot-rebuild >/dev/null || { echo 'omarchy-boot-rebuild is required.' >&2; exit 1; }
[[ -f "$installed_dir/backend.py" ]] || installed_dir="$plugin_dir"

for candidate in "$plugin_dir/scripts/write-unlock-lighting" "$installed_dir/scripts/write-unlock-lighting"; do
  if [[ -f "$candidate" ]]; then
    [[ "$(sha256sum "$candidate" | awk '{print $1}')" == "$expected_writer_sha256" ]] || {
      echo 'Installed plugin unlock-lighting helper differs from reviewed snapshot.' >&2
      exit 1
    }
  fi
done

# Stage and verify all pinned helper and initcpio files in root-owned staging,
# and roll back every system change if omarchy-boot-rebuild fails.
sudo bash -euo pipefail -s -- \
  "$expected_writer_sha256" \
  "$expected_hook_sha256" \
  "$expected_install_sha256" \
  "$expected_conf_sha256" \
  "$USER" \
  "$HOME" \
  "$installed_dir" <<'ROOT_INSTALL'
expected_writer_sha256="$1"
expected_hook_sha256="$2"
expected_install_sha256="$3"
expected_conf_sha256="$4"
target_user="$5"
target_home="$6"
target_installed_dir="$7"

root_tmp="$(mktemp -d /run/rog-helper-unlock.XXXXXX)"
chmod 700 "$root_tmp"
backup_dir="$root_tmp/backup"
mkdir -p "$backup_dir"

committed=0
systemd_touched=0
created_rog_dir=0
created_dropin_dir=0
tracked_files=(
  /usr/local/libexec/rog-helper-write-unlock-lighting
  /etc/initcpio/hooks/rog-z13-keyboard
  /etc/initcpio/install/rog-z13-keyboard
  /etc/mkinitcpio.conf.d/zz-rog-z13-keyboard.conf
  /etc/rog-helper/unlock-lighting
  /etc/systemd/system/z13-login-keyboard-light.service.d/10-rog-helper.conf
)

backup_key() {
  printf '%s' "$1" | tr '/' '_'
}

rollback() {
  local path key
  for path in "${tracked_files[@]}"; do
    key="$(backup_key "$path")"
    if [[ -f "$backup_dir/$key.present" ]]; then
      cp -p -- "$backup_dir/$key.data" "$path" 2>/dev/null || true
    elif [[ -f "$backup_dir/$key.absent" ]]; then
      rm -f -- "$path" 2>/dev/null || true
    fi
  done
  if [[ $created_dropin_dir -eq 1 ]]; then
    rmdir /etc/systemd/system/z13-login-keyboard-light.service.d 2>/dev/null || true
  fi
  if [[ $created_rog_dir -eq 1 ]]; then
    rmdir /etc/rog-helper 2>/dev/null || true
  fi
  if [[ $systemd_touched -eq 1 ]]; then
    systemctl daemon-reload 2>/dev/null || true
  fi
}

cleanup() {
  if [[ $committed -ne 1 ]]; then
    rollback
  fi
  rm -rf -- "$root_tmp"
}
trap cleanup EXIT

verify_staged() {
  local file="$1" expected="$2" label="$3"
  [[ "$(sha256sum "$file" | awk '{print $1}')" == "$expected" ]] || {
    echo "Root-staged $label checksum mismatch." >&2
    exit 1
  }
}

cat > "$root_tmp/write-unlock-lighting" <<'WRITER'
#!/bin/bash
set -euo pipefail
[[ $# == 2 && $1 =~ ^(off|low|medium|high)$ && $2 =~ ^(logo|[0-9a-fA-F]{6})$ ]] || exit 2
dir=/etc/rog-helper
target="$dir/unlock-lighting"
created_dir=0
had_prev=0
backup=""
tmp=""
if [[ ! -d "$dir" ]]; then
  install -d -m 755 "$dir"
  created_dir=1
fi
cleanup() {
  rm -f -- "$tmp" "$backup"
}
rollback() {
  if [[ $had_prev -eq 1 && -n "$backup" && -f "$backup" ]]; then
    mv -f -- "$backup" "$target" 2>/dev/null || true
    sync -f "$dir" 2>/dev/null || true
  else
    rm -f -- "$target" 2>/dev/null || true
    if [[ $created_dir -eq 1 ]]; then
      rmdir -- "$dir" 2>/dev/null || true
    fi
  fi
}
trap cleanup EXIT
if [[ -f "$target" ]]; then
  backup=$(mktemp "$dir/.rog-keyboard-bak.XXXXXX")
  cp -p -- "$target" "$backup"
  had_prev=1
fi
tmp=$(mktemp "$dir/.rog-keyboard.XXXXXX")
printf '%s %s\n' "$1" "$2" > "$tmp"
chmod 0644 "$tmp"
mv -f -- "$tmp" "$target"
tmp=""
sync -f "$dir"
if ! /usr/bin/omarchy-boot-rebuild linux-omarchy; then
  rollback
  exit 1
fi
WRITER

cat > "$root_tmp/rog-z13-keyboard.hook" <<'HOOK'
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

cat > "$root_tmp/rog-z13-keyboard.install" <<'INSTALL'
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

cat > "$root_tmp/zz-rog-z13-keyboard.conf" <<'CONF'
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

cat > "$root_tmp/10-rog-helper.conf" <<DROPIN
[Service]
User=$target_user
Environment=HOME=$target_home
ExecStart=
ExecStart=/usr/bin/python3 -B $target_installed_dir/backend.py login-boot
DROPIN

verify_staged "$root_tmp/write-unlock-lighting" "$expected_writer_sha256" "unlock-lighting helper"
verify_staged "$root_tmp/rog-z13-keyboard.hook" "$expected_hook_sha256" "initcpio hook"
verify_staged "$root_tmp/rog-z13-keyboard.install" "$expected_install_sha256" "initcpio install script"
verify_staged "$root_tmp/zz-rog-z13-keyboard.conf" "$expected_conf_sha256" "mkinitcpio drop-in"

for path in "${tracked_files[@]}"; do
  key="$(backup_key "$path")"
  if [[ -f "$path" ]]; then
    cp -p -- "$path" "$backup_dir/$key.data"
    : > "$backup_dir/$key.present"
  else
    : > "$backup_dir/$key.absent"
  fi
done

[[ -d /etc/rog-helper ]] || created_rog_dir=1
install -d -m 755 /usr/local/libexec /etc/rog-helper /etc/initcpio/hooks /etc/initcpio/install /etc/mkinitcpio.conf.d
install -m 755 "$root_tmp/write-unlock-lighting" /usr/local/libexec/rog-helper-write-unlock-lighting
install -m 644 "$root_tmp/rog-z13-keyboard.hook" /etc/initcpio/hooks/rog-z13-keyboard
install -m 644 "$root_tmp/rog-z13-keyboard.install" /etc/initcpio/install/rog-z13-keyboard
install -m 644 "$root_tmp/zz-rog-z13-keyboard.conf" /etc/mkinitcpio.conf.d/zz-rog-z13-keyboard.conf

if [[ ! -f /etc/rog-helper/unlock-lighting ]]; then
  printf 'medium logo\n' > "$root_tmp/unlock-lighting"
  install -m 644 "$root_tmp/unlock-lighting" /etc/rog-helper/unlock-lighting
else
  chmod 644 /etc/rog-helper/unlock-lighting
fi

if [[ -f /etc/systemd/system/z13-login-keyboard-light.service ]]; then
  [[ -d /etc/systemd/system/z13-login-keyboard-light.service.d ]] || created_dropin_dir=1
  install -d -m 755 /etc/systemd/system/z13-login-keyboard-light.service.d
  install -m 644 "$root_tmp/10-rog-helper.conf" /etc/systemd/system/z13-login-keyboard-light.service.d/10-rog-helper.conf
  systemd_touched=1
  systemctl daemon-reload
fi

/usr/bin/omarchy-boot-rebuild linux-omarchy
committed=1
ROOT_INSTALL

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

echo 'Disk-unlock keyboard lighting helper installed and boot image rebuilt.'
