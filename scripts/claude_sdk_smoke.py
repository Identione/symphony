"""Smoke test of the Claude SDK: one real session with one subagent.

Usage: python claude_sdk_smoke.py <empty working folder>
Exit code 0 only when the session ends with success. It costs a small amount
of API money. scripts/auto-upgrade-tools.sh runs it as a gate.
"""
import asyncio, sys
from claude_agent_sdk import query, ClaudeAgentOptions, AssistantMessage, ResultMessage, SystemMessage
async def main() -> int:
    ok = False
    opts = ClaudeAgentOptions(model="sonnet", cwd=sys.argv[1], permission_mode="dontAsk",
                              allowed_tools=["Agent", "Task", "Read", "Bash(echo:*)"], max_turns=6)
    prompt = ("Start one subagent with the Agent tool (subagent_type general-purpose, model sonnet) with the task: "
              "'Reply with the single word PONG.' Then reply with the single word DONE.")
    async for m in query(prompt=prompt, options=opts):
        if isinstance(m, SystemMessage) and m.subtype == "init":
            print("init:", m.data.get("claude_code_version"), m.data.get("model"))
        elif isinstance(m, AssistantMessage):
            print("assistant:", m.model, "parent_tool_use_id=", m.parent_tool_use_id, [type(b).__name__ for b in m.content])
        elif isinstance(m, ResultMessage):
            print("result:", m.subtype, "is_error=", m.is_error, "cost=", m.total_cost_usd, "session=", m.session_id)
            ok = m.subtype == "success" and not m.is_error
    return 0 if ok else 1
sys.exit(asyncio.run(main()))
