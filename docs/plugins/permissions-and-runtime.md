## Plugin discovery

Zay discovers plugins from these directories:

| Directory | Scope |
|-----------|-------|
| `~/.config/zay/plugins/` | Global - available in all projects (on Windows, `%APPDATA%\zay\plugins` is probed first, falling back to `.config\zay\plugins`) |
| `plugins/` | Project-local plugins; `plugins/packages/` contains distribution/catalog packages |
| `.zay/plugins/` | Project-local plugins - read as a fallback for existing projects |

Each subdirectory containing a `plugin.lua` file is treated as a plugin.

## Plugin store

Open `/plugins` in the TUI. The Store tab always includes the Zay GitHub
catalog; when running from a Zay checkout it uses `plugins/store.json`, and
otherwise it fetches the same catalog from the repository. Plugin packages and
their catalog live together under `plugins/`. Press `a`, enter another HTTPS
catalog URL (plain `http://` is permitted only for loopback hosts: `localhost`,
`127.0.0.1`, `::1`, `[::1]`), and press Enter to save it and refresh the catalog list. Select a
plugin and press Enter to stage it into the user's global plugin directory.
Use Tab to move among Installed, Store, and Sources. Sources shows custom
catalog status, including stale cached entries and fetch errors. Press Space
to disable or re-enable a source, `x` to remove it, and `r` to retry catalog
refresh.
Store URLs are persisted globally in `plugin-stores.json` under Zay's platform
config directory; installing from a checkout does not make the checkout dirty.
In the Installed tab, press Space to enable or disable a plugin for the current
project; restart Zay to apply the change. Press `x` to remove a disabled global
installation after restarting to unload it, and confirm with `y`. Project
plugins are not deleted by the Store removal action.

Source identity rules: store catalog URLs are compared exactly, so a
trailing slash or different letter case registers as a distinct source;
local catalog paths treat `/` and `\` as equivalent separators, and local
catalogs may use either separator in relative package paths. Remote store and
file URLs must use `https://` (plain `http://` is permitted only for loopback
hosts, and empty hosts are rejected). A source is
registered at most once - duplicates cannot accumulate in the catalog
bundle or the Store UI - and removing a source with `x` purges every
registration of it.

Remote catalogs use explicit file URLs and must include `plugin.lua` and
`init.lua` for each plugin. Every `files` entry must also carry both a
`sha256` digest and an exact `size` - a catalog entry omitting either fails
catalog parse. Catalogs and files have bounded sizes, relative
package paths, and safe plugin IDs; installs are published only after all
files are validated. Restart Zay to activate a newly installed plugin.
Same-project sessions reuse the loaded plugin set. A guarded cross-project
resume rediscovers project plugins only when no lane turn is active.

### Plugin prompts

A directory containing `plugin.lua` may provide `prompt.md` instructions.
These use the manifest name for enablement and are included only for the
active physical copy loaded by the runtime. Symlinked `prompt.md` files are
rejected. Disabled, invalid, failed-init,
and shadowed copies do not contribute tool instructions. A directory with
`prompt.md` and no manifest is intentionally supported as standalone prompt
content. Same-project lanes clone the assembled prompt inputs; plugin
changes take effect at restart or the guarded project-switch boundary.

## Plugin API - `zay` bridge functions

### Filesystem

| Function | Parameters | Returns | Description |
|----------|-----------|---------|-------------|
| `zay.read_file(path, opts?)` | `path`, `opts.start_line`, `opts.end_line`, `opts.max_size` | `{path, content, size, lines, total_lines, truncated, full_size, language, mime_type}` | Read file with metadata (`truncated` is `true` only when the read cap clipped the file; `total_lines` counts the whole read body) |
| `zay.write_file(path, content)` | `path`, `content` | `true` or `nil` | Atomic file write |
| `zay.edit_file(path, old, new)` | `path`, `old_string`, `new_string` | `true` or `nil` | Find-and-replace (first occurrence) |
| `zay.search_files(root, pattern, opts?)` | `root`, `pattern`, `opts.file_pattern`, `opts.case_sensitive`, `opts.max_results` | `{query, total_matches, results, truncated}` | Recursive content grep (substring) |
| `zay.find_files(root, pattern, opts?)` | `root`, `pattern` (glob), `opts.max_results` | `{root, total_matches, truncated, results}` | Recursive filename glob match |
| `zay.list_dir(path)` | `path` | `{path, files, directories, total_items}` | Directory listing (single level). `files`/`directories` are **arrays of plain name strings**, not tables |
| `zay.file_info(path)` | `path` | `{size, type, extension, language, mime_type}` | File metadata |
| `zay.mkdir(path)` | `path` | `true` or `nil` | Create directory (recursive, with parents) |
| `zay.copy_path(src, dst)` | `source_path`, `destination_path` | `true` or `nil` | Copy a single file |
| `zay.move_path(src, dst)` | `source_path`, `destination_path` | `true` or `nil` | Move/rename a file or directory *(requires `allow_os_remove`)* |
| `zay.delete_path(path, opts?)` | `path`, `opts.recursive` | `true` or `nil` | Delete file or directory (recursive opt-in) *(requires `allow_os_remove`)* |

Result rows: `search_files` → `{file, line, content}` (content truncated to 200 bytes per line); `find_files` → `{path, name}`. On a mid-walk failure the bridge returns partial data with an `error` string field plus the usual `total_matches`/`truncated` fields - check `result.error` before trusting `results`.

All filesystem functions validate paths through `sanitizePath`: relative paths
resolve against the active workspace/effective cwd and are **rejected if they
escape it**. This
makes the dedicated path ops (`mkdir`/`copy_path`/`move_path`/`delete_path`)
safer and more precise than shell-outs: `zay.run_bash` commands pass through
the shell safety classifier (destructive forms are hard-blocked with
`UnsafeShellBlocked` - see the API reference), but the dedicated tools carry
no shell-quoting or classification burden at all. Prefer them for file
operations.

`zay.find_files` supports glob patterns: `**` (spans directories), `*`
(within a segment), `?` (single char). Example: `find_files(".", "**/*.zig")`
matches every `.zig` file at any depth. gitignore is NOT honored.

### Shell & environment

| Function | Parameters | Returns | Description |
|----------|-----------|---------|-------------|
| `zay.run_bash(cmd, opts?)` | `cmd`, `opts.cwd`, `opts.timeout`, `opts.stdin` | `{stdout, stderr, code}` | Bash command execution, gated by the shell safety classifier *(requires `allow_os_execute`)* |
| `zay.run_shell(cmd, opts?)` | `cmd`, `opts.cwd`, `opts.timeout`, `opts.stdin` | `{stdout, stderr, code}` | Platform-native shell (pwsh on Windows, bash on POSIX), same gate *(requires `allow_os_execute`)* |
| `zay.shell_quote(s, dialect?)` | `s`, `dialect` (`"posix"` default, `"native"`) | `string` or `nil, err` | Quote one argument for a shell command line - use it for every interpolated value |
| `zay.get_env(name)` | `name` | `string` or `nil, err` | Environment variable. Without the `allow_env` permission only a harmless allowlist (`PATH`, `HOME`, `LANG`, `LC_ALL`, `TERM`, `TMPDIR`, `SHELL`, `USER`, `TZ`) is readable; other names return `nil` plus a denial message |
| `zay.get_cwd()` | - | `string` | Current working directory |
| `zay.get_project_root()` | - | `string` | Git repo root or cwd |

### Git

| Function | Parameters | Returns | Description |
|----------|-----------|---------|-------------|
| `zay.git_status()` | - | `string` | Git status (porcelain) |
| `zay.git_diff(path?)` | `path` (optional) | `string` | Git diff |
| `zay.git_log(n)` | `n` (default 10) | `string` | Recent commits |
| `zay.git_branch()` | - | `string` | Current branch name |
| `zay.git_add(files)` | one path `string` or array of paths | `{success, output}` | Stage files for commit *(requires `allow_os_execute`; `nil` otherwise)* |
| `zay.git_commit(msg, opts?)` | `msg`, `opts.files`, `opts.staged_only` | `{success, output}` | Create commit *(requires `allow_os_execute`; `nil` otherwise)*; with neither option it runs `git add -A` first (see the API reference) |

Unlike `zay.run_bash`, the git bridges do **not** go through the shell safety
classifier - they don't prompt. They are safe by construction instead: each
bridge builds a fixed `git <subcommand>` invocation, plugin-supplied values
reach the command line only through `zay.shell_quote`-style quoting
(`quoteShellArg`) or over stdin (the commit message never touches the shell),
and command injection has regression tests. The read-only bridges
(`git_status`, `git_diff`, `git_log`, `git_branch`) are always available;
the mutating bridges (`git_add`, `git_commit`) are gated behind
`allow_os_execute` because they change the index/history and run the
repository's hooks.

Rule for future bridges: a new git bridge must either keep this fixed-verb
shape (fixed subcommand, quoted args or stdin for every plugin value) or
route through the classified path (`runShellWithBackend`). Do not add a
bridge that interpolates plugin values into a free-form command line. See
[Shell Command Safety and Classifier](../wiki/SAFETY_CLASSIFIER.md) for the
full classified/not-classified surface.

### Plugin system

| Function | Parameters | Returns | Description |
|----------|-----------|---------|-------------|
| `zay.register_tool(spec)` | `spec.name`, `spec.description`, `spec.parameters`, `spec.handler` | `true` or `nil, err` | Register a tool (rejects duplicate names and post-init calls) |
| `zay.on(event, callback)` | `event`, `callback` | `true` | Register a callback; only tool-call events currently fire |
| `zay.require(mod_path)` | module path relative to the plugin dir | module table | Load another Lua module from the plugin directory (cached; circular requires safe) |
| `zay.think(prompt)` | `prompt` | _(stub)_ | Recursive LLM call (not yet implemented) |

### JSON

| Function | Parameters | Returns | Description |
|----------|-----------|---------|-------------|
| `zay.json_decode(str)` | JSON `string` | Lua value (table/string/number/boolean/nil) or `nil, err` | Parse JSON into a native Lua value. Objects → tables, arrays → 1-indexed tables. |
| `zay.json_encode(value, opts?)` | any Lua value, `opts.pretty` (bool) | JSON `string` or `nil, err` | Serialize a Lua value to JSON. Tables with contiguous 1..N integer keys become arrays `[...]`; others become objects `{...}`. Empty tables serialize as `[]`. Set `opts.pretty = true` for indent_2 output (human-editable files). Functions/userdata/threads (no JSON form) emit `null`. Checkpoints the dispatch budget (cancel/timeout/memory) during traversal and returns `nil, "json_encode: PluginExecutionStopped"` if stopped. |

Use these instead of hand-rolling a JSON parser or shelling out to `jq`. They
round-trip cleanly: `json_decode(json_encode(t))` recovers `t` for data tables.
Note: Lua tables have no array/map distinction, so the encoder infers it from the
key shape - a table with non-integer or sparse keys serializes as an object.

### Events

`zay.on(event_name, callback)` registers a callback for an event. The callback
receives a `data` table whose shape depends on the event. Events are emitted by
the agent loop at tool-call boundaries and delivered to every active plugin.
Only `tool_call_started` and `tool_call_finished` are currently emitted in
production; the other five accepted event names do not currently fire.

| Event | `data` shape | When it fires |
|-------|--------------|---------------|
| `turn_started` | `{}` | A new agent turn starts *(not currently emitted)* |
| `turn_ended` | `{}` | An agent turn ends *(not currently emitted)* |
| `tool_call_started` | `{ name, call_id }` | A tool call begins |
| `tool_call_finished` | `{ name, call_id, success }` | A tool call completes |
| `response_received` | `{}` | A response was received from the LLM *(not currently emitted)* |
| `plugin_loaded` | `{ name }` | A plugin was loaded *(not currently emitted)* |
| `plugin_unloaded` | `{ name }` | A plugin was unloaded *(not currently emitted)* |

```lua
zay.on("tool_call_finished", function(data)
  if data.name == "lua__file-tools__write" and data.success then
    -- track that a file was written this turn
  end
end)
```

Each loaded plugin has one shared Lua state across lanes. Globals and event
subscriptions are shared, not lane-local. A per-instance execution mutex
serializes handlers, callbacks and state persistence; different plugins can
execute concurrently. Callbacks run synchronously on the calling worker at
tool boundaries, with that worker's cwd and classifier context. Within one
worker, started → handler → finished order is preserved; events from different
lanes have no total ordering guarantee. Event delivery checks host-owned
subscription bits before entering Lua. It has
a shared 1000 ms budget for waiting and callbacks across subscribed plugins.
Delivery is best-effort: a busy instance that exhausts the wait budget is
skipped and logged; events are not queued for later replay. A callback that
exhausts the execution budget stops the remaining callbacks.

Tool registration is initialization-only. Tool names, descriptions and schemas
are captured after `init.lua`; UI/provider reads use independent owned copies
without entering Lua or waiting for the execution mutex.

Tool calls wait at most 1000 ms for the instance mutex, then return
`PluginBusy`. Cancellation while waiting exits before touching Lua. Running
handlers retain the mutex through bridge I/O. Their sandbox budget starts
after the mutex is acquired. Cancellation and resource exhaustion remain
latched until the next host dispatch: `pcall`, `xpcall`, and coroutine resume
cannot swallow them. Ordinary Lua errors remain catchable. The instruction
hook also runs for `full_access` and timeout-only configurations; zero limits
disable those limits but retain cancellation checks.

Shell and git subprocesses use the remaining Lua deadline, and permitted
`os.execute` uses the bounded native shell bridge. Classifier network requests
have a cancelable watchdog covering connection, response headers, and body.
File reads reject non-regular files. These protections do not provide a hard
kill for uninterruptible kernel/filesystem I/O. Trusted `full_access` plugins
can also replace hooks or invoke arbitrary native code; a strict termination
guarantee would require process isolation.

Reload, unload and project repoint refuse with `InFlightTurn` while
turns or dispatches remain active. Owners must cancel and join workers before
teardown, including workers still interrupting.

### Plugin state persistence (reload)

State persistence across plugin reloads uses **global functions**, not a
`plugin.*` namespace. Define top-level `get_state()` and `set_state(state)`
functions in your `init.lua`. `PluginManager` calls them at reload time:

```lua
-- Return a string (JSON recommended) to be saved.
function get_state()
  return encode_state(my_state_table)
end

-- Receive the previously-saved string.
function set_state(state)
  my_state_table = decode_state(state)
end
```

This state is in-memory only and is lost on restart. For durable state, write
a file sidecar (`.zay/<plugin>/state.json` via `zay.write_file` +
`zay.json_encode`) - the pattern the `todo` example plugin uses.

### Plugin configuration

`plugin.get_config()` returns your plugin's `config.json` settings as a table
(or `nil` when unconfigured). `plugin` is a reserved global name. Settings are
read once at App start - set `"enabled": false` in config.json to skip loading
a plugin entirely; either way, restart Zay to apply config changes. See the
API reference for the full contract and `docs/config/README.md` for both settings
forms (escaped JSON string or inline object).

## Permissions

Plugins declare permissions in their manifest. Permissions are granted at load
time and cannot be changed at runtime. Only the three `allow_*` keys actually
gate runtime behavior; the first three are **advisory metadata** - declared
intent for readers and review - because the sandbox never exposes `io.*` or
sockets to any plugin regardless of what it declares.

| Permission | Description | Default | Enforced |
|------------|-------------|---------|----------|
| `file_access` | Declares the plugin reads/writes files (via `zay.*` bridges) | `false` | advisory only - `io.*` is never exposed |
| `network_access` | Declares the plugin needs network access | `false` | advisory only - no network API exists in the sandbox |
| `require_others` | Declares the plugin may `require()` modules | `true` | advisory only - `zay.require` is always scoped to the plugin's own directory |
| `allow_os_execute` | Allow `os.execute`, `zay.run_bash`, `zay.run_shell`, `zay.git_add`, and `zay.git_commit` (those fields are `nil` unless granted) | `false` | yes |
| `allow_os_remove` | Allow `os.remove`/`os.rename`, `zay.delete_path`, and `zay.move_path` (those fields are `nil` unless granted) | `false` | yes |
| `allow_env` | Allow `zay.get_env` to read arbitrary environment variables; without it only the harmless allowlist above is served | `false` | yes |

Embedded plugins (shipped with Zay) always get full access.
