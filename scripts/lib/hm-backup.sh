# shellcheck shell=bash
# hm-backup.sh — rotating backup command for `home-manager switch -B`.
#
# Home Manager's plain `-b <ext>` refuses to switch once `<file>.<ext>` already
# exists ("would be clobbered"), so a file some program keeps rewriting (e.g.
# ~/.gtkrc-2.0) blocks every switch after the first. This moves the conflicting
# file aside and keeps the newest FT_HM_BACKUP_KEEP copies:
#
#   <file>.backup     newest
#   <file>.backup.1
#   ...
#   <file>.backup.<KEEP-1>   oldest; dropped on the next rotation
#
# The newest slot keeps the `.backup` name the recipes used before, so backups
# left by earlier switches join the rotation instead of conflicting with it.
#
# Usage: bash hm-backup.sh <target-path>   (Home Manager appends the path)
set -euo pipefail

target="${1:?usage: hm-backup.sh <target-path>}"
keep="${FT_HM_BACKUP_KEEP:-5}"
base="${target}.backup"

# Nothing to move aside: leave the existing backups untouched.
if [ ! -e "$target" ] && [ ! -L "$target" ]; then exit 0; fi
[[ "$keep" =~ ^[1-9][0-9]*$ ]] || { echo "hm-backup: FT_HM_BACKUP_KEEP must be >= 1" >&2; exit 1; }

# slot 0 is "$base", slot N>0 is "$base.N"
slot() { if [ "$1" -eq 0 ]; then printf '%s' "$base"; else printf '%s.%s' "$base" "$1"; fi; }

# Drop the oldest slot (and anything beyond it, should KEEP have shrunk).
rm -rf -- "$(slot $((keep - 1)))"
for extra in "$base".*; do
  n="${extra##*.}"
  if [[ "$n" =~ ^[0-9]+$ ]] && [ "$n" -ge "$keep" ]; then rm -rf -- "$extra"; fi
done

# Shift every remaining slot one older, oldest first.
for ((i = keep - 2; i >= 0; i--)); do
  src="$(slot "$i")"
  if [ -e "$src" ] || [ -L "$src" ]; then mv -f -- "$src" "$(slot $((i + 1)))"; fi
done

mv -- "$target" "$base"
echo "hm-backup: moved '$target' to '$base' (keeping $keep)" >&2
