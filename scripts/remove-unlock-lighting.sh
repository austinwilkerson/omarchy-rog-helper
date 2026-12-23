#!/usr/bin/env bash
set -euo pipefail
config_dir="${XDG_CONFIG_HOME:-$HOME/.config}"

sudo bash -euo pipefail -s <<'ROOT_REMOVE'
boot_store=/var/lib/omarchy/boot
root_tmp="$(mktemp -d /run/rog-helper-remove.XXXXXX)"
chmod 700 "$root_tmp"
backup_dir="$root_tmp/backup"
boot_backup_dir="$root_tmp/boot-backup"
mkdir -p "$backup_dir" "$boot_backup_dir"

committed=0
config_touched=0
systemd_touched=0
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

verify_file_integrity() {
  local file="$1" expected_sha256="$2" expected_size="$3" expected_mode="$4" check_mode="$5"
  local actual_size actual_sha256 actual_mode
  [[ -f "$file" && ! -L "$file" ]] || return 1
  actual_size="$(stat -c '%s' -- "$file" 2>/dev/null)" || return 1
  [[ "$actual_size" == "$expected_size" ]] || return 1
  actual_sha256="$(sha256sum -- "$file" 2>/dev/null | awk '{print $1}')" || return 1
  [[ "$actual_sha256" == "$expected_sha256" ]] || return 1
  if [[ "$check_mode" == "1" && -n "$expected_mode" ]]; then
    actual_mode="$(stat -c '%a' -- "$file" 2>/dev/null)" || return 1
    [[ "$actual_mode" == "$expected_mode" ]] || return 1
  fi
  return 0
}

stage_and_replace_file() {
  local src="$1" dest="$2" expected_sha256="$3" expected_size="$4" expected_mode="$5" check_mode="$6"
  local dest_dir stage_file
  verify_file_integrity "$src" "$expected_sha256" "$expected_size" "" 0 || return 1
  dest_dir="$(dirname -- "$dest")"
  mkdir -p -- "$dest_dir" 2>/dev/null || return 1
  stage_file="$(mktemp "$dest_dir/.rog-helper-restore.XXXXXX" 2>/dev/null)" || return 1
  if ! cp -p -- "$src" "$stage_file" 2>/dev/null; then
    rm -f -- "$stage_file" 2>/dev/null || true
    return 1
  fi
  if [[ "$check_mode" == "1" && -n "$expected_mode" ]]; then
    chmod "$expected_mode" -- "$stage_file" 2>/dev/null || true
  fi
  if ! verify_file_integrity "$stage_file" "$expected_sha256" "$expected_size" "$expected_mode" "$check_mode"; then
    rm -f -- "$stage_file" 2>/dev/null || true
    return 1
  fi
  sync -f "$stage_file" 2>/dev/null || true
  if ! mv -f -- "$stage_file" "$dest" 2>/dev/null; then
    rm -f -- "$stage_file" 2>/dev/null || true
    return 1
  fi
  sync -f "$dest_dir" 2>/dev/null || true
  verify_file_integrity "$dest" "$expected_sha256" "$expected_size" "$expected_mode" "$check_mode"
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

snapshot_single_file() {
  local path="$1" manifest="$2"
  local key sha size mode
  key="$(backup_key "$path")"
  sha="$(sha256sum -- "$path" | awk '{print $1}')"
  size="$(stat -c '%s' -- "$path")"
  mode="$(stat -c '%a' -- "$path")"
  cp -p -- "$path" "$boot_backup_dir/$key.data"
  verify_file_integrity "$boot_backup_dir/$key.data" "$sha" "$size" "" 0 || return 1
  printf '%s\n' "$sha" > "$boot_backup_dir/$key.sha256"
  printf '%s\n' "$size" > "$boot_backup_dir/$key.size"
  printf '%s\n' "$mode" > "$boot_backup_dir/$key.mode"
  printf '%s\n' "$path" >> "$manifest"
}

snapshot_boot_artifacts() {
  local nullglob_was_set=0 bdir path prev_target prev_name prev_img_dir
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
          verify_dir_matches_manifest "$store_bak_dir/prev-image" "$boot_backup_dir/store-prev-image.sha256" || return 1
        else
          cp -a --reflink=auto -- "$prev_img_dir" "$boot_backup_dir/prev-image"
          verify_dir_matches_manifest "$boot_backup_dir/prev-image" "$boot_backup_dir/store-prev-image.sha256" || return 1
        fi
      fi
    fi
    : > "$boot_backup_dir/store-published.manifest"
    for path in "$boot_store"/published/*linux-omarchy*; do
      [[ -f "$path" && ! -L "$path" ]] || continue
      snapshot_single_file "$path" "$boot_backup_dir/store-published.manifest"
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
      snapshot_single_file "$path" "$boot_backup_dir/boot-files.manifest"
    done
  done
  [[ $nullglob_was_set -eq 1 ]] || shopt -u nullglob
}

verify_boot_state() {
  local prev_target prev_name path key expected expected_size expected_mode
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
        [[ -f "$boot_backup_dir/$key.sha256" && -f "$boot_backup_dir/$key.size" && -f "$boot_backup_dir/$key.mode" ]] || return 1
        expected="$(cat "$boot_backup_dir/$key.sha256")"
        expected_size="$(cat "$boot_backup_dir/$key.size")"
        expected_mode="$(cat "$boot_backup_dir/$key.mode")"
        verify_file_integrity "$path" "$expected" "$expected_size" "$expected_mode" 1 || return 1
      done < "$boot_backup_dir/store-published.manifest"
    fi
  fi
  if [[ -f "$boot_backup_dir/boot-files.manifest" ]]; then
    while IFS= read -r path; do
      [[ -n "$path" ]] || continue
      key="$(backup_key "$path")"
      [[ -f "$boot_backup_dir/$key.sha256" && -f "$boot_backup_dir/$key.size" ]] || return 1
      expected="$(cat "$boot_backup_dir/$key.sha256")"
      expected_size="$(cat "$boot_backup_dir/$key.size")"
      verify_file_integrity "$path" "$expected" "$expected_size" "" 0 || return 1
    done < "$boot_backup_dir/boot-files.manifest"
  fi
  return 0
}

restore_boot_artifacts() {
  local nullglob_was_set=0 bdir path key prev_target prev_name prev_backup img_name
  local stage_dir displaced_dir image_ok=1 store_ok=1 files_ok=1 expected expected_size expected_mode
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
          if [[ -f "$boot_backup_dir/$key.data" && -f "$boot_backup_dir/$key.sha256" && -f "$boot_backup_dir/$key.size" && -f "$boot_backup_dir/$key.mode" ]]; then
            expected="$(cat "$boot_backup_dir/$key.sha256")"
            expected_size="$(cat "$boot_backup_dir/$key.size")"
            expected_mode="$(cat "$boot_backup_dir/$key.mode")"
            if ! verify_file_integrity "$path" "$expected" "$expected_size" "$expected_mode" 1; then
              stage_and_replace_file "$boot_backup_dir/$key.data" "$path" "$expected" "$expected_size" "$expected_mode" 1 || store_ok=0
            fi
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
      if [[ -f "$boot_backup_dir/$key.data" && -f "$boot_backup_dir/$key.sha256" && -f "$boot_backup_dir/$key.size" ]]; then
        expected="$(cat "$boot_backup_dir/$key.sha256")"
        expected_size="$(cat "$boot_backup_dir/$key.size")"
        expected_mode=""
        [[ -f "$boot_backup_dir/$key.mode" ]] && expected_mode="$(cat "$boot_backup_dir/$key.mode")"
        if ! verify_file_integrity "$path" "$expected" "$expected_size" "" 0; then
          stage_and_replace_file "$boot_backup_dir/$key.data" "$path" "$expected" "$expected_size" "$expected_mode" 0 || files_ok=0
        fi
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
  local path key ok=1 expected expected_size expected_mode
  config_restore_verified=0
  if [[ $config_touched -eq 1 ]]; then
    for path in "${tracked_files[@]}"; do
      key="$(backup_key "$path")"
      if [[ -f "$backup_dir/$key.present" ]]; then
        if [[ -f "$backup_dir/$key.data" && -f "$backup_dir/$key.sha256" && -f "$backup_dir/$key.size" && -f "$backup_dir/$key.mode" ]]; then
          expected="$(cat "$backup_dir/$key.sha256")"
          expected_size="$(cat "$backup_dir/$key.size")"
          expected_mode="$(cat "$backup_dir/$key.mode")"
          if ! verify_file_integrity "$path" "$expected" "$expected_size" "$expected_mode" 1; then
            stage_and_replace_file "$backup_dir/$key.data" "$path" "$expected" "$expected_size" "$expected_mode" 1 || ok=0
          fi
        else
          ok=0
        fi
      fi
    done
    if [[ $systemd_touched -eq 1 ]]; then
      systemctl daemon-reload 2>/dev/null || true
    fi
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
    if [[ -n "$store_bak_dir" && -d "$store_bak_dir" ]]; then
      [[ -d "$boot_backup_dir" ]] && cp -a -- "$boot_backup_dir" "$store_bak_dir/boot-backup" 2>/dev/null || true
      [[ -d "$backup_dir" ]] && cp -a -- "$backup_dir" "$store_bak_dir/config-backup" 2>/dev/null || true
    fi
    echo "rog-helper: removal rollback verification incomplete; retaining recovery data at ${store_bak_dir:-$root_tmp} (root_tmp=$root_tmp)." >&2
  fi
}
trap cleanup EXIT

for path in "${tracked_files[@]}"; do
  key="$(backup_key "$path")"
  if [[ -f "$path" && ! -L "$path" ]]; then
    sha="$(sha256sum -- "$path" | awk '{print $1}')"
    size="$(stat -c '%s' -- "$path")"
    mode="$(stat -c '%a' -- "$path")"
    cp -p -- "$path" "$backup_dir/$key.data"
    verify_file_integrity "$backup_dir/$key.data" "$sha" "$size" "$mode" 1
    printf '%s\n' "$sha" > "$backup_dir/$key.sha256"
    printf '%s\n' "$size" > "$backup_dir/$key.size"
    printf '%s\n' "$mode" > "$backup_dir/$key.mode"
    : > "$backup_dir/$key.present"
  elif [[ ! -e "$path" && ! -L "$path" ]]; then
    : > "$backup_dir/$key.absent"
  else
    echo "rog-helper: refusing to remove non-regular tracked file $path." >&2
    exit 1
  fi
done

snapshot_boot_artifacts

config_touched=1
rm -f \
  /usr/local/libexec/rog-helper-write-unlock-lighting \
  /etc/initcpio/hooks/rog-z13-keyboard \
  /etc/initcpio/install/rog-z13-keyboard \
  /etc/mkinitcpio.conf.d/zz-rog-z13-keyboard.conf \
  /etc/rog-helper/unlock-lighting \
  /etc/systemd/system/z13-login-keyboard-light.service.d/10-rog-helper.conf
rmdir /etc/rog-helper /etc/systemd/system/z13-login-keyboard-light.service.d 2>/dev/null || true
systemd_touched=1
systemctl daemon-reload 2>/dev/null || true

if command -v omarchy-boot-rebuild >/dev/null || [[ -x /usr/bin/omarchy-boot-rebuild ]]; then
  boot_rebuild_started=1
  /usr/bin/omarchy-boot-rebuild linux-omarchy
fi
committed=1
ROOT_REMOVE

systemctl --user disable --now rog-helper-restore-keyboard.service 2>/dev/null || true
rm -f "$config_dir/systemd/user/rog-helper-restore-keyboard.service"
systemctl --user daemon-reload 2>/dev/null || true

echo 'Disk-unlock keyboard lighting helper removed.'
