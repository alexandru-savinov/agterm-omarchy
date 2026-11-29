#!/bin/bash
# Run inside a disposable x86_64 Arch container, with /repo and both packages mounted read-only.
set -euo pipefail
export LC_ALL=C

package=agterm-omarchy-bin
old="/pkg/$package-${OLD_VERSION:?}-1-x86_64.pkg.tar.zst"
new="/pkg/$package-${NEW_VERSION:?}-1-x86_64.pkg.tar.zst"
failures=0

row() {
  printf 'UPG\t%s\t%s\t%s\n' "$1" "$2" "$3"
  if [[ "$2" == FAIL ]]; then failures=$((failures + 1)); fi
}

upgrade_reported() {
  grep -Eq '^[[:space:]]*upgrading agterm-omarchy-bin(\.\.\.)?[[:space:]]*$' "$1"
}

# Ignore shared directories, but detect broken symlinks among the packaged files.
remaining_files() {
  local path
  while IFS= read -r path; do
    if [[ "$path" != */ && ( -e "$path" || -L "$path" ) ]]; then
      printf '%s\n' "$path"
    fi
  done
}

inventory() { pacman -Qlq "$package" | sort; }
pacman_sidecars() { find /etc /usr -name '*.pacnew' -o -name '*.pacsave' | sort; }
local_inventory() { find "$owner_home/.local" -printf '%P\t%y\t%s\t%T@\t%l\n' | sort; }

if [[ "$(uname -m)" != x86_64 || ! -r "$old" || ! -r "$new" ]]; then
  row preflight INFRA "expected an x86_64 container and both built packages"
  exit 1
fi

# Same stable mirror, Omarchy desktop and runtime packages as the x86_64 package smoke job.
mkdir -p /out
if ! GATE_ARCHIVE="${old##*/}" timeout --kill-after=30s 15m bash /repo/.github/omarchy-x86-native/gates.sh setup; then
  row preflight INFRA "Arch container setup failed"
  exit 1
fi
if pacman -Q "$package" >/dev/null 2>&1 || [[ -e /usr/lib/agterm || -L /usr/lib/agterm ]]; then
  row preflight INFRA "expected a fresh Arch root without $package"
  exit 1
fi

cd /out
cat omarchy-ref.txt
owner_home="$(mktemp -d)"
install -d -o nobody -m 700 "$owner_home/.local"
chown nobody "$owner_home"
local_inventory > local-before

if pacman -U --noconfirm "$old" 2>&1 | tee pacman-old.log &&
  [[ "$(pacman -Q "$package")" == "$package $OLD_VERSION-1" ]]; then
  row install-old PASS "pacman -Q: $OLD_VERSION-1"
else
  row install-old FAIL "pacman -U or pacman -Q failed for $OLD_VERSION-1"
  exit 1
fi
inventory > files-old
pacman_sidecars > sidecars-before
pacman -Q | awk -v pkg="$package" '$1 != pkg' > packages-without-agterm

status=0
pacman -U --noconfirm "$new" 2>&1 | tee pacman-new.log || status=$?
if (( status == 0 )) && [[ "$(pacman -Q "$package")" == "$package $NEW_VERSION-1" ]]; then
  row upgrade PASS "pacman -U exit 0; pacman -Q: $NEW_VERSION-1"
else
  row upgrade FAIL "pacman -U exit $status; expected pacman -Q: $NEW_VERSION-1"
fi
if upgrade_reported pacman-new.log; then
  row upgrade-path PASS "pacman reported an upgrade"
else
  row upgrade-path FAIL "no 'upgrading' line in pacman output"
fi
if pacman -Qkk "$package" 2>&1 | tee integrity.log &&
  grep -Eq "^$package: [0-9]+ total files, 0 altered files$" integrity.log; then
  row integrity PASS "$(tail -n 1 integrity.log)"
else
  row integrity FAIL "pacman -Qkk did not confirm 0 altered files"
fi

inventory > files-new
comm -23 files-old files-new > files-dropped
dropped="$(remaining_files < files-dropped)"
if [[ -z "$dropped" ]]; then
  row dropped-files PASS "$(wc -l < files-dropped) paths only in $OLD_VERSION; none left on disk"
else
  printf '%s\n' "$dropped"
  row dropped-files FAIL "paths from $OLD_VERSION remain on disk"
fi
pacman_sidecars > sidecars-after-upgrade
sidecars="$(comm -13 sidecars-before sidecars-after-upgrade)"
if [[ -z "$sidecars" ]]; then
  row pacnew PASS "no .pacnew/.pacsave created by the upgrade"
else
  printf '%s\n' "$sidecars"
  row pacnew FAIL "upgrade created .pacnew/.pacsave files"
fi
if runuser -u nobody -- env HOME="$owner_home" /usr/bin/agtermctl --help; then
  row cli-runs PASS "/usr/bin/agtermctl --help exits 0 after the upgrade"
else
  row cli-runs FAIL "/usr/bin/agtermctl --help failed"
fi

status=0
pacman -R --noconfirm "$package" 2>&1 | tee pacman-remove.log || status=$?
pacman_sidecars > sidecars-after-remove
sidecars="$(comm -13 sidecars-before sidecars-after-remove)"
left="$(remaining_files < files-new)"
if (( status == 0 )) && [[ -z "$left" && -z "$sidecars" && ! -e /usr/lib/agterm && ! -L /usr/lib/agterm ]]; then
  row remove PASS "pacman -R exit 0; no packaged file left"
else
  printf '%s\n' "$left" "$sidecars"
  row remove FAIL "pacman -R exit $status; see remaining-file checks"
fi
if pacman -Q | diff -u packages-without-agterm -; then
  row restore PASS "package database restored to the dependency set"
else
  row restore FAIL "package database differs from the expected dependency set"
fi
if local_inventory | diff -u local-before -; then
  row owner-local PASS "container user's ~/.local unchanged"
else
  row owner-local FAIL "container user's ~/.local changed"
fi

(( failures == 0 ))
