# Interactive Bash helpers

These files are sourced by Bash rather than executed as standalone programs.
They target a Linux/SecureBlue environment and refer to GNU utilities and
optional tools that must be installed separately.

| File | Purpose |
| --- | --- |
| [aliases.bash](aliases.bash) | Defines navigation, file-operation, editor, networking, and system-information aliases, plus archive extraction and `sysupgrade-all`. It also provides opt-in approval modes for coding agents. |
| [environment.bash](environment.bash) | Loads Linux Homebrew, prefers its OpenSSH, GnuPG and Git binaries, and sets `GPG_TTY` when standard input is a terminal. |
| [vi-mode.bash](vi-mode.bash) | Enables vi editing in interactive Bash sessions and sets `EDITOR=vim` and `VISUAL=kak` only when they are unset. |

To load the files from a checkout:

```bash
source /path/to/scripts/shell/aliases.bash
source /path/to/scripts/shell/environment.bash
source /path/to/scripts/shell/vi-mode.bash
```

Add those lines to your interactive Bash configuration if desired. On
SecureBlue, `make install-shell` installs the files into
`/var/home/${SECUREBLUE_USER}/.bashrc.d` (default user: `david`). The installer
uses `chattr` to manage immutable attributes. Override `SECUREBLUE_USER` or
`BASH_CONF_DST_DIR` to select another destination; your Bash configuration must
source that directory's files. With `DESTDIR`, both installation and
removal use the staged path and skip `chattr`. Removal uses install
records and preserves untracked files and changed content.

Both `opencode` and `opencode-auto` set `JavaScriptCoreUseJIT=1` for the
OpenCode process on SecureBlue. Only `opencode-auto` adds `--auto`.

Use `codex-yolo`, `copilot-yolo`, `opencode-auto`, `crush-yolo`,
`claude-yolo`, or `swival-yolo` to opt in to the corresponding CLI mode.
`crush-yolo` skips approval prompts and retains Crush's dangerous-command
blocks. `claude-yolo` selects Claude Code's `bypassPermissions` mode.
[Crush releases](https://github.com/charmbracelet/crush/releases/latest) ·
[Claude Code CLI reference](https://code.claude.com/docs/en/cli-reference)

`swival-yolo` passes Swival's `--yolo` flag, shorthand for
`--files all --commands all`.
[Swival 1.9.6 flag definition](https://github.com/Swival/swival/blob/1.9.6/swival/agent.py#L7987-L7992)

`sysupgrade-all` calls the maintenance helpers documented in
[../secureblue/README.md](../secureblue/README.md), followed by `pipx upgrade-all`.
When available, `environment.bash` defaults `PIPX_DEFAULT_PYTHON` to
`/usr/bin/python3` so new pipx environments avoid the shared Linuxbrew
interpreter. An explicit nonempty setting takes precedence.

After `make install-shell`, open a new Bash session and run `sysupgrade-all`.
With the system default above, the pipx step first runs
`pipx reinstall mbake --python /usr/bin/python3` if the existing mbake
environment still links to Linuxbrew Python. A failed reinstall stops
the pipx step. Loading the shell files alone never reinstalls packages.

The `extract` function selects an archive tool based on the filename extension.
