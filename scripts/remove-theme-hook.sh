#!/usr/bin/env bash
# Safely remove the ROG Helper theme-set hook if it is managed by ROG Helper.
set -euo pipefail
config_dir="${XDG_CONFIG_HOME:-$HOME/.config}"
hook="$config_dir/omarchy/hooks/theme-set.d/90-rog-helper-theme.sh"

if [[ ! -e "$hook" && ! -L "$hook" ]]; then
    exit 0
fi

if [[ -L "$hook" ]]; then
    echo "Refusing to remove symbolic link at $hook" >&2
    exit 1
fi

if grep -qx '# managed-by: rog-helper' "$hook" || (
    grep -q "^# Omarchy invokes theme-set hooks after applying the theme's keyboard RGB\.\$" "$hook" \
    && grep -q 'omarchy/plugins/rog-helper/backend.py' "$hook"
); then
    rm -f "$hook"
else
    echo "Refusing to remove unmanaged theme hook at $hook" >&2
    exit 1
fi
