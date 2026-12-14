"""Read-only MCP adapter for an already running tart serve instance."""

import sys
from uuid import UUID

import httpx
from mcp.server.fastmcp import FastMCP

mcp = FastMCP("Tart")


def get(path: str) -> dict:
    transport = httpx.HTTPTransport(uds=sys.argv[1])
    with httpx.Client(transport=transport, base_url="http://localhost") as client:
        response = client.get(path)
        response.raise_for_status()
        return response.json()


@mcp.tool()
def host_status() -> dict:
    """Return Tart version, host capacity and active operation count."""
    return get("/v1/status")


@mcp.tool()
def list_vms() -> dict:
    """List local VM names, states, CPU counts and memory sizes."""
    return get("/v1/vms")


@mcp.tool()
def operation_status(operation_id: UUID) -> dict:
    """Look up a lifecycle operation by its ID."""
    return get(f"/v1/operations/{str(operation_id).upper()}")


if __name__ == "__main__":
    if len(sys.argv) != 2:
        sys.exit("Usage: tart-mcp.py SOCKET")
    mcp.run(transport="stdio")
