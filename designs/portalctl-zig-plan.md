# Implementation plan: portalctl in Zig

Companion to [`designs/portalctl-zig.md`](portalctl-zig.md), which is the specification. That document says _what_ must
be true; this one says _in what order_ it gets built, what each step touches, and how each step proves itself before the
next begins.

Seventeen phases, `P0` through `P16`. Every phase ends with a green `zig build test`, a reviewable diff, and a commit.
No phase depends on work introduced later, so any phase can be the last one merged if the effort is interrupted.

---

## 0. Baseline, as verified in this tree

| Fact                   | Evidence                                                                        |
| ---------------------- | ------------------------------------------------------------------------------- |
| Branch and scope       | branch `zig`, no `*.go` files in the tree; `master` holds the Go reference      |
| Toolchain              | `zig version` → `0.17.1`, matching `build.zig.zon`'s `minimum_zig_version`      |
| `dap` pin              | `06f620d44af45e4482c3c40c71a2d7d4db000ab9`, vendored under `zig-pkg/`           |
| `dap` module name      | `b.dependency("dap", .{}).module("dap")`, per the package's own `build.zig`     |
| Fixtures               | all four `testdata/` files present, sha256 and sizes match design §19.3 exactly |
| `build.zig`            | a stub (`_ = b`); nothing builds today, so `P1` starts from zero                |
| `build.zig.zon` import | `@import("build.zig.zon")` inside `build.zig` works on 0.17.1 (verified)        |
| Build shape            | exe + `addOptions` + `addOptionPath` + `addTest` + `run` verified locally       |
| Markdown               | `.prettierrc`: `proseWrap: always`, `printWidth: 120`; prettier not installed   |

API facts the plan relies on, checked in the vendored `dap` and Zig 0.17.1 std:

- `CLI = dap.generate(dap.App{...}, def)`; `CLI.parse(arena, init, null, args, &diag)` accepts a `null` i18n builder;
  `CLI.deinit(&cli, arena)`; `CLI.command(cli)` yields `?CommandPayload`; command views live in `View._<field>`.
- `CLI.completion(arena, "portalctl", .zsh, &CLI.default_locale)` returns a handle with `text()`, `show(io)` and
  `install(io, environ)`.
- `std.process.Init` carries `arena: *std.heap.ArenaAllocator`, `io: std.Io`, `minimal.args`, `minimal.environ`.
- `std.process.Environ.getPosix(key)` for reads; a test can build `Environ` from `Environ.Map.createPosixBlock`.
- Process tests get `std.process.run(gpa, io, .{ .argv, .environ_map, .cwd })` → `{ term, stdout, stderr }`.
- `std.leb` provides unsigned LEB128 with the consumed-byte count repair needs (§7).
- `std.posix`/`std.c` have **no** `openpty`; the pty case in §19.4 needs a libc extern (see `D6`).

---

## 1. Phase index

| Phase | Outcome                                                         | Design §           | Files                                                         | Size |
| ----- | --------------------------------------------------------------- | ------------------ | ------------------------------------------------------------- | ---- |
| `P0`  | Baseline audit and repo hygiene                                 | §2, §19.3          | `.gitignore`                                                  | S    |
| `P1`  | `zig build`, `zig build run`, `zig build test` all work         | §2, §3, §19.5      | `build.zig`, `src/main.zig`                                   | M    |
| `P2`  | Byte-exact codec, pinned by hex vectors                         | §5, §6, §19.1      | `src/portallog.zig`                                           | M    |
| `P3`  | Cache root, portal directory, log path, lazy creation           | §4                 | `src/cache.zig`                                               | S    |
| `P4`  | Reader with repair, appender, compaction primitives             | §6, §7, §8, §19.2  | `src/portallog.zig`                                           | L    |
| `P5`  | Declaration, dispatch, one-line failures, exit codes, help rows | §10, §11, §12, §17 | `src/main.zig`, `src/portal_name.zig`, `src/process_test.zig` | L    |
| `P6`  | Current-directory resolution and the colour predicate           | §9, §13            | `src/cache.zig`, `src/color.zig`                              | S    |
| `P7`  | `here`                                                          | §12                | `src/command_here.zig`                                        | S    |
| `P8`  | `delete`                                                        | §12                | `src/command_delete.zig`                                      | S    |
| `P9`  | `show` with `joinClean`                                         | §12, §14           | `src/command_show.zig`                                        | M    |
| `P10` | `list` including padding, sorting and conditional colour        | §12, §13           | `src/command_list.zig`                                        | M    |
| `P11` | `prefix`, all three shapes                                      | §12, §15           | `src/command_prefix.zig`                                      | M    |
| `P12` | `log-compact`                                                   | §8, §12            | `src/command_log_compact.zig`                                 | S    |
| `P13` | `version`                                                       | §12, §18           | `src/command_version.zig`                                     | S    |
| `P14` | Committed Go fixtures reproduced byte for byte                  | §19.3              | `src/process_test.zig`                                        | M    |
| `P15` | `completion` for three shells, jumper files, rc blocks          | §12, §16, §17      | `src/jumper.zig`, `src/command_completion.zig`                | L    |
| `P16` | Full §19.4 process matrix, §20 deviation audit, docs            | §19.4, §20         | `src/process_test.zig`, `README.md`                           | M    |

Dependency graph; the three leaf commands after `P6` may proceed in any order or in parallel:

```text
P0 → P1 → P2 → P3 → P4 → P5 → P6 ─┬─→ P7 ─┐
                                  ├─→ P8 ─┤
                                  └─→ P9 ─┴─→ P10 → P11 → P12 → P13 → P14 → P15 → P16
```

---

## 2. Ground rules for every phase

1. **Green gate.** `zig fmt --check build.zig src` and `zig build test` must pass before the phase commit. `zig build`
   must also pass, since it is what a user runs.
2. **One commit per phase**, message describing the user-visible capability, not the file list.
3. **Unimplemented commands fail loudly.** Until its phase lands, a dispatch arm returns `error.NotImplemented`, which
   `main` renders as `portalctl: NotImplemented` with exit 1. This is interim scaffolding, removed by `P16`.
4. **Tests sit next to the code they cover.** Unit tests live in the `src/*.zig` file itself; process-level tests live
   in `src/process_test.zig`, reached only through a `test { _ = @import("process_test.zig"); }` block in `main.zig`, so
   the executable never links them (see `D2`).
5. **`testdata/` is immutable.** No phase rewrites, regenerates or reformats those four files. They are the interop
   proof, not build products.
6. **No source comments** beyond what the design's code excerpts already contain. The plan's rationale belongs here, in
   commit messages and in the design, not in the implementation.
7. **No process-global mutation in tests.** Environment and working directory are supplied through `environ_map` and
   `cwd`, never through `setenv` or `chdir`.
8. **Strings are constants.** Every fixed message of §4, §11, §12, §13 and §16 lives in one place per command and is
   compared as bytes by a test, so a typo cannot pass review.

---

## 3. Phases

### P0. Baseline audit and hygiene

**Goal.** Confirm the starting state matches the table in §0 and leave the repo ready to build.

**Work.**

1. Re-run the baseline checks: `zig version`, `sha256sum testdata/*`, `git status`, `rg --files -g '*.go'`.
2. Add `zig-out/` and `.zig-cache/` to `.gitignore`. `zig-pkg/` is already ignored; leave the Go-era entries alone.
3. Record the confirmed `dap` revision and Zig version in the commit message, so a later toolchain bump is traceable.

**Tests.** None; this phase changes no Zig source.

**Gate.** `git status` clean after the commit; all four fixture hashes match §19.3.

**Exit criteria.** `.gitignore` covers build output; no fixture, design or design-plan file is modified.

---

### P1. Build wiring and a skeleton executable

**Goal.** `zig build`, `zig build run --` and `zig build test` succeed, producing one executable named `portalctl`, with
`build_options.version` generated from `build.zig.zon` and the executable path available to the test binary.

**Design.** §2, §3, §19.5.

**Depends.** `P0`.

**Files.** `build.zig`, `src/main.zig` (skeleton only).

**Work.**

1. Read the version with `const zon = @import("build.zig.zon");` and expose it through `b.addOptions()` as `version`
   (`[]const u8`). Verified to work on 0.17.1; no `git describe`, no `b.option` override.
2. Create the executable module: `src/main.zig`, `target`/`optimize` from the standard options, import
   `b.dependency("dap", .{}).module("dap")` under the name `dap`. Attach the version options module under the name
   `build_options`. Add the executable with `.name = "portalctl"` and `b.installArtifact`.
3. Add a `run` step as `b.addRunArtifact(exe)` with `addPassthruArgs()`, so `zig build run -- list` forwards `list`.
4. Add the test step: a **separate** module rooted at `src/main.zig` (do not reuse `exe.root_module`, see `D3`), with
   the same `dap` import and its own options module carrying both `version` and
   `addOptionPath("portalctl_exe", exe.getEmittedBin())`. Add `testdata_dir` as `addOptionPath` in the same module for
   `P14`. `b.addTest` on that module, `b.addRunArtifact`, depend from the `test` step.
5. `src/main.zig` at this point: `pub fn main(init: std.process.Init) !void { _ = init; }` plus a test asserting
   `build_options.version` is non-empty. Nothing else.
6. Keep the options module per-module: the executable must not see `portalctl_exe`, because a non-test build would then
   depend on its own emitted binary.

**Tests.**

- the smoke test above;
- a `build wiring` assertion that `build_options.version` equals the `build.zig.zon` literal (`0.0.1`), catching a
  wiring regression before version formatting exists.

**Gate.**

```sh
zig fmt --check build.zig src
zig build
zig build run --
zig build test
```

**Exit criteria.** All four commands exit 0, `zig-out/bin/portalctl` exists, and the build emits no warnings.

---

### P2. The codec, against hex vectors

**Goal.** A hand-written codec for the two operations that is byte-identical to Go's, proven by the vectors in §5 and
the rejection cases of §19.1, with no filesystem involved.

**Design.** §5, §6 (encoding half), §19.1.

**Depends.** `P1`.

**Files.** `src/portallog.zig`.

**Work.**

1. Model the data:

   ```zig
   pub const Op = union(enum) {
       add: struct { name: []const u8, path: []const u8 },
       delete: struct { name: []const u8 },
   };
   ```

   with codes `1` and `2` as little-endian `u32`, matching §5's table.

2. `encodeRecord(allocator, op) ![]u8`: size the record first (length prefix + 4-byte code + each `uvarint(len)` +
   bytes), allocate once, then fill. This is the buffer sizing §6 promises, so an oversized string fails before any
   write.
3. `decodePayload(allocator, payload) !Op`: strict payload decoding, meaning exactly four code bytes, exactly the
   declared string lengths, no trailing bytes. Strings are copied into `allocator` so callers can drop the file buffer.
4. `decodeRecord(allocator, bytes) RecordError!struct { op: Op, consumed: usize }`: read the length prefix with
   `std.leb`, reject a declared length above `64 << 20` **before** allocating, and report bytes consumed so a
   non-minimal prefix (`0x80 0x00`) advances correctly.
5. Distinguish the two failure families the reader needs in `P4`: a malformed tail (`error.Malformed`) and a hard read
   failure (`error.OpenFailed`, added in `P4`). Keep `error.OutOfMemory` separate.

**Tests** (in-file, exactly the §19.1 list, one `test "..."` per bullet).

- `AddPortal("proj", "/home/u/p")` equals the 20-byte record hex of §5 (a 19-byte payload behind its length prefix), and
  `DeletePortal("proj")` equals the 11-byte record hex (a 10-byte payload);
- a UTF-8 name and path round-trip byte for byte;
- names of length 127 and 128, crossing the one-byte/two-byte uvarint boundary, both directions;
- empty name and empty path encode and decode, even though the commands reject empty names at the CLI layer;
- rejections: a 3-byte record, operation codes `0` and `3`, trailing bytes inside a record, a truncated string length, a
  string length larger than the remaining record, a truncated payload, a zero-length payload;
- acceptance: a non-minimal length prefix decodes and reports the true consumed size.

**Gate.** `zig build test`.

**Exit criteria.** The hex vectors of §5 are literal byte arrays in the test, not re-derived from the encoder.

---

### P3. Cache directory and log path

**Goal.** Resolve `$XDG_CACHE_HOME`/`$HOME` into `<root>/portalctl/portalctl.bin`, create the directory lazily with mode
`0755`, and fail with the one fixed sentence of §4 when nothing is usable.

**Design.** §4.

**Depends.** `P2` (for `error` vocabulary only, otherwise independent).

**Files.** `src/cache.zig`.

**Work.**

1. `pub const Cache = struct { dir: []const u8, log_path: []const u8 };` with both fields arena-allocated and absolute.
2. `pub fn resolve(arena, environ) ResolveError!Cache`: `$XDG_CACHE_HOME` when set **and absolute**
   (`std.fs.path.isAbsolute`), else `$HOME/.cache` when `$HOME` is non-empty; then join `portalctl` and `portalctl.bin`.
   When neither is usable return `error.CacheDirUnresolved`; the caller owns the sentence, per §11's division of labour.
   Use `environ.getPosix`, since only Linux needs to work (§4).
3. `pub fn ensure(io, cache) !void`: `std.Io.Dir.cwd().createDirPathOpen(io, cache.dir, .{ .mode = 0o755 })`,
   idempotent, never called by `version` or before parsing (§4's last paragraph).
4. No `realpath`, no `mkdir` of the log file, no touch on read paths.

**Tests** (in-file, all with a temp directory and a `std.process.Environ` built from an `Environ.Map`, per §2 rule 7).

- `XDG_CACHE_HOME` absolute → used verbatim;
- `XDG_CACHE_HOME` relative or empty → `$HOME/.cache` used, silently;
- both unset → `error.CacheDirUnresolved`;
- `resolve` creates nothing;
- `ensure` creates the directory with `0755`, is idempotent, and creates parents;
- the composed log path ends in `portalctl/portalctl.bin`.

**Gate.** `zig build test`.

**Exit criteria.** No environment read outside `resolve`; a test can run the whole module with a fabricated environment.

---

### P4. Reader, repair, appender, compaction primitives

**Goal.** Read the log with `last_good` repair, append single records with one `O_APPEND` write, and compact through a
temp file plus rename, all against real files in a temp directory, per §19.2.

**Design.** §6, §7, §8, §19.2.

**Depends.** `P2`, `P3`.

**Files.** `src/portallog.zig`.

**Work.**

1. `pub fn readAll(arena, io, cache, warn: ?*std.Io.Writer) ![]Op`:
   - open with `std.Io.Dir.cwd().openFile(io, cache.log_path, .{})`; `error.FileNotFound` yields an empty slice and
     creates nothing; **any other** open failure is returned, never repaired (§7);
   - loop: `decodeRecord`, advance by `consumed`, track `last_good`; on malformed data stop;
   - when stopped before EOF: truncate to `last_good` with `File.setLength(io, ...)`, write the single line of §7 to
     `warn`, and return what was read. A failing truncate becomes `error.TruncateOpLog` for the caller to render;
   - the `64 MiB` cap is enforced in `decodeRecord`, before allocation, as `P2` built it;
   - the warning text is formatted by the caller-supplied writer so tests can capture it (`D4`).
2. `pub fn append(io, arena, cache, op) !void`: `O_APPEND|O_CREATE|O_WRONLY`, mode `0644`, one `writeAll` of the whole
   record, `close`. No `fsync`, no locking, no read-modify-write.
3. `pub fn load(arena, io, cache, warn) !PortalSet` for the read-then-decide commands: applies records in order, later
   `add` overwriting an earlier one, `delete` removing; returns a map plus the `Op` list in file order.
4. `pub fn compact(arena, io, cache) !void`: read everything, sort surviving names ascending, write one `add` record per
   portal to `<dir>/.tmp`, close, `Dir.renameAbsolute(io, tmp, log_path)`; on any failure remove `.tmp` and leave the
   log untouched.

**Tests** (in-file, each using `std.testing.tmpDir` and an explicit `.tmp/…` cache).

- missing file → empty result, no warning, file still absent;
- empty file → empty result, no warning, no truncation;
- one good record plus a truncated tail → the good record, file truncated to the good offset, one warning;
- garbage as the first record → nothing, file size zero, one warning;
- unknown operation code in the middle → repaired to the record before it;
- declared length above `64 MiB` → repaired with no allocation (assert via a failing allocator or a size probe);
- non-minimal length prefix accepted and the next record still parses;
- a directory where the log should be → error, no truncation;
- a `0000`-mode file → error, no truncation (skip when running as root, where permissions do not apply);
- append round trip: `append` then `readAll` returns the same op;
- compaction writes `.tmp`, renames, leaves no `.tmp` behind, is idempotent on its own output;
- a failed rename (log path replaced by a non-empty directory) leaves the log's bytes untouched and removes `.tmp`.

**Gate.** `zig build test`.

**Exit criteria.** Every §19.2 bullet has a named test; no test touches the real user cache.

---

### P5. Declaration, dispatch, failure plumbing, exit codes

**Goal.** The command tree of §10 parses, dispatches, and honours every row of §12 that does not belong to a command:
help, no subcommand, usage failures. One `fail` helper, one exit-code decision point, one process-test harness.

**Design.** §10, §11, §12 (help rows), §17 (`PortalName`), §19.5 (harness).

**Depends.** `P4`.

**Files.** `src/main.zig`, `src/portal_name.zig`, `src/process_test.zig`.

**Work.**

1. `src/portal_name.zig`: `PortalName` backed by `[]const u8` with `decode`/`encode`/`deinit` per `dap`'s custom value
   contract. `decode` copies the token into the allocator; `encode` returns an owned spelling; `deinit` frees.
2. **Validation, not decode, carries the sentences of §17** (see `D1`): `decode` accepts the token's shape, and a
   `portalNameValidation(allocator, value) !?String` returns `portal name must not be empty` or
   `portal name must have only alphanumeric characters with optional _ and - signs in the middle`, applying Go's
   `^[a-zA-Z0-9]([a-zA-Z0-9_\-]*[a-zA-Z0-9])+$` verbatim. `dap` reports `diag.message` only for validation, so this is
   the only route to the specified text.
3. `src/main.zig`: the `def` literal of §10 verbatim (field names, help strings, defaults, `jumperValidation`), then
   `const CLI = dap.generate(dap.App{ .name = "portalctl", .help = "..." }, def);`.
4. Dispatch: `argv = try init.minimal.args.toSlice(init.arena.allocator())`; **before** `parse`, handle `argv.len == 1`
   by rendering `CLI.helpText(arena)` to stdout and exiting 1 (`D5`); otherwise
   `CLI.parse(arena, init, null, argv[1..], &diag)` with `defer CLI.deinit(&cli, arena)` and `defer diag.deinit(arena)`.
   Then `CLI.command(cli)` switches to the per-command `run`, each arm still `error.NotImplemented` at this phase.
5. `fail(arena, io, comptime fmt, args) error{Failed}`: format into the arena, write one `portalctl: `-prefixed line to
   stderr, return `error.Failed`. `failContext(arena, io, context, err)` renders `portalctl: <context>: <ErrorName>`
   from §11's fixed context list. `main` maps `error.Failed` to exit 1 without printing again, and any other escape gets
   `portalctl: <ErrorName>` plus exit 1.
6. `src/process_test.zig`: the harness. `runCase(arena, .{ .argv, .env = tinyEnvMap, .cwd })` calling
   `std.process.run(gpa, io, .{ .argv = exe ++ args, .environ_map = &map, .cwd = ... })`, returning
   `{ stdout, stderr, code }` with the `.exited` term decoded. `exe` comes from
   `@import("build_options").portalctl_exe`. A `tmpHome` helper builds `HOME`, `XDG_CACHE_HOME`, `XDG_DATA_HOME`,
   `XDG_CONFIG_HOME` inside a `std.testing.tmpDir`.

**Tests.**

- unit: `portalNameValidation` accepts `ab`, `a-b`, `a_b`, `a1`; rejects `a`, empty, `-ab`, `ab-`, `a b`, `a/b` with the
  exact §17 sentences;
- unit: `jumperValidation` accepts `pj`, `_x`, `p1`, a name with a non-ASCII second byte; rejects empty, `1x`, `x-y`
  with `jumper must be an identifier`;
- process: no arguments → help on stdout, empty stderr, exit 1;
- process: `-h` and `--help` → help on stdout, exit 0;
- process: `here` with no argument → dap's diagnostic on stderr, exit 1, stdout empty;
- process: `here ""` and `here a` → the §17 sentences on stderr, exit 1;
- process: `list --nope` → unknown-flag diagnostic, exit 1.

**Gate.** `zig build test`; `zig build run -- --help`.

**Exit criteria.** `error.NotImplemented` reaches the user for all seven pending commands; the harness can assert
stdout, stderr and exit status in one call.

---

### P6. Current directory and colour

**Goal.** The two small shared predicates both `here` and `list` need: the `$PWD`-preferring working directory, and
`useColor`.

**Design.** §9, §13.

**Depends.** `P5`.

**Files.** `src/cache.zig` (working directory, see `D7`), `src/color.zig`.

**Work.**

1. `pub fn currentDir(arena, io, environ) ![]const u8` exactly as §9: return `$PWD` when it is absolute **and**
   `realPath($PWD)` equals `realPath(".")`; else the physical `realPath(".")`. Physical paths through
   `std.Io.Dir.cwd().realPath`. A failing `realPath($PWD)` is not an error, it just falls through to the physical path.
2. `src/color.zig`: `pub fn useColor(io: std.Io, no_color: bool) bool` =
   `!no_color and std.Io.File.stdout().supportsAnsiEscapeCodes(io) catch false`, matching §13's two conditions.

**Tests.**

- `currentDir` returns `$PWD` when `$PWD` names the cwd (spawn the child with `cwd` and `PWD` set consistently? No: set
  `cwd` on the process and `PWD` in its environment is not observable in-process, so the unit test instead calls
  `currentDir` with an `Environ` map and compares against `realPath(".")`);
- `$PWD` pointing elsewhere → physical path returned;
- `$PWD` relative → physical path returned;
- a symlinked directory entered through `$PWD` keeps the logical spelling;
- `useColor`: `no_color = true` is always false; with `no_color = false` the result equals `supportsAnsiEscapeCodes`,
  asserted only for the piped case the test runner actually has.

**Gate.** `zig build test`.

**Exit criteria.** No module other than `color.zig` decides about escapes; no module but `cache.zig` computes the cwd.

---

### P7. `here`

**Goal.** `portalctl here <name>` records the working directory, refuses duplicates with the §12 sentence.

**Design.** §12, §9.

**Depends.** `P6`.

**Files.** `src/command_here.zig`; dispatch arm in `src/main.zig`; process tests.

**Work.**

1. `run(arena, init, cfg, view)`: `cache.ensure`, `currentDir`, `readAll` (repairing), then `fail` with
   `portal "<name>" already exists` when the name exists, else `append(.{ .add = .{ .name, .path = cwd } })`.
2. Remove the `error.NotImplemented` arm for `here` from `main.zig`.

**Tests** (process, §19.4's first three cases).

- `here proj` → exit 0, no output on either stream; `list` then shows it;
- `here proj` twice → stdout empty, stderr `portal "proj" already exists`, exit 1, log unchanged in size;
- `here` after a fresh `XDG_CACHE_HOME` → log created under the temp root only.

**Gate.** `zig build test`.

**Exit criteria.** The §12 row pair for `here` is asserted byte for byte, including the absence of any trailing
decoration.

---

### P8. `delete`

**Goal.** `portalctl delete <name>` appends a `DeletePortal` record, or reports `unknown portal "<name>"`.

**Design.** §12, §6.

**Depends.** `P6` (and `P7` for the setup in tests).

**Files.** `src/command_delete.zig`; dispatch arm; tests.

**Work.**

1. `run`: `cache.ensure`, `readAll`, look the name up, `fail` with `unknown portal "<name>"` when absent, else
   `append(.{ .delete = .{ .name = name } })`. Never compacts, never rewrites.
2. Remove the arm from `main.zig`.

**Tests** (process).

- `here p` then `delete p` then `list` → empty stdout on the final `list`, exit 0;
- `delete missing` → stderr `unknown portal "missing"`, exit 1, log byte-identical to before;
- `delete` after a repaired log still works (seed a truncated tail, then delete).

**Gate.** `zig build test`.

**Exit criteria.** Deleting an unknown portal leaves the log's bytes untouched (compared with a checksum in the test).

---

### P9. `show` and `joinClean`

**Goal.** `show` prints a portal path, follows nested suffixes with Go's cleaning rules, and stays silent on a leading
slash and on an unknown name.

**Design.** §12, §14.

**Depends.** `P6` (and `P7` for data).

**Files.** `src/command_show.zig`; dispatch arm; tests.

**Work.**

1. `joinClean(allocator, base, rest) ![]const u8` in `command_show.zig`, hand-written per §14: split on `/`, drop empty
   and `.`, pop on `..` (discarding pops that would escape), preserve a single leading `/`, rejoin with `/`. No
   `std.fs.path.join`, no `std.fs.path.resolve` (which would resolve against the cwd).
2. `run`: leading `/` in the argument → return success with no output; no `/` → print the stored path; otherwise split
   at the first `/`, require the portal to exist (else `unknown portal "<name>"`), and print `joinClean(path, rest)`.
   `show` touches no cache directory: reading only opens the log if it exists.

**Tests.**

- unit `joinClean` table: `a/b/../c` → `a/c`, `a//b` → `a/b`, `a/b/` → `a/b`, `a/./b` → `a/b`, `../x` → `x`, `a/../../x`
  → `x`, `/a/../b` → `/b`;
- process: `show p` → path plus newline; `show p/a/b` → joined path; `show /abs` → no output, exit 0;
- process: `show missing` → `unknown portal "missing"`, exit 1;
- process: cleaning cases through the binary for `a/../b`, `a//b`, `a/b/`, `a/./b` (§19.4).

**Gate.** `zig build test`.

**Exit criteria.** `show /…` exits 0 with completely empty streams and creates no cache directory.

---

### P10. `list`

**Goal.** The §13 line, sorted by name, padded to the longest matching name, green only for the current directory and
only when colour is on.

**Design.** §12, §13.

**Depends.** `P6`.

**Files.** `src/command_list.zig`; dispatch arm; tests.

**Work.**

1. `run`: `readAll`, filter by `prefix` (inclusive, byte prefix, empty means all), sort ascending by name, compute
   `width` over the **matching** names only, then print `name ++ " " ** (width - len(name) + 1) ++ "-> " ++ path` and,
   when the entry's path equals `currentDir` and `useColor` holds, wrap as `\x1b[1;32m` + name … `\x1b[0m` before the
   newline. One buffered writer for the whole listing, one flush.
2. No other escape ever; when the predicate is false the line is exactly the plain form.

**Tests.**

- unit: a `renderList` helper over a fixed op list, asserting padding, sort order and the plain/colour pair for a
  synthetic current directory;
- process: `list` and `list pre` with a temp cache seeded through `here`;
- process colour: piped → plain (§19.4), `NO_COLOR=1` → plain, a pty → `\x1b[1;32m` present;
- process: `list` of an empty cache → empty stdout, exit 0;
- process: padding width reacts to the longest **matching** name only.

**Gate.** `zig build test`.

**Exit criteria.** The pty case is the only test that needs a terminal; see `D6` for how it is obtained.

---

### P11. `prefix`

**Goal.** The three shapes of §15, with their deliberate silences, unchanged because the generated completions consume
them.

**Design.** §12, §15.

**Depends.** `P10` (shares the sort and the portal set loading).

**Files.** `src/command_prefix.zig`; dispatch arm; tests.

**Work.**

1. Count `/` occurrences. Zero → every name starting with the argument, printed twice (`name`, then `name/`), sorted.
2. Exactly two parts and a known portal → list that directory's **subdirectories**, sorted, as `p/s`. A trailing slash
   gives an empty second part and stays two parts.
3. Any other shape, an unknown portal, or an unreadable portal directory → print nothing, exit 0. Only a directory
   listing failure that is not `FileNotFound` is an error; follow §15 exactly.

**Tests** (process, per §19.4).

- `prefix` with no argument → every name doubled, sorted;
- `prefix m` → `mine` and `mine/`;
- `prefix p/s` → subdirectories of the portal, sorted, directories only;
- `prefix p/` → same shape as `p/` with an empty second part;
- `prefix p/s/t` → empty output, exit 0;
- `prefix unknown/x` → empty output, exit 0;
- `prefix` with a portal whose directory was deleted → empty output, exit 0.

**Gate.** `zig build test`.

**Exit criteria.** Every shape's silence is asserted as "empty stdout, empty stderr, exit 0"; nothing prints a hint.

---

### P12. `log-compact`

**Goal.** Rewrite the log as one sorted `AddPortal` record per portal, atomically.

**Design.** §8, §12.

**Depends.** `P4` (compaction primitive), `P8`/`P10` (commands used to observe it).

**Files.** `src/command_log_compact.zig`; dispatch arm; tests.

**Work.**

1. `run`: `cache.ensure`, then `portallog.compact`. Prints nothing. A failure is
   `portalctl: compact op log: <ErrorName>`.

**Tests** (process).

- seed `here a`, `here b`, `delete a`, `here a`, then `log-compact` → log holds one `add` per name, sorted, no `.tmp`;
- compaction twice → identical bytes (idempotence);
- compaction of a missing log → creates a valid empty log? No: §8 writes a fresh log, so an empty log exists afterwards;
  assert the resulting size is 0;
- a repaired log compacts to the surviving set.

**Gate.** `zig build test`.

**Exit criteria.** Deterministic byte output for the same portal set, asserted twice in the same test.

---

### P13. `version`

**Goal.** `portalctl version 0.0.1` on stdout, exit 0, no cache access.

**Design.** §12, §18.

**Depends.** `P1` (options wiring).

**Files.** `src/command_version.zig`; dispatch arm; test.

**Work.**

1. Print `portalctl version <build_options.version>` plus a newline; touch nothing else. No `git describe`, no stderr.

**Tests.**

- process: stdout exactly `portalctl version 0.0.1\n`, stderr empty, exit 0, with `XDG_CACHE_HOME` pointing at a
  directory path that does not exist, which must remain absent afterwards.

**Gate.** `zig build test`.

**Exit criteria.** Version output is pinned to the `build.zig.zon` value in the test, so a version bump breaks exactly
one assertion.

---

### P14. Fixture interop

**Goal.** Prove a Go-written log is read, listed, prefixed and compacted identically by the port.

**Design.** §19.3.

**Depends.** `P10`, `P11`, `P12`.

**Files.** `src/process_test.zig`.

**Work.**

1. Locate fixtures through `@import("build_options").testdata_dir`, never through the process cwd, and re-assert the
   four sha256 values in the test before using them.
2. Copy `go-log.bin` into a temp `XDG_CACHE_HOME`/`portalctl/portalctl.bin`, then run the built binary:
   - `list` → bytes equal `go-log.list.txt` (217 bytes, piped, so colour is off);
   - `prefix m` → bytes equal `go-log.prefix-m.txt` (`mine\nmine/\n`);
   - `log-compact` → the log now equals `go-log.compact.bin` (207 bytes, sorted order, never compared with a Go-produced
     compaction, per §19.3).
3. One test asserts the 15 records decode to exactly five portals (`3rd`, `cmd-tools`, `icons`, `mine`, `work`), so a
   fixture swap cannot silently weaken the comparison.

**Tests.** The four assertions above, plus "the fixture files are unmodified after the run" (hash re-check).

**Gate.** `zig build test`.

**Exit criteria.** All three golden comparisons are `std.mem.eql`, not line by line, and no test writes into
`testdata/`.

---

### P15. `completion`

**Goal.** Generate and install completion for `bash`, `zsh` and `fish`, with the jumper files, the rc blocks and the
instruction line of §16.

**Design.** §12, §16, §17 (`jumperValidation` lands in `P5`).

**Depends.** `P13` (final dispatch order), `P6` (colour helper).

**Files.** `src/jumper.zig`, `src/command_completion.zig`; dispatch arm; tests.

**Work.**

1. `src/jumper.zig`: install roots computed once from `init.minimal.environ`, namely `$XDG_DATA_HOME` if set and
   absolute else `<home>/.local/share`, and `$XDG_CONFIG_HOME` if set and absolute else `<home>/.config`; the three path
   tables of §16; the five template bodies as byte-exact string literals (`<j>` substituted at write time); `writeAll`
   that creates every parent directory recursively before each write; `rcBlock(shell, name, color)` returning the
   comment plus snippet.
2. `src/command_completion.zig`: the portalctl script comes from
   `CLI.completion(arena, "portalctl", shell, &CLI.default_locale).text()` and is installed by `.install(io, environ)`,
   never written by hand. Then stdout in §16's order: `generated script:`, the script, the rc block for zsh and bash
   only, and `Saved it in <path>. Restart your <shell> or reload your <rc>.` with `~` abbreviation and the real rc
   names.
3. The empty-and-invalid jumper name is caught by `dap` validation before `run`, so `run` sees only valid identifiers.

**Tests** (process, §19.4's `completion` cases).

- per shell: the written portalctl script, jumper function and jumper completion file match the §16 bytes exactly,
  including the zsh tab and the trailing-newline column;
- `-j zz` renames every file and rewrites `#compdef zz` and every `<j>` occurrence;
- zsh and bash print the rc block with and without colour; fish prints none;
- the instruction line names `~/.zshrc`, `~/.bashrc`, `~/.config/fish/config.fish` respectively;
- nothing outside the temp `HOME`/XDG tree is created (before/after directory listing);
- a fresh home with no `completions/` or `functions/` still succeeds (the Go bug §16 fixes).

**Gate.** `zig build test`.

**Exit criteria.** All five templates are compared as complete file contents, not as fragments.

---

### P16. Full matrix, deviation audit, docs

**Goal.** Close the gap between "each phase tested itself" and "the program is correct": run the whole §19.4 matrix,
walk §20 line by line, remove the scaffolding, and fix the stale documentation.

**Design.** §19.4, §20, §1.

**Depends.** `P15`.

**Files.** `src/process_test.zig`, `src/main.zig`, `README.md`.

**Work.**

1. Remove every remaining `error.NotImplemented` arm and the scaffolding note from `main.zig`; assert that each
   subcommand's `run` is reachable from `CLI.command`.
2. Fill the process matrix so each §19.4 case has a name, grouped by command, including: the full
   `here → list → delete → list` cycle; every `show` cleaning case; `list` padding with a deliberately long name;
   `prefix` `p/s/t` and unknown-portal silences; the pty colour case; `log-compact` round trip and idempotence;
   `version`; help rows.
3. Walk §20 item by item and record, per bullet, the test that pins it. Any bullet without a test gets one here.
4. Update `README.md`: remove `setup`, describe `completion`, state the Zig build (`zig build`, `zig build test`), and
   leave the Go compatibility statement of §1.
5. Optional hygiene, only if trivially available: run prettier over the two design documents when the binary is present.

**Tests.** The complete suite; `zig build test` from a clean cache (`rm -rf .zig-cache zig-out`) to prove no hidden
state.

**Gate.**

```sh
zig fmt --check build.zig src
rm -rf .zig-cache zig-out
zig build
zig build test
zig build run -- list
```

**Exit criteria.** §20's twelve bullets each map to a named test; the suite passes from a clean tree; the README no
longer mentions `setup`.

---

## 4. Test matrix traceability

| Design item                                   | Phase              | Test kind       |
| --------------------------------------------- | ------------------ | --------------- |
| §19.1 codec vectors, lengths, rejections      | `P2`               | unit            |
| §19.2 reader, repair, append, compaction      | `P4`               | unit (temp dir) |
| §19.3 Go fixtures, three golden comparisons   | `P14`              | process         |
| §19.4 `here`/`delete`/`show`                  | `P7`–`P9`          | process         |
| §19.4 `list`, colour, pty                     | `P10`              | process         |
| §19.4 `prefix` shapes                         | `P11`              | process         |
| §19.4 `log-compact`, `version`, help          | `P12`, `P13`, `P5` | process         |
| §19.4 `completion` per shell, rc blocks, `-j` | `P15`              | process         |
| §19.5 build wiring, `portalctl_exe`           | `P1`               | build + test    |
| §12 output contract (all rows)                | `P5`–`P13`, `P15`  | process         |
| §20 deviations                                | `P16`              | audit + tests   |

---

## 5. Decision register

Points where the specification and the available APIs disagree, or the plan must choose something the design leaves
open. Each needs either an implementation choice or a small design amendment.

- **D1. `PortalName` messages cannot come from `decode`.** `dap.DecodeError` is only `InvalidWire`/`InvalidValue`, and
  `diag.message` is populated from a `.validation` function. So both §17 sentences must be emitted by
  `portalNameValidation`, with `decode` accepting the token's shape. The observable behaviour matches §17; the design's
  sentence "`decode` rejects an empty token with …" should be reworded. Same for the regex message.
- **D2. Process tests need a home.** §3's layout has no test-only module, but the harness needs
  `build_options.portalctl_exe`, which must not reach the executable. Plan: `src/process_test.zig`, imported only from a
  `test { _ = @import("process_test.zig"); }` block in `main.zig`, and a separate test module in `build.zig`.
- **D3. `addTest` gets its own module.** §19.5's wording suggests reusing `exe.root_module`; that would push
  `portalctl_exe` into the installed artifact and its own build graph. Plan: a distinct module rooted at the same
  `src/main.zig`.
- **D4. Warnings need a sink.** §19.2 asserts "warns once", and §7 fixes the text, but stderr from inside a unit test is
  hard to assert. Plan: `readAll` takes `warn: ?*std.Io.Writer`; `main` passes a stderr writer, tests pass a buffer.
- **D5. "No subcommand" is interceptable only before `parse`.** `dap` renders parse failures, including a missing
  required command, to **stderr** and exits 1, while §12 requires the help page on **stdout** with empty stderr. Plan:
  handle `argv.len == 1` in `main` before `parse` via `CLI.helpText`, then exit 1. `-h` keeps `dap`'s own path (stdout,
  exit 0), which matches.
- **D6. The pty case needs libc.** `std` exposes no `openpty` in 0.17.1. Plan: a test-only `extern "c" fn openpty(...)`
  in `src/process_test.zig` with `link_libc` on the test module; fallback, if that proves fragile, is to assert the
  colour predicate directly in `P10` and note the gap.
- **D7. Working-directory resolution has no module.** §9 says "both ask one function" but §3 lists no file for it. Plan:
  put `currentDir` in `src/cache.zig`, the module that already owns path resolution, rather than adding a file the
  design does not list.
- **D8. Cache-resolution error text has two spellings.** §4 fixes
  `portalctl: cannot resolve cache directory: $HOME is not set`, while §11 lists `resolve cache directory` as an I/O
  context. Plan: the §4 sentence for the missing-variable case; `portalctl: resolve cache directory: <ErrorName>` for a
  failing filesystem call (`realPath`, directory creation is separate and uses `create cache directory`).
- **D9. `@FieldType(CLI.View, "_here")` is optional.** The stored field is `?ViewHere`; the unwrapped payload is what
  `run` receives. Plan: use `@FieldType(CLI.View, "_here").?` in the `run` signatures, or accept the optional and unwrap
  at the call site.
- **D10. `std.Io` has no append mode.** §6 requires `O_APPEND|O_CREATE|O_WRONLY`; `std.Io.Dir.createFile` never sets
  `APPEND` and `std.Io.File` cannot seek, so opening for writing would rewrite the log from offset zero. Plan: `append`
  opens the descriptor with `std.posix.openat(AT.FDCWD, path, .{ .ACCMODE = .WRONLY, .CREAT, .APPEND, .CLOEXEC }, 0o644)`
  and wraps it in a `std.Io.File` for the single streaming write and the close, so the append stays atomic and the write
  still goes through `std.Io`. Linux only, like the rest of §4.
- **D11. Context and error name travel together.** §11 prints `portalctl: <context>: <ErrorName>`, but an error set
  carries only the error, and the open, read and truncate error sets overlap (`AccessDenied`, `IsDir`), so a return type
  cannot say which context produced the failure. Plan: `readAll`, `load` and `compact` take
  `*Failure { context, err }` and return `error.OpLogFailed`, with `error.OutOfMemory` kept separate; this replaces the
  P4 sketch's `error.OpenFailed` and `error.TruncateOpLog`. `append` has a single context, so it returns its raw error and
  the caller names `write op record`. `compact` also takes the `warn` sink, because it reads through the same repairing
  reader and §7's warning applies. Consequence: a read failure repairs per §7 and never surfaces, so `read op log` stays
  an unused entry of §11's context list.

---

## 6. Commit sequence

Each phase is one commit, in the order `P0` → `P16`. Suggested subjects, all under 72 characters:

```
chore: ignore Zig build output
build: produce the portalctl executable and a test step
feat: add the byte-compatible operation log codec
feat: resolve the cache directory and log path
feat: read the log with repair, append records, compact it
feat: declare the command tree and report failures in one line
feat: resolve the working directory and decide on colour
feat: record the current directory with here
feat: remove portals with delete
feat: show portal paths with Go-compatible cleaning
feat: list portals with padded, sorted, conditional colour
feat: complete portal names with prefix
feat: rewrite the log sorted with log-compact
feat: report the program version on stdout
test: reproduce the Go-written log byte for byte
feat: install shell completion and jumper function
chore: align the remaining cases with the deviation list
```

---

## 7. Definition of done

The port is finished when, on a clean checkout:

1. `zig build` produces `zig-out/bin/portalctl` and `zig build test` passes, covering every bullet of §19.1–§19.5.
2. A log written by the Go binary on `master` lists, prefixes and compacts to the committed goldens byte for byte, and a
   log written by this binary is readable by the Go binary, argued from the shared codec vectors as §19.3 does.
3. Every row of the §12 table is asserted with stdout bytes, stderr bytes and exit status.
4. Every bullet of §20 is either pinned by a test or removed from the document as no longer true.
5. No `error.NotImplemented`, no scaffolding path, and no `testdata/` modification remains.
6. `README.md` matches the shipped behaviour: no `setup`, `completion` documented, Zig build commands stated.
