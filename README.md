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
- `docker-rebuild.conf` — optional list of Docker Compose files to rebuild
- `update-arch.log` — created at runtime and stores the update output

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
./update-arch.sh --help
```

### Options

- `--dry-run` prints the commands that would run without changing the system
- `--no-reboot` skips the reboot prompt after the update completes
- `--help` shows the usage message

### Docker Compose rebuilds

The script automatically rebuilds and recreates the Compose projects listed in
`docker-rebuild.conf` next to the script. Add one Compose file path per line;
relative paths are resolved from the script's directory, and lines beginning
with `#` or left blank are ignored. An absent or empty config skips Docker
rebuilds. For example:

```conf
# Paths can be relative to this script or absolute.
docker/my-app/compose.yaml
/srv/containers/homepage/docker-compose.yml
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

- The script creates a log file in the same directory as the script named `update-arch.log`.
- It prompts for a reboot by default when the update completes without failures.
- a .lock file may be created named `.acknowledged-lock` after first run. this is needed to make sure the advisory is not shown multiple times.

## Safety note

This script performs package management and can remove orphaned packages and clear caches. Review the script before running it on a system that you want to keep in a very specific state.
