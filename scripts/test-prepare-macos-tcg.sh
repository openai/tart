#!/bin/sh
# Self-contained fixture harness for scripts/prepare-macos-tcg.sh.
# Run manually (no built binary or VM required):
#   ./scripts/test-prepare-macos-tcg.sh
set -eu

prepare="$(cd "$(dirname "$0")" && pwd)/prepare-macos-tcg.sh"
workspace=$(mktemp -d)
trap 'rm -rf -- "$workspace"' EXIT
source_vm="$workspace/source VM"
output_vm="$workspace/output VM"
mkdir "$source_vm"
printf disk > "$source_vm/disk.img"
printf nvram > "$source_vm/nvram.bin"
printf disk > "$workspace/expected-disk"
printf nvram > "$workspace/expected-nvram"
plutil -create binary1 "$workspace/id.plist"
plutil -insert ECID -integer 123456 "$workspace/id.plist"
encoded=$(base64 < "$workspace/id.plist" | tr -d '\n')
config="$source_vm/config.json"

if "$prepare" "$workspace/missing-source" "$workspace/missing-output" 2>"$workspace/error"; then
    printf '%s\n' 'Unexpected acceptance of a missing source directory' >&2
    exit 1
fi
grep -Fq 'Could not access source VM directory' "$workspace/error"
mkdir "$workspace/no-config"
if "$prepare" "$workspace/no-config" "$workspace/missing-output" 2>"$workspace/error"; then
    printf '%s\n' 'Unexpected acceptance of a source without config.json' >&2
    exit 1
fi
grep -Fq 'Missing Tart VM config.json' "$workspace/error"

fixture() {
    printf '{"os":"%s","arch":"%s","diskFormat":"%s","ecid":"%s"}\n' "$1" "$2" "$3" "$4" > "$config"
}

reject() {
    if "$prepare" "$source_vm" "$workspace/rejected" 2>"$workspace/error"; then
        printf '%s\n' "Expected rejection for $1" >&2
        exit 1
    fi
    grep -Fq "$1" "$workspace/error"
    [ ! -e "$workspace/rejected" ]
}

fixture darwin arm64 raw "$encoded"
"$prepare" "$source_vm" "$output_vm"
cmp "$source_vm/disk.img" "$output_vm/disk.img"

mkdir "$source_vm/output-parent"
if "$prepare" "$source_vm" "$source_vm/output-parent/nested" 2>"$workspace/error"; then
    printf '%s\n' 'Unexpected output inside the source VM directory' >&2
    exit 1
fi
grep -Fq 'outside the source VM directory' "$workspace/error"
[ ! -e "$source_vm/output-parent/nested" ]
cmp "$source_vm/nvram.bin" "$output_vm/aux.img"
[ "$(cat "$output_vm/ecid")" = 123456 ]
if "$prepare" "$source_vm" "$output_vm" 2>/dev/null; then
    printf '%s\n' 'Unexpected overwrite of an existing directory' >&2
    exit 1
fi
cmp "$source_vm/disk.img" "$output_vm/disk.img"
printf changed >> "$output_vm/disk.img"
printf changed >> "$output_vm/aux.img"
cmp "$source_vm/disk.img" "$workspace/expected-disk"
cmp "$source_vm/nvram.bin" "$workspace/expected-nvram"

printf '{"ecid":"%s"}\n' "$encoded" > "$config"
"$prepare" "$source_vm" "$workspace/legacy"
[ "$(cat "$workspace/legacy/ecid")" = 123456 ]
fixture darwin arm64 raw "$encoded"

# Tart uses POSIX fcntl record locks on config.json. Hold that lock while
# invoking the adapter and assert it fails without creating a destination.
python3 - "$config" "$prepare" "$source_vm" "$workspace/locked-output" <<'PYTHON'
import fcntl
import subprocess
import sys
from pathlib import Path

config, prepare, source, destination = sys.argv[1:]
with open(config, "r+b") as lock_file:
    fcntl.lockf(lock_file, fcntl.LOCK_EX)
    result = subprocess.run([prepare, source, destination], capture_output=True, text=True)
    assert result.returncode != 0, "adapter unexpectedly accepted a locked VM"
    assert "source VM is running" in result.stderr, result.stderr
    assert not Path(destination).exists(), "adapter created output for a locked VM"
PYTHON

touch "$source_vm/state.vzvmsave"
reject 'Shut down'
rm "$source_vm/state.vzvmsave"
touch "$source_vm/manifest.json"
reject 'standalone raw'
rm "$source_vm/manifest.json"
touch "$source_vm/overlay.asif"
reject 'standalone raw'
rm "$source_vm/overlay.asif"

fixture linux arm64 raw "$encoded"
reject 'Expected a macOS VM'
printf '{"os":true,"arch":"arm64","diskFormat":"raw","ecid":"%s"}\n' "$encoded" > "$config"
reject 'Expected a macOS VM'
fixture darwin amd64 raw "$encoded"
reject 'Expected an ARM64 VM'
fixture darwin arm64 asif "$encoded"
reject 'standalone raw'
printf '{"os":"darwin","arch":"arm64","diskFormat":false,"ecid":"%s"}\n' "$encoded" > "$config"
reject 'standalone raw'
fixture darwin arm64 raw '!'
reject 'base64'
fixture darwin arm64 raw "$encoded"
rm "$source_vm/nvram.bin"
reject 'Missing or empty'

printf '%s\n' 'macOS TCG preparation tests passed.'
