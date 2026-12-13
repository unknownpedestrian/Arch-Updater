#!/usr/bin/env bash
set -uo pipefail

# default variables
REBOOT_AFTER=true
DRY_RUN=false
ONLY_DOCKER=false
LOGGING=true
INHIBITOR=true
CLEAR_PACKAGE_CACHE=true
SKIP_AUR=false
SKIP_BROKEN_PACKAGES=true
REMOVE_ORPHANS=true
INTERACTIVE=false
BIG_SCARY_WARNING=true
SCRIPT_PATH="$(readlink -f "${BASH_SOURCE[0]}")"
SCRIPT_DIR="$(dirname "$SCRIPT_PATH")"
LOG_FILE="$SCRIPT_DIR/update-arch.log"
CONFIG_FILE="$SCRIPT_DIR/updater.conf"
PACMAN_LOCK_FILE="/var/lib/pacman/db.lck"
FAILED_STEPS=0
OFFICIAL_UPDATES=0
AUR_UPDATES=0
FLATPAK_UPDATES=0
IGNORED_PACKAGES=()
AUR_IGNORED_PACKAGES=()
COMPOSE_FILES=()

# set up cleanup for systemd-inhibit
INHIBITOR_PID=""
ACTIVE_COMMAND_PID=""
ACTIVE_OUTPUT_FILE=""
LOG_TEE_PID=""
cleanup_inhibitor() {
  local exit_status=$?

  if [[ "$DRY_RUN" == true ]]; then
    printf 'Dry run: system inhibitor was not started.\n'
  elif [[ -n "$INHIBITOR_PID" ]] && kill -0 "$INHIBITOR_PID" 2>/dev/null; then
    printf 'Terminating system inhibitor (PID %s)...\n' "$INHIBITOR_PID"
    kill "$INHIBITOR_PID" 2>/dev/null || true
    wait "$INHIBITOR_PID" 2>/dev/null || true
    printf 'System inhibitor (PID %s) terminated.\n' "$INHIBITOR_PID"
  else
    printf 'Inhibitor not running or already terminated.\n'
  fi

  if [[ -n "$LOG_TEE_PID" ]]; then
    exec 1>&- 2>&-
    wait "$LOG_TEE_PID" 2>/dev/null || true
  fi

  exit "$exit_status"
}
# Ask before a task only when interactive mode is enabled.
confirm_task() {
  local label="$1" answer

  [[ "$INTERACTIVE" == true ]] || return 0
  while true; do
    printf 'Run "%s"? [Y/n] ' "$label"
    if ! IFS= read -r answer; then
      echo
      echo "No response; skipping $label."
      return 1
    fi
    case "$answer" in
      ""|[Yy]|[Yy][Ee][Ss]) return 0 ;;
      [Nn]|[Nn][Oo])
        echo "Skipping $label."
        return 1
        ;;
      *) echo "Please answer y or n." ;;
    esac
  done
}
check_package_database_lock() {
  if [[ -e "$PACMAN_LOCK_FILE" ]]; then
    echo "Package database lock found at $PACMAN_LOCK_FILE." >&2
    echo "Another package manager may be running; stopping without removing the lock." >&2
    if [[ -n "$ACTIVE_OUTPUT_FILE" ]]; then
      rm -f -- "$ACTIVE_OUTPUT_FILE"
    fi
    exit 1
  fi
}
# handle interrupts
handle_signal() {
  local signal="$1" exit_status="$2"
  local proc_stat proc_stat_contents pid ppid parent child index
  local -a pending=("$BASHPID") descendants=() fields=()
  local -A children_by_parent=()

  trap '' INT TERM HUP
  printf '\nReceived SIG%s; forwarding it to subprocesses...\n' "$signal"

  # Signal descendants, not the process group, which may include the caller's shell.
  for proc_stat in /proc/[0-9]*/stat; do
    [[ -r "$proc_stat" ]] || continue
    IFS= read -r proc_stat_contents < "$proc_stat" || continue
    pid="${proc_stat#/proc/}"
    pid="${pid%/stat}"
    read -r -a fields <<< "${proc_stat_contents##*) }"
    ppid="${fields[1]-}"
    [[ -n "$ppid" ]] || continue
    children_by_parent["$ppid"]+="$pid "
  done

  for ((index = 0; index < ${#pending[@]}; index++)); do
    parent="${pending[index]}"
    for child in ${children_by_parent[$parent]-}; do
      descendants+=("$child")
      pending+=("$child")
    done
  done

  for pid in "${descendants[@]}"; do
    kill -s "$signal" "$pid" 2>/dev/null || true
  done

  if [[ -n "$ACTIVE_COMMAND_PID" ]]; then
    wait "$ACTIVE_COMMAND_PID" 2>/dev/null || true
  fi
  if [[ -n "$ACTIVE_OUTPUT_FILE" ]]; then
    rm -f -- "$ACTIVE_OUTPUT_FILE"
  fi

  exit "$exit_status"
}
trap 'handle_signal INT 130' INT
trap 'handle_signal TERM 143' TERM
trap 'handle_signal HUP 129' HUP
# make cleanup happen on exit
trap cleanup_inhibitor EXIT
# find a terminal emulator to run in if not running in one
if [[ ! -t 0 || ! -t 1 ]]; then
  for terminal in gnome-terminal x-terminal-emulator xfce4-terminal konsole kitty alacritty; do
    if command -v "$terminal" >/dev/null 2>&1; then
      case "$terminal" in
        # your favorite terminal here, add more if you want
        gnome-terminal)
          exec gnome-terminal -- bash -lc 'bash "$1" "${@:2}"; exit $?' _ "$0" "$@"
          ;;
        x-terminal-emulator|xfce4-terminal)
          exec "$terminal" -- bash -lc 'bash "$1" "${@:2}"; exit $?' _ "$0" "$@"
          ;;
        konsole)
          exec konsole -e bash -lc 'bash "$1" "${@:2}"; exit $?' _ "$0" "$@"
          ;;
        kitty)
          exec kitty bash -lc 'bash "$1" "${@:2}"; exit $?' _ "$0" "$@"
          ;;
        alacritty)
          exec alacritty -e bash -lc 'bash "$1" "${@:2}"; exit $?' _ "$0" "$@"
          ;;
      esac
    fi
  done

  echo "This script must be run from a terminal." >&2
  exit 1
fi
# command line arguments
for arg in "$@"; do
  case "$arg" in
    --no-reboot)
      REBOOT_AFTER=false
      ;;
    --dry-run)
      DRY_RUN=true
      REBOOT_AFTER=false
      ;;
    --only-docker)
      ONLY_DOCKER=true
      REBOOT_AFTER=false
      ;;
    --help)
      echo "Usage: $0 [--no-reboot] [--dry-run] [--only-docker]"
      exit 0
      ;;
    *)
      echo "Unknown option: $arg" >&2
      echo "Usage: $0 [--no-reboot] [--dry-run] [--only-docker]" >&2
      exit 1
      ;;
  esac
done

# Read only recognized settings rather than sourcing an executable shell file.
if [[ -f "$CONFIG_FILE" ]]; then
  while IFS= read -r entry || [[ -n "$entry" ]]; do
    entry="${entry#"${entry%%[![:space:]]*}"}"
    entry="${entry%"${entry##*[![:space:]]}"}"
    [[ -z "$entry" || "$entry" == \#* ]] && continue
    if [[ "$entry" != *=* ]]; then
      echo "Invalid config entry in $CONFIG_FILE: $entry" >&2
      exit 1
    fi

    key="${entry%%=*}"
    value="${entry#*=}"
    key="${key#"${key%%[![:space:]]*}"}"
    key="${key%"${key##*[![:space:]]}"}"
    value="${value#"${value%%[![:space:]]*}"}"
    value="${value%"${value##*[![:space:]]}"}"
    value="${value%%[[:space:]]#*}"
    value="${value%"${value##*[![:space:]]}"}"

    case "$key" in
      COMPOSE_FILE)
        [[ -n "$value" ]] && COMPOSE_FILES+=("$value")
        ;;
      LOGGING|INHIBITOR|CLEAR_PACKAGE_CACHE|SKIP_AUR|SKIP_BROKEN_PACKAGES|REMOVE_ORPHANS|INTERACTIVE|BIG_SCARY_WARNING)
        if [[ "$value" != "true" && "$value" != "false" ]]; then
          echo "Invalid value for $key in $CONFIG_FILE: expected true or false." >&2
          exit 1
        fi
        case "$key" in
          LOGGING) LOGGING="$value" ;;
          INHIBITOR) INHIBITOR="$value" ;;
          CLEAR_PACKAGE_CACHE) CLEAR_PACKAGE_CACHE="$value" ;;
          SKIP_AUR) SKIP_AUR="$value" ;;
          SKIP_BROKEN_PACKAGES) SKIP_BROKEN_PACKAGES="$value" ;;
          REMOVE_ORPHANS) REMOVE_ORPHANS="$value" ;;
          INTERACTIVE) INTERACTIVE="$value" ;;
          BIG_SCARY_WARNING) BIG_SCARY_WARNING="$value" ;;
        esac
        ;;
      *)
        echo "Unknown setting in $CONFIG_FILE: $key" >&2
        exit 1
        ;;
    esac
  done < "$CONFIG_FILE"
fi

acknowledge_warning() {
  local temp_file

  temp_file=$(mktemp "${CONFIG_FILE}.XXXXXX") || {
    echo "Could not create a temporary file to update $CONFIG_FILE." >&2
    return 1
  }

  if [[ -f "$CONFIG_FILE" ]]; then
    if ! awk '
      /^[[:space:]]*BIG_SCARY_WARNING[[:space:]]*=/ {
        print "BIG_SCARY_WARNING=false"
        found = 1
        next
      }
      { print }
      END {
        if (!found) print "BIG_SCARY_WARNING=false"
      }
    ' "$CONFIG_FILE" > "$temp_file"; then
      rm -f -- "$temp_file"
      echo "Could not update $CONFIG_FILE after displaying the warning." >&2
      return 1
    fi
    if ! chmod --reference="$CONFIG_FILE" "$temp_file"; then
      rm -f -- "$temp_file"
      echo "Could not preserve permissions while updating $CONFIG_FILE." >&2
      return 1
    fi
  elif ! printf 'BIG_SCARY_WARNING=false\n' > "$temp_file"; then
    rm -f -- "$temp_file"
    echo "Could not write $CONFIG_FILE after displaying the warning." >&2
    return 1
  fi

  if ! mv -f -- "$temp_file" "$CONFIG_FILE"; then
    rm -f -- "$temp_file"
    echo "Could not save the warning acknowledgement in $CONFIG_FILE." >&2
    return 1
  fi

  return 0
}

# make log file
if [[ "$LOGGING" == true ]]; then
  mkdir -p "$(dirname "$LOG_FILE")"
  printf 'Update log started: %s\n' "$(date '+%Y-%m-%d %H:%M:%S %Z')" > "$LOG_FILE"
  exec > >(tee -a "$LOG_FILE") 2>&1
  LOG_TEE_PID=$!
  echo "Log file: $LOG_FILE"
else
  echo "Logging is disabled."
fi
echo "Configuration file: $CONFIG_FILE"
check_package_database_lock

# try to prevent system sleep and screen locking
if [[ "$INHIBITOR" == false ]]; then
  echo "System inhibitor is disabled in the configuration."
elif command -v systemd-inhibit >/dev/null 2>&1; then
  if confirm_task "Starting system inhibitor"; then
    if [[ "$DRY_RUN" == true ]]; then
      echo "[DRY RUN] systemd-inhibit --what=idle:sleep:handle-lid-switch --why=\"Updates are in progress\" --mode=block sleep infinity"
    else
      systemd-inhibit --what=idle:sleep:handle-lid-switch \
        --why="Updates are in progress" --mode=block sleep infinity &
      INHIBITOR_PID=$!
      echo "systemd-inhibit started (PID $INHIBITOR_PID) to prevent sleep and screen locking."
    fi
  fi
else
  echo "systemd-inhibit is unavailable; screen locking and sleep may occur." >&2
fi

if [[ "$ONLY_DOCKER" == false ]]; then
  ## BIG SCARY WARNING
  if [[ "$DRY_RUN" == false && "$BIG_SCARY_WARNING" == true ]]; then
    echo
    echo "By running this script, you are granting it permission to execute"
    echo "commands with elevated privileges (sudo) as needed for system updates"
    echo
    echo "The script will prompt for your password."
    echo
    echo "If you do not wish to grant this permission, please exit the script now (Ctrl+C)."
    echo
    echo "By proceeding, you acknowledge that you understand the implications of"
    echo "granting elevated privileges and accept responsibility for any"
    echo "changes made to your system."
    echo
    echo "This warning will only be shown once."
    echo
    sleep 20
    check_package_database_lock
    if ! acknowledge_warning; then
      exit 1
    fi
  fi

  if [[ "$DRY_RUN" == false ]]; then
    # Cache the sudo credential once so all privileged commands can run without
    # prompting again for a password during the same session.
    sudo -v
  fi
fi

# Run commands asynchronously so Bash can handle signals while waiting.
# Background jobs inherit ignored SIGINT from Bash; reset it before exec.
run_interruptible() {
  local status

  check_package_database_lock
  env --default-signal=INT "$@" <&0 &
  ACTIVE_COMMAND_PID=$!
  wait "$ACTIVE_COMMAND_PID"
  status=$?
  ACTIVE_COMMAND_PID=""
  check_package_database_lock
  return "$status"
}

run_logged_command() {
  local output_file="$1" status
  shift

  check_package_database_lock
  ACTIVE_OUTPUT_FILE="$output_file"
  env --default-signal=INT bash -c '
    output_file=$1
    shift
    "$@" 2>&1 | tee "$output_file"
    exit "${PIPESTATUS[0]}"
  ' _ "$output_file" "$@" <&0 &
  ACTIVE_COMMAND_PID=$!
  wait "$ACTIVE_COMMAND_PID"
  status=$?
  ACTIVE_COMMAND_PID=""
  check_package_database_lock
  ACTIVE_OUTPUT_FILE=""
  return "$status"
}

# main loop
run_and_check() {
  local label="$1"
  shift

  check_package_database_lock
  echo
  echo "==> $label"

  if ! confirm_task "$label"; then
    return 0
  fi

  if [[ "$DRY_RUN" == true ]]; then
    local command
    printf -v command ' %s' "$@"
    echo "[DRY RUN]$command"
    return 0
  fi

  run_interruptible "$@"
  local status=$?

  if [[ "$status" -ne 0 ]]; then
    echo "!! FAILED: $label (exit code $status)"
    ((FAILED_STEPS += 1))
  fi

  return 0
}

# Rebuild and recreate Docker Compose projects listed in the adjacent config.
rebuild_docker_containers() {
  local entry compose_file

  if ((${#COMPOSE_FILES[@]} == 0)); then
    echo
    echo "==> No Docker Compose projects configured; skipping Docker rebuild."
    return 0
  fi

  for entry in "${COMPOSE_FILES[@]}"; do
    if [[ "$entry" == /* ]]; then
      compose_file="$entry"
    else
      compose_file="$SCRIPT_DIR/$entry"
    fi

    if [[ ! -f "$compose_file" ]]; then
      echo
      echo "==> Docker Compose file not found: $compose_file"
      ((FAILED_STEPS += 1))
      continue
    fi

    run_and_check "Rebuilding Docker Compose project from $entry" \
      docker compose -f "$compose_file" up -d --build --pull always --force-recreate
  done
}

# counter logic
count_updates() {
  local package_manager="$1"

  "$package_manager" -Qu 2>/dev/null | awk '/ -> / { count++ } END { print count + 0 }'
}

# Retry pacman once while ignoring packages it reports as breaking dependencies.
update_pacman_packages() {
  local output_file status
  local ignored_list

  echo
  echo "==> Updating system packages"

  if ! confirm_task "Updating system packages"; then
    return 0
  fi

  if [[ "$DRY_RUN" == true ]]; then
    echo "[DRY RUN] sudo pacman -Syu --noconfirm"
    return 0
  fi

  output_file=$(mktemp) || {
    echo "!! FAILED: Updating system packages (could not create temporary output file)"
    ((FAILED_STEPS += 1))
    return 0
  }

  run_logged_command "$output_file" sudo pacman -Syu --noconfirm
  status=$?

  if [[ "$status" -ne 0 && "$SKIP_BROKEN_PACKAGES" == true ]]; then
    mapfile -t IGNORED_PACKAGES < <(
      awk '
        / breaks dependency / {
          for (i = 1; i < NF; i++) {
            if ($i == "installing" || $i == "upgrading" || $i == "downgrading") {
              print $(i + 1)
              break
            }
          }
        }
      ' "$output_file" | sort -u
    )

    if ((${#IGNORED_PACKAGES[@]})); then
      echo
      printf 'Pacman reported dependency-breaking packages: %s\n' "${IGNORED_PACKAGES[*]}"
      echo "Retrying the system update with these packages ignored."
      local IFS=,
      ignored_list="${IGNORED_PACKAGES[*]}"

      run_logged_command "$output_file" sudo pacman -Syu --noconfirm --ignore "$ignored_list"
      status=$?
    fi
  fi

  rm -f "$output_file"

  if [[ "$status" -ne 0 ]]; then
    echo "!! FAILED: Updating system packages (exit code $status)"
    ((FAILED_STEPS += 1))
  fi

  return 0
}

# Retry the selected AUR helper once while ignoring reported dependency breakers.
update_aur_packages() {
  local output_file status ignored_list

  echo
  echo "==> Updating AUR packages"

  if ! confirm_task "Updating AUR packages"; then
    return 0
  fi

  if [[ "$DRY_RUN" == true ]]; then
    echo "[DRY RUN] $AUR_HELPER -Syu --noconfirm"
    return 0
  fi

  output_file=$(mktemp) || {
    echo "!! FAILED: Updating AUR packages (could not create temporary output file)"
    ((FAILED_STEPS += 1))
    return 0
  }

  run_logged_command "$output_file" "$AUR_HELPER" -Syu --noconfirm
  status=$?

  if [[ "$status" -ne 0 && "$SKIP_BROKEN_PACKAGES" == true ]]; then
    mapfile -t AUR_IGNORED_PACKAGES < <(
      awk '
        / breaks dependency / {
          for (i = 1; i < NF; i++) {
            if ($i == "installing" || $i == "upgrading" || $i == "downgrading") {
              print $(i + 1)
              break
            }
          }
        }
      ' "$output_file" | sort -u
    )

    if ((${#AUR_IGNORED_PACKAGES[@]})); then
      echo
      printf '%s reported dependency-breaking packages: %s\n' "$AUR_HELPER" "${AUR_IGNORED_PACKAGES[*]}"
      echo "Retrying the AUR update with these packages ignored."
      local IFS=,
      ignored_list="${AUR_IGNORED_PACKAGES[*]}"

      run_logged_command "$output_file" "$AUR_HELPER" -Syu --noconfirm --ignore "$ignored_list"
      status=$?
    fi
  fi

  rm -f "$output_file"

  if [[ "$status" -ne 0 ]]; then
    echo "!! FAILED: Updating AUR packages (exit code $status)"
    ((FAILED_STEPS += 1))
  fi

  return 0
}

# count flatpaks differently
count_flatpak_updates() {
  flatpak remote-ls --updates --app --columns=ref 2>/dev/null \
    | awk 'NF { count++ } END { print count + 0 }'
}

# reboot logic
check_for_reboot() {
  if [[ "$REBOOT_AFTER" == true ]]; then
    if (( FAILED_STEPS > 0 )); then
      echo
      if [[ "$LOGGING" == true ]]; then
        echo "Update completed with $FAILED_STEPS failed step(s). Review $LOG_FILE."
      else
        echo "Update completed with $FAILED_STEPS failed step(s). Logging is disabled."
      fi
    else
      echo
      echo "System update complete."
    fi

    if [[ "$LOGGING" == true ]]; then
      echo "Log file: $LOG_FILE"
    fi
    echo "Would you like to reboot now? [Y/n] (default: yes, timeout in 10s)"
    read -r -s -n 1 -t 10 answer || answer="y"
    case "$answer" in
      "")
        answer="y"
        ;;
    esac
    case "$answer" in
      [Yy]|[Yy][Ee][Ss])
        echo "Rebooting now..."
        check_package_database_lock
        sudo reboot
        ;;
      *)
        echo "Reboot skipped by user."
        ;;
    esac
  else
    echo
    if [[ "$DRY_RUN" == true ]]; then
      echo "Dry run complete. No system changes were made and reboot was skipped."
    else
      echo "System update complete. Reboot skipped because --no-reboot was used."
    fi
    if (( FAILED_STEPS > 0 )); then
      if [[ "$LOGGING" == true ]]; then
        echo "There were $FAILED_STEPS failed step(s). Review $LOG_FILE."
      else
        echo "There were $FAILED_STEPS failed step(s). Logging is disabled."
      fi
    fi
  fi
}
## ----- main script execution ------ ##
if [[ "$ONLY_DOCKER" == true ]]; then
  rebuild_docker_containers
else
# check for AUR helpers
if [[ "$SKIP_AUR" == true ]]; then
  AUR_HELPER=""
  echo
  echo "==> AUR updates and cleanup are disabled in the configuration."
elif command -v yay >/dev/null 2>&1 && command -v paru >/dev/null 2>&1; then
  AUR_HELPER=""
  echo
  echo "==> Multiple AUR helpers are installed; skipping AUR update."
  echo "    Manual intervention may be required because the helpers may conflict."
elif command -v yay >/dev/null 2>&1; then
  AUR_HELPER="yay"
elif command -v paru >/dev/null 2>&1; then
  AUR_HELPER="paru"
else
  AUR_HELPER=""
  echo
  echo "==> No AUR helper is installed; skipping AUR update."
fi

if [[ "$DRY_RUN" == true ]]; then
  echo "[DRY RUN] pacman -Qu"
else
  check_package_database_lock
  OFFICIAL_UPDATES=$(count_updates pacman) # update counter
  check_package_database_lock
fi

if [[ -n "$AUR_HELPER" ]]; then
  if [[ "$DRY_RUN" == true ]]; then
    echo "[DRY RUN] $AUR_HELPER -Qu"
  else
    check_package_database_lock
    AUR_UPDATES=$(count_updates "$AUR_HELPER") # update counter
    check_package_database_lock
  fi
fi

run_and_check "Refreshing Arch keyring" sudo pacman -Sy --noconfirm archlinux-keyring

if [[ "$CLEAR_PACKAGE_CACHE" == true ]]; then
  run_and_check "Cleaning package cache" sudo pacman -Scc --noconfirm
  # remove packages that pacman misses (hotfix)
  run_and_check "Tidying package cache" sudo rm -rf /var/cache/pacman/pkg/download* 2>/dev/null || true
else
  echo
  echo "==> Package cache cleaning is disabled in the configuration."
fi

update_pacman_packages

if [[ -n "$AUR_HELPER" ]]; then
  if [[ "$CLEAR_PACKAGE_CACHE" == true ]]; then
    run_and_check "Cleaning $AUR_HELPER cache" "$AUR_HELPER" -Scc --noconfirm
  fi
  update_aur_packages
fi
# map unused orphans (pacman)
if [[ "$REMOVE_ORPHANS" == true ]]; then
  if [[ "$DRY_RUN" == true ]]; then
    echo
    echo "==> Checking for orphaned pacman packages"
    echo "[DRY RUN] pacman -Qdtq"
    run_and_check "Removing orphaned pacman packages if any are found" \
      sudo pacman -Rns --noconfirm "[packages returned by pacman -Qdtq]"
  else
    check_package_database_lock
    mapfile -t pacman_orphans < <(pacman -Qdtq 2>/dev/null || true)
    if ((${#pacman_orphans[@]})); then
      # clean orphans
      run_and_check "Removing orphaned pacman packages" sudo pacman -Rns --noconfirm "${pacman_orphans[@]}"
    else
      echo
      echo "==> No orphaned pacman packages found."
    fi
  fi
else
  echo
  echo "==> Orphan removal is disabled in the configuration."
fi
# map unused orphans (AUR)
if [[ "$REMOVE_ORPHANS" == true && -n "$AUR_HELPER" ]]; then
  if [[ "$DRY_RUN" == true ]]; then
    echo
    echo "==> Checking for orphaned $AUR_HELPER packages"
    echo "[DRY RUN] $AUR_HELPER -Qdtq"
    run_and_check "Removing orphaned $AUR_HELPER packages if any are found" \
      "$AUR_HELPER" -Rns --noconfirm "[packages returned by $AUR_HELPER -Qdtq]"
  else
    check_package_database_lock
    mapfile -t aur_orphans < <("$AUR_HELPER" -Qdtq 2>/dev/null || true)
    if ((${#aur_orphans[@]})); then
      # clean orphans
      run_and_check "Removing orphaned $AUR_HELPER packages" "$AUR_HELPER" -Rns --noconfirm "${aur_orphans[@]}"
    else
      echo
      echo "==> No orphaned $AUR_HELPER packages found."
    fi
  fi
fi
# flapak 
if command -v flatpak >/dev/null 2>&1; then
  if [[ "$DRY_RUN" == true ]]; then
    echo "[DRY RUN] flatpak remote-ls --updates --app --columns=ref"
  else
    FLATPAK_UPDATES=$(count_flatpak_updates) # update counter
  fi
  run_and_check "Updating Flatpak applications" flatpak update --noninteractive
else
  echo
  echo "==> flatpak is not installed; skipping Flatpak update."
fi
# rebuild configured Docker Compose projects
rebuild_docker_containers
# reflector
if [[ "$DRY_RUN" == true ]]; then
  echo "[DRY RUN] systemctl list-unit-files reflector.service"
  run_and_check "Starting reflector service if installed" sudo systemctl start reflector.service
elif systemctl list-unit-files reflector.service >/dev/null 2>&1; then
  run_and_check "Starting reflector service" sudo systemctl start reflector.service
else
  echo
  echo "==> reflector.service not found; skipping service start."
fi
fi
## ----- main script execution end ------ ##

if (( FAILED_STEPS > 0 )); then
  echo
  if [[ "$LOGGING" == true ]]; then
    echo "Script finished with $FAILED_STEPS failed step(s). See $LOG_FILE for details."
  else
    echo "Script finished with $FAILED_STEPS failed step(s)."
  fi
fi
# print summary of updates
echo
if [[ "$ONLY_DOCKER" == true ]]; then
  echo "Docker-only run complete."
elif [[ "$DRY_RUN" == true ]]; then
  echo "Update counts were not queried during the dry run."
else
  echo "Packages selected for upgrade: $((OFFICIAL_UPDATES + AUR_UPDATES + FLATPAK_UPDATES))"
  echo "  Official repository packages: $OFFICIAL_UPDATES"
  echo "  AUR packages: $AUR_UPDATES"
  echo "  Flatpak applications: $FLATPAK_UPDATES"
fi
if [[ "$ONLY_DOCKER" == false ]]; then
  if ((${#IGNORED_PACKAGES[@]})); then
    echo "Packages ignored by pacman due to dependency breaks: ${IGNORED_PACKAGES[*]}"
  else
    echo "Packages ignored by pacman due to dependency breaks: none"
  fi
  if ((${#AUR_IGNORED_PACKAGES[@]})); then
    echo "Packages ignored by $AUR_HELPER due to dependency breaks: ${AUR_IGNORED_PACKAGES[*]}"
  else
    echo "Packages ignored by AUR helper due to dependency breaks: none"
  fi
fi
# finish up
if [[ "$ONLY_DOCKER" == false ]]; then
  check_for_reboot
fi
