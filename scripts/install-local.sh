#!/usr/bin/env bash
set -euo pipefail
source_dir="$(cd -- "$(dirname -- "$0")/.." && pwd)"
config_dir="${XDG_CONFIG_HOME:-$HOME/.config}"
state_dir="${XDG_STATE_HOME:-$HOME/.local/state}"
target_dir="$config_dir/omarchy/plugins/rog-helper"
backup_root="$state_dir/rog-helper/backups"
omarchy plugin validate "$source_dir"
if [[ -e "$target_dir" && "$source_dir" != "$target_dir" ]]; then
    backup_dir="$backup_root/$(date +%Y%m%d-%H%M%S)"
    mkdir -p "$backup_dir"
    cp -a "$target_dir" "$backup_dir/plugin"
fi
if [[ "$source_dir" != "$target_dir" ]]; then
    mkdir -p "$target_dir/i18n" "$target_dir/scripts"
    cp "$source_dir"/{Panel.qml,PowerService.qml,ColorPicker.qml,LedColorControl.qml,manifest.json,backend.py,helper_update.py,power_state.py,button_listener.py,fnlock.py,fnlock.lua,README.md,LICENSE,RESEARCH.md,VALIDATION.md,THIRD_PARTY_NOTICES.md} "$target_dir/"
    cp "$source_dir"/i18n/*.json "$target_dir/i18n/"
    cp "$source_dir"/scripts/{*.sh,*.py,*.rules,write-unlock-lighting} "$target_dir/scripts/"
    rm -rf "$target_dir/__pycache__" "$target_dir/scripts/__pycache__"
fi
if [[ -f "$config_dir/omarchy/shell.json" ]]; then
    mkdir -p "$backup_root"
    cp "$config_dir/omarchy/shell.json" "$backup_root/shell-$(date +%Y%m%d-%H%M%S).json"
fi
omarchy-shell shell rescanPlugins
# Discovery is asynchronous; allow the host's file watcher to settle.
for attempt in {1..20}; do
    if omarchy plugin list --json | python3 -B -c 'import json,sys; sys.exit(not any(x["id"]=="rog-helper" for x in json.load(sys.stdin)))'; then
        omarchy plugin enable rog-helper --section right
        exit 0
    fi
    sleep 0.2
done
echo 'Plugin discovery did not finish. Run omarchy-shell shell rescanPlugins and enable rog-helper after the shell is ready.' >&2
exit 1
