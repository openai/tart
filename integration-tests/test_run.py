import os
import signal
import subprocess
import time
import uuid

import pytest
from paramiko.client import SSHClient, AutoAddPolicy


@pytest.mark.parametrize("run_opts", [[], ["--no-graphics"]])
def test_run(tart, run_opts):
    vm_name = f"integration-test-run-{uuid.uuid4()}"

    # Instantiate a VM with admin:admin SSH access
    tart.run(["clone", "ghcr.io/cirruslabs/macos-tahoe-base:latest", vm_name])

    # Run the VM asynchronously
    tart_run_process = tart.run_async(["run", vm_name] + run_opts)

    # Obtain the VM's IP
    stdout, _ = tart.run(["ip", vm_name, "--wait", "120"])
    ip = stdout.strip()

    # Connect to the VM over SSH and shutdown it
    client = SSHClient()
    client.set_missing_host_key_policy(AutoAddPolicy)
    client.connect(ip, username="admin", password="admin")
    client.exec_command("sudo shutdown -h now")

    # Wait for the "tart run" to finish successfully
    tart_run_process.wait()
    assert tart_run_process.returncode == 0

    # Delete the VM
    _, _ = tart.run(["delete", vm_name])


def virtualization_pid(tart, vm_name, timeout=60) -> int:
    """Find the Virtualization.Framework's process that has the VM's disk open."""
    disk_path = os.path.join(tart.home(), "vms", vm_name, "disk.img")
    deadline = time.monotonic() + timeout

    while time.monotonic() < deadline:
        lsof = subprocess.run(["lsof", "-t", disk_path], capture_output=True, text=True)
        for pid in lsof.stdout.split():
            ps = subprocess.run(["ps", "-o", "comm=", "-p", pid], capture_output=True, text=True)
            if ps.stdout.strip().endswith("com.apple.Virtualization.VirtualMachine"):
                return int(pid)
        time.sleep(1)

    raise TimeoutError(f"no virtualization process found for {vm_name}")


@pytest.mark.parametrize("crash", [True, False])
def test_run_exit_code(tart, crash):
    vm_name = f"integration-test-run-exit-code-{uuid.uuid4()}"

    tart.run(["clone", "ghcr.io/cirruslabs/macos-tahoe-base:latest", vm_name])

    tart_run_process = tart.run_async(["run", vm_name, "--no-graphics"])

    try:
        pid = virtualization_pid(tart, vm_name)
        # Let the VM finish starting
        time.sleep(5)

        if crash:
            os.kill(pid, signal.SIGKILL)
        else:
            tart.run(["stop", vm_name])

        # "tart run" should only fail when the VM stops because of an error
        assert tart_run_process.wait(timeout=60) == (1 if crash else 0)
    finally:
        if tart_run_process.poll() is None:
            tart_run_process.kill()
            tart_run_process.wait()

    tart.run(["delete", vm_name])
