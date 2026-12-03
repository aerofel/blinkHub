# blinkHub — instructions for Claude

## Subagents

- A subagent must not launch background subagents of its own. If it needs help, it runs the helper in the
  foreground and waits for the result, or does the work itself. Every brief to a subagent states this rule.
  Reason: a helper whose parent has already finished cannot hand its report back; the handback is refused, retried
  and finally delivered twice through a fallback message.
