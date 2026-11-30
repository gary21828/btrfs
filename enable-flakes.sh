#!/usr/bin/env bash
# enable-flakes.sh
# Enables the Nix experimental features "nix-command" and "flakes".
#
# Usage:
#   source ./enable-flakes.sh          # sets the export for the current shell
#   ./enable-flakes.sh --permanent     # also writes the setting to nix.conf
#
# The export only lasts for the current shell session. For a permanent
# change (recommended when building a system), use --permanent or add
# the line to ~/.config/nix/nix.conf yourself.

set -euo pipefail

NIX_CONF_DIR="${HOME}/.config/nix"
NIX_CONF="${NIX_CONF_DIR}/nix.conf"
LINE="experimental-features = nix-command flakes"

# Always export for the current process (useful when the script is sourced)
export NIX_CONFIG="$LINE"

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
  # Script was executed, not sourced
  echo "NIX_CONFIG has been exported for this process only."
  echo "To keep it in your current shell, run:"
  echo "  source $0"
fi

if [[ "${1:-}" == "--permanent" ]]; then
  mkdir -p "$NIX_CONF_DIR"
  if [[ -f "$NIX_CONF" ]] && grep -q '^experimental-features' "$NIX_CONF"; then
    # Update existing line
    sed -i 's/^experimental-features.*/experimental-features = nix-command flakes/' "$NIX_CONF"
    echo "Updated existing experimental-features line in $NIX_CONF"
  else
    echo "$LINE" >> "$NIX_CONF"
    echo "Added experimental-features line to $NIX_CONF"
  fi
  echo "Flakes are now enabled permanently for this user."
  echo "You may need to restart any long-running Nix daemons or open a new shell."
fi

# Quick verification when the nix command is available
if command -v nix >/dev/null 2>&1; then
  echo
  echo "Current experimental features:"
  nix --extra-experimental-features nix-command config show experimental-features 2>/dev/null || true
fi
