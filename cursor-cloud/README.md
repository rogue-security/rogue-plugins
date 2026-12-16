# Rogue AIDR for Cursor Cloud Agents

Cursor Cloud Agents do not run plugin hooks, so the Rogue Cursor plugin sends no events from them. Cloud Agents run only the hooks in a repository's `.cursor/hooks.json` and, on the Enterprise plan, the team hooks that an admin adds in the Cursor dashboard. This folder holds the team hook scripts:

| Script | Cloud agent OS | Shell |
| --- | --- | --- |
| `rogue-team-hook.sh` | Linux | `sh` |
| `rogue-team-hook.ps1` | Windows | Windows PowerShell 5.1 |

Each script reads the event name from the payload, so you add the same script for every event. On the first event of a cloud VM, the script downloads the `rogue-hook` binary through the Rogue API. It installs the binary only if its SHA-256 matches the pin in the script. Then it gives each event to `rogue-hook cursor <event>`, which updates itself after that.

## Requirements

- A Cursor Enterprise plan. Only Enterprise plans have team hooks.
- A Rogue organization with the rogue-hook binary turned on. Ask Rogue support to turn it on. For other organizations, the script downloads nothing and sends no events.
- A Rogue API key.

## Set up

1. Open the Cloud Agents secrets page of the Cursor dashboard (`/dashboard/cloud-agents/secrets`). Add a secret named `ROGUE_API_KEY` with your Rogue API key. If your organization uses an API host other than `https://api.rogue.security`, also add `ROGUE_BASE_URL`.
2. Open the hooks page of the dashboard (`/dashboard/rules/hooks`). Add one hook for each event in the list below:
   - Script: the content of `rogue-team-hook.sh`.
   - Script name: `rogue-team-hook.sh`.
   - Operating system: Linux.
3. If your team uses Windows cloud agents, add one more hook for each event:
   - Script: the content of `rogue-team-hook.ps1`.
   - Script name: `rogue-team-hook.ps1`.
   - Operating system: Windows.

Events:

- `beforeSubmitPrompt`
- `preToolUse`
- `postToolUse`
- `postToolUseFailure`
- `beforeShellExecution`
- `afterShellExecution`
- `beforeReadFile`
- `afterFileEdit`
- `subagentStart`
- `subagentStop`
- `preCompact`
- `afterAgentResponse`
- `afterAgentThought`
- `stop`

AIDR shows each event under a person's email. A cloud VM's login and git identity belong to the agent, so the script uses, in this order: a `ROGUE_ACTOR_EMAIL` secret, the payload's `user_email`, then the email of the person who started the turn or of the agent's owner from the agent metadata. If none of them has an email, `rogue-hook` uses its usual order (git identity, then login and host).

Cursor also syncs team hooks to the desktop app of every team member. On a desktop, the script does nothing and answers `{}`, because the Rogue plugin sends those events there. The Linux script acts only when the agent metadata socket (`/run/cursor/api.sock`, or `$CURSOR_AGENT_SOCKET`) exists. The Windows script acts only when `C:\agent\repos` or `$env:CURSOR_AGENT_SOCKET` exists.

## Check that it works

1. Start a cloud agent and ask it to run `echo hello`.
2. In the Rogue console, open **AIDR > Sessions**. A Cursor session shows the prompt and the shell command.
3. If no session shows, ask the cloud agent to print `~/.rogue/hook-binary.log` (on Windows, `%USERPROFILE%\.rogue\hook-binary.log`). The log gives the reason, for example `not served to this organization`.

## Limits

- Cloud agents can start in a read-only environment for their first exploration turns. Cursor runs no hooks in those turns, so Rogue does not see them.
- Cursor sends no `sessionStart`, `sessionEnd`, `beforeMCPExecution` or `afterMCPExecution` events from cloud agents. For HTTP MCP servers, `postToolUse` gets `{"redacted": true}` in place of the tool output.
- The scripts do nothing on Self-Hosted Machines workers, because those workers have no agent metadata socket.
- The agent runs as the same user as the hook. It can change the files in `~/.rogue`, because a cloud VM has no Rogue anti-tamper.
- Each failure lets the agent continue (fail open) and writes the reason to the log.
- If `rogue-hook` does not answer in 30 seconds, the script stops it and the agent continues.
- The binary's self-update reads `ROGUE_BASE_URL` only from an env file, never from the environment. With `ROGUE_BASE_URL` set as a secret, events go to that host, but the binary asks `https://api.rogue.security` for updates. A VM then keeps the pinned version.

## Updates

The `rogue-hook` binary updates itself on each VM. The pin in the script sets only the version that a new VM downloads first. When this folder changes, replace the script in each dashboard hook.
