# Local API and MCP

Start the service explicitly in a terminal. Other Tart commands work independently.
Use a private directory owned by your account. Anyone with socket access can
control and delete local VMs. Do not forward the socket to the network.

```sh
mkdir -m 700 "$HOME/.tart-control"
tart serve --socket "$HOME/.tart-control/api.sock"
```

In another terminal, inspect the host and local VMs, then clone a local VM
named `base` into a new VM named `demo`.

```sh
socket="$HOME/.tart-control/api.sock"
curl --unix-socket "$socket" http://localhost/v1/status
curl --unix-socket "$socket" http://localhost/v1/vms
curl --unix-socket "$socket" http://localhost/v1/operations \
  -H 'Content-Type: application/json' \
  -d '{"action":"clone","source":"base","name":"demo"}'
```

An HTTP 202 response includes an operation ID. Poll it with
`curl --unix-socket "$socket" http://localhost/v1/operations/ID`.
Operations move from `running` to `succeeded` or `failed`. A failed command
returns `"error":"command_failed"` without exposing child output.

Each operation takes a local `name`. Only `clone` takes a local `source`.
Other actions are `create` (empty Linux VM), `run` (headless), `stop`, and
`delete`. A run remains active until the VM exits. Requests are limited to
4 KiB. The service tracks 16 concurrent operations with an extra slot for
stop and retains the last 128 completions in memory.

Ctrl+C or SIGTERM closes the listener and discards operation history. It does not
stop VMs. Use `tart list` and `tart stop` to manage them after shutdown.

## Read-only MCP example

From a checkout, install the optional dependencies in a Python 3.11 virtual
environment and run the example as a stdio server.

```sh
python3 -m venv .venv
.venv/bin/pip install 'mcp>=1.9,<2' httpx
.venv/bin/python scripts/tart-mcp.py "$HOME/.tart-control/api.sock"
```

Use absolute paths for the interpreter, script and socket in your MCP client.
The adapter exposes `host_status`, `list_vms` and `operation_status`. Connecting
a client shares the returned metadata, including local VM names, with it.
