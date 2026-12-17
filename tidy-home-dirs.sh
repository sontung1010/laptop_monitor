#!/usr/bin/env bash
# Tidy the default folders in $HOME (Ubuntu / GNOME, no sudo).
#
#   - Desktop, Documents, Music, Public, Templates: disabled (XDG dir = $HOME),
#     removed if empty, hidden in Files if an app recreates them.
#   - Pictures + Videos: both become ~/Media. Screenshots and screen recordings
#     are saved directly in ~/Media (no sub-folder).
#   - Downloads: unchanged.
#   - xdg-user-dirs-update is told not to recreate the folders at login.
#   - Desktop icons extension (ding) is disabled: with Desktop = $HOME it would
#     show every file of $HOME on the desktop.
#
#   ./tidy-home-dirs.sh            # apply (safe to run again)
#   ./tidy-home-dirs.sh --restore  # back to Ubuntu defaults (~/Media is kept)
#
# Log out and back in afterwards: GNOME Shell reads the folder settings at login.
#
# How screenshots land in ~/Media: GNOME Shell always saves screenshots to
# <Pictures>/Screenshots and, in most versions (Ubuntu's 42.9 included), screen
# recordings to <Videos>/Screencasts,
# the folder name translated to the session language. With Pictures = Videos = ~/Media,
# ~/Media/Screenshots is a symlink to "." (= ~/Media itself), hidden in Files.
# Do not delete it, or GNOME creates a real sub-folder again.
set -euo pipefail

MEDIA_NAME=Media
CFG="${XDG_CONFIG_HOME:-$HOME/.config}"
DIRS_FILE="$CFG/user-dirs.dirs"
CONF_FILE="$CFG/user-dirs.conf"
BOOKMARKS="$CFG/gtk-3.0/bookmarks"
MEDIA="$HOME/$MEDIA_NAME"
DISABLED_KEYS=(DESKTOP DOCUMENTS MUSIC PUBLICSHARE TEMPLATES)
MEDIA_KEYS=(PICTURES VIDEOS)
DING=ding@rastersoft.com

mode=apply
case "${1:-}" in
    "") ;;
    --restore) mode=restore ;;
    -h|--help) sed -n '2,23p' "$0"; exit 0 ;;
    *) echo "Unknown option: $1 (use --restore or --help)"; exit 2 ;;
esac

say()  { echo "  $*"; }
warn() { echo "  ! $*"; }

# Current path of an XDG dir, e.g. xdg_path DOCUMENTS -> /home/me/Documents
xdg_path() { xdg-user-dir "$1" 2>/dev/null || echo "$HOME"; }

# Write XDG_<KEY>_DIR="<value>" (value like '$HOME/Media') into user-dirs.dirs
set_xdg() {
    local key=$1 value=$2
    if grep -q "^XDG_${key}_DIR=" "$DIRS_FILE"; then
        sed -i "s#^XDG_${key}_DIR=.*#XDG_${key}_DIR=\"${value}\"#" "$DIRS_FILE"
    else
        echo "XDG_${key}_DIR=\"${value}\"" >> "$DIRS_FILE"
    fi
}

add_line()    { grep -qxF "$2" "$1" 2>/dev/null || echo "$2" >> "$1"; }
remove_line() { [ -f "$1" ] || return 0; { grep -vxF "$2" "$1" || true; } > "$1.tmp"; mv "$1.tmp" "$1"; }

file_uri() { python3 -c 'import sys, pathlib; print(pathlib.Path(sys.argv[1]).as_uri())' "$1"; }

# Drop the Files sidebar bookmark that points to a folder
remove_bookmark() {
    [ -f "$BOOKMARKS" ] || return 0
    local uri; uri=$(file_uri "$1")
    awk -v u="$uri" '$1 != u' "$BOOKMARKS" > "$BOOKMARKS.tmp" && mv "$BOOKMARKS.tmp" "$BOOKMARKS"
}

# Translated folder name GNOME Shell uses (session language), e.g. "Screenshots"
shell_name() { gettext -d gnome-shell "$1" 2>/dev/null || echo "$1"; }

# True if this GNOME Shell saves into a translated sub-folder named $1
shell_uses_subfolder() {
    local f r
    while IFS= read -r f; do
        while IFS= read -r r; do
            gresource extract "$f" "$r" 2>/dev/null | grep -qF "_('$1')" && return 0
        done < <(gresource list "$f" 2>/dev/null | grep -iE 'screen(shot|cast)[^/]*\.js$')
    done < <(find /usr/lib /usr/share/gnome-shell -path '*gnome-shell*' \
                  \( -name '*.so' -o -name '*.gresource' \) 2>/dev/null)
    return 1
}

# Move everything from $1 into $MEDIA (never overwrites), then remove $1 if empty
merge_into_media() {
    local src=$1 entry name
    [ -d "$src" ] && [ ! -L "$src" ] || return 0
    [ "$(realpath "$src")" = "$(realpath "$MEDIA")" ] && return 0
    while IFS= read -r -d '' entry; do
        name=$(basename "$entry")
        if [ -d "$entry" ] && [ ! -L "$entry" ] && [ "$name" = "$SHOT" -o "$name" = "$CAST" ]; then
            merge_into_media "$entry"          # e.g. Pictures/Screenshots/* -> Media/*
        elif [ -e "$MEDIA/$name" ] || [ -L "$MEDIA/$name" ]; then
            warn "not moved, $MEDIA/$name already exists: $entry"
        else
            mv -n "$entry" "$MEDIA/"
        fi
    done < <(find "$src" -mindepth 1 -maxdepth 1 -print0)
    if rmdir "$src" 2>/dev/null; then say "moved $src -> $MEDIA"; else warn "kept $src (not empty, see above)"; fi
}

SHOT=$(shell_name Screenshots)
CAST=$(shell_name Screencasts)
mkdir -p "$CFG"; touch "$DIRS_FILE"

# ---------------------------------------------------------------- restore
if [ "$mode" = restore ]; then
    echo "Restoring Ubuntu default home folders:"
    for link in "$MEDIA/$SHOT" "$MEDIA/$CAST"; do
        if [ -L "$link" ] && [ "$(readlink "$link")" = . ]; then
            rm "$link"; remove_line "$MEDIA/.hidden" "$(basename "$link")"; say "removed link $link"
        fi
    done
    [ -f "$MEDIA/.hidden" ] && [ ! -s "$MEDIA/.hidden" ] && rm "$MEDIA/.hidden"
    printf 'enabled=True\nfilename_encoding=UTF-8\n' > "$CONF_FILE"
    xdg-user-dirs-update --force                      # default paths + recreates the folders
    for key in "${DISABLED_KEYS[@]}" "${MEDIA_KEYS[@]}"; do
        remove_line "$HOME/.hidden" "$(basename "$(xdg_path "$key")")"
    done
    command -v xdg-user-dirs-gtk-update >/dev/null && xdg-user-dirs-gtk-update || true
    gnome-extensions enable "$DING" 2>/dev/null && say "desktop icons re-enabled" || true
    grep '^XDG_' "$DIRS_FILE" | sed 's/^/  /'
    echo "$MEDIA is kept: move its files back to Pictures/Videos if you want."
    echo "Log out and back in to apply."
    exit 0
fi

# ---------------------------------------------------------------- apply
echo "Tidying home folders (screenshot folder name: '$SHOT'):"

# Read the current paths before changing anything (names may be translated)
declare -A OLD
for key in "${DISABLED_KEYS[@]}" "${MEDIA_KEYS[@]}"; do OLD[$key]=$(xdg_path "$key"); done

cp -n "$DIRS_FILE" "$DIRS_FILE.bak" 2>/dev/null || true
[ -f "$BOOKMARKS" ] && cp -n "$BOOKMARKS" "$BOOKMARKS.bak" || true

# 1. Stop xdg-user-dirs-update from resetting the paths / recreating folders at login
printf 'enabled=False\nfilename_encoding=UTF-8\n' > "$CONF_FILE"

# 2. New XDG paths
for key in "${DISABLED_KEYS[@]}"; do set_xdg "$key" '$HOME'; done
for key in "${MEDIA_KEYS[@]}";    do set_xdg "$key" "\$HOME/$MEDIA_NAME"; done
mkdir -p "$MEDIA"

# 3. Old folders: move Pictures/Videos content to Media, remove empty disabled folders
for key in "${MEDIA_KEYS[@]}"; do
    old=${OLD[$key]}
    [ "$old" = "$HOME" ] || [ "$old" = "$MEDIA" ] && continue
    merge_into_media "$old"
    remove_bookmark "$old"
    [ -e "$old" ] && continue                      # kept (not empty): leave it visible
    [ "$(dirname "$old")" = "$HOME" ] && add_line "$HOME/.hidden" "$(basename "$old")"
done
for key in "${DISABLED_KEYS[@]}"; do
    old=${OLD[$key]}
    [ "$old" = "$HOME" ] && continue
    remove_bookmark "$old"
    if [ -d "$old" ] && ! rmdir "$old" 2>/dev/null; then
        warn "kept $old: not empty. Move its files elsewhere, then run this again."
        continue                                   # never hide a folder that still has files
    fi
    say "removed $old"
    [ "$(dirname "$old")" = "$HOME" ] && add_line "$HOME/.hidden" "$(basename "$old")"
done

# 4. Screenshot / screen recording sub-folders -> links to Media itself
links=("$SHOT")
shell_uses_subfolder Screencasts && links+=("$CAST")
for name in "${links[@]}"; do
    path="$MEDIA/$name"
    if [ -d "$path" ] && [ ! -L "$path" ]; then merge_into_media "$path"; fi
    if [ ! -e "$path" ] && [ ! -L "$path" ]; then ln -s . "$path"; say "linked $path -> $MEDIA"; fi
    add_line "$MEDIA/.hidden" "$name"
done

# 5. Desktop icons would show all of $HOME
if gnome-extensions list --enabled 2>/dev/null | grep -qx "$DING"; then
    gnome-extensions disable "$DING" && say "desktop icons extension disabled"
fi

echo
grep '^XDG_' "$DIRS_FILE" | sed 's/^/  /'
echo "Done. Log out and back in so GNOME Shell saves screenshots/recordings to $MEDIA."
echo "Files sidebar only: close all Files windows and run 'nautilus -q'."
