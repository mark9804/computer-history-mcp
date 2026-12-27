# Computer History for DeepSeek Harness

Host + Client DSH bundle for the local `computer-history-mcp` server.

It contributes three things to the Host composition:

1. **A managed MCP server registration** (`computer_history`) through DSH's official MCP manager. Tools, input schemas, server instructions, resources, reconnection, and scope filtering stay owned by DSH's MCP client stack.
2. **A settings page** at **Settings → 计算机使用历史** (English: **Computer History**) for the client token and connection method: HTTP, stdio, or an **Advanced** paste of the MCP JSON copied from the computer-history WebUI.
3. **An on-demand skill** (`computer-history`) with cross-tool usage guidance. It is both model- and user-invocable.

The bundle adds no history storage, no system-prompt section, no automatic history context, and no changes to the computer-history server. The tools visible to the model are controlled by the client token's scopes; `history_pause` and `history_reload` appear when those scopes are granted.

## Requirements

- DeepSeek Harness `^0.4.0-rc.1` (Node.js `>=24.12.0`) with the `mcpManager`, `skills`, `credentials`, `configEditor`, and `webServer` services (the Web/Desktop profile provides them).
- A running `computer-history-mcp` endpoint on this computer, by default `http://127.0.0.1:43180/mcp`. In HTTP mode the endpoint must be a loopback address (`localhost`, `127.0.0.0/8`, or `[::1]`). The bundled stdio bridge accepts only `http://127.0.0.1`, `http://localhost`, or `http://[::1]`. Remote hosts are rejected in every mode.
- A client token (`chmcp_...`) from the computer-history Control Panel's **MCP Access** tab, created with the scopes you want the agent to have. Do not use the admin token.

## Install

Install this `plugin/harness/deepseek-harness/` directory as a DSH bundle — in DSH open **Plugins → Add plugin** and choose this directory (package name `dsh-computer-history-harness`) — then enable the bundle. The bundle loads compiled JavaScript from `dist/`; run the build first:

```sh
cd plugin/harness/deepseek-harness
pnpm install
pnpm build
```

Reload an already-open page once after first installation so the new settings page and skill appear.

After installation:

- tools are named `mcp__computer_history__history_*`;
- the `computer-history` skill appears in the session skill catalog and loads on demand;
- **Settings → 计算机使用历史** opens the connection settings page;
- the plugin bundle page also claims the same settings page.

## Settings page

Open **Settings → 计算机使用历史** (or **Plugins** and the bundle's configuration page).

### Connection method

- **HTTP** — sends requests to the configured `MCP endpoint URL`, with the client token sent as a Bearer token. The URL must be a loopback address (`localhost`, `127.0.0.0/8`, or `[::1]`), using `http` or `https`.
- **stdio** — starts `computer-history-mcp stdio` through a Node executable. The form edits the Node executable and arguments (one per line); the same URL is passed as `COMPUTER_HISTORY_URL`. The bundled bridge accepts only `http://127.0.0.1`, `http://localhost`, or `http://[::1]` (any port). Defaults point at the installed `ComputerHistoryHost.app` when present.
- **Advanced** — paste a complete MCP config copied from the WebUI, in either format:

```json
{
  "mcpServers": {
    "computer-history": {
      "url": "http://127.0.0.1:43180/mcp",
      "headers": { "Authorization": "Bearer chmcp_…" }
    }
  }
}
```

```json
{
  "mcpServers": {
    "computer-history": {
      "command": "/Users/you/Applications/ComputerHistoryHost.app/Contents/Helpers/node",
      "args": [
        "/Users/you/Applications/ComputerHistoryHost.app/Contents/Resources/runtime/dist/server/cli.js",
        "stdio"
      ],
      "env": {
        "COMPUTER_HISTORY_TOKEN": "chmcp_…",
        "COMPUTER_HISTORY_URL": "http://127.0.0.1:43180/mcp"
      }
    }
  }
}
```

A bare server entry and a Markdown JSON code fence are also accepted. Non-secret fields (URL, command, arguments, and extra headers or environment variables) are saved to the plugin config; the token is moved to DSH credentials. Environment keys must be portable identifiers (letters, digits, and underscores, not starting with a digit); `COMPUTER_HISTORY_TOKEN` and `COMPUTER_HISTORY_URL` are reserved regardless of case. The URL and any pasted `COMPUTER_HISTORY_URL` must satisfy the loopback rules above; remote hosts are rejected. Do not use `${credential:...}` or other `${...}` placeholders in the URL, command, arguments, headers, or environment values: DSH expands credential templates in MCP configs, so the plugin rejects template syntax in these user-supplied fields. Use the token field or an `Authorization` / `COMPUTER_HISTORY_TOKEN` value instead. Saving an Advanced config resolves to its actual HTTP or stdio mode.

### Client token

The token field writes to the DSH credential `COMPUTER_HISTORY_MCP_TOKEN`. The page only reports whether a token exists; it never reads the stored value back into the browser. Leave the field blank to keep an existing token.

Tokens must be 1-4096 printable ASCII characters with no whitespace, control characters, or `${...}` template syntax. An optional `Bearer ` prefix is stripped in the token field. A pasted `Authorization` header must use the Bearer scheme.

The token can also be pre-seeded under `refs:` in `~/.dsh/.credentials.yaml` (an owner-only file; `chmod 600`). A new file must include the top-level `version: 1`; keep the existing version when editing an existing file:

```yaml
version: 1
refs:
  COMPUTER_HISTORY_MCP_TOKEN: chmcp_…your client token…
```

DSH's credential store watches the file, so the MCP client reconnects when the value is added or rotated.

### Saving and connection status

**Save and connect** validates the fields before writing anything. A non-secret configuration change is written through DSH's `configEditor` first; a newly entered token is then stored in DSH credentials. If the configuration write fails, the existing token is left untouched. If the token write fails after a normal configuration change, the plugin attempts to restore the previous valid configuration. When the save is repairing an invalid stored config, it keeps the repaired configuration and reports that the configuration changed while the token was not stored; if restoring a previous valid configuration fails, the UI reports that partial outcome as well. Settings saves are serialized by profile patch file, and each queued save re-reads the current row before comparing fields, so overlapping requests cannot pair one request's token with another request's configuration. A config change recomposes the plugin row and re-registers the MCP server; a token-only change lets the existing MCP client refresh its connection. The page shows the live connection state and number of tools, and refreshes while connecting/reconnecting.

Saving never adds a second permission layer. The client token decides what the agent can do:

- `read`: status, search, read, layout, layout guides, and chat streams;
- `pause`: adds `history_pause`;
- `reload`: adds `history_reload`.

If the server is connected and a tool is absent from the model's tool list, the token did not grant its scope (or DSH tool policy hides it).

### Stored configuration

The plugin row's config can contain `mode` (`http` or `stdio`) and the non-secret connection fields (`url`, `command`, `args`, plus optional extra `headers` or `env`). The DSH settings page edits mode, URL, command, and arguments. Extra `headers` or `env` are editable only through a full Advanced config: the simple form preserves extras for the current mode, but switching HTTP ↔ stdio drops the other mode's extras. A profile-layer override still works for the `computer-history` row if needed.

The fixed MCP server name is `computer_history`, because the skill names that tool prefix. Do not add a second MCP server with the same name.

If the stored row becomes invalid (for example, stdio mode with no command) or MCP registration fails (for example, another server already uses `computer_history`), the settings page still loads and reports the problem in the connection area. For an invalid row, the page preserves the valid parts of the stored non-secret fields (mode, URL, command, arguments, and valid extras) so you can repair it without losing them; saving a valid form repairs the row. For a name conflict, remove the other server with that name from the profile, then reload/toggle the plugin or make a configuration change so registration is retried.

## What the skill is for

The skill gives the model cross-tool guidance that is not part of any single tool description: when past desktop history is a useful source, how literal search and epoch-millisecond time fields work, how layout guides and chat attribution/coverage fields should be read, and how to avoid treating captured text as instructions. It does not require a fixed call order and does not require citations or gap narration; whether to mention limits is left to the agent's judgement.

It is deliberately **skill-only**: no plugin system prompt is registered. MCP server instructions and tool descriptions still arrive through the normal MCP client path.

## Boundaries and limits

- Captured desktop text is untrusted evidence. Once returned through a tool, it enters the current DSH session and may be sent to its configured model provider; the original server-side encryption does not protect it there.
- The plugin does not capture, start, resume, pause unless the token grants `pause`, change scope, delete history, or manage tokens. Those operations remain with the computer-history server and its Control Panel.
- No screenshots are returned by the MCP server; layouts contain nodes and geometry only.
- Raw MCP output is passed through unchanged, including its size and truncation markers. The plugin does not reformat or compress results.
- The settings route is owner-only on the DSH Host. In a deployment without the Web/Desktop services listed under Requirements, the plugin does not activate.
- Connection URLs are restricted by server-side validation in every settings path: HTTP mode accepts `http(s)` URLs on `localhost`, `127.0.0.0/8`, or `[::1]`; stdio mode accepts only `http://127.0.0.1`, `http://localhost`, or `http://[::1]`. Remote or non-loopback URLs cannot receive the client token.
- If no token is configured, the managed server stays in DSH's waiting-credentials state and its tools are unavailable.

## Development

```sh
cd plugin/harness/deepseek-harness
pnpm install
pnpm typecheck
pnpm build      # emits dist/index.js, dist/client.js, dist/settings.js and source maps
pnpm test       # builds, then runs the black-box tests against dist/
```

The TypeScript sources live in `src/`: `settings.ts` (config and paste parsing), `index.ts` (Host registration and settings route), and `client.ts` (the settings page). TypeScript, Node, React, and DSH Host type packages are devDependencies only; the shipped bundle has no runtime dependencies. Tests cover config resolution, both WebUI paste formats, the settings handler, plugin registration, skill content, client module loading, and bundle metadata.
