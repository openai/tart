#!/bin/sh
# Experimental one-time adapter: copy a stopped raw macOS Tart VM into a
# directory that Ambrosia's QEMU TCG runner can boot. macOS only.
# Usage: ./scripts/prepare-macos-tcg.sh STOPPED_TART_VM_DIRECTORY NEW_OUTPUT_DIRECTORY
# Requires Python 3 (standard library only).
exec python3 - "$0" "$@" <<'PYTHON'
"""Copy a stopped raw macOS Tart VM for Ambrosia's QEMU runner."""

import base64
import fcntl
import json
import plistlib
import subprocess
import sys
from pathlib import Path


def fail(message):
    print(message, file=sys.stderr)
    raise SystemExit(1)


def main():
    if len(sys.argv) != 4:
        fail(f"Usage: {sys.argv[1]} STOPPED_TART_VM_DIRECTORY NEW_OUTPUT_DIRECTORY")

    try:
        source = Path(sys.argv[2]).resolve(strict=True)
    except OSError as error:
        fail(f"Could not access source VM directory: {error}")
    if not source.is_dir():
        fail("Source VM path must be a directory.")
    config_path = source / "config.json"
    if not config_path.is_file():
        fail("Missing Tart VM config.json.")

    # Tart's PIDLock is a POSIX fcntl lock on config.json. Lock this descriptor
    # before reading it, then keep the lock while checking and copying the VM.
    try:
        lock_file_context = config_path.open("r+b")
    except OSError as error:
        fail(f"Could not open Tart VM config.json: {error}")
    with lock_file_context as lock_file:
        try:
            fcntl.lockf(lock_file, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except OSError:
            fail("The source VM is running or could not be locked. Shut it down before copying.")
        try:
            config = json.load(lock_file)
        except (OSError, ValueError) as error:
            fail(f"Could not read Tart VM config.json: {error}")
        if not isinstance(config, dict):
            fail("Tart VM config.json must contain a JSON object.")

        if config.get("os", "darwin") != "darwin":
            fail("Expected a macOS VM.")
        if config.get("arch", "arm64") != "arm64":
            fail("Expected an ARM64 VM.")
        if (
            config.get("diskFormat", "raw") != "raw"
            or (source / "manifest.json").exists()
            or (source / "overlay.asif").exists()
        ):
            fail("Expected a standalone raw VM disk.")
        if (source / "state.vzvmsave").exists():
            fail("Shut down the source VM before copying it.")

        disk = source / "disk.img"
        nvram = source / "nvram.bin"
        if not disk.is_file() or disk.stat().st_size == 0 or not nvram.is_file() or nvram.stat().st_size == 0:
            fail("Missing or empty disk.img or nvram.bin.")

        try:
            encoded_identifier = config["ecid"]
            if not isinstance(encoded_identifier, str):
                raise ValueError("ECID is not a string")
            identifier = plistlib.loads(base64.b64decode(encoded_identifier, validate=True))
            ecid = identifier["ECID"]
            if isinstance(ecid, bool) or not isinstance(ecid, int) or not 0 <= ecid <= 0xFFFFFFFFFFFFFFFF:
                raise ValueError("ECID is not an unsigned 64-bit integer")
        except (KeyError, TypeError, ValueError, plistlib.InvalidFileException) as error:
            fail(f"Invalid macOS VM ECID: {error}")

        requested_output = Path(sys.argv[3])
        try:
            output_parent = requested_output.parent.resolve(strict=True)
        except OSError as error:
            fail(f"Could not access output parent directory: {error}")
        output = output_parent / requested_output.name
        if output == source or source in output.parents:
            fail("Output directory must be outside the source VM directory.")

        try:
            output.mkdir()
        except FileExistsError:
            fail("Output directory already exists.")
        except OSError as error:
            fail(f"Could not create output directory: {error}")

        try:
            subprocess.run(["/bin/cp", "-c", "--", str(disk), str(output / "disk.img")], check=True)
            subprocess.run(["/bin/cp", "-c", "--", str(nvram), str(output / "aux.img")], check=True)
            (output / "ecid").write_text(f"{ecid}\n")
        except BaseException:
            for name in ("disk.img", "aux.img", "ecid"):
                (output / name).unlink(missing_ok=True)
            output.rmdir()
            raise


if __name__ == "__main__":
    main()
PYTHON
