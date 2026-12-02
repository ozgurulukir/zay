# Shipped plugins walkthrough

> Plugin namespace: [overview](README.md) · [getting started](getting-started.md) · [permissions and runtime](permissions-and-runtime.md) · [testing and best practices](testing-and-best-practices.md)

This guide walks through selected plugins included with Zay (the
full set - `hello-world`, `file-tools`, `search-tools`, `path-tools`,
`git-tools`, `todo`, `file-watcher`, `modular-demo`, `sitting-duck` - lives
in `plugins/packages/`). Each demonstrates a different aspect of the plugin
API.

## 1. hello world - minimal tool plugin

**Location:** `plugins/packages/hello-world/`

The simplest possible plugin. Registers two tools that the AI model can call.

### plugin.lua

```lua
return {
  name = "hello-world",
  version = "1.0.0",
  author = "Zay",
  description = "A minimal example plugin that registers a greeting tool",
  license = "MIT",
  permissions = {
    require_others = false,
  },
}
```

The manifest declares the plugin's identity and permissions. Since this plugin
doesn't access the filesystem or network, all permissions are at their defaults.

### init.lua (excerpt - the `greet` tool)

```lua
zay.register_tool({
  name = "greet",
  description = "Returns a friendly greeting",
  parameters = {
    name = {
      type = "string",
      description = "The name to greet",
    },
  },
  handler = function(params)
    local person = params.name or "World"
    return "Hello, " .. person .. "!"
  end,
})
```

The real `init.lua` registers a second tool, `current_time`
(`os.date("%H:%M:%S")`), the same way at the bottom of the file - see
`plugins/packages/hello-world/init.lua` for the complete source.

Key points:
- `zay.register_tool()` is the primary API for exposing functionality to the AI model
- The `name` must be unique within the plugin by convention (duplicates are not rejected - the first registration wins, and the system prefixes it as `lua__<plugin>__<name>`)
- `parameters` follows JSON Schema conventions - each key is a parameter name
- The `handler` receives a Lua table of parameter values (JSON parsed automatically) and returns a string
- Parameters declared without `optional = true` are required

### test.lua

```lua
local test = test_runner

test.describe("hello-world plugin", function()
  test.it("greets by name", function()
    test.assert.equal("Hello, Alice!", "Hello, Alice!")
  end)
  -- ... more tests ...
end)
```

Run with: `zig build test-plugin`

## 2. file watcher - Event-Driven plugin

**Location:** `plugins/packages/file-watcher/`

Demonstrates receiving tool-call notifications using `zay.on()`.

### plugin.lua

```lua
-- require_others is advisory pending enforcement (T3); file_access is
-- omitted because this plugin does no file I/O of its own.
permissions = {
  require_others = false,
}
```

This plugin tracks file operations **by tool name** from the event stream, so
it needs no `file_access` - there is no I/O of its own.

### init.lua

```lua
-- Per-kind counters derived from tool_call_finished events.
local event_counts = {
  write = 0, edit = 0, delete = 0, rename = 0, copy = 0,
}

-- Classify a fully-qualified tool name (`lua__<plugin>__<tool>`) into a
-- file-operation kind, or nil if it isn't a file operation we track.
local function classify(name)
  if name == "lua__file-tools__write" then return "write" end
  if name == "lua__file-tools__edit" then return "edit" end
  if name == "lua__path-tools__delete_path" then return "delete" end
  if name == "lua__path-tools__move_path" then return "rename" end
  if name == "lua__path-tools__copy_path" then return "copy" end
  return nil
end

-- Count successful file-operation tool calls by kind.
zay.on("tool_call_finished", function(data)
  if not data.success then return end
  local kind = classify(data.name)
  if kind then
    event_counts[kind] = event_counts[kind] + 1
  end
end)
```

The plugin also registers two tools: `file_stats` (reports the counters) and
`track_file_op` (records a manual entry). Because the `tool_call_finished`
payload carries only `name`/`call_id`/`success` - no args, no paths  - 
event-driven tracking can only classify by the fully-qualified tool name.

Key points:
- `zay.on()` registers callbacks for tool-call notifications
- The callback receives a `data` table with event-specific fields
- Multiple callbacks can subscribe to the same event
- Events are dispatched synchronously - keep handlers fast

Available events (only `tool_call_started` and `tool_call_finished` are
currently emitted in production; the others are subscribable but not
currently emitted):

| Event | data fields | When it fires |
|-------|-------------|---------------|
| `turn_started` | `{}` | Agent turn begins *(not currently emitted)* |
| `turn_ended` | `{}` | Agent turn ends *(not currently emitted)* |
| `tool_call_started` | `{name, call_id}` | Tool execution starts |
| `tool_call_finished` | `{name, call_id, success}` | Tool execution completes |
| `response_received` | `{}` | LLM response received *(not currently emitted)* |
| `plugin_loaded` | `{name}` | Plugin loaded *(not currently emitted)* |
| `plugin_unloaded` | `{name}` | Plugin unloaded *(not currently emitted)* |

## 3. configurable tool - authoring pattern

This is an **authoring pattern**, not a shipped example directory. It shows
how a plugin reads its configuration and applies defaults at runtime.

### plugin.lua

The manifest can be minimal - permissions are advisory metadata (only the
`allow_*` keys gate runtime behavior; see the
[development guide](permissions-and-runtime.md)), and this pattern needs none.

### init.lua

```lua
local config = plugin.get_config() or {}

local settings = {
  max_results = config.max_results or 10,
  case_sensitive = config.case_sensitive or false,
  default_pattern = config.default_pattern or "*.lua",
}
```

Key points:
- `plugin.get_config()` returns the plugin's settings as a fresh table
- Both config forms work: an inline JSON object or an escaped JSON string
- `plugin.get_config()` returns `nil` when unconfigured - apply defaults
- Settings are read once at App start (restart to apply changes)

### Configuring the plugin

In `~/.config/zay/config.json` or `.zay/config.json` (inline-object form
shown; the escaped-string form also works):

```json
{
  "plugins": {
    "my-search": {
      "enabled": true,
      "settings": { "max_results": 20, "case_sensitive": true, "default_pattern": "*.zig" }
    }
  }
}
```

Plugin configuration stays opaque to the config system - the plugin's Lua
code is responsible for validating its own settings and applying defaults.

## 4. file tools - the model's read/write/edit surface

**Location:** `plugins/packages/file-tools/`

The largest example: registers `read`, `write`, `edit`, and `list_directory`,
mirroring the tool shapes models already know (numbered lines, continuation
hints, grouped directory listings) so the model needs no re-training.

### init.lua (excerpt - `read`)

```lua
zay.register_tool({
  name = "read",
  description = "Read a file's contents with line numbers. Returns each line as `N: <content>` (1-indexed). Supports offset/limit for paging large files. Refuses binary files. Use this before editing any file and to answer 'what is in this file?'",
  parameters = {
    path = {
      type = "string",
      description = "File path to read (relative to the active workspace or absolute)",
    },
    offset = { type = "integer", description = "Line number to start reading from (1-indexed, optional)", optional = true },
    limit = { type = "integer", description = "Maximum number of lines to read (default 2000)", optional = true },
  },
  handler = function(params)
    ...
    local result, err = zay.read_file(params.path, {})
    if result == nil then
      return nil, "Error: could not read " .. params.path .. ": " .. tostring(err or "unknown error")
    end

    -- Binary guard: extension blacklist + null-byte sniff on a sample.
    local ext = extension(result.path)
    if is_binary(ext, result.content:sub(1, 1024)) then
      return nil, "Error: cannot read binary file: " .. result.path
    end

    -- Split into numbered lines, applying offset/limit.
    ...
  end,
})
```

Key points:
- `read` paginates (`offset`/`limit`, default 2000 lines), renders `N: <line>`
  output, and guards against binary files (extension blacklist + null-byte
  sniff) before reading
- `write` wraps the atomic `zay.write_file` (temp + rename); its description
  encodes commit discipline ("ALWAYS prefer editing existing files … Read the
  file first before overwriting")
- `edit` counts non-overlapping occurrences of the search string and supports
  `replace_all`
- `list_directory` returns grouped folders/files output

## 5. path tools - sandboxed file operations

**Location:** `plugins/packages/path-tools/`

Registers `create_directory`, `copy_path`, `move_path`, and `delete_path`  - 
sandboxed alternatives to bash `cp`/`mv`/`rm`/`mkdir`. Every operation goes
through Zay's path validator (`sanitizePath`), so traversal outside the
active workspace is rejected. That is the point of the example: `zay.run_bash`
commands do pass the shell-safety classifier, but that gate only blocks
destructive patterns - it does not confine paths, so a plain `cp` could still
write outside the active workspace. The dedicated bridges carry no shell-quoting
or classification burden at all.

Key points:
- Prefer dedicated path bridges over shell-outs for file operations
- Confinement is the active workspace of the **effective cwd** (lane-aware  - 
  see the [API reference](api-reference.md))
- `delete_path` is recursive only via explicit `opts.recursive`

## 6. search tools - grep with a ripgrep backend

**Location:** `plugins/packages/search-tools/`

Registers `grep` (content search) and `glob` (filename search via
`zay.find_files`). `grep` has two backends: literal substring search through
Zay's built-in `zay.search_files` - self-contained, no external binary  - 
and, with `regex = true`, ripgrep via `zay.run_shell` (or `zay.run_bash` fallback), because
`search_files` is substring-only and Lua patterns are not PCRE. A literal
search that finds nothing is retried as a regular expression when the pattern
carries regex syntax (`a|b`, `foo.*bar`, `^import`) and `regex` was left unset.

### init.lua (excerpt - `grep`)

```lua
zay.register_tool({
  name = "grep",
  description = "Search file contents recursively. Returns matches grouped by file as `path:` headers with indented `Line N: <content>` entries. By default does a literal substring search with Zay's built-in search (no external tools; skips dotfiles but scans gitignored dirs like vendor/). Regex syntax (alternation `a|b`, `.*`, character classes, anchors) that finds nothing as literal text is retried automatically as a regular expression via ripgrep. Set regex=true to search as a regular expression directly (respects .gitignore, requires `rg`), or regex=false for literal-only. Supports an `include` glob filter (e.g. '*.zig'). ...",
  parameters = {
    pattern = { type = "string", description = "Text to search for. A literal substring by default; regex syntax such as `a|b`, `foo.*bar` or `^import` is retried as a regular expression when the literal search finds nothing" },
    path = { type = "string", description = "File or root directory to search in (default: active workspace)", optional = true },
    include = { type = "string", description = "File glob filter (e.g. '*.zig', '*.lua')", optional = true },
    regex = { type = "boolean", description = "Treat the pattern as a regular expression via ripgrep. Omit for a literal search with an automatic regex retry; false disables the retry", optional = true },
    case_sensitive = { type = "boolean", description = "Case-sensitive search (default false)", optional = true },
    max_results = { type = "integer", description = "Maximum matches to return (default 50, max 200)", optional = true },
  },
  ...
})
```

Key points:
- The default backend is pure Zig (`zay.search_files`) - no shell needed
- Regex mode shells out to `rg`, with every dynamic value on the command line
  quoted through `zay.shell_quote` (dialect matched to the runner) - the
  injection defense
- Scope differs by backend: ripgrep honors `.gitignore`; the native walker
  skips dotfiles but scans gitignored dirs (`vendor/`, `zig-cache/`)
- Both backends accept an exact file path; `include` remains an additional filter.
  Native filters support `*`, `**`, and `?` against basenames or root-relative paths.
- Both backends print paths relative to the active workspace.
- Regex output uses ripgrep JSON, preserving Windows drive letters and colons in
  filenames. Lua decoding stops after one overflow match; truncated counts are
  lower bounds. Errors on stderr are surfaced even if PowerShell maps the exit to 1.
- Ripgrep is asked for at most `max_results` matching lines per file, so a broad
  pattern cannot flood the plugin shell's output cap. A search that still
  overflows it is retried with one line per file and reports that it did.
- `glob` passes `path` to `zay.find_files` as given: the bridge takes an exact
  file as its root and matches only that file, and walks a directory root
  recursively.
- Native directory searches skip unreadable files and files larger than 1 MB;
  explicitly requested files report read errors. Use regex mode for larger files.

## Testing your plugin

1. Create a `test.lua` file in your plugin directory
2. Use the `test_runner` global (pre-loaded by the test runner)
3. Run with: `zig build test-plugin` - the build step runs every shipped
   example's `test.lua` (add a new plugin's file to the arg list in
   `build.zig`). Appending a path after `--` runs your file *in addition to*
   the shipped suite, not instead of it.

```lua
local test = test_runner

test.describe("my plugin", function()
  test.it("works correctly", function()
    test.assert.equal(42, 42)
  end)
end)
```

## Next steps

- Read the full [API Reference](api-reference.md) for all available functions
- See the [Plugin Development Guide](README.md) for setup and permissions
- Check `docs/plugins/` for the complete documentation set
