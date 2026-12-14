#!/usr/bin/env bash
set -euo pipefail
plugin_dir="$(cd -- "$(dirname -- "$0")/.." && pwd)"
config_dir="${XDG_CONFIG_HOME:-$HOME/.config}"
installed_dir="$config_dir/omarchy/plugins/rog-helper"

expected_writer_sha256="f4a5ee54ea5d6117f29103d83b03d0cc7574f9427732f6b4f193d13fc5785619"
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
# derive target identity from the authenticated sudo user, and verify rollback
# of config, boot store, and ESP artifacts before discarding recovery backups.
sudo bash -euo pipefail -s -- \
  "$expected_writer_sha256" \
  "$expected_hook_sha256" \
  "$expected_install_sha256" \
  "$expected_conf_sha256" <<'ROOT_INSTALL'
expected_writer_sha256="$1"
expected_hook_sha256="$2"
expected_install_sha256="$3"
expected_conf_sha256="$4"

boot_store=/var/lib/omarchy/boot
root_tmp="$(mktemp -d /run/rog-helper-unlock.XXXXXX)"
chmod 700 "$root_tmp"
backup_dir="$root_tmp/backup"
boot_backup_dir="$root_tmp/boot-backup"
mkdir -p "$backup_dir" "$boot_backup_dir"

committed=0
systemd_touched=0
created_rog_dir=0
created_dropin_dir=0
boot_rebuild_started=0
boot_restore_verified=0
config_restore_verified=0
store_present=0
store_bak_dir=""
boot_roots=()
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

resolve_boot_roots() {
  local esp="" boot_part="" candidate existing seen
  boot_roots=(/boot)
  if [[ -x /usr/bin/omarchy-boot-partitions ]]; then
    if IFS=$'\t' read -r esp boot_part < <(/usr/bin/omarchy-boot-partitions 2>/dev/null || true); then
      for candidate in "$boot_part" "$esp"; do
        [[ -n "$candidate" && -d "$candidate" ]] || continue
        seen=0
        for existing in "${boot_roots[@]}"; do
          [[ "$existing" == "$candidate" ]] && seen=1 && break
        done
        [[ $seen -eq 1 ]] || boot_roots+=("$candidate")
      done
    fi
  fi
}

hash_dir_files() {
  local base_dir="$1"
  (
    cd -- "$base_dir"
    find . -type f -print0 | LC_ALL=C sort -z | xargs -0 -r sha256sum
  )
}

verify_dir_matches_manifest() {
  local base_dir="$1" manifest="$2"
  [[ -d "$base_dir" && ! -L "$base_dir" && -f "$manifest" ]] || return 1
  local current
  current="$(hash_dir_files "$base_dir" 2>/dev/null)" || return 1
  [[ "$current" == "$(cat "$manifest")" ]]
}

snapshot_boot_artifacts() {
  local nullglob_was_set=0 bdir path key prev_target prev_name prev_img_dir
  shopt -q nullglob && nullglob_was_set=1
  shopt -s nullglob
  resolve_boot_roots

  if [[ -d "$boot_store" ]]; then
    store_present=1
    : > "$boot_backup_dir/store-images.manifest"
    for path in "$boot_store"/images/linux-omarchy-*; do
      [[ -d "$path" && ! -L "$path" ]] || continue
      printf '%s\n' "$(basename "$path")" >> "$boot_backup_dir/store-images.manifest"
    done
    if [[ -L "$boot_store/current/linux-omarchy" ]]; then
      prev_target="$(readlink "$boot_store/current/linux-omarchy")"
      printf '%s\n' "$prev_target" > "$boot_backup_dir/store-current.target"
      prev_name="$(basename "$prev_target")"
      prev_img_dir="$boot_store/images/$prev_name"
      if [[ -d "$prev_img_dir" && ! -L "$prev_img_dir" ]]; then
        printf '%s\n' "$prev_name" > "$boot_backup_dir/store-prev-image.name"
        hash_dir_files "$prev_img_dir" > "$boot_backup_dir/store-prev-image.sha256"
        if [[ -d "$boot_store/tmp" ]]; then
          store_bak_dir="$(mktemp -d "$boot_store/tmp/rog-helper-bak.XXXXXX")"
          chmod 700 "$store_bak_dir"
          cp -a --reflink=auto -- "$prev_img_dir" "$store_bak_dir/prev-image"
        else
          cp -a --reflink=auto -- "$prev_img_dir" "$boot_backup_dir/prev-image"
        fi
      fi
    fi
    : > "$boot_backup_dir/store-published.manifest"
    for path in "$boot_store"/published/*linux-omarchy*; do
      [[ -f "$path" && ! -L "$path" ]] || continue
      key="$(backup_key "$path")"
      cp -p -- "$path" "$boot_backup_dir/$key.data"
      sha256sum "$path" | awk '{print $1}' > "$boot_backup_dir/$key.sha256"
      printf '%s\n' "$path" >> "$boot_backup_dir/store-published.manifest"
    done
  fi

  : > "$boot_backup_dir/boot-files.manifest"
  for bdir in "${boot_roots[@]}"; do
    [[ -d "$bdir" ]] || continue
    for path in \
      "$bdir"/initramfs-linux-omarchy*.img \
      "$bdir"/EFI/Linux/*linux-omarchy*.efi \
      "$bdir"/loader/entries/*linux-omarchy*.conf; do
      [[ -f "$path" && ! -L "$path" ]] || continue
      key="$(backup_key "$path")"
      cp -p -- "$path" "$boot_backup_dir/$key.data"
      sha256sum "$path" | awk '{print $1}' > "$boot_backup_dir/$key.sha256"
      printf '%s\n' "$path" >> "$boot_backup_dir/boot-files.manifest"
    done
  done
  [[ $nullglob_was_set -eq 1 ]] || shopt -u nullglob
}

verify_boot_state() {
  local prev_target prev_name path key expected actual
  if [[ $store_present -eq 1 ]]; then
    [[ -d "$boot_store" ]] || return 1
    if [[ -f "$boot_backup_dir/store-current.target" ]]; then
      prev_target="$(cat "$boot_backup_dir/store-current.target")"
      if [[ -f "$boot_backup_dir/store-prev-image.name" ]]; then
        prev_name="$(cat "$boot_backup_dir/store-prev-image.name")"
        verify_dir_matches_manifest "$boot_store/images/$prev_name" "$boot_backup_dir/store-prev-image.sha256" || return 1
      fi
      [[ -L "$boot_store/current/linux-omarchy" ]] || return 1
      [[ "$(readlink "$boot_store/current/linux-omarchy")" == "$prev_target" ]] || return 1
      [[ -d "$boot_store/current/linux-omarchy" ]] || return 1
    else
      [[ ! -e "$boot_store/current/linux-omarchy" && ! -L "$boot_store/current/linux-omarchy" ]] || return 1
    fi
    if [[ -f "$boot_backup_dir/store-published.manifest" ]]; then
      while IFS= read -r path; do
        [[ -n "$path" ]] || continue
        key="$(backup_key "$path")"
        [[ -f "$path" && -f "$boot_backup_dir/$key.sha256" ]] || return 1
        expected="$(cat "$boot_backup_dir/$key.sha256")"
        actual="$(sha256sum "$path" 2>/dev/null | awk '{print $1}')"
        [[ "$actual" == "$expected" ]] || return 1
      done < "$boot_backup_dir/store-published.manifest"
    fi
  fi
  if [[ -f "$boot_backup_dir/boot-files.manifest" ]]; then
    while IFS= read -r path; do
      [[ -n "$path" ]] || continue
      key="$(backup_key "$path")"
      [[ -f "$path" && -f "$boot_backup_dir/$key.sha256" ]] || return 1
      expected="$(cat "$boot_backup_dir/$key.sha256")"
      actual="$(sha256sum "$path" 2>/dev/null | awk '{print $1}')"
      [[ "$actual" == "$expected" ]] || return 1
    done < "$boot_backup_dir/boot-files.manifest"
  fi
  return 0
}

restore_boot_artifacts() {
  local nullglob_was_set=0 bdir path key tmp_restore prev_target prev_name prev_backup img_name
  local stage_dir displaced_dir image_ok=1 store_ok=1 files_ok=1 expected actual
  boot_restore_verified=0
  shopt -q nullglob && nullglob_was_set=1
  shopt -s nullglob

  if [[ $store_present -eq 1 ]]; then
    if [[ ! -d "$boot_store" ]]; then
      store_ok=0
    else
      prev_target=""
      prev_name=""
      if [[ -f "$boot_backup_dir/store-current.target" ]]; then
        prev_target="$(cat "$boot_backup_dir/store-current.target")"
      fi
      if [[ -f "$boot_backup_dir/store-prev-image.name" ]]; then
        prev_name="$(cat "$boot_backup_dir/store-prev-image.name")"
      fi
      prev_backup=""
      if [[ -n "$store_bak_dir" && -d "$store_bak_dir/prev-image" ]]; then
        prev_backup="$store_bak_dir/prev-image"
      elif [[ -d "$boot_backup_dir/prev-image" ]]; then
        prev_backup="$boot_backup_dir/prev-image"
      fi

      if [[ -n "$prev_name" ]]; then
        if ! verify_dir_matches_manifest "$boot_store/images/$prev_name" "$boot_backup_dir/store-prev-image.sha256"; then
          image_ok=0
          if [[ -n "$prev_backup" ]] && verify_dir_matches_manifest "$prev_backup" "$boot_backup_dir/store-prev-image.sha256"; then
            mkdir -p "$boot_store/images" 2>/dev/null || true
            stage_dir="$boot_store/images/.$prev_name.rog-helper-restore.$$"
            displaced_dir="$boot_store/images/.$prev_name.rog-helper-old.$$"
            rm -rf -- "$stage_dir" "$displaced_dir" 2>/dev/null || true
            if cp -a --reflink=auto -- "$prev_backup" "$stage_dir" 2>/dev/null && \
               verify_dir_matches_manifest "$stage_dir" "$boot_backup_dir/store-prev-image.sha256"; then
              if [[ -e "$boot_store/images/$prev_name" || -L "$boot_store/images/$prev_name" ]]; then
                if mv -T -- "$boot_store/images/$prev_name" "$displaced_dir" 2>/dev/null; then
                  if mv -T -- "$stage_dir" "$boot_store/images/$prev_name" 2>/dev/null && \
                     verify_dir_matches_manifest "$boot_store/images/$prev_name" "$boot_backup_dir/store-prev-image.sha256"; then
                    rm -rf -- "$displaced_dir" 2>/dev/null || true
                    image_ok=1
                  else
                    [[ -e "$boot_store/images/$prev_name" || -L "$boot_store/images/$prev_name" ]] || \
                      mv -T -- "$displaced_dir" "$boot_store/images/$prev_name" 2>/dev/null || true
                    rm -rf -- "$stage_dir" 2>/dev/null || true
                  fi
                else
                  rm -rf -- "$stage_dir" 2>/dev/null || true
                fi
              else
                if mv -T -- "$stage_dir" "$boot_store/images/$prev_name" 2>/dev/null && \
                   verify_dir_matches_manifest "$boot_store/images/$prev_name" "$boot_backup_dir/store-prev-image.sha256"; then
                  image_ok=1
                else
                  rm -rf -- "$stage_dir" 2>/dev/null || true
                fi
              fi
            else
              rm -rf -- "$stage_dir" 2>/dev/null || true
            fi
          fi
        fi
      fi

      if [[ -n "$prev_target" ]]; then
        if [[ $image_ok -eq 1 ]]; then
          mkdir -p "$boot_store/current" 2>/dev/null || true
          if ln -sfn "$prev_target" "$boot_store/current/.linux-omarchy.rog-helper-rollback" 2>/dev/null && \
             mv -T "$boot_store/current/.linux-omarchy.rog-helper-rollback" "$boot_store/current/linux-omarchy" 2>/dev/null; then
            if [[ ! -L "$boot_store/current/linux-omarchy" || \
                  "$(readlink "$boot_store/current/linux-omarchy" 2>/dev/null || true)" != "$prev_target" || \
                  ! -d "$boot_store/current/linux-omarchy" ]]; then
              store_ok=0
            fi
          else
            rm -f -- "$boot_store/current/.linux-omarchy.rog-helper-rollback" 2>/dev/null || true
            store_ok=0
          fi
        else
          store_ok=0
        fi
      else
        rm -f -- "$boot_store/current/linux-omarchy" 2>/dev/null || true
        [[ ! -e "$boot_store/current/linux-omarchy" && ! -L "$boot_store/current/linux-omarchy" ]] || store_ok=0
      fi

      if [[ $store_ok -eq 1 && -f "$boot_backup_dir/store-images.manifest" ]]; then
        for path in "$boot_store"/images/linux-omarchy-*; do
          [[ -d "$path" && ! -L "$path" ]] || continue
          img_name="$(basename "$path")"
          [[ -n "$prev_name" && "$img_name" == "$prev_name" ]] && continue
          if ! grep -Fxq -- "$img_name" "$boot_backup_dir/store-images.manifest"; then
            rm -rf -- "$path" 2>/dev/null || true
          fi
        done
      fi
      if [[ -f "$boot_backup_dir/store-published.manifest" ]]; then
        while IFS= read -r path; do
          [[ -n "$path" ]] || continue
          key="$(backup_key "$path")"
          if [[ -f "$boot_backup_dir/$key.data" && -f "$boot_backup_dir/$key.sha256" ]]; then
            cp -p -- "$boot_backup_dir/$key.data" "$path" 2>/dev/null || true
            expected="$(cat "$boot_backup_dir/$key.sha256")"
            actual="$(sha256sum "$path" 2>/dev/null | awk '{print $1}')"
            [[ "$actual" == "$expected" ]] || store_ok=0
          else
            store_ok=0
          fi
        done < "$boot_backup_dir/store-published.manifest"
        if [[ $store_ok -eq 1 ]]; then
          for path in "$boot_store"/published/*linux-omarchy*; do
            [[ -e "$path" || -L "$path" ]] || continue
            if ! grep -Fxq -- "$path" "$boot_backup_dir/store-published.manifest"; then
              rm -f -- "$path" 2>/dev/null || true
            fi
          done
        fi
      fi
    fi
  fi

  if [[ -f "$boot_backup_dir/boot-files.manifest" ]]; then
    while IFS= read -r path; do
      [[ -n "$path" ]] || continue
      key="$(backup_key "$path")"
      if [[ -f "$boot_backup_dir/$key.data" && -f "$boot_backup_dir/$key.sha256" ]]; then
        tmp_restore="${path}.rog-helper-restore.$$"
        if cp -p -- "$boot_backup_dir/$key.data" "$tmp_restore" 2>/dev/null; then
          mv -f -- "$tmp_restore" "$path" 2>/dev/null || rm -f -- "$tmp_restore" 2>/dev/null || true
        else
          cp -p -- "$boot_backup_dir/$key.data" "$path" 2>/dev/null || true
        fi
        expected="$(cat "$boot_backup_dir/$key.sha256")"
        actual="$(sha256sum "$path" 2>/dev/null | awk '{print $1}')"
        [[ "$actual" == "$expected" ]] || files_ok=0
      else
        files_ok=0
      fi
    done < "$boot_backup_dir/boot-files.manifest"
    if [[ $store_ok -eq 1 && $files_ok -eq 1 ]]; then
      for bdir in "${boot_roots[@]}"; do
        [[ -d "$bdir" ]] || continue
        for path in \
          "$bdir"/initramfs-linux-omarchy*.img \
          "$bdir"/EFI/Linux/*linux-omarchy*.efi \
          "$bdir"/EFI/Linux/*linux-omarchy*.efi.new \
          "$bdir"/loader/entries/*linux-omarchy*.conf \
          "$bdir"/loader/entries/*linux-omarchy*.conf.new; do
          [[ -e "$path" || -L "$path" ]] || continue
          if ! grep -Fxq -- "$path" "$boot_backup_dir/boot-files.manifest"; then
            rm -f -- "$path" 2>/dev/null || true
          fi
        done
      done
    fi
  fi

  sync 2>/dev/null || true
  if [[ $store_ok -eq 1 && $files_ok -eq 1 ]] && verify_boot_state; then
    boot_restore_verified=1
  fi
  [[ $nullglob_was_set -eq 1 ]] || shopt -u nullglob
  [[ $boot_restore_verified -eq 1 ]]
}

rollback() {
  local path key ok=1
  config_restore_verified=0
  for path in "${tracked_files[@]}"; do
    key="$(backup_key "$path")"
    if [[ -f "$backup_dir/$key.present" ]]; then
      if cp -p -- "$backup_dir/$key.data" "$path" 2>/dev/null && cmp -s -- "$backup_dir/$key.data" "$path" 2>/dev/null; then
        :
      else
        ok=0
      fi
    elif [[ -f "$backup_dir/$key.absent" ]]; then
      rm -f -- "$path" 2>/dev/null || true
      [[ ! -e "$path" && ! -L "$path" ]] || ok=0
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
  [[ $ok -eq 1 ]] && config_restore_verified=1
  if [[ $boot_rebuild_started -eq 1 ]]; then
    restore_boot_artifacts || true
    if [[ $boot_restore_verified -eq 1 ]]; then
      if [[ $store_present -eq 1 && -x /usr/bin/omarchy-boot-sync ]]; then
        if ! /usr/bin/omarchy-boot-sync sync >/dev/null 2>&1 || ! verify_boot_state; then
          restore_boot_artifacts || true
        fi
      elif ! /usr/bin/omarchy-boot-rebuild linux-omarchy >/dev/null 2>&1 || ! verify_boot_state; then
        restore_boot_artifacts || true
      fi
    fi
  fi
}

cleanup() {
  if [[ $committed -eq 1 ]]; then
    [[ -z "$store_bak_dir" ]] || rm -rf -- "$store_bak_dir"
    rm -rf -- "$root_tmp"
    return 0
  fi
  rollback
  if [[ $config_restore_verified -eq 1 && ($boot_rebuild_started -eq 0 || $boot_restore_verified -eq 1) ]]; then
    [[ -z "$store_bak_dir" ]] || rm -rf -- "$store_bak_dir"
    rm -rf -- "$root_tmp"
  else
    if [[ -n "$store_bak_dir" && -d "$store_bak_dir" && -d "$boot_backup_dir" ]]; then
      cp -a -- "$boot_backup_dir" "$store_bak_dir/boot-backup" 2>/dev/null || true
    fi
    echo "rog-helper: rollback verification incomplete; retaining recovery data at ${store_bak_dir:-$root_tmp} (root_tmp=$root_tmp)." >&2
  fi
}
trap cleanup EXIT

verify_staged() {
  local file="$1" expected="$2" label="$3"
  [[ "$(sha256sum "$file" | awk '{print $1}')" == "$expected" ]] || {
    echo "Root-staged $label checksum mismatch." >&2
    exit 1
  }
}

build_systemd_dropin() {
  local output_file="$1"
  python3 -B - "$output_file" <<'DROPIN_GEN'
import os
import pwd
import re
import stat
import sys
from pathlib import Path

output_file = Path(sys.argv[1])
sudo_user = os.environ.get('SUDO_USER', '')
if not sudo_user or sudo_user == 'root' or not re.fullmatch(r'[a-z_][a-z0-9_-]*', sudo_user):
    raise SystemExit('Could not derive a valid non-root SUDO_USER for the systemd drop-in.')

try:
    pw = pwd.getpwnam(sudo_user)
except KeyError:
    raise SystemExit(f'Authenticated SUDO_USER {sudo_user!r} not found in passwd database.')

sudo_uid_raw = os.environ.get('SUDO_UID', '')
if sudo_uid_raw:
    if not sudo_uid_raw.isdigit() or int(sudo_uid_raw) != pw.pw_uid:
        raise SystemExit('SUDO_UID does not match passwd entry for SUDO_USER.')
if pw.pw_uid == 0:
    raise SystemExit('Refusing to target root account for login keyboard lighting.')

home_str = pw.pw_dir
if not home_str.startswith('/') or any(ord(c) < 0x20 or ord(c) == 0x7f for c in home_str):
    raise SystemExit('Invalid home directory in passwd database.')
home_path = Path(home_str)
if home_path.is_symlink() or not home_path.is_dir():
    raise SystemExit('Target user home directory must be a real directory.')
home_st = os.lstat(home_path)
if home_st.st_uid != pw.pw_uid:
    raise SystemExit('Target user home directory is not owned by SUDO_USER.')

backend_path = home_path / '.config' / 'omarchy' / 'plugins' / 'rog-helper' / 'backend.py'
if backend_path.is_symlink() or not backend_path.is_file():
    raise SystemExit('Installed ROG Helper backend.py not found under target user home.')
backend_st = os.lstat(backend_path)
if not stat.S_ISREG(backend_st.st_mode) or backend_st.st_uid != pw.pw_uid:
    raise SystemExit('Installed ROG Helper backend.py must be a regular file owned by SUDO_USER.')

def encode_systemd_value(value):
    if any(ord(c) < 0x20 or ord(c) == 0x7f for c in value):
        raise SystemExit('Control characters are not allowed in systemd unit values.')
    return value.replace('\\', '\\\\').replace('"', '\\"').replace('%', '%%')

enc_home = encode_systemd_value(str(home_path))
enc_backend = encode_systemd_value(str(backend_path))
unit = (
    '[Service]\n'
    f'User={sudo_user}\n'
    f'Environment="HOME={enc_home}"\n'
    'ExecStart=\n'
    f'ExecStart=/usr/bin/python3 -B "{enc_backend}" login-boot\n'
)
output_file.write_text(unit, encoding='utf-8')
DROPIN_GEN
}

cat > "$root_tmp/write-unlock-lighting" <<'WRITER'
#!/bin/bash
set -euo pipefail
[[ $# == 2 && $1 =~ ^(off|low|medium|high)$ && $2 =~ ^(logo|[0-9a-fA-F]{6})$ ]] || exit 2
dir=/etc/rog-helper
target="$dir/unlock-lighting"
boot_store=/var/lib/omarchy/boot
created_dir=0
had_prev=0
backup=""
tmp=""
committed=0
boot_rebuild_started=0
boot_restore_verified=0
config_restore_verified=0
work_dir="$(mktemp -d /run/rog-helper-write.XXXXXX)"
chmod 700 "$work_dir"
boot_backup_dir="$work_dir/boot-backup"
mkdir -p "$boot_backup_dir"
store_bak_dir=""
store_present=0
boot_roots=()

backup_key() {
  printf '%s' "$1" | tr '/' '_'
}

resolve_boot_roots() {
  local esp="" boot_part="" candidate existing seen
  boot_roots=(/boot)
  if [[ -x /usr/bin/omarchy-boot-partitions ]]; then
    if IFS=$'\t' read -r esp boot_part < <(/usr/bin/omarchy-boot-partitions 2>/dev/null || true); then
      for candidate in "$boot_part" "$esp"; do
        [[ -n "$candidate" && -d "$candidate" ]] || continue
        seen=0
        for existing in "${boot_roots[@]}"; do
          [[ "$existing" == "$candidate" ]] && seen=1 && break
        done
        [[ $seen -eq 1 ]] || boot_roots+=("$candidate")
      done
    fi
  fi
}

hash_dir_files() {
  local base_dir="$1"
  (
    cd -- "$base_dir"
    find . -type f -print0 | LC_ALL=C sort -z | xargs -0 -r sha256sum
  )
}

verify_dir_matches_manifest() {
  local base_dir="$1" manifest="$2"
  [[ -d "$base_dir" && ! -L "$base_dir" && -f "$manifest" ]] || return 1
  local current
  current="$(hash_dir_files "$base_dir" 2>/dev/null)" || return 1
  [[ "$current" == "$(cat "$manifest")" ]]
}

snapshot_boot_artifacts() {
  local nullglob_was_set=0 bdir path key prev_target prev_name prev_img_dir
  shopt -q nullglob && nullglob_was_set=1
  shopt -s nullglob
  resolve_boot_roots

  if [[ -d "$boot_store" ]]; then
    store_present=1
    : > "$boot_backup_dir/store-images.manifest"
    for path in "$boot_store"/images/linux-omarchy-*; do
      [[ -d "$path" && ! -L "$path" ]] || continue
      printf '%s\n' "$(basename "$path")" >> "$boot_backup_dir/store-images.manifest"
    done
    if [[ -L "$boot_store/current/linux-omarchy" ]]; then
      prev_target="$(readlink "$boot_store/current/linux-omarchy")"
      printf '%s\n' "$prev_target" > "$boot_backup_dir/store-current.target"
      prev_name="$(basename "$prev_target")"
      prev_img_dir="$boot_store/images/$prev_name"
      if [[ -d "$prev_img_dir" && ! -L "$prev_img_dir" ]]; then
        printf '%s\n' "$prev_name" > "$boot_backup_dir/store-prev-image.name"
        hash_dir_files "$prev_img_dir" > "$boot_backup_dir/store-prev-image.sha256"
        if [[ -d "$boot_store/tmp" ]]; then
          store_bak_dir="$(mktemp -d "$boot_store/tmp/rog-helper-bak.XXXXXX")"
          chmod 700 "$store_bak_dir"
          cp -a --reflink=auto -- "$prev_img_dir" "$store_bak_dir/prev-image"
        else
          cp -a --reflink=auto -- "$prev_img_dir" "$boot_backup_dir/prev-image"
        fi
      fi
    fi
    : > "$boot_backup_dir/store-published.manifest"
    for path in "$boot_store"/published/*linux-omarchy*; do
      [[ -f "$path" && ! -L "$path" ]] || continue
      key="$(backup_key "$path")"
      cp -p -- "$path" "$boot_backup_dir/$key.data"
      sha256sum "$path" | awk '{print $1}' > "$boot_backup_dir/$key.sha256"
      printf '%s\n' "$path" >> "$boot_backup_dir/store-published.manifest"
    done
  fi

  : > "$boot_backup_dir/boot-files.manifest"
  for bdir in "${boot_roots[@]}"; do
    [[ -d "$bdir" ]] || continue
    for path in \
      "$bdir"/initramfs-linux-omarchy*.img \
      "$bdir"/EFI/Linux/*linux-omarchy*.efi \
      "$bdir"/loader/entries/*linux-omarchy*.conf; do
      [[ -f "$path" && ! -L "$path" ]] || continue
      key="$(backup_key "$path")"
      cp -p -- "$path" "$boot_backup_dir/$key.data"
      sha256sum "$path" | awk '{print $1}' > "$boot_backup_dir/$key.sha256"
      printf '%s\n' "$path" >> "$boot_backup_dir/boot-files.manifest"
    done
  done
  [[ $nullglob_was_set -eq 1 ]] || shopt -u nullglob
}

verify_boot_state() {
  local prev_target prev_name path key expected actual
  if [[ $store_present -eq 1 ]]; then
    [[ -d "$boot_store" ]] || return 1
    if [[ -f "$boot_backup_dir/store-current.target" ]]; then
      prev_target="$(cat "$boot_backup_dir/store-current.target")"
      if [[ -f "$boot_backup_dir/store-prev-image.name" ]]; then
        prev_name="$(cat "$boot_backup_dir/store-prev-image.name")"
        verify_dir_matches_manifest "$boot_store/images/$prev_name" "$boot_backup_dir/store-prev-image.sha256" || return 1
      fi
      [[ -L "$boot_store/current/linux-omarchy" ]] || return 1
      [[ "$(readlink "$boot_store/current/linux-omarchy")" == "$prev_target" ]] || return 1
      [[ -d "$boot_store/current/linux-omarchy" ]] || return 1
    else
      [[ ! -e "$boot_store/current/linux-omarchy" && ! -L "$boot_store/current/linux-omarchy" ]] || return 1
    fi
    if [[ -f "$boot_backup_dir/store-published.manifest" ]]; then
      while IFS= read -r path; do
        [[ -n "$path" ]] || continue
        key="$(backup_key "$path")"
        [[ -f "$path" && -f "$boot_backup_dir/$key.sha256" ]] || return 1
        expected="$(cat "$boot_backup_dir/$key.sha256")"
        actual="$(sha256sum "$path" 2>/dev/null | awk '{print $1}')"
        [[ "$actual" == "$expected" ]] || return 1
      done < "$boot_backup_dir/store-published.manifest"
    fi
  fi
  if [[ -f "$boot_backup_dir/boot-files.manifest" ]]; then
    while IFS= read -r path; do
      [[ -n "$path" ]] || continue
      key="$(backup_key "$path")"
      [[ -f "$path" && -f "$boot_backup_dir/$key.sha256" ]] || return 1
      expected="$(cat "$boot_backup_dir/$key.sha256")"
      actual="$(sha256sum "$path" 2>/dev/null | awk '{print $1}')"
      [[ "$actual" == "$expected" ]] || return 1
    done < "$boot_backup_dir/boot-files.manifest"
  fi
  return 0
}

restore_boot_artifacts() {
  local nullglob_was_set=0 bdir path key tmp_restore prev_target prev_name prev_backup img_name
  local stage_dir displaced_dir image_ok=1 store_ok=1 files_ok=1 expected actual
  boot_restore_verified=0
  shopt -q nullglob && nullglob_was_set=1
  shopt -s nullglob

  if [[ $store_present -eq 1 ]]; then
    if [[ ! -d "$boot_store" ]]; then
      store_ok=0
    else
      prev_target=""
      prev_name=""
      if [[ -f "$boot_backup_dir/store-current.target" ]]; then
        prev_target="$(cat "$boot_backup_dir/store-current.target")"
      fi
      if [[ -f "$boot_backup_dir/store-prev-image.name" ]]; then
        prev_name="$(cat "$boot_backup_dir/store-prev-image.name")"
      fi
      prev_backup=""
      if [[ -n "$store_bak_dir" && -d "$store_bak_dir/prev-image" ]]; then
        prev_backup="$store_bak_dir/prev-image"
      elif [[ -d "$boot_backup_dir/prev-image" ]]; then
        prev_backup="$boot_backup_dir/prev-image"
      fi

      if [[ -n "$prev_name" ]]; then
        if ! verify_dir_matches_manifest "$boot_store/images/$prev_name" "$boot_backup_dir/store-prev-image.sha256"; then
          image_ok=0
          if [[ -n "$prev_backup" ]] && verify_dir_matches_manifest "$prev_backup" "$boot_backup_dir/store-prev-image.sha256"; then
            mkdir -p "$boot_store/images" 2>/dev/null || true
            stage_dir="$boot_store/images/.$prev_name.rog-helper-restore.$$"
            displaced_dir="$boot_store/images/.$prev_name.rog-helper-old.$$"
            rm -rf -- "$stage_dir" "$displaced_dir" 2>/dev/null || true
            if cp -a --reflink=auto -- "$prev_backup" "$stage_dir" 2>/dev/null && \
               verify_dir_matches_manifest "$stage_dir" "$boot_backup_dir/store-prev-image.sha256"; then
              if [[ -e "$boot_store/images/$prev_name" || -L "$boot_store/images/$prev_name" ]]; then
                if mv -T -- "$boot_store/images/$prev_name" "$displaced_dir" 2>/dev/null; then
                  if mv -T -- "$stage_dir" "$boot_store/images/$prev_name" 2>/dev/null && \
                     verify_dir_matches_manifest "$boot_store/images/$prev_name" "$boot_backup_dir/store-prev-image.sha256"; then
                    rm -rf -- "$displaced_dir" 2>/dev/null || true
                    image_ok=1
                  else
                    [[ -e "$boot_store/images/$prev_name" || -L "$boot_store/images/$prev_name" ]] || \
                      mv -T -- "$displaced_dir" "$boot_store/images/$prev_name" 2>/dev/null || true
                    rm -rf -- "$stage_dir" 2>/dev/null || true
                  fi
                else
                  rm -rf -- "$stage_dir" 2>/dev/null || true
                fi
              else
                if mv -T -- "$stage_dir" "$boot_store/images/$prev_name" 2>/dev/null && \
                   verify_dir_matches_manifest "$boot_store/images/$prev_name" "$boot_backup_dir/store-prev-image.sha256"; then
                  image_ok=1
                else
                  rm -rf -- "$stage_dir" 2>/dev/null || true
                fi
              fi
            else
              rm -rf -- "$stage_dir" 2>/dev/null || true
            fi
          fi
        fi
      fi

      if [[ -n "$prev_target" ]]; then
        if [[ $image_ok -eq 1 ]]; then
          mkdir -p "$boot_store/current" 2>/dev/null || true
          if ln -sfn "$prev_target" "$boot_store/current/.linux-omarchy.rog-helper-rollback" 2>/dev/null && \
             mv -T "$boot_store/current/.linux-omarchy.rog-helper-rollback" "$boot_store/current/linux-omarchy" 2>/dev/null; then
            if [[ ! -L "$boot_store/current/linux-omarchy" || \
                  "$(readlink "$boot_store/current/linux-omarchy" 2>/dev/null || true)" != "$prev_target" || \
                  ! -d "$boot_store/current/linux-omarchy" ]]; then
              store_ok=0
            fi
          else
            rm -f -- "$boot_store/current/.linux-omarchy.rog-helper-rollback" 2>/dev/null || true
            store_ok=0
          fi
        else
          store_ok=0
        fi
      else
        rm -f -- "$boot_store/current/linux-omarchy" 2>/dev/null || true
        [[ ! -e "$boot_store/current/linux-omarchy" && ! -L "$boot_store/current/linux-omarchy" ]] || store_ok=0
      fi

      # Only prune newly created images and published keys once prior image + symlink are verified.
      if [[ $store_ok -eq 1 && -f "$boot_backup_dir/store-images.manifest" ]]; then
        for path in "$boot_store"/images/linux-omarchy-*; do
          [[ -d "$path" && ! -L "$path" ]] || continue
          img_name="$(basename "$path")"
          [[ -n "$prev_name" && "$img_name" == "$prev_name" ]] && continue
          if ! grep -Fxq -- "$img_name" "$boot_backup_dir/store-images.manifest"; then
            rm -rf -- "$path" 2>/dev/null || true
          fi
        done
      fi
      if [[ -f "$boot_backup_dir/store-published.manifest" ]]; then
        while IFS= read -r path; do
          [[ -n "$path" ]] || continue
          key="$(backup_key "$path")"
          if [[ -f "$boot_backup_dir/$key.data" && -f "$boot_backup_dir/$key.sha256" ]]; then
            cp -p -- "$boot_backup_dir/$key.data" "$path" 2>/dev/null || true
            expected="$(cat "$boot_backup_dir/$key.sha256")"
            actual="$(sha256sum "$path" 2>/dev/null | awk '{print $1}')"
            [[ "$actual" == "$expected" ]] || store_ok=0
          else
            store_ok=0
          fi
        done < "$boot_backup_dir/store-published.manifest"
        if [[ $store_ok -eq 1 ]]; then
          for path in "$boot_store"/published/*linux-omarchy*; do
            [[ -e "$path" || -L "$path" ]] || continue
            if ! grep -Fxq -- "$path" "$boot_backup_dir/store-published.manifest"; then
              rm -f -- "$path" 2>/dev/null || true
            fi
          done
        fi
      fi
    fi
  fi

  if [[ -f "$boot_backup_dir/boot-files.manifest" ]]; then
    while IFS= read -r path; do
      [[ -n "$path" ]] || continue
      key="$(backup_key "$path")"
      if [[ -f "$boot_backup_dir/$key.data" && -f "$boot_backup_dir/$key.sha256" ]]; then
        tmp_restore="${path}.rog-helper-restore.$$"
        if cp -p -- "$boot_backup_dir/$key.data" "$tmp_restore" 2>/dev/null; then
          mv -f -- "$tmp_restore" "$path" 2>/dev/null || rm -f -- "$tmp_restore" 2>/dev/null || true
        else
          cp -p -- "$boot_backup_dir/$key.data" "$path" 2>/dev/null || true
        fi
        expected="$(cat "$boot_backup_dir/$key.sha256")"
        actual="$(sha256sum "$path" 2>/dev/null | awk '{print $1}')"
        [[ "$actual" == "$expected" ]] || files_ok=0
      else
        files_ok=0
      fi
    done < "$boot_backup_dir/boot-files.manifest"
    # Only remove newly created $BOOT artifacts after all pre-existing files & boot store are verified.
    if [[ $store_ok -eq 1 && $files_ok -eq 1 ]]; then
      for bdir in "${boot_roots[@]}"; do
        [[ -d "$bdir" ]] || continue
        for path in \
          "$bdir"/initramfs-linux-omarchy*.img \
          "$bdir"/EFI/Linux/*linux-omarchy*.efi \
          "$bdir"/EFI/Linux/*linux-omarchy*.efi.new \
          "$bdir"/loader/entries/*linux-omarchy*.conf \
          "$bdir"/loader/entries/*linux-omarchy*.conf.new; do
          [[ -e "$path" || -L "$path" ]] || continue
          if ! grep -Fxq -- "$path" "$boot_backup_dir/boot-files.manifest"; then
            rm -f -- "$path" 2>/dev/null || true
          fi
        done
      done
    fi
  fi

  sync 2>/dev/null || true
  if [[ $store_ok -eq 1 && $files_ok -eq 1 ]] && verify_boot_state; then
    boot_restore_verified=1
  fi
  [[ $nullglob_was_set -eq 1 ]] || shopt -u nullglob
  [[ $boot_restore_verified -eq 1 ]]
}

if [[ ! -d "$dir" ]]; then
  install -d -m 755 "$dir"
  created_dir=1
fi
cleanup() {
  rm -f -- "$tmp"
  if [[ $committed -eq 1 ]]; then
    rm -f -- "$backup"
    [[ -z "$store_bak_dir" ]] || rm -rf -- "$store_bak_dir"
    rm -rf -- "$work_dir"
    return 0
  fi
  if [[ $boot_rebuild_started -eq 1 ]]; then
    rollback
  else
    restore_config
  fi
  if [[ $config_restore_verified -eq 1 && ($boot_rebuild_started -eq 0 || $boot_restore_verified -eq 1) ]]; then
    rm -f -- "$backup"
    [[ -z "$store_bak_dir" ]] || rm -rf -- "$store_bak_dir"
    rm -rf -- "$work_dir"
  else
    # Persist ESP/boot metadata beside the btrfs store backup when available and retain all recovery data.
    if [[ -n "$store_bak_dir" && -d "$store_bak_dir" && -d "$boot_backup_dir" ]]; then
      cp -a -- "$boot_backup_dir" "$store_bak_dir/boot-backup" 2>/dev/null || true
    fi
    echo "rog-helper: rollback verification incomplete; retaining recovery data at ${store_bak_dir:-$work_dir} (work_dir=$work_dir)." >&2
  fi
}
restore_config() {
  config_restore_verified=0
  if [[ $had_prev -eq 1 && -n "$backup" && -f "$backup" ]]; then
    if cp -p -- "$backup" "$target" 2>/dev/null; then
      sync -f "$dir" 2>/dev/null || true
      if cmp -s -- "$backup" "$target" 2>/dev/null; then
        config_restore_verified=1
      fi
    fi
  else
    rm -f -- "$target" 2>/dev/null || true
    if [[ $created_dir -eq 1 ]]; then
      rmdir -- "$dir" 2>/dev/null || true
    fi
    [[ ! -e "$target" ]] && config_restore_verified=1
  fi
}
rollback() {
  restore_config
  restore_boot_artifacts || true
  if [[ $boot_restore_verified -eq 1 ]]; then
    if [[ $store_present -eq 1 && -x /usr/bin/omarchy-boot-sync ]]; then
      if ! /usr/bin/omarchy-boot-sync sync >/dev/null 2>&1 || ! verify_boot_state; then
        restore_boot_artifacts || true
      fi
    elif ! /usr/bin/omarchy-boot-rebuild linux-omarchy >/dev/null 2>&1 || ! verify_boot_state; then
      restore_boot_artifacts || true
    fi
  fi
}
trap cleanup EXIT
if [[ -f "$target" ]]; then
  backup=$(mktemp "$dir/.rog-keyboard-bak.XXXXXX")
  cp -p -- "$target" "$backup"
  had_prev=1
fi
snapshot_boot_artifacts
tmp=$(mktemp "$dir/.rog-keyboard.XXXXXX")
printf '%s %s\n' "$1" "$2" > "$tmp"
chmod 0644 "$tmp"
mv -f -- "$tmp" "$target"
tmp=""
sync -f "$dir"
boot_rebuild_started=1
if ! /usr/bin/omarchy-boot-rebuild linux-omarchy; then
  exit 1
fi
committed=1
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

verify_staged "$root_tmp/write-unlock-lighting" "$expected_writer_sha256" "unlock-lighting helper"
verify_staged "$root_tmp/rog-z13-keyboard.hook" "$expected_hook_sha256" "initcpio hook"
verify_staged "$root_tmp/rog-z13-keyboard.install" "$expected_install_sha256" "initcpio install script"
verify_staged "$root_tmp/zz-rog-z13-keyboard.conf" "$expected_conf_sha256" "mkinitcpio drop-in"

if [[ -f /etc/systemd/system/z13-login-keyboard-light.service ]]; then
  build_systemd_dropin "$root_tmp/10-rog-helper.conf"
fi

for path in "${tracked_files[@]}"; do
  key="$(backup_key "$path")"
  if [[ -f "$path" ]]; then
    cp -p -- "$path" "$backup_dir/$key.data"
    : > "$backup_dir/$key.present"
  else
    : > "$backup_dir/$key.absent"
  fi
done

snapshot_boot_artifacts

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

boot_rebuild_started=1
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
