# Building Zay from source

This guide is for compiling Zay locally. For normal use, prefer a release
binary or one of the installers in the root README.

## Requirements

- Zig 0.16.0
- Git 2.20 or newer
- Network access for the first dependency fetch

## Clone, fetch, build, and install

```bash
git clone https://github.com/ozgurulukir/zay.git
cd zay
zig build --fetch
zig build
zig build test
zig build install -Doptimize=ReleaseFast --prefix "$HOME/.local"
```

The pinned libvaxis revision includes the upstream fixes for the Windows input
loop, bracketed paste handling, and FocusHandler recovery. No local vaxis patch
application step is required.

On Windows PowerShell:

```powershell
git clone https://github.com/ozgurulukir/zay.git
Set-Location zay
zig build --fetch
zig build
zig build test
zig build install -Doptimize=ReleaseFast --prefix "$HOME/.local"
```

## Troubleshooting

If dependency fetching fails, resolve the network or Git error and rerun
`zig build --fetch`. The dependency is fetched into Zig's package cache; it
does not need to be modified in the Zay checkout.

Zay's x86_64 Debug artifacts use LLVM explicitly to avoid a Zig 0.16.0
compiler SIGSEGV in the default backend. The failure also reproduces with
the vendored C sources removed; changing SQLite or Lua is unnecessary.
Debug safety checks and the C trap sanitizer remain enabled. Other targets
and optimization modes retain Zig's default backend selection.

## Verifying

Run after code changes:

- `zig fmt` on the changed Zig files
- `zig build test`
- `python3 scripts/check_boundaries.py` - enforces `INV-LEAF-1` (`lib/` never imports `src/`), `INV-WIDGET-1` (widgets never import the `src/tui.zig` umbrella), and decision-module purity. Pure Python; no Zig toolchain needed.
- `zig build test-plugin` - runs the example Lua plugins' `test.lua` suites. Its exit code is the gate: must be 0. `test_runner.run()` is idempotent; `test_runner.zig` logs at `warn` (not `err`) so the intentional syntax-error test doesn't fail the build. New `test.lua` files under `plugins/packages/*/` are discovered automatically at configure time, and a plugin directory with **no** `test.lua` fails configure: add the test, or add the directory to `plugin_test_exemptions` in `build.zig` so the exception is reviewable. The Zig runner auto-runs `return test_runner.run()` after loading each file and **fails on 0 tests** - a test file with no `it` blocks is a failure.
- After TUI changes that touch mode transitions, focus routing, overlay open/close, or the input draw path: `zig build` then `python3 tools/pty-smoke/pty_smoke.py` - it drives the real binary under a pty and asserts, among other checks, that typed input still echoes after leaving the command menu, transcript search, and help - vxfw focus calls are no-ops under `zig build test`, so this is the only gate for the dead-typed-input crash class. On Windows run it as `uv run --with pywinpty python tools/pty-smoke/pty_smoke.py` (ConPTY via pywinpty); on POSIX plain `python3` suffices (a standard-library pty). The script picks `zig-out/bin/zay.exe` on Windows and `zig-out/bin/zay` on POSIX; pass another exe as argv[1]. Takes ~2-3 minutes (boot can legitimately take ~25s).

CI (`.github/workflows/ci.yml`) enforces this gate on every push and pull request: `zig build test`, `zig build test-plugin`, `zig fmt --check` (project sources; vendored code is excluded so it stays byte-identical to upstream), the control-byte check on tracked text files, the doc-link check (`scripts/check_doc_links.py`) with its self-tests (`scripts/test_check_doc_links.py`), and the module-boundary/purity check (`scripts/check_boundaries.py`) with its self-tests. A separate `windows-gates` job runs the Windows-gated containment test suites (`zig build test -Dtest-filter=pwsh`, `zig build test -Dtest-filter="refresh snapshot"`, and `zig build test -Dtest-filter=sanitizePath`), executes `scripts/verify_plugin_quality.ps1` under PowerShell, and runs the built `zay.exe --version`, so Windows-only suites and scripts are proven on a Windows runner rather than reviewed statically.

### Test runner quirks (read before debugging a failure)

The authoritative signal for a test run is `zig build test`'s **exit code**, not its printed output:

- **Windows test-server hang.** Zig 0.16's Windows `--listen=-` test-server transport can wait forever after a test process exits. `build.zig::addTestRun` runs test executables directly on Windows and checks their exit codes; non-Windows builds retain `b.addRunArtifact`.
- **Build-server false failures on non-Windows.** On hosts that still use Zig's build-server test runner, `zig build test` may print a `failed command: ... zig test ...` line despite passing tests. The process exit code is authoritative; if `EXIT=0`, the run passed. Filter it out when needed: `zig build test 2>&1 | grep -v '^failed command'`.
- **Test output is on stderr.** Both the `zig build test` step and the standalone `test` binary write their results to STDERR, so `2>/dev/null` hides everything and `2>&1 >/dev/null` reveals it. The standalone binary is authoritative when you need a real count: `ls -t .zig-cache/o/*/test | head -1 | xargs -I{} sh -c '{} 2>&1 >/dev/null | tail -3'` (expect `All N tests passed.`).
- **Stale cache with `-Dtest-filter`.** The `addTest` cache key does not distinguish `-Dtest-filter` filters, and `ls -t .zig-cache/o/*/test` can surface an older binary. After changing filters or code, trust `zig build test`'s exit code or the freshly built standalone binary - never a cached artifact's count.
- **Silent test discovery.** The test root is `src/root.zig`, which ends with `std.testing.refAllDecls(@This())` - only `test` blocks in files reachable through its `pub const` imports are compiled. A new file that nothing imports compiles fine but its tests **silently never run**. Wire the file into the module graph - add a `pub const` in `root.zig`, or import it from a module already in the graph - to make its tests appear. A guard test in `root.zig` ("every file with test blocks under src/ is reachable from a test root") walks `src/`, computes the transitive import closure of both test roots (`src/root.zig`, `src/main.zig`), and fails the suite naming any test-bearing file outside it, so the gap can no longer be silent.
- **A lazy `pub const tests = @import("tui/tests.zig")` on `tui.zig` is NOT enough.** `refAllDecls` only takes the address of the *referencing* module's own decls; nothing takes the address of `tui.tests`, so `tests.zig` is never analyzed and its test blocks silently vanish. The TUI tests are wired with `_ = @import("tui/tests.zig")` **inside `root.zig`'s `test` block** - reference the moved file's address directly, don't re-export it lazily. Verify any moved test file by strings-scanning the fresh binary for its test names, not by the suite exit code.
- **`ai.scripted_client.Client` is the socket-free `LanguageModel` test seam (2026-09-18, `src/ai/scripted_client.zig`).** It replays a bounded script of `Step`s (`.text`, `.tool_calls`, `.truncated_tool_calls` count, `.fail`) through the same three-method contract, selected via the `LanguageModel` tag `.{ .scripted = &client }`. It enables full begin→`runAgentTurn`→converge agent-level and TUI tests with no sockets - the portable complement to the SkipZigTest-gated truncation suites, which keep owning SSE/wire-shape coverage. Steps are owned by the client until `deinit`; every returned `Turn` follows the normal `Turn.deinit`/`takeAssistantMessage` contract. Regression tests: `"run completes a scripted text turn and streams deltas through the observer"`, `"run retries once when the provider truncates tool-call arguments (scripted, socket-free)"` (agent.zig).
- **Test-fixture lifetime pitfalls:**
  - A helper that dupes its inputs leaks the temp: `appendViolation` dupes `got`/`expected`, so a caller passing `valueShortRepr(...)` / `toOwnedSlice(...)` results must `defer gpa.free` those temps, or DebugAllocator reports a leak at teardown.
  - A `&.{…}` compound literal with runtime elements lives on the **current frame's stack**. If later teardown dereferences the schema after the helper returned, the free hits garbage. Test fixtures that outlive the helper must `gpa.alloc` the backing array; empty `&.{}` literals are fine because they live in read-only memory.
  - **`FailingAllocator` with an explicit `fail_index` beats `checkAllAllocationFailures` for OOM tests.** `checkAllAllocationFailures` requires the test fn to take the allocator as its first arg and fails when the *input construction* also allocates with the failing allocator. When building inputs with the real allocator and failing only inside the code-under-test, use `FailingAllocator` and set `fail_index` directly, then assert the expected error path and that no partial copies leak.
  - **`test_helpers.LockedAllocator` for tests that run a real worker thread** (`src/tui/test_helpers.zig`). The raw testing allocator is not thread-safe, and scripted-turn tests run `runAgentTurn` on a worker thread while the UI thread allocates; the facade wraps a child allocator in `std.Io.Mutex` via `lockUncancelable` (never `std.atomic.Mutex` - spinlock; see [Concurrency and event ownership](patterns/tui-lanes-and-worktrees.md#concurrency-and-event-ownership); there is no `ThreadSafeAllocator` in Zig 0.16). Both sides - UI thread AND the spawned worker - must share the ONE facade; two facades serialize on separate mutexes and still race.

- **Windows socket-test gates.** Real-socket tests that rely on *abrupt truncation* (server closes mid-response / close-without-response / connection poke with no bytes) hang on Windows: the close does not surface as a client read error and the test client (no socket timeout in test configs) blocks forever. The retry / 429 / gzip-error-body socket suites DO run on Windows - only the truncation class is gated with `if (os.is_windows) return error.SkipZigTest;` (openai_compatible "stream-phase ReadFailed", responses_core head/stream-phase ReadFailed, agent "length-cut stream", codex watchdog poke). Gate new truncation-style socket tests the same way; keep raw-request/response suites unguarded.

- **Windows baseline failure set.** On Windows 11, known load flakes (pass in isolation, come and go between runs) include `session.test.initFromConfig ... external service offline` and the git-fixture `tui.lane_lifecycle` tests under suite load - the failure migrates between them (`S11: a cancelled spawned worker ...` with `TestUnexpectedError`, `S17: collectParkedLanes ...` with `GitCommandFailed`). The adjacent `modelsdev.vendored.failed err=FileNotFound` warn is unrelated noise: it prints in every suite run because the vendored `api.json` sits next to the *installed* binary, not the test binary. Run the suite cleanly (no concurrent builds - concurrency wedges the run and flips timing flakes) and re-run a failing test filtered before diagnosing. On this box the build runner itself can also die in the configure phase (`unable to read results of configure phase ... FileNotFound`, looks like AV interference with freshly-written `.zig-cache/tmp`); the freshly compiled `test.exe` under `.zig-cache/o/` (the ~33+ MB one, not a sub-suite binary) is authoritative - run it directly and read the `N passed; M skipped; K failed` stderr tail.

### Fuzzing external-byte parsers

The decoders that consume network, tool, config, manifest, and session bytes
have `std.testing.fuzz` targets under `tests/fuzz/`. Target metadata lives in
`tests/fuzz/targets.json`; seeds live in `tests/fuzz/corpus/<target>/`.

`zig build test` replays only the checked-in corpus (plus one empty input), so
the normal suite stays fast. Use the `fuzz` step for real exploration:

```bash
# Run one target for 200 iterations.
zig build fuzz -Dfuzz-target=stream_parser -Dfuzz-budget=200

# Run every target with the short default budget (1000 iterations).
zig build fuzz
```

The first run compiles every target in its own cache directory, so a full local
pass takes a few minutes even at a small budget. Target names are the `name`
fields in `tests/fuzz/targets.json`.

`zig build fuzz` delegates to `scripts/fuzz.py`, which invokes
`zig build test --fuzz=<budget> -Dtest-filter='fuzz: <target>'` once per target
with its own `.zig-cache/fuzz/<target>` cache directory (Zig's test cache key
does not include the filter, so sharing one would run the wrong target). It
builds in `ReleaseSafe`: Zig 0.16.0's Debug fuzz test runner does not compile
its error-reporting path, while `ReleaseSafe` keeps the safety checks that turn
a bad decode into a fuzz failure. A crashing input is stored under
`.zig-cache/fuzz/<target>/` (`f/crash` and `v/`, alongside corpus state in `f/`
and `h/`); copy the reproducer into `tests/fuzz/corpus/<target>/` so the
regular suite covers it from then on.

`.github/workflows/fuzz.yml` caches `.zig-cache/fuzz`, runs
`zig build fuzz -Dfuzz-nightly` nightly and on manual dispatch using each
target's `budget` from `tests/fuzz/targets.json`, and uploads only the
reproducer paths (`.zig-cache/fuzz/*/f/crash` and `.zig-cache/fuzz/*/v`) when a
run fails.
Fuzzing is unsupported on Windows (the Zig build runner's `--fuzz` mode is
POSIX-only); the corpus-only tests still run there via `zig build test`.

## Installed artifact verification

- **Stale `zig build install` artifact can silently ship old code.** `zig build install` copies the cached executable to the prefix; a stale `.zig-cache` artifact is copied verbatim, so the installed binary may keep running pre-fix code even after the source is changed - `zig build install` exits 0 and the file timestamp does not move. If a fix appears to have no effect on the installed binary, verify the binary actually contains it (`nm ~/.local/bin/zay | grep <symbol>`) and its mtime advanced; when in doubt, `rm -rf .zig-cache && rm -f <prefix>/bin/zay` then rebuild and install.

`vendor/fzy/` is the vendored MIT fuzzy matcher and is compiled directly into the binary by `build.zig`; no separate build step is required.
