import os
import platform
import plistlib
import stat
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


@pytest.mark.skipif(
    platform.machine() != "arm64",
    reason="the --vnc flag is only supported on Apple Silicon",
)
def test_vnc_url_screen_sharing(tart):
    vm_name = f"integration-test-vnc-url-screen-sharing-{uuid.uuid4()}"

    # Instantiate a VM
    tart.run(["clone", "ghcr.io/cirruslabs/macos-tahoe-base:latest", vm_name])

    # Run the VM headless, with the guest's own Screen Sharing server used for VNC
    tart_run_process = tart.run_async(["run", "--no-graphics", "--vnc", vm_name])

    # The Screen Sharing connection string is based on the guest's own IP
    stdout, _ = tart.run(["ip", vm_name, "--wait", "120"])
    ip = stdout.strip()

    stdout, _ = tart.run(["vnc-url", vm_name, "--wait", "120"])
    vnc_url = stdout.strip()
    assert vnc_url == f"vnc://{ip}"

    # The connection string is also a double-clickable .vncloc document
    vncloc_path = os.path.join(tart.home(), "vms", vm_name, "vnc.vncloc")
    with open(vncloc_path, "rb") as vncloc_file:
        assert plistlib.load(vncloc_file)["URL"] == vnc_url

    # The .vncloc document carries a generated passphrase, so it must be
    # readable by the owner only, regardless of the umask
    assert stat.S_IMODE(os.stat(vncloc_path).st_mode) == 0o600

    tart.run(["stop", vm_name])
    tart_run_process.wait()
    assert tart_run_process.returncode == 0

    # The connection file is gone once the VM stops
    assert not os.path.exists(vncloc_path)

    # Delete the VM
    _, _ = tart.run(["delete", vm_name])


def test_vnc_url(tart):
    vm_name = f"integration-test-vnc-url-{uuid.uuid4()}"

    # Instantiate a VM
    tart.run(["clone", "ghcr.io/cirruslabs/macos-tahoe-base:latest", vm_name])

    # Run the VM headless, with the experimental VNC server enabled
    tart_run_process = tart.run_async(["run", "--no-graphics", "--vnc-experimental", vm_name])

    # Obtain the VNC server's connection string
    stdout, _ = tart.run(["vnc-url", vm_name, "--wait", "120"])
    vnc_url = stdout.strip()
    assert vnc_url.startswith("vnc://:")

    # The connection string is also a double-clickable .vncloc document
    vncloc_path = os.path.join(tart.home(), "vms", vm_name, "vnc.vncloc")
    with open(vncloc_path, "rb") as vncloc_file:
        assert plistlib.load(vncloc_file)["URL"] == vnc_url

    tart.run(["stop", vm_name])
    tart_run_process.wait()
    assert tart_run_process.returncode == 0

    # The connection file is gone once the VM stops
    assert not os.path.exists(vncloc_path)

    # Delete the VM
    _, _ = tart.run(["delete", vm_name])
