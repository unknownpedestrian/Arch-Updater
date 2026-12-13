# Arch Updater

This repository contains a Bash script that performs a routine Arch Linux update workflow with a few convenience safeguards.

## What the script does

The script will:
- create a temporary inhibit on screen locking and sleep (systemd only)
- refresh the Arch keyring
- clear the package cache
- remove stale package downloads
- update core system packages via `pacman`
- update AUR packages if `yay` or `paru` is installed
- remove orphaned packages from both pacman and the AUR helper
- update Flatpak packages when `flatpak` is installed
- rebuild and recreate configured Docker Compose projects
- start the `reflector.service` if it exists (currently only SYSTEMD)
- optionally reboot after a successful update
- write actions and output to a log file

## Files

- `update-arch.sh` — the main update script
- `updater.conf` — updater settings and optional Docker Compose file list
- `update-arch.log` — stores update output when logging is enabled

## Usage

Run the script directly:

```bash
./update-arch.sh
```

To run it from any terminal with the `update` command, create a global symlink
from the project directory:

```bash
sudo ln -sfn "[project-location]/update-arch.sh" /usr/local/bin/update
```

After that, run the updater with:

```bash
update
```

Available options:

```bash
./update-arch.sh --dry-run
./update-arch.sh --no-reboot
./update-arch.sh --only-docker
./update-arch.sh --help
```

### Options

- `--dry-run` prints the commands that would run without changing the system
- `--no-reboot` skips the reboot prompt after the update completes
- `--only-docker` skips system updates and rebuilds only configured Docker
  Compose projects
- `--help` shows the usage message

### Configuration

The script looks for `updater.conf` next to `update-arch.sh` and prints its
location near the startup warning. The repository includes an example at
`updater.conf.example`; copy it to `updater.conf` to customize settings. When
the file is absent, the defaults below are used.

```conf
LOGGING=true
INHIBITOR=true
CLEAR_PACKAGE_CACHE=true
SKIP_AUR=false
SKIP_BROKEN_PACKAGES=true
REMOVE_ORPHANS=true
INTERACTIVE=false
BIG_SCARY_WARNING=true
COMPOSE_FILE=~/my/compose.yaml
```

- `LOGGING` writes output to `update-arch.log`.
- `INHIBITOR` prevents sleep and screen locking while the script runs, when
  `systemd-inhibit` is available.
- `CLEAR_PACKAGE_CACHE` clears pacman and AUR-helper caches.
- `SKIP_AUR` skips AUR package update checks, updates, cache cleaning, and
  orphan removal when set to `true`.
- `SKIP_BROKEN_PACKAGES` retries failed pacman/AUR updates while
  ignoring packages reported to break dependencies.
- `REMOVE_ORPHANS` removes orphaned pacman and AUR-helper packages.
- `INTERACTIVE` prompts before each action; answer yes (the default) to run it
  or no to skip it. Disabled by default to preserve automatic updates.
- `BIG_SCARY_WARNING` controls the elevated-privileges warning. It defaults to
  `true` and is automatically changed to `false` in `updater.conf` after the
  warning is shown. Set it back to `true` to display the warning again.
- Each `COMPOSE_FILE` adds a Docker Compose project to rebuild.

Boolean values must be `true` or `false`. `SKIP_AUR` defaults to `false` to
preserve the existing update behavior.

### Docker Compose rebuilds

The script automatically rebuilds and recreates each Compose project listed
with a `COMPOSE_FILE` entry in `updater.conf`. Relative paths are resolved from
the script's directory. Lines beginning with `#` or left blank are ignored.
For example:

```conf
COMPOSE_FILE=docker/my-app/compose.yaml
COMPOSE_FILE=/srv/containers/homepage/docker-compose.yml
```

For each configured project, the script runs `docker compose up -d --build
--pull always --force-recreate`. `--dry-run` prints these commands without
executing them.

## Requirements

This script is intended for Arch Linux systems and assumes:

- `sudo` is available and configured
- `pacman` is installed
- `yay` or `paru` may be installed for AUR updates
- `flatpak` may be installed for Flatpak updates

## Notes

- When `LOGGING=true`, the script creates `update-arch.log` next to itself.
- The script stops if `/var/lib/pacman/db.lck` exists and does not remove it.
- It prompts for a reboot by default when the update completes without failures.
- After the warning is shown, `BIG_SCARY_WARNING` is set to `false` in
  `updater.conf` so no acknowledgement lockfile is needed.

## Safety note

This script performs package management and can remove orphaned packages and clear caches. Review the script before running it on a system that you want to keep in a very specific state.
