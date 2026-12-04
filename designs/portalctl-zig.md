# portalctl in Zig

Promoted from `.mailbox/portalctl-zig/4.md`.

## 1. Purpose and scope

`portalctl` records named directories ("portals") so a shell can jump to them by name. The Zig program in this
repository replaces the Go implementation that lives on the `master` branch, and the two are interchangeable in
practice: the operation log keeps Go's byte format and stays at Go's path, so either binary can read and extend a log
written by the other.

Compatibility is limited to what a user or a test can observe: the log bytes and location, the data written to stdout,
and the exit status. Error text on stderr is the port's own, plain and undecorated, and is not required to match Go.

The Go code generator (`internal/portalgen`, `fenneg`) is not ported. The codec is written by hand and pinned by
byte-exact tests instead. There is no `setup` command: the work it once did lives in `completion`, and the `README.md`
inherited from `master` is stale on that point.

## 2. Repository and toolchain

The Zig branch holds no Go sources; `master` keeps them as the reference implementation. The toolchain is Zig 0.17.1 and
`dap` at the revision recorded in `build.zig.zon`, which also carries the program version.

`build.zig` currently builds nothing and is replaced by a build that produces one executable named `portalctl`, exposes
`dap` as a module, generates `build_options.version` from the version field of `build.zig.zon`, and runs tests through a
`test` step. `zig build` builds the executable, `zig build run -- list` runs it, and `zig build test` runs the whole
suite.

## 3. Module layout

```text
build.zig                  exe `portalctl`, `dap` module, `build_options.version`, `test` step
build.zig.zon              version 0.0.1, dap pin
src/main.zig               Init, App + declaration, dispatch, single-line error reporting, exit codes
src/cache.zig              cache root and log path resolution, directory creation
src/portallog.zig          codec, record iterator with repair, appender, compaction
src/portal_name.zig        `PortalName` custom value type
src/jumper.zig             jumper file bodies, rc snippets, install roots per shell
src/color.zig              `useColor(io, no_color) bool`
src/command_here.zig       one file per command, each exposing one `run` fn
src/command_delete.zig
src/command_show.zig
src/command_list.zig
src/command_prefix.zig
src/command_log_compact.zig
src/command_version.zig
src/command_completion.zig
testdata/                  committed Go-written fixtures and golden outputs (§18.3)
```

`main.zig` owns the only declaration and the only dispatch. Each `command_*.zig` exposes exactly one entry point, of the
shape

```zig
pub fn run(
    arena: std.mem.Allocator,
    init: std.process.Init,
    cfg: *const cache.Cache,             // resolved by the caller, the only one that may create it
    view: @FieldType(CLI.View, "_here"), // the command's own sub-view
) anyerror!void
```

returning `error.Failed` once it has written its one stderr line, or any other error when it has not.

## 4. Cache directory and log path

The cache root is `$XDG_CACHE_HOME` when that variable is set and absolute, and `$HOME/.cache` otherwise. The portal
directory is the root plus `portalctl`, created recursively with mode `0755`, and the log is `portalctl.bin` inside it,
so a default Linux installation uses `$HOME/.cache/portalctl/portalctl.bin`.

Only Linux resolution is implemented. With neither variable usable the program prints
`portalctl: cannot resolve cache directory: $HOME is not set` and exits 1.

The directory is created lazily, by the commands that need the log, and never before `dap` has parsed the arguments:
`-h`, a parse failure, and the hidden completion route create nothing. `version` never touches the cache. `completion`
creates only the directories it writes into.

## 5. Op log format

A record is `uvarint(payload_len)` followed by exactly `payload_len` bytes of payload. The payload starts with a
little-endian `u32` operation code, and every argument is a string encoded as `uvarint(len)` followed by the bytes.

| Op                      | Code | Payload                                                               |
| ----------------------- | ---- | --------------------------------------------------------------------- |
| `AddPortal(name, path)` | 1    | `01 00 00 00`, `uvarint(len(name))`, name, `uvarint(len(path))`, path |
| `DeletePortal(name)`    | 2    | `02 00 00 00`, `uvarint(len(name))`, name                             |

`AddPortal("proj", "/home/u/p")` has a 19-byte payload and the record

```text
13 01 00 00 00 04 70 72 6f 6a 09 2f 68 6f 6d 65 2f 75 2f 70
```

and `DeletePortal("proj")` is

```text
09 02 00 00 00 04 70 72 6f 6a
```

There is no header, no version marker, no trailing checksum, and no file-level truncation marker. A `DeletePortal`
record is the only way a name leaves the log apart from compaction.

## 6. Writing records

Appending opens the log once with `O_APPEND|O_CREATE|O_WRONLY` and mode `0644`, writes the whole record in a single
`write`, and closes. There is no `fsync`, no locking, and no read-modify-write.

Because appends are unsynchronised, two concurrent runs can interleave at record granularity or worse; the reader below
treats any damage as a malformed tail. Encoding happens into a buffer sized by the record before the write, so a string
length that does not fit the log is an error rather than a partial append.

## 7. Reading and repairing

The reader iterates records and keeps `last_good`, the offset just past the last successfully dispatched record. After
each dispatch, offsets advance by the number of bytes actually consumed, so a non-minimal length prefix such as
`0x80 0x00` repairs at the true boundary.

Damage is repaired, not reported as failure. On a truncated `uvarint`, a payload shorter than its declared length, an
unknown operation code, trailing bytes inside a record, or a declared record length above 64 MiB, the reader truncates
the file back to `last_good`, prints

```text
portalctl: warning: truncating malformed op log at offset <n>
```

on stderr, and succeeds with the records read so far. The 64 MiB cap is checked before any allocation. This warning is
the only warning the program ever prints.

A missing log (`ENOENT`) is an empty log and is not an error; no file is created by reading. Any other open failure,
such as a directory in place of the file or a file with no read permission, is an error: the program exits 1 and never
truncates, because the tool must not silently swallow "permission denied" or destroy a log it cannot read. Decode and
read failures still repair.

Repair rewrites the file to a shorter length; a repair that cannot be performed is reported as
`portalctl: truncate op log: <ErrorName>` and exits 1.

## 8. Compaction

`log-compact` reads the whole log, then writes a fresh one containing one `AddPortal` record per surviving portal,
sorted by name. The new content is written completely to `<cache dir>/.tmp`, closed, and renamed over the log, matching
Go's `os.Create` plus `os.Rename`. On any failure the temp file is removed and the log is left untouched. Compaction is
idempotent, and its record order is deterministic, which Go's map iteration is not.

## 9. Current directory resolution

`here` records the working directory and `list` compares stored paths against it, so both ask one function. That
function returns `$PWD` when the variable is absolute and `realPath($PWD)` equals `realPath(".")`, and the physical path
from `realPath(".")` otherwise. This reproduces Go's `os.Getwd`, which prefers a logically spelled `$PWD` after checking
that it names the current directory.

The consequence is that a directory reached through a symlink is recorded, and later recognised by `list`, under the
spelling the user's shell reported. Bind mounts are the only divergence: Go compares device and inode where this rule
compares two `realPath` results, so a bind-mounted working directory may be spelled differently than Go would spell it.
The record format is unaffected.

## 10. CLI declaration

The command tree is declared once, in `main.zig`:

```zig
const def = .{
    .here = dap.Command(.{ .help = "Add current directory to portals under the given name." }, .{
        .name = dap.Argument(PortalName){ .help = "Portal name." },
    }),
    .delete = dap.Command(.{ .help = "Remove portal with the given name." }, .{
        .name = dap.Argument(PortalName){ .help = "Portal name to delete." },
    }),
    .show = dap.Command(.{ .help = "Show path of the given portal." }, .{
        .name = dap.Argument(dap.String){ .help = "Portal name." },
    }),
    .list = dap.Command(.{ .help = "List portals." }, .{
        .prefix = dap.Argument(dap.String){
            .default = dap.defaultValue(dap.String, ""),
            .help = "Prefix filter.",
        },
    }),
    .prefix = dap.Command(.{ .help = "List all portals with the given prefix." }, .{
        .prefix = dap.Argument(dap.String){
            .default = dap.defaultValue(dap.String, ""),
            .help = "Portal name prefix.",
        },
    }),
    .log_compact = dap.Command(.{ .name = "log-compact", .help = "Compact existing op log." }, .{}),
    .version = dap.Command(.{ .help = "Show version and exit." }, .{}),
    .completion = dap.Command(.{ .help = "Generate completion function." }, .{
        .shell = dap.Argument(dap.Completion.ShellType){},
        .jumper = dap.Flag(dap.String){
            .short = "j",
            .default = dap.defaultValue(dap.String, "pj"),
            .validation = jumperValidation,
            .help = "Jumper function name to cd into portals.",
        },
    }),
};
```

`show` and `prefix` take plain strings so their arguments can carry `/`. The completion shell is `dap`'s own
enumeration, whose branches are `bash`, `zsh`, `fish`; the help page renders the value list from the enumeration, so no
sentence about supported shells is written by hand. No command level mixes subcommands with positional arguments.

Parsing is the first thing that touches the world; nothing reads the environment, the filesystem or the network before
it.

Memory: the `View` and per-command work use `init.arena`, and `CLI.deinit` is still called for correctness. All I/O goes
through `std.Io` from `Init` — `Dir.cwd().openFile(io, ...)`, `File.setLength(io, ...)` for repair,
`Dir.createDirPath(io, ...)` for directory creation, `Dir.renameAbsolute(io, ...)` for compaction, and the physical-path
side of §9 through `Dir.realPath` — so no `os`-style globals are involved.

## 11. Dispatch, failures, exit codes

There is one way to fail visibly and one place that decides an exit code. A command that has a message to print calls a
`fail` helper, which formats into the arena, writes one line to stderr, and returns `error.Failed`; `main.zig` maps
`error.Failed` to exit 1 without printing again. An error that reaches `main.zig` without a printed line prints
`portalctl: <ErrorName>` and exits 1.

Every line this program prints about a failure begins with `portalctl: `. Semantic failures use the fixed sentences of
§12. I/O failures use `portalctl: <context>: <ErrorName>` with the context drawn from a fixed list: `open op log`,
`read op log`, `truncate op log`, `write op record`, `compact op log`, `create cache directory`,
`resolve cache directory`, `install completion script`, `write completion script`, `write jumper file`.

Exit codes: 0 on success, 1 for every failure, including an invocation with no subcommand.

## 12. Command semantics and output contract

"stderr" below means exactly one line, uncoloured, with no decoration beyond the text shown.

| Invocation                    | stdout                                                | stderr                           | exit |
| ----------------------------- | ----------------------------------------------------- | -------------------------------- | ---- |
| `here <name>` new             | empty                                                 | empty                            | 0    |
| `here <name>` existing        | empty                                                 | `portal "<name>" already exists` | 1    |
| `delete <name>` known         | empty                                                 | empty                            | 0    |
| `delete <name>` unknown       | empty                                                 | `unknown portal "<name>"`        | 1    |
| `show <name>` known           | `<path>\n`                                            | empty                            | 0    |
| `show <name>` unknown         | empty                                                 | `unknown portal "<name>"`        | 1    |
| `show /…` (leading slash)     | empty                                                 | empty                            | 0    |
| `show a/b…` known portal      | `joinClean(path, rest)\n`                             | empty                            | 0    |
| `list [prefix]`               | one line per match, sorted by name                    | empty                            | 0    |
| `prefix [p]` no slash         | for each match, `<name>\n<name>/\n`, sorted           | empty                            | 0    |
| `prefix p/s` exactly 2 parts  | `<p>/<sub>\n` per matching subdirectory of the portal | empty                            | 0    |
| `prefix` other shapes         | empty                                                 | empty                            | 0    |
| `log-compact`                 | empty                                                 | empty                            | 0    |
| `version`                     | `portalctl version <v>\n`                             | empty                            | 0    |
| `completion <shell> [-j <n>]` | §16                                                   | empty                            | 0    |
| no subcommand                 | help page                                             | empty                            | 1    |
| `-h` / `--help`               | help page                                             | empty                            | 0    |
| usage or validation failure   | empty                                                 | dap's diagnostic plus help page  | 1    |

`here` and `delete` are read-then-append: each reads the log, decides, and appends one record. `here` on a name that
already exists and `delete`/`show` on a name that does not exist are reported as the plain lines above; Go's
implementation of the first two panics with a nil-pointer dereference because it wraps a nil error, and that behaviour
is deliberately not carried over.

Names are sorted ascending wherever a set of portals is enumerated, so `list`, `prefix` and compaction agree and are
reproducible.

## 13. The `list` line

Each matching portal is printed as `name`, then `width - len(name) + 1` spaces, then `-> `, then the path, then a
newline, where `width` is the byte length of the longest _matching_ name.

When a portal's path equals the current directory as §9 resolves it, and colour is enabled, the line carries
`\x1b[1;32m` before the name and `\x1b[0m` between the path and the newline. No other escape is ever emitted, and lines
for other portals carry no bytes outside the format above.

Colour is enabled when stdout is a terminal (`supportsAnsiEscapeCodes`) and `NO_COLOR` was unset or empty, which `dap`'s
`view.__no_color` already records; `src/color.zig` folds both conditions into `useColor(io, view.__no_color)`. Piping
the output or setting `NO_COLOR=1` therefore produces the same plain bytes as Go's piped output, and the two are pinned
against one golden file.

## 14. Path cleaning in `show`

`show` without a `/` prints the portal path. With a leading `/` it prints nothing and exits 0. Otherwise it splits at
the first `/` and prints the portal path joined with the rest.

The join cleans, as Go's `filepath.Join` does, rather than concatenating: `a/b/../c` yields `<portal>/c`, `a//b`
collapses duplicate slashes, `a/b/` drops the trailing slash, and `a/./b` drops the dot. Components are split on `/`,
empty and `.` components dropped, `..` pops the previous component, and the result is rejoined with `/`; a single
leading `/` is preserved. Leading pops that would escape the base are discarded, which matches Go. The helper is a small
`joinClean` function in `command_show.zig`, not `std.fs.path.join`.

## 15. `prefix`

With no `/` in the argument, every portal whose name starts with the argument is printed twice: once as `name` and once
as `name/`, each on its own line. This doubled form is what the generated shell completions consume.

With exactly two `/`-separated parts and a known portal, the entries of that portal directory are listed as `p/s`, one
per line, directories only, sorted by name. A trailing slash makes an empty second part, which is still two parts.

Any other shape prints nothing. A missing portal, a read failure on the portal directory, and a name that is not exactly
`p/s` are all silent; a directory listing failure is the only error. These quirks are Go's and are preserved because the
shell completions depend on the exact silence.

## 16. `completion`

The argument is `dap.Completion.ShellType`, so the accepted tokens are exactly `bash`, `zsh` and `fish`; upper-case
spellings are usage errors where Go lowercased first. The `portalctl` script itself is generated by
`CLI.completion(arena, "portalctl", shell, locale).text()` and written by `install(io, environ)`, never written by hand.
The jumper files are written from the templates below with `<j>` substituted, and every parent directory is created
recursively.

Install roots, computed once in `jumper.zig` from the same environment `dap`'s `install` uses:

```text
data   = $XDG_DATA_HOME   if set and absolute, else <home>/.local/share
config = $XDG_CONFIG_HOME if set and absolute, else <home>/.config

zsh   portalctl script   <data>/zsh/site-functions/_portalctl
      jumper function    <data>/zsh/site-functions/<j>          (autoloadable)
      jumper completion  <data>/zsh/site-functions/_<j>
bash  portalctl script   <data>/bash-completion/completions/portalctl
      jumper completion  <data>/bash-completion/completions/<j>
      jumper function    printed only, for the user's rc
fish  portalctl script   <config>/fish/completions/portalctl.fish
      jumper function    <config>/fish/functions/<j>.fish
      jumper completion  <config>/fish/completions/<j>.fish
```

Templates, byte-exact. Note the tab in the zsh completion and the trailing-newline column.

`<data>/zsh/site-functions/<j>` (no trailing newline):

```zsh
<j>() {
    cd "`portalctl show $1`"
}
```

`<data>/zsh/site-functions/_<j>` (trailing newline, a tab before `    return`):

```zsh
#compdef <j>
compdef _<j> <j>

_<j>() {
    if [ ${#words[@]} -ge 3 ]; then
	    return
    fi
    local -a _values
    tocomp=${words[2]}
    _values=("${(@f)$(portalctl prefix $tocomp)}")
    compadd -a _values
}
```

`<data>/bash-completion/completions/<j>` (no trailing newline; `complete_portal` is Go's fixed helper name):

```bash
complete_portal() {
    COMPREPLY=($(compgen -W "`portalctl prefix $2`"))
}
complete -F complete_portal <j>
```

`<config>/fish/functions/<j>.fish` (no trailing newline):

```fish
function <j>
    cd "(portalctl show $argv[1])"
end
```

`<config>/fish/completions/<j>.fish` (no trailing newline):

```fish
complete -c <j> -f -a "(portalctl prefix (commandline -ct) 2>/dev/null)"
```

stdout, in order:

1. `generated script:\n`,
2. the rendered `portalctl` script, which ends with exactly one `\n`,
3. for zsh and bash only, an rc block: a blank line, a comment line, the snippet, and a closing blank line. With colour
   enabled it is `\x1b[0;31m` before the comment, `\x1b[0;32m` at the end of the comment line, and `\x1b[0m` on a line
   of its own; with colour disabled, the same three lines without escapes. The zsh comment is
   `# Put this into your ~/.zshrc` and its snippet is `autoload -Uz <j>`; the bash comment is
   `# Put this into your ~/.bashrc` and its snippet is the completion function body above,
4. `Saved it in <path>. Restart your <shell> or reload your <rc>.\n`, where `<path>` is the `portalctl` script path with
   the home directory abbreviated to `~`, and `<rc>` is `~/.zshrc`, `~/.bashrc` or `~/.config/fish/config.fish`.

fish prints no rc block, because its function file is autoloaded. The instruction block uses the same colour helper as
`list`, so `NO_COLOR=1` and a piped run produce plain text. Parent directories are created before every write, which
fixes a Go failure where a fresh home directory makes `completion zsh` fail on a missing `completions/` (and a missing
`functions/` after the first file has already been written).

## 17. Values and validation

`PortalName` is a custom `dap` value type backed by `[]const u8`. `decode` rejects an empty token with
`portal name must not be empty`, applies Go's regex `^[a-zA-Z0-9]([a-zA-Z0-9_\-]*[a-zA-Z0-9])+$` verbatim — so a
single-character name such as `a` is rejected and `_`/`-` may not lead or trail — and otherwise reports
`portal name must have only alphanumeric characters with optional _ and - signs in the middle`. `encode` returns the
slice and `deinit` frees it. The regex is a compatibility quirk and is kept as Go wrote it.

`show` and `prefix` use plain `dap.String`.

The jumper name is a `dap.Flag(dap.String)` with a validation function, because no `dap` type expresses "identifier":
the first byte must be ASCII `[A-Za-z_]`, the remaining bytes ASCII `[A-Za-z0-9_]`, and any non-ASCII byte is accepted
verbatim. That rule is narrower than Go in one place, a name whose first byte is a non-ASCII letter, and wider in one, a
non-ASCII byte that is not a letter; both are accepted because classifying Unicode letters needs tables `std` does not
have. An empty or otherwise invalid value reports `jumper must be an identifier`.

## 18. Version

`version` prints `portalctl version <v>\n` on stdout and exits 0, where `<v>` is the `version` field of `build.zig.zon`
passed to the program as `build_options.version`; today that is `portalctl version 0.0.1`. Nothing derives the version
from `git describe`, so builds are reproducible. Go's `version` wrote a decorated line to stderr; this is stdout, as the
output contract requires.

## 19. Test matrix

### 19.1 Codec, pure bytes

Encode `AddPortal("proj", "/home/u/p")` and `DeletePortal("proj")` and compare against the hex of §5; encode a UTF-8
name and path; encode names of length 127 and 128 to cross the uvarint boundary; encode an empty name and an empty path,
which the codec accepts even though the commands reject empty portal names earlier. Decode the same vectors. Rejections:
a 3-byte record, unknown operation codes 0 and 3, trailing bytes inside a record, a truncated string length, a string
length larger than the remaining record, a truncated payload, and a zero-length payload.

### 19.2 Reader and repair, real files in a temp directory

A missing file yields an empty result, no warning, and is not created. An empty file yields an empty result. One good
record plus a truncated tail yields the good record, truncates the file to the good offset, and warns once. Garbage as
the first record yields nothing and a zero-size file. An unknown operation code in the middle is repaired to the record
before it. A declared length above 64 MiB is repaired without allocating. A non-minimal uvarint length prefix
(`0x80 0x00`) is accepted. An open failure, a directory or a mode `0000` file, is an error with no truncation.
Compaction writes `.tmp`, renames, leaves no `.tmp` behind, and a failed rename leaves the log untouched.

### 19.3 Fixture interop

The reference log written by Go and the golden outputs generated from it are committed:

| file                           | bytes | sha256                                                             | meaning                                    |
| ------------------------------ | ----- | ------------------------------------------------------------------ | ------------------------------------------ |
| `testdata/go-log.bin`          | 647   | `386f9464b3078a969e388029681a6121cea246a511dbf4303bea4bdb6733d554` | the real Go-written log, copied verbatim   |
| `testdata/go-log.list.txt`     | 217   | `dfc2fc5996029bf2b5b1a82519781da292e0d1b7e4cd3703fab031f1c22c9cbe` | `list` output piped, i.e. without colour   |
| `testdata/go-log.prefix-m.txt` | 11    | `b55b32bb59bb7f6aa0f84b7ea2831aa46a52889b498c486cb26c1bc2385238bb` | `prefix m` → `mine\nmine/\n`               |
| `testdata/go-log.compact.bin`  | 207   | `3d64b522e41257b370f898d891419589a3aa1a8a9d1ee5697c056dd2e7625fc3` | sorted compaction, sizes identical to Go's |

The log holds 15 records that decode to five portals: `3rd`, `cmd-tools`, `icons`, `mine`, `work`. `list` over it must
reproduce `go-log.list.txt` byte for byte, `prefix m` must reproduce `go-log.prefix-m.txt`, and `log-compact` over a
copy must reproduce `go-log.compact.bin`. Go's own compaction produced the same 207 bytes in a different record order,
so the compacted fixture is never compared against a Go-produced file directly; the sorted order is the port's contract.

These fixtures are the whole interop proof. There is no reverse-direction harness, no `tools/interop/` directory, and no
build step that shells out to a Go toolchain: a Go-written log is proven readable by the port byte for byte, while the
other direction is argued from the shared codec vectors. Go on `master` remains a reference implementation, not a test
dependency.

### 19.4 Process-level command tests

The built binary runs with `XDG_CACHE_HOME` and `HOME` pointed at a temp tree, so the real cache is never touched.
Cases: `here` then `list` then `delete` then `list`; `here` on a duplicate name and `delete` on an unknown name,
checking message and exit status; `show` plain, nested (`a/b`), cleaning (`a/../b`, `a//b`, `a/b/`, `a/./b`), leading
slash (silent), and unknown; `list` with and without a prefix, padding width, and colour (piped → plain, `NO_COLOR=1` →
plain, a pty → green); `prefix` plain, `p/s`, `p/s/t` (silent), `p/` (subdirectories), and an unknown portal (silent);
`log-compact` round trip and idempotence; `version`; no subcommand (help on stdout, exit 1); `-h` (exit 0); `completion`
for each shell with `HOME` and the XDG variables in a temp tree, checking the written files byte for byte, the `-j`
name, the corrected `#compdef`, the rc blocks with and without colour, and that nothing outside the temp tree is
created.

### 19.5 Build wiring

`zig build test` builds the executable and runs both the unit tests and the process tests; the executable path reaches
the test binary through `b.addTest(...).root_module.addOptions()` with
`addOptionPath("portalctl_exe", exe.getEmittedBin())`.

## 20. Deliberate deviations from Go

Every observable difference is listed here; anything not listed is intended to match.

- **Colour is conditional.** `list` emits its green escape only on a terminal with `NO_COLOR` unset or empty, where Go
  coloured unconditionally. The completion instruction block follows the same rule.
- **Stderr is plain.** Errors are one undecorated `portalctl: `-prefixed line, not Go's decorated messages, and
  `version` goes to stdout where Go used stderr.
- **No panic.** `here` on an existing name and `delete`/`show` on an unknown name exit 1 with a message instead of
  dereferencing a nil error.
- **Deterministic order.** `prefix` and `log-compact` sort names, where Go inherited map iteration order.
- **Open failures are errors.** A log that cannot be opened for a reason other than `ENOENT` exits 1 without truncation,
  where Go swallowed the error, warned, and could truncate the file.
- **Repair counts real bytes.** Repair offsets advance by the bytes actually consumed, so a non-minimal uvarint prefix
  repairs at the true boundary rather than one byte early.
- **Lazy directory creation.** The cache directory is created by commands that need it, after argument parsing, where Go
  created it before parsing.
- **Completion is fixed.** Install roots are the XDG ones for all three shells, the zsh jumper lives in `site-functions`
  so `autoload -Uz <j>` needs no extra `fpath` line, `#compdef <j>` names the actual function instead of a hardcoded
  `pj`, the rc names are the real `~/.zshrc`, `~/.bashrc` and `~/.config/fish/config.fish` instead of Go's invented
  `.zsh.rc` and `.fish.rc`, and every parent directory is created recursively instead of only the first one.
- **Shell type is exact.** `bash`, `zsh` and `fish` are matched case-sensitively, where Go lowercased the token.
- **Jumper validation is byte-based.** ASCII `[A-Za-z_]` then ASCII `[A-Za-z0-9_]`, with non-ASCII bytes accepted
  verbatim, instead of Go's Unicode-letter identifier rule.
- **No `setup` command.** The stale `README.md` still mentions it; the work lives in `completion`, as on `master`.

## 21. Implementation order

The codec and its fixture tests come first, then the reader with repair, then the commands in the order of the §12
table, then `completion`. Every step is testable on its own: the codec against the hex vectors, the reader against the
temp-file cases, the commands against the process suite, and the whole program against the committed Go fixtures.
