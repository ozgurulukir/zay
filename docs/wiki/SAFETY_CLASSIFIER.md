# Shell command safety and classifier

Zay classifies shell commands (`bash` on Linux and macOS, `pwsh` on Windows)
and `skill` command-mode calls before execution. Classification is a
heuristic approval gate, not an operating-system sandbox. See the [README](../../README.md)
for project overview and installation, [Architecture](../ARCHITECTURE.md)
for broader structure, and [Plugin permissions and runtime](../plugins/permissions-and-runtime.md)
for plugin boundaries.

## How command classification works

```mermaid
flowchart TD
    A[Shell or skill command] --> B{External classifier configured?}
    B -->|No| C[Built-in pattern matcher]
    B -->|Yes| D[POST /classify]
    D -->|Request fails| C
    D -->|Verdict returned| E{safe or unsafe}
    C --> E
    E -->|safe| F[Run command]
    E -->|unsafe| G[Ask for interactive approval]
```

Zay uses the built-in matcher when no external URL is configured. With an
external URL, it uses that verdict; if the request fails, Zay falls back to
the built-in matcher. A verdict of `unsafe` asks the user to approve or
reject the command. A `safe` verdict runs without a prompt.

The built-in matcher recognizes selected patterns, including some
destructive disk operations (matched wherever `rm`/`dd` appear in command
position: standalone, after separators such as `&&`, inside command
substitution, backticks, or quotes, or backslash-escaped as `\rm`; the
PowerShell spelling covers `Remove-Item` and its aliases with either path
separator, and its drive-root targets include the drive-letter forms plus a
bare `/` or `\`, which resolves to the current drive's root, optionally
followed by no-op dot components (`C:\.`, `C:\..`)), critical
system-file redirects (matched wherever a `>` introduces one of the
dangerous targets, with or without whitespace, a quote, or the
force-clobber `|` between the redirect and the target), shell
fork-bomb forms - including the PowerShell `while ($true)` loop
spawning `Start-Job` or `Start-Process`, and the
`ForEach-Object -Parallel` + `Start-ThreadJob` construct - and privileged
package-management commands (Unix managers
and the Windows installers `winget`, `choco`, and `scoop`). It does not
parse arbitrary commands into a complete security policy and cannot detect
every dangerous action. A command not classified as unsafe may run without
an approval prompt.

The one exception to matching inside quotes is a **lone search command**:
`rg`, `grep`, `egrep` or `fgrep` on its own, whose arguments are text to
search for rather than code. `rg -e 'sudo'` searches for a word and cannot
run it, so its arguments are ignored by the rules - before this, searching
for `sudo`, `apt` or `:()` was blocked outright. The exception fails closed.
It applies only when all of the following hold; otherwise the command is
classified exactly like any other:

- it is a single simple command with no separator, redirect, substitution,
  environment prefix or path qualifier (`sudo rg`, `rg ...; apt install`
  and `rg ... > /etc/passwd` are not lone search commands);
- outside single quotes it contains only inert ASCII - no `$`, backticks,
  double quotes, braces, backslashes, `@`, or non-ASCII bytes (PowerShell
  reads several Unicode characters as quotes or newlines);
- every option before `--` is on a short allowlist of options that only
  choose what to read or how to print. Options that run programs or load
  further options are not on it: ripgrep's `--pre`, `--hostname-bin`,
  `--hyperlink-format` and `--config-path`, and grep variants' `--filter`,
  `--config` or `-Q`. An unknown option ends the exception for the whole
  command, whether or not it is quoted.

Parallel lanes use separate Git worktrees for branch and working-file
isolation. Worktrees do not restrict a process's permissions. The shell tool
validates its requested working directory against the project root, with
symlink resolution best-effort; contained Bash runs also strip `BASH_ENV`,
`ENV`, and `BASH_FUNC_*` from the child environment (even when passed in the
tool's `env` argument) and exit with status `70` if the workspace containment
guard fails its install-integrity probe. This does not sandbox filesystem
access after a process starts. Use an operating-system container or virtual
machine when untrusted code needs a stronger boundary.

## What is classified (and what is not)

- **Classified:** model-facing `bash`/`pwsh` tool calls and `skill`
  command-mode calls - all go through the executor's approval gate
  (`executor_safety.shouldRejectUnsafeShell`) before dispatch. Lua
  `zay.run_bash` / `zay.run_shell` (only exposed when `allow_os_execute = true`,
  along with `os.execute` which dispatches through `zay.run_shell`) classify
  and spawn through one fused bridge helper
  (`spawnClassifiedShell` in `src/lua/bridges/shell.zig`):
  `bash_safety.classify` → hard-block `unsafe` verdicts → spawn, with the
  raw backend spawn calls private to that helper so a new bridge entry
  point cannot reach execution without classification. Plugins
  cannot show the interactive approval prompt, so the block is a hard
  error (`UnsafeShellBlocked`) rather than a prompt.
- **Not classified - safe by construction:** the Lua git bridges
  (`zay.git_status` / `git_diff` / `git_log` / `git_branch` / `git_add` /
  `git_commit`). Each builds a fixed `git <subcommand>` invocation; plugin
  values reach it only through `quoteShellArg` or stdin, and injection has
  regression tests. Mutations are additionally gated by the manifest
  permission system. See [Plugin permissions and runtime](../plugins/permissions-and-runtime.md).
- **Not classified - classified by the caller:** `runContained` /
  `runContainedWithCancellation` (`src/tools/shell.zig`) never classify
  themselves. The executor gate is the sole classification point for
  contained execution: the runners require a `bash_safety.ClassifiedCommand`
  token minted by the gate (`executor_safety.mintClassified`), and the
  executor's contained path refuses a missing token at runtime
  (`error.UnclassifiedContainedRun`). The `skill` tool's command mode
  is gated the same way: the gate's mint travels through the tool context
  (`ToolContext.shell_gate_mint`, set per dispatch by the executor and
  cleared after), and an ungated caller is refused
  (`error.UnclassifiedSkillCommandRun`). Any new caller must route through
  the executor - minting by hand is the bypass the token exists to expose.
  This is stated in the function docs in `shell.zig` and `skill.zig`.

### External classifier failures and timing

If an external classifier request fails or its response cannot be used, Zay
falls back to the built-in matcher. That fallback is heuristic and does not
guarantee that the command will be stopped.

On POSIX, plain `http://` classifier URLs use a five-second receive deadline
for the response exchange. Connection setup and sending are outside that
deadline. Windows and `https://` URLs use the standard HTTP-client path
without this explicit five-second bound.

## Run the classifier service

The standalone service is in `tools/classifier/` and requires Python
dependencies managed with `uv`. Run the commands below from the repository
root.

```bash
# Start the zero-ML rules preset
uv run -m tools.classifier.server --model rules --port 8765

# Or request the ModernBERT ONNX preset
uv run -m tools.classifier.server --model modernbert --port 8765
```

The service loads its selected model in the background. If downloading
ModernBERT weights fails, the loader logs a warning and falls back to the
rules preset. Other initialization errors are reported by the service;
`/health` returns an error and `/classify` returns HTTP 500. Set
`ZAY_CLASSIFIER_REPO_ID` and `ZAY_CLASSIFIER_REVISION` to choose a model
repository and revision. The rules preset does not download weights.

To run it in Docker:

```bash
docker build -t zay-classifier -f tools/classifier/Dockerfile tools/classifier
docker run -d --network host --name zay-classifier zay-classifier
```

The container binds `127.0.0.1` because the service has no authentication
(#777). `--network host` makes that loopback address reachable from the host
on Linux. Publishing the port with `-p 0.0.0.0:8765:8765` would expose an
unauthenticated command-safety oracle; if you must expose it, override the
bind explicitly (`--host 0.0.0.0 --allow-unauthenticated`) and put an
authenticated proxy in front of it.

## Configure Zay

Set the endpoint with an environment variable:

```bash
export ZAY_BASH_CLASSIFIER_URL="http://127.0.0.1:8765/classify"
```

In PowerShell:

```powershell
$env:ZAY_BASH_CLASSIFIER_URL = "http://127.0.0.1:8765/classify"
```

Or add it to `~/.config/zay/config.json`:

```json
{
  "bashClassifierUrl": "http://127.0.0.1:8765/classify"
}
```

The same setting is available in the TUI under Settings → Advanced. See the
[configuration reference](../config/file-format-and-schema.md#supported-fields)
for its exact behavior.

## REST API for custom classifiers

Implement `POST /classify` with a JSON request containing the command and
working directory:

```json
{
  "command": "rm -rf /var/log/app.log",
  "cwd": "/home/user/project"
}
```

Return `label` as `safe` or `unsafe`. `score` and `latency_ms` are optional
numeric response fields:

```json
{
  "label": "unsafe",
  "score": 0.98,
  "latency_ms": 12.5
}
```

The service also provides `GET /health` with its loading status. Its
`/classify` endpoint returns an error while the selected model is loading or
if loading failed.

## Available service presets

| Preset | Behavior |
|---|---|
| `modernbert` | ONNX preset; weight-download failures fall back to `rules`. Other initialization errors are reported. |
| `rules` | Local regex and token heuristics; no model weights. |
| `llm-proxy` | Delegates classification to a configured remote LLM (`OPENAI_BASE_URL` normalized to `/chat/completions`, `OPENAI_API_KEY`; fails closed to `unsafe` on request or parse failure). |

For service implementation notes, see [`tools/classifier/README.md`](../../tools/classifier/README.md).
