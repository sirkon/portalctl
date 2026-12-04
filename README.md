# portalctl

`portalctl` and `pj` make diving into "deep" directories easy!

# Installation

The program is written in Zig. Build it from a checkout and put it on your `PATH`:

```shell
zig build --release=fast
portalctl completion zsh # Or `bash`, or `fish`.
```

or

```shell
mise use -g zig-build:git+https://github.com/sirkon/portalctl@latest
```

with the zig-build plugin installed:

```shell
mise plugin install zig-build https://github.com/deevus/mise-zig-build
```

`completion` writes the `portalctl` completion script and the `pj` jumper function, then prints the block to add to your
shell's startup file. See [Shell integration](#shell-integration) below.

# What it is and how to use.

Imagine we have a project with deep hierachy of folders. You may do something like
`cd project/internal/libray/internal/sublibrary/…/destination` one time, two times, but it quickly becomes bothersome
once you need to do this again and again and again. Meh.

`portalctl` and `pj` are means to do this pretty easy. The usage scenario with them is:

- Once in a directory you run
  ```shell
  portalctl here <dest>
  ```
  Where `<dest>` is some identifier.
- When you need to cd in that folder again you just
  ```shell
  pj <dest>
  ```
  And your `bash`, `zsh` or `fish` will move you there.

# More on the `portalctl`.

You can do some management with it:

| command                       | info                                                        |
| ----------------------------- | ----------------------------------------------------------- |
| `here <name>`                 | Adds current directory under the given name - a new portal. |
| `delete <name>`               | Removes both name and path once registered with `here`.     |
| `show <name>`                 | Prints a path once registered under the given name.         |
| `list [prefix]`               | List all available "portals" with name and its path.        |
| `prefix <prefix>`             | List all names having the given `<prefix>`.                 |
| `log-compact`                 | Removes all log entries related to removed portals.         |
| `version`                     | Prints version and exits.                                   |
| `completion <shell> [-j <n>]` | Installs shell completion and the jumper function.          |

# Shell integration

`portalctl completion <shell>` accepts exactly `bash`, `zsh` and `fish`, writes the completion script and the jumper
function into the XDG directories for that shell, and prints what is left to do: for `zsh` and `bash` it prints the
startup file block, and for `fish` the completion and function files are all that is needed.

The jumper function is called `pj`; `-j <name>` installs it under a different name and rewrites the completion files to
match. Every parent directory is created as needed, so a fresh home directory works.

# What is under the hood.

`portalctl` works like a database:

- once you do "write" type operations, it adds a new record to a log file placed in `<user cache directory>/portalctl/`.
- it reads records in the log file and do a response logic once you do "read" type operation. It is always "full scan",
  so that's why `log-compact` is provided. Albeit, the log shouldn't be that huge to really care about this: there are
  only a few directories you need to go into regularly in any reasonable scenario.

# Relationship to the Go implementation

The Zig program replaces the Go implementation that lives on the `master` branch, and the two are interchangeable in
practice: the operation log keeps Go's byte format and stays at Go's path, so either binary can read and extend a log
written by the other. Compatibility covers what a user or a test can observe, namely the log bytes and location, the
data written to stdout, and the exit status. Error messages on stderr are this program's own, plain and undecorated.

Shell registration and completion both live in `completion`. Go's code generator is not ported, and the codec is written
by hand and pinned by byte-exact tests instead.

Build the program with `zig build` and run the whole test suite with `zig build test`.
