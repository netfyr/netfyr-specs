# SPEC-505: Install Script

## What

Provide `scripts/install.sh` to install pre-built netfyr binaries, man
pages, bash completions, systemd unit files, example policies, and
configuration directories to the system.

## Why

Users who build from source or download release binaries need a single
command to install everything to the right locations. A shell script
avoids a build-system dependency (no `make install` / `cargo install`
required) and can be customized via environment variables or flags.

## Implementation details

- Files:
  - `scripts/install.sh`
- Dependencies: `install` (coreutils), pre-built binaries in `target/`

### Usage

```
scripts/install.sh [--prefix PREFIX] [--debug] [--no-daemon]
                   [--no-completions] [--no-systemd]
```

### Options

| Flag               | Effect |
|--------------------|--------|
| `--prefix DIR`     | Set installation prefix (default: `/usr/local`) |
| `--debug`          | Install from `target/debug` instead of `target/release` |
| `--no-daemon`      | Skip `netfyr-daemon` binary and its systemd units |
| `--no-completions` | Skip bash completion generation |
| `--no-systemd`     | Skip systemd unit file installation |
| `-h`, `--help`     | Show help message |

### Environment variables

All directory paths can be overridden individually:

| Variable        | Default                                    |
|-----------------|--------------------------------------------|
| `PREFIX`        | `/usr/local`                               |
| `BINDIR`        | `$PREFIX/bin`                              |
| `MANDIR`        | `$PREFIX/share/man`                        |
| `COMPLETIONDIR` | `$PREFIX/share/bash-completion/completions` |
| `SYSTEMDDIR`    | `/usr/lib/systemd/system`                  |
| `SYSCONFDIR`    | `/etc`                                     |
| `DOCDIR`        | `$PREFIX/share/doc/netfyr`                 |

### Installed artifacts

1. **Binaries**: `netfyr` (always), `netfyr-daemon` (unless `--no-daemon`)
   — installed with mode 0755

2. **Man pages**: All pages from `man/` directory, sorted into
   `man1/`, `man5/`, `man7/`, `man8/` by extension. Section 8 pages
   are skipped when `--no-daemon` is set.

3. **Bash completions**: Generated at install time by running
   `netfyr completions bash` and writing to `$COMPLETIONDIR/netfyr`.
   Skipped with `--no-completions`.

4. **Systemd units**: `netfyr.service` and `netfyr.socket` from
   `dist/systemd/`. Only installed when both daemon and systemd are
   enabled.

5. **Configuration directory**: Creates `$SYSCONFDIR/netfyr/policies/`
   (the default policy directory for `netfyr apply`).

6. **Example policies**: Copies `examples/policies/*.yaml` to
   `$DOCDIR/examples/policies/`.

### Pre-flight checks

The script verifies that the required binaries exist in the build
directory before proceeding. If `netfyr` (or `netfyr-daemon` when
daemon installation is enabled) is missing, the script prints an error
message indicating which `cargo build` command to run and exits with
status 1.

## Depends on

- SPEC-501 (man pages — the pages installed by this script)
- SPEC-380 (bash completions — the completion generator invoked during install)
- SPEC-403 (daemon — the binary and systemd units)

## Acceptance criteria

```gherkin
Feature: Install script

  Scenario: Default installation
    Given netfyr and netfyr-daemon are built in target/release
    When I run scripts/install.sh --prefix /tmp/test-install
    Then /tmp/test-install/bin/netfyr exists and is executable
    And /tmp/test-install/bin/netfyr-daemon exists and is executable
    And man pages are installed under /tmp/test-install/share/man/
    And bash completions are installed under /tmp/test-install/share/bash-completion/completions/
    And systemd units are installed under /usr/lib/systemd/system/
    And /etc/netfyr/policies/ directory exists
    And example policies are installed under /tmp/test-install/share/doc/netfyr/examples/policies/

  Scenario: Install without daemon
    Given netfyr is built in target/release
    When I run scripts/install.sh --prefix /tmp/test-install --no-daemon
    Then /tmp/test-install/bin/netfyr exists and is executable
    And /tmp/test-install/bin/netfyr-daemon does not exist
    And section 8 man pages are not installed
    And no systemd units are installed

  Scenario: Install from debug build
    Given netfyr is built in target/debug
    When I run scripts/install.sh --prefix /tmp/test-install --debug
    Then /tmp/test-install/bin/netfyr exists and is executable

  Scenario: Missing binary
    Given target/release/netfyr does not exist
    When I run scripts/install.sh
    Then the script exits with status 1
    And the error message mentions "cargo build"

  Scenario: Skip completions
    When I run scripts/install.sh --prefix /tmp/test-install --no-completions
    Then no bash completion file is created

  Scenario: Skip systemd units
    When I run scripts/install.sh --prefix /tmp/test-install --no-systemd
    Then no systemd unit files are installed
    And netfyr-daemon is still installed
```
