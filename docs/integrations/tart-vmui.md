---
title: UI automation with tart-vmui
description: Read the accessibility tree, click, type and take screenshots in a macOS VM from the host, through MCP.
---

# UI automation with tart-vmui

[tart-vmui](https://github.com/PointBlueTechnology/tart-vmui) lets tools on the host see and operate the user
interface of a macOS Tart VM: read an app's accessibility tree, press buttons, set text, click, type, press key
combinations and take screenshots. It exposes these as a [Model Context Protocol](https://modelcontextprotocol.io)
(MCP) server, so any MCP client can drive the VM, for example an AI agent testing your app, or a test harness.

It is built entirely on `tart exec`: a small helper runs inside the VM through the
[Tart Guest Agent](https://github.com/openai/tart-guest-agent), and nothing else needs to be installed in the guest.

!!! note "Community project"

    tart-vmui is maintained by [PointBlue Technology](https://www.pointbluetech.com), not by the Tart maintainers.
    Please report problems in its [issue tracker](https://github.com/PointBlueTechnology/tart-vmui/issues).

## Requirements

* A host Mac running macOS 14 (Sonoma) or newer, which `tart exec` requires.
* A macOS 14 or newer VM with the Tart Guest Agent running in the user session (`--run-agent`). The
  [Cirrus Labs macOS images](https://github.com/cirruslabs/macos-image-templates) include it.
* Accessibility and Screen Recording permission for the guest agent in the VM. They were already granted on the
  `macos-golden-gate-base` image used for testing; otherwise, grant them once and save the VM with `tart clone`.
* Python 3 and the Swift command line tools on the host.

## Setup

Start a VM and build the helper:

```bash
tart clone ghcr.io/cirruslabs/macos-golden-gate-base:latest ui-test
tart run ui-test &

git clone https://github.com/PointBlueTechnology/tart-vmui.git
cd tart-vmui
./build.sh ui-test
```

Then register the server with your MCP client. Most clients accept an entry like this:

```json
{
  "mcpServers": {
    "tart-vmui": {
      "command": "python3",
      "args": ["/absolute/path/to/tart-vmui/host/vmui_mcp.py"],
      "env": { "TART_VM": "ui-test" }
    }
  }
}
```

`TART_VM` is the name of the VM to control, as shown by `tart list`. If you leave it out, the server uses the only
running VM.

## Example

The project includes a small command-line MCP client, which is a quick way to see what the tools return:

```bash
python3 host/mcp_call.py vm_open_app '{"name": "TextEdit"}'
python3 host/mcp_call.py vm_ax_find '{"app": "TextEdit", "role": "button"}'
python3 host/mcp_call.py vm_screenshot '{}' --save screen.jpg
```

Elements come back with a path, their frame in screen points and the actions they support, so a client can press a
control by path (`vm_ax_press`) instead of guessing coordinates from a screenshot.

## Security

tart-vmui gives whatever drives it full control of the VM's user interface, and everything it reads comes from apps
inside the VM. Treat the VM as disposable and keep personal accounts and credentials out of it. If an AI model
is driving it, remember that text on screen in the VM can try to steer the model. See the project's
[security considerations](https://github.com/PointBlueTechnology/tart-vmui#security-considerations) for networking
and clipboard settings worth reviewing.
