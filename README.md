# Pop!_OS → Ubuntu Migration & Android Build Environment Setup

[![License: Apache 2.0](https://img.shields.io/badge/License-Apache%202.0-blue.svg)](LICENSE)
![Shell](https://img.shields.io/badge/Shell-Bash-4EAA25)
![Platform](https://img.shields.io/badge/Platform-Linux%20%2F%20Ubuntu--based-orange)
![Fault tolerant](https://img.shields.io/badge/Fault%20tolerant-yes-brightgreen)

A single, self-contained Bash script that turns a **fresh Ubuntu-based installation** into a
reproduction of a previously audited **Pop!_OS 26.04** workstation — including a complete
**Android / LineageOS build environment** and a snapshot of the applications that were
installed on the original machine.

The script is deliberately *non-fatal*: no missing, renamed, or conflicting package will ever
abort a run. Every failure is recorded and the script moves on.

> The script is [`setup.sh`](setup.sh): its `--help` banner, comments and documented defaults
> all use the current file name and the values actually used by the code.

---

## Table of contents

- [What it does](#what-it-does)
- [Highlights](#highlights)
- [Prerequisites](#prerequisites)
- [Quick start — clone and run](#quick-start--clone-and-run)
- [Command-line options](#command-line-options)
- [Configuration (environment variables)](#configuration-environment-variables)
- [What gets installed](#what-gets-installed)
- [How failures, resuming and dry runs work](#how-failures-resuming-and-dry-runs-work)
- [Verify the result](#verify-the-result)
- [Troubleshooting](#troubleshooting)
- [Safety notes and caveats](#safety-notes-and-caveats)
- [Repository layout](#repository-layout)
- [License](#license)

---

## What it does

`setup.sh` performs, in order, a series of independent **phases**:

1. Checks free disk space, repairs and refreshes `apt`, and optionally runs `apt full-upgrade`.
2. Installs a large set of **Android build dependencies** (compilers, 32-bit libraries,
   `bison`, `flex`, `ccache`, `adb`/`fastboot`, etc.).
3. Installs / verifies the **GitHub CLI** (`gh`), with a fallback to the upstream repository.
4. Installs **ADB udev rules** so physical devices are detected without root.
5. Builds **GNU make ≥ 4.3 from source** when the system version is too old (optional).
6. Installs Google's **`repo` tool**, both system-wide and into `~/bin`.
7. Installs the **AOSP / LineageOS guide packages**, configures **OpenJDK 17 / `JAVA_HOME`**,
   creates `~/bin` and `~/android/lineage`, sets a **git identity**, and enables **zram swap**.
8. Restores the audited application inventory: **Flatpak**, **Snap**, **pipx**, **pip** and
   **npm** packages.
9. Mirrors the entire run to a log file and prints a summary of which sections ran and which
   packages failed. Downloaded tarballs and launchers are checksum-verified when a hash is known.

The inventory was collected on **2026-12-12** from a Pop!_OS 26.04 host using
`apt-mark showmanual`, `flatpak list`, `snap list`, `pipx list`, `pip list` and
`npm list -g`. Pop!_OS-only packages and everything already covered by the build environment
were filtered out.

---

## Highlights

| Feature | Description |
| --- | --- |
| **Fault tolerant** | No `set -e`. Each package is attempted individually; failures are logged, never fatal. |
| **Resumable** | Completed phases are tracked in a state directory and skipped on the next run. |
| **Idempotent** | Re-running is safe: already-installed packages and existing config are left alone. |
| **Dry run** | `--dry-run` shows the detected OS and every planned package list without changing anything. |
| **OS aware** | Detects Ubuntu, Pop!_OS, Linux Mint, Debian and `ID_LIKE` derivatives from `/etc/os-release`. |
| **Fully configurable** | Paths, versions, zram settings, git identity and feature toggles are all environment-overridable. |
| **Non-interactive friendly** | Uses `DEBIAN_FRONTEND=noninteractive`, conflict-safe dpkg options and retries. |
| **Integrity checks** | SHA-256 verification for the `make` tarball and optional verification for the `repo` launcher. |
| **Full run log** | All output is teed to `~/setup_run.log`, not only the failures. |
| **Self-diagnosing** | Ends with a summary plus `~/migration_failed_packages.log` for anything that was skipped. |

---

## Prerequisites

- A **Ubuntu-based system** (Ubuntu, Pop!_OS, Linux Mint) or a Debian derivative. A fresh
  install is the intended target.
- `bash`, `curl`, `sudo` (or run as `root`), and working internet access.
- An `apt`-compatible package manager with usable package lists.
- Enough disk space and time — this installs hundreds of packages and may run a full upgrade.

> The script does **not** require `lsb-release`/`lsb_release`; it parses `/etc/os-release`
> directly and continues even if that file is missing.

---

## Quick start — clone and run

```bash
# 1. Update system packages
sudo apt update

# 2. Install git
sudo apt install git -y

# 3. Clone this repository
git clone https://github.com/michaelowusuntim6/system_tools.git
cd system_tools

# 4. Make sure the script is executable (the executable bit is tracked, so this is usually a no-op)
chmod +x setup.sh

# 5. Preview what would happen — no changes are made
./setup.sh --dry-run

# 6. Run the full migration
./setup.sh
```

During the run:

- You will be prompted for your **`sudo` password** when root-owned operations are needed.
  Prefer running as a normal user (not `sudo ./setup.sh`) so `HOME` points at your account and
  files such as the failure log and `~/bin` land in the right place.
- Progress is printed with `==>` section headers and `OK` / `warn:` messages.
- The whole run can take a long time. When it finishes, **reboot** so kernel modules (zram),
  udev rules and `PATH` changes take effect.

To inspect what was skipped after the run:

```bash
cat ~/migration_failed_packages.log
```

---

## Command-line options

All options are optional — with no arguments the script performs the full migration.

| Option | Effect |
| --- | --- |
| `-f`, `--force` | Re-run phases that were already completed (see [resuming](#how-failures-resuming-and-dry-runs-work)). |
| `-n`, `--dry-run` | Print the detected OS and all planned package lists; make **no** changes. |
| `--no-upgrade` | Skip `apt full-upgrade`. |
| `--upgrade` | Run `apt full-upgrade` (default). |
| `--no-gh` | Skip GitHub CLI installation/setup. |
| `--no-make` | Skip building GNU make from source. |
| `--reset-state` | Delete the saved phase state and exit. The next normal run starts from scratch. |
| `-h`, `--help` | Show the built-in usage text and exit. |

Examples:

```bash
./setup.sh --dry-run                 # inspect the plan
./setup.sh --no-upgrade --no-make    # faster, less invasive run
./setup.sh --force                   # retry everything, including finished phases
./setup.sh --reset-state             # forget completed phases
```

---

## Configuration (environment variables)

Every default can be overridden by exporting a variable before running the script.

| Variable | Default | Purpose |
| --- | --- | --- |
| `LATEST_MAKE_VERSION` | `4.3` | Minimum GNU make version; a newer version is built from source if needed. |
| `STATE_DIR` | `${XDG_CACHE_HOME:-$HOME/.cache}/pop-to-ubuntu-migrate` | Directory holding per-phase completion markers. |
| `FAILED_LOG` | `$HOME/migration_failed_packages.log` | File receiving `<manager>: <package>` lines for every failure. |
| `GITHUB_CLI_KEYRING` | `/usr/share/keyrings/githubcli-archive-keyring.gpg` | GPG keyring for the upstream GitHub CLI apt repository. |
| `ADB_UDEV_RULES` | `/etc/udev/rules.d/51-android.rules` | Destination for the ADB udev rules. |
| `REPO_URL` | `https://storage.googleapis.com/git-repo-downloads/repo` | Source for the `repo` launcher. |
| `UDEV_RULES_URL` | `https://raw.githubusercontent.com/M0Rf30/android-udev-rules/master/51-android.rules` | Source for the ADB udev rules. |
| `FLATHUB_REPO_URL` | `https://dl.flathub.org/repo/flathub.flatpakrepo` | Flathub remote definition. |
| `JAVA_HOME_PATH` | *(empty — auto-detected)* | Explicit JDK home override. |
| `BIN_DIR` | `$HOME/bin` | Where the user-level `repo` copy is installed. |
| `WORK_DIR` | `$HOME/android/lineage` | LineageOS source working directory created by the script. |
| `GIT_EMAIL` | `you@example.com` | Git email used **only if none is configured globally**. |
| `GIT_NAME` | `Your Name` | Git name used **only if none is configured globally**. |
| `ZRAM_ALGO` | `zstd` | zram compression algorithm written to `/etc/default/zramswap`. |
| `ZRAM_PERCENT` | `200` | zram size as a percentage of RAM. |
| `ZRAM_PRIORITY` | `100` | zram swap priority. |
| `RUN_LOG` | `$HOME/setup_run.log` | File receiving the complete output of the run. |
| `MIN_FREE_MB` | `2048` | Minimum free megabytes on `/`; a lower value produces a warning. |
| `MAKE_SHA256` | *(pinned for `4.3`)* | Expected SHA-256 of the downloaded `make` tarball. |
| `REPO_SHA256` | *(empty — optional)* | Expected SHA-256 of the downloaded `repo` launcher. |
| `NO_COLOR` | *(unset)* | Set to any value to disable colored output. |
| `SUDO_ASKPASS` | *(unset)* | If set, `sudo -A` is used instead of interactive `sudo`. |

Example:

```bash
GIT_EMAIL=you@example.com GIT_NAME="Your Name" \
ZRAM_ALGO=zstd ZRAM_PERCENT=200 \
./setup.sh --no-upgrade
```

---

## What gets installed

| Manager / area | Count | Notes |
| --- | --- | --- |
| Base Android build packages | 88 | Compilers, 32-bit libs, `bison`, `flex`, `ccache`, `adb`, `fastboot`, `git`, … |
| Audited apt inventory | 280 | Manually-installed packages from the Pop!_OS host, deduplicated against the base set. |
| AOSP / LineageOS guide packages | 42 | Extras from the LineageOS 23.2 / AOSP guide; unavailable names are skipped. |
| Flatpak apps | 5 | `ai.jan.Jan`, `com.google.Chrome`, `com.visualstudio.code`, `org.gnome.Loupe`, `org.videolan.VLC`. |
| Snap apps | 0 | The audited host had no `snapd`; runtimes are excluded by design. |
| pipx apps | 1 | `huggingface-hub`. |
| pip packages | 117 | Names only — versions are intentionally not pinned. |
| npm global packages | 1 | `omniroute`. |

Additional configuration performed:

- Warns when free space on `/` is below `MIN_FREE_MB`, and mirrors all output into `RUN_LOG`.
- Checks availability of every apt candidate — base, audited and guide lists — silently skipping
  names that do not exist on the target release.
- Verifies the `make` tarball against a known SHA-256 (for the default version) and the `repo`
  launcher when `REPO_SHA256` is supplied; a mismatch skips that download.
- Adds the Flathub remote and installs the Flatpak apps above.
- Adds the upstream GitHub CLI apt repository if `gh` is not in the distro repositories.
- Writes `/etc/udev/rules.d/51-android.rules` and reloads udev.
- Builds GNU make from source into `/usr/local/bin/make` when the installed version is older
  than `LATEST_MAKE_VERSION`.
- Installs `repo` to `/usr/local/bin/repo` and `~/bin/repo`, and appends
  `export PATH="$HOME/bin:$PATH"` to `~/.profile`.
- Installs `openjdk-17-jdk`, exports `JAVA_HOME`, prepends `$JAVA_HOME/bin` to `PATH`, and
  switches the `java`/`javac` alternatives to 17 if needed.
- Creates `$WORK_DIR` (`~/android/lineage`) for your source tree.
- Sets global `git user.email` / `git user.name` **only when they are not already set**.
- Installs `zram-tools`, writes `/etc/default/zramswap`, and enables `zramswap.service`.

---

## How failures, resuming and dry runs work

### Failure handling

The script intentionally avoids `set -e`. Packages are installed **one at a time**; a failure
is appended to `$FAILED_LOG` as `<manager>: <package>` and the run continues. At the end you
get a summary with the failed count and the first 20 offending entries.

> Because the script always finishes with a successful status, the **exit code is not a
> reliable success indicator** — check `~/migration_failed_packages.log` instead.

Legacy package names that no longer exist on newer releases are skipped quietly during list
construction rather than being reported as failures.

### Resumable phases

Each successful phase writes a timestamp file into `$STATE_DIR`. On a later run a completed
phase is skipped with an `already done:` note. This makes interrupted runs cheap to resume.

```bash
./setup.sh --force        # rerun completed phases
./setup.sh --reset-state  # clear all markers, then run again from scratch
```

Note that `--force` also re-downloads/reinstalls tools such as `repo` and re-applies config.

### Dry run

`./setup.sh --dry-run` detects the OS, builds the package lists (including availability checks)
and prints them all. It creates no files, installs nothing and never asks for `sudo`.

---

## Verify the result

After the run (and a reboot):

```bash
make --version                          # should report >= 4.3
java -version                           # should report 17.x
repo --version                          # repo tool on PATH
gh --version                            # GitHub CLI
git config --global --get user.name
git config --global --get user.email
cat /proc/swaps                         # zram devices should be listed
cat ~/migration_failed_packages.log     # anything that was skipped
tail -n 50 ~/setup_run.log              # end of the full run log
```

If you plan to build LineageOS, your source tree directory is ready at:

```bash
cd ~/android/lineage
```

---

## Troubleshooting

| Symptom | What to do |
| --- | --- |
| `repo: command not found` | Open a new shell, or run `export PATH="$HOME/bin:$PATH"`. The script appends this to `~/.profile`. |
| Java is not version 17 | `sudo update-alternatives --config java` (and `javac`), or set `JAVA_HOME_PATH` and rerun with `--force`. |
| zram is not active | Reboot, or run `sudo systemctl enable --now zramswap.service`. |
| A phase says `already done` | Use `--force` to rerun it, or `--reset-state` to forget all phases. |
| ADB device not detected | Check `/etc/udev/rules.d/51-android.rules`; run `sudo udevadm control --reload-rules && sudo udevadm trigger`, then replug. |
| Many apt failures | Check the failure log; re-run with `--force`. Ensure package lists are current and no other package manager holds the apt lock. |
| `apt` lock messages | Wait for other package installs/updates to finish, then rerun. |
| Want to skip the invasive steps | Use `--no-upgrade --no-make` (and optionally `--no-gh`). |
| Want to know the plan first | `./setup.sh --dry-run`. |

---

## Safety notes and caveats

Please read this before running on a machine you care about.

- **This changes the system.** It performs `apt full-upgrade`, installs hundreds of packages,
  writes files under `/etc`, changes global git config and `~/.profile`, and enables a systemd
  service. A fresh Ubuntu-based installation is the intended target.
- **The inventory is a snapshot**, taken on Pop!_OS 26.04 on 2026-12-12. Package names are not
  pinned and availability varies between Ubuntu/Mint/Debian releases; unavailable names are
  skipped, not substituted.
- **`pip` installs use `--break-system-packages --ignore-installed`** to get around PEP 668.
  This can overwrite or shadow distro-managed Python packages. `pipx` is used for CLI apps where
  possible; prefer virtual environments for anything else.
- **`npm` installs use `--force`** and **`apt` uses `--force-overwrite` / `--force-confold`**
  so Pop!_OS-managed files can be replaced. Review the log if a package did not land as expected.
- **`SNAP_APPS` is intentionally empty** — the audited host had no `snapd`. Adding applications
  there is safe; runtime snaps are explicitly filtered out.
- **zram defaults are `zstd`, `200%` of RAM and priority `100`** — the same values are used by
  the code and shown in `--help`. Override `ZRAM_ALGO`, `ZRAM_PERCENT` and `ZRAM_PRIORITY` if you
  need different settings.
- **Remote-access tools are enabled** for build hosts; restrict SSH access with keys and a
  firewall before exposing the machine to a network.
- **Java 17 stays the default** even when other JDKs are present. Use `JAVA_HOME_PATH` if your
  target branch needs a different JDK.
- **Checksum verification is advisory**: a missing hash produces a warning, and a mismatch skips
  that download. Set `MAKE_SHA256` / `REPO_SHA256` to enforce it for other versions or URLs.
- **A successful exit code does not mean everything installed.** Always check the failure log.

---

## Repository layout

| File | Description |
| --- | --- |
| [`setup.sh`](setup.sh) | The complete migration / environment-setup script. |
| [`README.md`](README.md) | This documentation. |
| [`LICENSE`](LICENSE) | Apache License, Version 2.0. |
| [`.gitignore`](.gitignore) | Ignores local logs, phase state and editor/OS noise. |

---

## License

Licensed under the **Apache License, Version 2.0**. See [LICENSE](LICENSE) for the full text.

Copyright © 2026 Michael Owusu.
