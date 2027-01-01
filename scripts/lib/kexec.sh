# shellcheck shell=bash
# kexec.sh — helpers for `ft bootstrap-kexec`, kept out of the recipe so they can
# be unit-tested without root, a real network or a machine to wipe.

# True when a NetworkManager profile can connect without a logged-in user. Keys
# stored by a desktop wallet (psk-flags=1) are not in the file, so the installer
# could not use such a profile.
# Usage: nm_profile_usable <file.nmconnection>
nm_profile_usable() {
  local file="$1"
  [ -r "$file" ] || return 1
  grep -q '^\[wifi-security\]' "$file" || return 0
  grep -qE '^(psk|password|wep-key0)=.+' "$file"
}

# Print the usable Wi-Fi profiles in a directory, one path per line.
# Usage: nm_wifi_profiles <dir>
nm_wifi_profiles() {
  local dir="$1" file
  for file in "$dir"/*.nmconnection; do
    [ -f "$file" ] || continue
    grep -qE '^type=(wifi|802-11-wireless)$' "$file" || continue
    if nm_profile_usable "$file"; then printf '%s\n' "$file"; fi
  done
}

# Print the interface carrying the default route (empty when offline).
default_route_dev() {
  ip route show default 2>/dev/null |
    awk '{ for (i = 1; i < NF; i++) if ($i == "dev") { print $(i + 1); exit } }'
}

# True when an interface is Wi-Fi.
# Usage: is_wifi_dev <iface> [sysfs-net-dir]
is_wifi_dev() {
  [ -n "$1" ] && [ -d "${2:-/sys/class/net}/$1/wireless" ]
}

# True when the connection active on an interface is one of the given profiles.
# Usage: nm_active_profile_in <iface> [<file.nmconnection>...]
nm_active_profile_in() {
  local dev="$1" uuid
  shift
  [ "$#" -gt 0 ] || return 1
  uuid=$(nmcli -g GENERAL.CON-UUID device show "$dev" 2>/dev/null || true)
  [ -n "$uuid" ] && grep -qxF "uuid=${uuid}" "$@"
}
