# Zay plugin API reference

> Plugin namespace: [overview](README.md) · [getting started](getting-started.md) · [permissions and runtime](permissions-and-runtime.md) · [testing and best practices](testing-and-best-practices.md)

## `zay` global table

The `zay` table is the primary API surface for plugins. It is injected into
the plugin's sandboxed environment at load time.

### `zay.register_tool(spec)`

Register a tool that the AI model can invoke. Managed plugins must register
all tools during `init.lua`. After initialization this returns `nil,
"tools may only be registered during plugin initialization"`. Names,
descriptions and parameter schemas are captured as owned immutable metadata
for the tool registry.

**Parameters:**

| Field | Type | Required | Description |
|-------|------|----------|-------------|
| `name` | string | yes | Tool identifier. **Enforced:** ≤64 chars, first char a lowercase letter, remaining chars lowercase letters, digits, or `_` (hyphens are rejected). Duplicate names within a plugin are **rejected** with `nil, "register_tool: a tool with this name is already registered"` (the first registration stays active). Exposed to the AI model as `lua__<plugin>__<name>`. |
| `description` | string | yes | Natural language description of what the tool does. The model uses this to decide when to call the tool. |
| `parameters` | table | no | JSON Schema-like parameter definitions. Each key is a parameter name, each value is a parameter-schema table (below). Omitted or empty → the tool takes no parameters. |
| `handler` | function | yes | Called with `(params)` when the model invokes the tool. `params` is a Lua table - JSON arguments from the model are automatically parsed. Return one string on success, or `nil, message` for an operational failure. |

Handlers have a two-result contract:

```lua
handler = function(params)
  local result, err = zay.read_file(params.path, {})
  if result == nil then
    return nil, "Error: could not read " .. tostring(err or "unknown error")
  end
  return result.content
end
```

The first form (`return "..."`) is a successful model-facing result even if
the text begins with `Error:`. The second form (`return nil, "..."`) marks the
tool call failed while preserving the diagnostic for the model. Lua exceptions
and any other return shape are also reported as failed calls. Do not encode
failure only in a successful string; callers and `tool_call_finished` rely on
the status bit.

**Parameter schema:**

```lua
{
  count = {
    type = "number",       -- "string", "number", "integer", "boolean", "object", "array"
    description = "...",   -- Description for the model
    optional = true,       -- If true, the model may omit this parameter
    nullable = true,       -- If true, the model may pass JSON null (strict mode emits ["<type>","null"])
    enum = { "low", "high" },        -- Allowed values, surfaced to the model
    default = "10",        -- JSON fragment recorded in the schema (informational)
  },
}
```

**Returns:** `true` on success, `nil` on error.

---

### `zay.on(event_name, callback)`

Register a callback for an event. Only `tool_call_started` and
`tool_call_finished` currently fire; the other accepted event names are
reserved for future use.

**Parameters:**

| Parameter | Type | Description |
|-----------|------|-------------|
| `event_name` | string | The event to subscribe to (see Events below). |
| `callback` | function | Function to call when the event fires. Receives a data table. |

**Returns:** `true` on success, `nil` on error.

**Events:**

Only `tool_call_started` and `tool_call_finished` are currently emitted in
production (by the agent around each tool dispatch). The other five are
subscribable but not currently emitted - they stay in the allow-list for
forward compatibility.

| Event | Data Fields | Description |
|-------|-------------|-------------|
| `turn_started` | `{}` | A new agent turn has started. *(not currently emitted)* |
| `turn_ended` | `{}` | An agent turn has ended. *(not currently emitted)* |
| `tool_call_started` | `{name, call_id}` | A tool execution began. |
| `tool_call_finished` | `{name, call_id, success}` | A tool execution completed. |
| `response_received` | `{}` | A response was received from the LLM. *(not currently emitted)* |
| `plugin_loaded` | `{name}` | A plugin was loaded. *(not currently emitted)* |
| `plugin_unloaded` | `{name}` | A plugin was unloaded. *(not currently emitted)* |

---

## `plugin` global table

The `plugin` table provides access to plugin-specific functionality. `plugin`
is a reserved global name for plugins - do not use it as a variable.

### `plugin.get_config()`

Returns the plugin's configured settings as a **fresh table on every call**,
or `nil` when the plugin has no config entry or no settings.

- Settings come from the plugin's `config.json` entry and are read once at
  App start (restart Zay to apply config changes). Both settings forms work
  (see `docs/config/README.md`): an escaped JSON string, or an inline JSON object.
- `plugins.<name>.enabled: false` means the plugin is never loaded at all -
  `get_config()` is moot for it.
- Malformed or non-object settings (e.g. a JSON array) return
  `nil, "get_config: settings must be a JSON object"`.
- Mutation is safe: each call re-parses the stored settings, so changing the
  returned table never corrupts the stored view (but also never persists).

**Example config.json:**

```json
{
  "plugins": {
    "my-plugin": {
      "enabled": true,
      "settings": { "theme": "dark", "max_results": 20 }
    }
  }
}
```

**Example usage:**

```lua
local config = plugin.get_config()
local theme = config and config.theme or "light"
```

### Plugin state (no `plugin.get_state`/`set_state` bridges)

There is no `plugin.get_state()`/`plugin.set_state()` bridge. The reload flow
calls the plugin's **top-level Lua globals** `get_state()`/`set_state(state)`
(`PluginManager.reload`), and that state is in-memory only - it is lost when
Zay restarts. For durable state, write a file sidecar under the project
(e.g. `.zay/<plugin>/state.json` via `zay.write_file`/`zay.json_encode`)
 -  this is the blessed pattern; the `todo` example plugin uses it.

---

## `test_runner` module

A minimal test framework for Lua plugins. See `docs/plugins/README.md` for usage.

### `test_runner.describe(name, fn)`

Define a test suite.

### `test_runner.it(name, fn)`

Define a single test case (must be inside `describe()`).

### `test_runner.assert`

Assertion table with methods:

| Method | Description |
|--------|-------------|
| `is_true(value, msg)` | Assert value is truthy |
| `is_false(value, msg)` | Assert value is falsy |
| `equal(expected, actual, msg)` | Assert equality |
| `not_equal(a, b, msg)` | Assert inequality |
| `matches(pattern, str, msg)` | Assert string matches Lua pattern |
| `error(fn, msg_pattern, msg)` | Assert function raises an error |
| `has_key(key, tbl, msg)` | Assert table has a key |
| `contains(sub, str, msg)` | Assert string contains substring |

### `test_runner.run()`

Run all registered test suites. Returns `true` if all tests pass.

---

## `zay` bridge functions

### Filesystem

| Function | Parameters | Returns | Description |
|----------|-----------|---------|-------------|
| `zay.read_file(path, opts?)` | `path`, `opts.start_line`, `opts.end_line`, `opts.max_size` | `{path, content, size, lines, total_lines, truncated, full_size, language, mime_type}` | Read file with metadata. `size`/`lines` describe `content`; `total_lines` counts the lines of the whole read body before a line range slices it (a trailing newline closes its line). `truncated` is `true` only when the read cap clipped the file - a line range alone never sets it |
| `zay.write_file(path, content)` | `path`, `content` | `true` or `nil` | Atomic file write (temp + rename) |
| `zay.edit_file(path, old, new)` | `path`, `old_string`, `new_string` | `true` or `nil` | Find-and-replace (first occurrence); refuses files over the 1 MB read cap (`nil, "…FileTooLarge…"`-class error) |
| `zay.search_files(root, pattern, opts?)` | `root`, `pattern`, `opts.file_pattern`, `opts.case_sensitive`, `opts.max_results` | `{query, total_matches, results, truncated}` | Literal content search of an exact file or recursive directory; include globs (`*`, `**`, `?`) match basenames or root-relative paths; `max_results` default 50, hard cap 200 |
| `zay.find_files(root, pattern, opts?)` | `root`, `pattern`, `opts.max_results` | `{root, total_matches, truncated, results}` | Filename glob (`**`, `*`, `?`) of an exact file basename or recursive directory; `max_results` default 100, hard cap 200; discovered dotfile entries are skipped |
| `zay.list_dir(path)` | `path` | `{path, files, directories, total_items}` | Directory listing |
| `zay.file_info(path)` | `path` | `{size, type, extension, language, mime_type}` | File metadata |
| `zay.mkdir(path)` | `path` | `true` or `nil` | Create directory recursively |
| `zay.copy_path(src, dst)` | `src`, `dst` | `true` or `nil` | Copy a single file |
| `zay.move_path(src, dst)` | `src`, `dst` | `true` or `nil` | Move/rename file or directory *(requires `allow_os_remove`; `nil` otherwise)* |
| `zay.delete_path(path, opts?)` | `path`, `opts.recursive` | `true` or `nil` | Delete file or directory safely *(requires `allow_os_remove`; `nil` otherwise)* |

### Shell & environment

| Function | Parameters | Returns | Description |
|----------|-----------|---------|-------------|
| `zay.run_shell(cmd, opts?)` | `cmd`, `opts.cwd`, `opts.timeout`, `opts.stdin` | `{stdout, stderr, code}` | Platform-native shell (`pwsh.exe` on Windows, `bash` on POSIX) *(requires `allow_os_execute`; `nil` otherwise)* |
| `zay.run_bash(cmd, opts?)` | `cmd`, `opts.cwd`, `opts.timeout`, `opts.stdin` | `{stdout, stderr, code}` | Bash command execution (git-bash on Windows) *(requires `allow_os_execute`; `nil` otherwise)* |
| `zay.shell_quote(s, dialect?)` | `s`, `dialect` (`"posix"` default, or `"native"`) | quoted `string` or `nil, err` | Quote one argument for a shell command line (see below) |
| `zay.get_env(name)` | `name` | `string` or `nil, err` | Environment variable. Without the `allow_env` permission only a harmless allowlist (`PATH`, `HOME`, `LANG`, `LC_ALL`, `TERM`, `TMPDIR`, `SHELL`, `USER`, `TZ`) is readable; other names return `nil` plus a denial message |
| `zay.get_cwd()` | - | `string` | Effective cwd of the current dispatch/event callback - a lane worktree root, or a resumed session's cwd; outside dispatch (init.lua load) the process cwd |
| `zay.get_project_root()` | - | `string` | Git root of the effective cwd (worktree root in a worktree, matching `git rev-parse --show-toplevel`) |

**`opts.stdin`** (string): bytes written to the child's stdin, then closed -
e.g. `zay.run_bash("cat", { stdin = "hello" })` returns
`{ stdout = "hello", code = 0 }`.

**`opts.timeout`** is in seconds: default 30, maximum 3600. Execution is also
capped by the remaining Lua dispatch deadline, which is the manifest's
`timeout_ms` (5 s unless the plugin raises it) - a larger `timeout` request is
silently clamped to it, so a plugin that shells out for longer must raise
`timeout_ms`. Cancellation and deadline errors abort the dispatch even inside
Lua protected calls.

**Shell safety gate.** Every `run_bash`/`run_shell` command is classified by
the same shell-safety checker as the built-in `bash` tool *before* it runs.
A rejected command returns
`nil, "UnsafeShellBlocked: command rejected by Zay's shell safety classifier; use the built-in bash tool for destructive commands"`.
There is no approval flow at the plugin bridge - the channel for destructive
work is the model-facing built-in `bash` tool, where the user can approve.
When no remote classifier is reachable (or none is configured), an always-armed
local pattern matcher still blocks obviously destructive forms (`rm -rf /`-
class, fork bombs, and their PowerShell spellings); plugin shell calls made
outside tool dispatch (e.g. during `init.lua` load, where no executor context
exists) are classified by that local backstop only. A lone `rg`/`grep` search
whose arguments are only search text is not flagged for that text - the
conditions are listed in [the classifier doc](../wiki/SAFETY_CLASSIFIER.md).
An empty command string
returns `nil, "command argument must not be empty"` before anything spawns.
If the shell binary itself is missing, the call returns `nil, err` where `err` is
the Zig error name for the failing backend - `"FileNotFound"` for `run_bash`, and
`"pwsh executable not found in PATH; ensure PowerShell is installed"` for
`run_shell` on Windows. Match on those strings, **not** on `ShellUnavailable`
(that text survives only in an unreachable duplicate mapper in `plugin_api.zig`).

**`zay.shell_quote(s, dialect?)`** quotes one argument so it reaches the
shell as a single inert word - this is the injection defense on the plugin
path, and it keeps the *intended* command equal to the *classified* command.
Always quote interpolated values instead of concatenating raw strings:

- `"posix"` (default): wrap in `'...'`, escape embedded `'` as `'\''` -
  correct for `run_bash` on both platforms (git-bash on Windows is a POSIX
  shell).
- `"native"`: the `run_shell` interpreter's rule - identical to posix on
  POSIX; on Windows (PowerShell) escape `'` as `''`.
- Any other dialect returns `nil, "shell_quote: dialect must be \"posix\" or \"native\""`.

```lua
local q = zay.shell_quote(user_input)
local r = zay.run_bash("grep -c " .. q .. " src/*.zig")
```

### Git

| Function | Parameters | Returns | Description |
|----------|-----------|---------|-------------|
| `zay.git_status()` | - | `string` | Git status (porcelain) |
| `zay.git_diff(path?)` | `path` (optional) | `string` | Git diff |
| `zay.git_log(n)` | `n` (default 10) | `string` | Recent commits |
| `zay.git_branch()` | - | `string` | Current branch name |
| `zay.git_add(files)` | `files` (string or array) | `{success, output}` | Stage specific files or patterns *(requires `allow_os_execute`)* |
| `zay.git_commit(msg, opts?)` | `msg`, `opts.files`, `opts.staged_only` | `{success, output}` | Create commit *(requires `allow_os_execute`)*. `opts.files` → `git add -- <files> && git commit -F -`; `opts.staged_only = true` → `git commit -F -` (no add); **neither → `git add -A && git commit -F -` (staging everything is the default).** There is no `stage_all` option. The message is passed over stdin, so it never reaches the shell. |

The git bridges bypass the shell safety classifier - they run fixed `git`
invocations without prompting; see [Permissions and runtime](permissions-and-runtime.md)
for why that boundary is safe and the rules future git bridges must follow.

**Result row shapes:** `search_files` rows are `{file, line, content}` (content truncated to 200 bytes per line); `find_files` rows are `{path, name}`; `list_dir`'s `files`/`directories` are **arrays of plain name strings**, not tables. On a mid-walk failure, `search_files`/`find_files` return partial data with an `error` string field plus the usual `total_matches`/`truncated` fields - check `result.error` before trusting `results`.

**Paged reads.** `read_file` never returns more than 1 MB. To page a large file, ask the bridge for the window (`{ start_line = first, end_line = last }`) instead of splitting the whole body in Lua. Two details make paging exact:

- A window that reaches the end of the file comes back without the newline after its last line, so a blank final line has no bytes left to return. Compare against `total_lines`: when the returned lines stop exactly one short of it, that line is the blank one.
- Never rewrite a file from a read whose `truncated` is `true` - the content is only the first 1 MB. Check the flag before `write_file`, or use `edit_file`, which refuses oversized files itself.

### Lane & session awareness

All filesystem bridges (`read_file`, `write_file`, `edit_file`, `search_files`,
`find_files`, `list_dir`, `file_info`, `mkdir`, `copy_path`, `move_path`,
`delete_path` - path confinement resolves against the effective cwd via
`sanitizePath`) plus the git and shell bridges (`zay.git_status`,
`zay.git_diff`, `zay.git_log`, `zay.git_branch`, `zay.git_add`,
`zay.git_commit`, `zay.get_cwd`, `zay.get_project_root`, `zay.run_shell`,
`zay.run_bash`) operate on the **effective cwd** automatically - no
`git -C <path>` workarounds needed. The effective cwd is:

- A **lane worktree root** when the call is made from a lane worker agent.
- The **resumed session's bound workspace** after a cross-project `/resume`.
- The **process cwd** (Zay's launch directory) when called outside tool
  dispatch (e.g. during `init.lua` load).

A lane/session descriptor table (id, branch, main-repo path) is a possible
future addition.

### Plugin system & modular code

| Function | Parameters | Returns | Description |
|----------|-----------|---------|-------------|
| `zay.require(mod_path)` | `mod_path` | `any` | Load relative Lua module with caching and directory confinement |
| `zay.register_tool(spec)` | `spec.name`, `spec.description`, `spec.parameters`, `spec.handler` | `true` or `nil, err` | Register a tool (rejects duplicates or post-init calls) |
| `zay.on(event, callback)` | `event`, `callback` | `true` | Subscribe to event |
| `zay.think(prompt)` | `prompt` | _(stub)_ | Recursive LLM call (not yet implemented) |

### JSON

| Function | Parameters | Returns | Description |
|----------|-----------|---------|-------------|
| `zay.json_decode(str)` | JSON `string` | Lua value or `nil, err` | Parse JSON into a native Lua value (objects → tables, arrays → 1-indexed tables). Rejects nesting deeper than 32 levels (`max_json_depth`) or exceeding Lua stack space without corrupting the stack. |
| `zay.json_encode(value, opts?)` | any value, `opts.pretty` | JSON `string` or `nil, err` | Serialize a Lua value to JSON. Contiguous 1..N integer keys → array; otherwise object. `pretty=true` → indent_2. Non-finite floats (`math.huge`, `-math.huge`, `0/0`) and values nested past 32 levels emit `null`. Checkpoints the dispatch budget (cancel, timeout, and memory limit) during traversal and returns `nil, "json_encode: PluginExecutionStopped"` if stopped mid-encode. |

These bridges let plugins parse and emit structured data without hand-rolling a
parser or shelling out to `jq`. `json_decode` reuses Zay's `std.json` parser;
`json_encode` traverses the Lua value and infers array vs object from key shape.

---

## Platform support matrix

Windows runtime support is in progress (tracked in upstream issues); the matrix
below reflects the current state of the bridge.

| Bridge | POSIX | Windows |
|--------|-------|---------|
| `zay.run_bash` | bash | git-bash candidates (`bash.exe` next to git, then `bash` on PATH); if none is found → `"FileNotFound"` |
| `zay.run_shell` | bash | `pwsh.exe`, falling back to `powershell.exe`; stdin is delivered via `$input`; if neither is found → `"pwsh executable not found in PATH; ensure PowerShell is installed"` |
| `zay.shell_quote` | `"posix"` and `"native"` behave identically | `"posix"` for `run_bash` (git-bash is POSIX); `"native"` applies the PowerShell `''` rule for `run_shell` |
| Path confinement (`opts.cwd`, path bridges) | cwd-confinement + symlink realpath re-check | cwd-confinement (lexical verdict; the realpath re-check is POSIX-only) |
| Shell safety gate | local matcher always armed; remote classifier when configured | same, and pwsh destructive patterns (`Remove-Item -Recurse -Force …`) are covered by the local matcher too |

Note for command authors: flags like `-init /dev/null` must be spelled with
`NUL` on Windows (`-init NUL`) - `/dev/null` does not exist there.

---

## Testing plugins

See `docs/plugins/README.md` for the `test.lua` convention and
`zig build test-plugin`. When writing Zig-side tests for bridge behavior,
platform-specific paths are gated with `if (os.is_windows) return error.SkipZigTest;`
(the established convention in `src/lua/plugin_api.zig`); Lua-side `test.lua`
files should stick to portable constructs (no real process spawns) so the
same suite runs on every platform.
