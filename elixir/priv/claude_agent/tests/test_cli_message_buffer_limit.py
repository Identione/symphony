"""Repro + regression test for the 1 MiB limit on one message of the Claude CLI.

Symptom: the SDK reads the output of the Claude CLI as JSON lines and refuses a
line over ``max_buffer_size`` (default 1 MiB): "Failed to decode JSON: JSON
message exceeded maximum buffer size of 1048576 bytes". The sidecar did not set
the option. An agent that read a few screenshots got one message over the
limit, the session stopped, and each retry of the issue read the same images
and stopped in the same way.

The second test uses the real transport of the SDK with a stand-in for the CLI
that sends one message of 2 MiB.

Run with: ``uv run --project priv/claude_agent pytest priv/claude_agent/tests``.
"""

from __future__ import annotations

import os
import stat
import sys
from pathlib import Path

import pytest

sys.path.insert(0, os.path.dirname(os.path.dirname(__file__)))

from symphony_claude_agent import sidecar  # noqa: E402

# Two times the default limit of the SDK.
_MESSAGE_BYTES = 2 * 1024 * 1024

_FAKE_CLI = """#!/usr/bin/env python3
import json, sys
if "-v" in sys.argv or "--version" in sys.argv:
    print("9.9.9 (Claude Code)")
    sys.exit(0)
sys.stdout.write(json.dumps({"type": "user", "data": "x" * %d}) + "\\n")
sys.stdout.flush()
"""


def test_options_payload_raises_the_message_limit_of_the_sdk() -> None:
    payload = sidecar.build_options_payload({"type": "init", "cwd": "/tmp/ws"})
    assert payload["max_buffer_size"] == sidecar._CLI_MESSAGE_BUFFER_LIMIT
    # Room for some tens of images in one message.
    assert sidecar._CLI_MESSAGE_BUFFER_LIMIT >= 32 * 1024 * 1024


@pytest.mark.asyncio
async def test_a_message_over_one_mebibyte_reaches_the_sidecar(tmp_path: Path) -> None:
    sdk = pytest.importorskip("claude_agent_sdk")
    from claude_agent_sdk._internal.transport.subprocess_cli import SubprocessCLITransport

    cli = tmp_path / "claude"
    cli.write_text(_FAKE_CLI % _MESSAGE_BYTES, encoding="utf-8")
    cli.chmod(cli.stat().st_mode | stat.S_IEXEC)

    payload = sidecar.build_options_payload({"type": "init", "cwd": str(tmp_path)})
    payload["cli_path"] = str(cli)
    transport = SubprocessCLITransport(prompt="hi", options=sdk.ClaudeAgentOptions(**payload))
    await transport.connect()
    try:
        messages = [message async for message in transport.read_messages()]
    finally:
        await transport.close()

    assert [len(message["data"]) for message in messages] == [_MESSAGE_BYTES]
