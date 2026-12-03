# updatebtw custom actions module
# shellcheck shell=bash
#
# Custom actions are commands that run at the end of every system update.
# They are stored as NUL-separated files in a root-only directory. Each file
# records the identity the action runs as, followed by the argv array.
#
# Actions added through `sudo updatebtw custom ...` run as the invoking user.
# Actions added by root directly run as root. Commands are always executed
# directly (never through a shell), so shell metacharacters are literal data.

UPDATERBTW_ACTIONS_DIR="${UPDATERBTW_ACTIONS_DIR:-/etc/updatebtw/actions.d}"
# Running via sudo — ignore user-supplied actions directory override. A user
# who can invoke `sudo updatebtw` could otherwise point the directory at a
# location they control and inject a root action.
if [ -n "${SUDO_USER:-}${SUDO_UID:-}" ] && [ "$UPDATERBTW_ACTIONS_DIR" != "/etc/updatebtw/actions.d" ]; then
  UPDATERBTW_ACTIONS_DIR="/etc/updatebtw/actions.d"
fi

_ACTION_SAFE_PATH="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"
_UPDATERBTW_ACTION_MAX_ARGS=64
_UPDATERBTW_ACTION_MAX_ARG_LEN=4096
_UPDATERBTW_ACTION_MAX_BYTES=65536
_UPDATERBTW_ACTION_TIMEOUT="${UPDATEBTW_ACTION_TIMEOUT:-600}"

_action_validate_run_as() {
  local user="$1"
  [ -n "$user" ] && [ "${#user}" -le 64 ] || return 1
  case "$user" in
    root) return 0 ;;
    [!a-zA-Z0-9_]*|*[!a-zA-Z0-9_-]*) return 1 ;;
  esac
  return 0
}

# Determine the identity a newly added action should run as. A non-root user
# invoking updatebtw through sudo owns the action; actual root owns root
# actions. This prevents `sudo updatebtw custom ...` from becoming a way to
# schedule arbitrary code as root.
_action_run_as_identity() {
  local user="${SUDO_USER:-}" sudo_uid="${SUDO_UID:-}" uid

  # sudo sets SUDO_USER and SUDO_UID together. Prefer the numeric UID and
  # require the name to agree, so a caller-supplied environment cannot name a
  # different account (or root) than the one sudo actually authenticated.
  if [ -n "$sudo_uid" ]; then
    case "$sudo_uid" in
      ''|*[!0-9]*)
        echo "updatebtw: invalid SUDO_UID, refusing" >&2
        return 1
        ;;
    esac
    # UIDs are at most 10 decimal digits (32-bit). Reject absurd values before
    # arithmetic, where a huge number could wrap around to 0.
    if [ "${#sudo_uid}" -gt 10 ]; then
      echo "updatebtw: invalid SUDO_UID, refusing" >&2
      return 1
    fi
    if [ "$sudo_uid" = "0" ]; then
      if [ -n "$user" ] && [ "$user" != "root" ]; then
        echo "updatebtw: SUDO_USER and SUDO_UID do not match, refusing" >&2
        return 1
      fi
      printf 'root\n'
      return 0
    fi
    if [ -z "$user" ]; then
      user="$(getent passwd "$sudo_uid" 2>/dev/null | cut -d: -f1)"
    fi
    if [ -z "$user" ] || [ "$user" = "root" ]; then
      echo "updatebtw: cannot determine the invoking user, refusing" >&2
      return 1
    fi
    uid="$(getent passwd "$user" 2>/dev/null | cut -d: -f3)"
    if [ "$uid" != "$sudo_uid" ]; then
      echo "updatebtw: SUDO_USER and SUDO_UID do not match, refusing" >&2
      return 1
    fi
    printf '%s\n' "$user"
    return 0
  fi

  if [ -n "$user" ] && [ "$user" != "root" ]; then
    printf '%s\n' "$user"
  else
    printf 'root\n'
  fi
}

# Load a non-root user's passwd fields into _ACTION_USER_UID/HOME/SHELL.
_action_load_user() {
  local user="$1" entry uid home shell
  _action_validate_run_as "$user" || return 1
  [ "$user" != "root" ] || return 1
  entry="$(getent passwd "$user" 2>/dev/null)" || return 1
  [ -n "$entry" ] || return 1
  uid="$(printf '%s\n' "$entry" | cut -d: -f3)"
  home="$(printf '%s\n' "$entry" | cut -d: -f6)"
  shell="$(printf '%s\n' "$entry" | cut -d: -f7)"
  case "$uid" in
    ''|*[!0-9]*) return 1 ;;
  esac
  # A non-root name that resolves to uid 0 would be a root alias. Refuse it.
  [ "$uid" != "0" ] || return 1
  case "$home" in
    /*) ;;
    *) return 1 ;;
  esac
  case "$home" in
    *[[:cntrl:]]*) return 1 ;;
  esac
  [ -n "$shell" ] || shell="/bin/sh"
  case "$shell" in
    /*) ;;
    *) shell="/bin/sh" ;;
  esac
  _ACTION_USER_UID="$uid"
  _ACTION_USER_HOME="$home"
  _ACTION_USER_SHELL="$shell"
  return 0
}

_action_validate_argv() {
  [ "$#" -ge 1 ] || { echo "updatebtw: custom action has no command" >&2; return 1; }
  [ "$#" -le "$_UPDATERBTW_ACTION_MAX_ARGS" ] || {
    echo "updatebtw: custom action has too many arguments (max $_UPDATERBTW_ACTION_MAX_ARGS)" >&2
    return 1
  }

  local arg
  for arg in "$@"; do
    if [ "${#arg}" -gt "$_UPDATERBTW_ACTION_MAX_ARG_LEN" ]; then
      echo "updatebtw: custom action argument is too long (max $_UPDATERBTW_ACTION_MAX_ARG_LEN bytes)" >&2
      return 1
    fi
    case "$arg" in
      *[[:cntrl:]]*)
        echo "updatebtw: custom action arguments must not contain control characters" >&2
        return 1
        ;;
    esac
  done

  [ -n "$1" ] || { echo "updatebtw: custom action command must not be empty" >&2; return 1; }
  return 0
}

# Digest over the run-as identity and the argv array. The filename is the
# digest, so a modified action file fails integrity checking.
_action_digest() {
  local arg
  {
    for arg in "$@"; do
      printf '%s\0' "$arg"
    done
  } | sha256sum | awk '{print $1}'
}

# Verify that a path and every parent directory are root-owned and are not
# group/world writable. This prevents root from executing a binary that an
# unprivileged user can replace between updates.
_action_trusted_path() {
  local cur="$1" uid perms group_digit other_digit
  case "$cur" in
    /*) ;;
    *) return 1 ;;
  esac
  case "$cur" in
    *[[:cntrl:]]*) return 1 ;;
  esac

  while [ -n "$cur" ] && [ "$cur" != "/" ]; do
    [ -e "$cur" ] || return 1
    uid="$(stat -c '%u' -- "$cur" 2>/dev/null)" || return 1
    [ "$uid" = "0" ] || return 1
    perms="$(stat -c '%a' -- "$cur" 2>/dev/null)" || return 1
    case "$perms" in
      ''|*[!0-7]*) return 1 ;;
    esac
    [ "${#perms}" -ge 3 ] || return 1
    group_digit="${perms: -2:1}"
    other_digit="${perms: -1:1}"
    case "${group_digit}${other_digit}" in
      *[2367]*) return 1 ;;
    esac
    cur="$(dirname -- "$cur")"
  done
  return 0
}

_action_verify_exec_path() {
  local stored="$1" real
  case "$stored" in
    /*) ;;
    *) return 1 ;;
  esac
  real="$(readlink -f -- "$stored" 2>/dev/null)" || return 1
  [ -n "$real" ] || return 1
  [ -f "$real" ] && [ -x "$real" ] || return 1
  _action_trusted_path "$real"
}

# A user-run action executes with that user's own privileges, so it needs no
# executable ownership checks: running it is no more powerful than the user
# running the same command in their shell. Only root-run actions are restricted
# to root-owned, non-writable paths.
_action_verify_user_exec_path() {
  local stored="$1"
  case "$stored" in
    /*) ;;
    *) return 1 ;;
  esac
  [ -f "$stored" ] && [ -x "$stored" ]
}

# Resolve a command name to a canonical absolute path and verify it is safe
# to execute as root. Bare names are looked up in a fixed system PATH only,
# never in the invoking user's PATH.
_action_resolve_exec() {
  local cmd="$1" resolved real
  case "$cmd" in
    /*) resolved="$cmd" ;;
    *)
      # type -P forces a PATH lookup, ignoring shell functions and builtins.
      # Accepting a function here would let the caller's shell decide what
      # "root" executes.
      resolved="$(PATH="$_ACTION_SAFE_PATH" type -P -- "$cmd" 2>/dev/null)" || return 1
      case "$resolved" in
        /*) ;;
        *) return 1 ;;
      esac
      ;;
  esac

  real="$(readlink -f -- "$resolved" 2>/dev/null)" || return 1
  [ -n "$real" ] || return 1
  [ -f "$real" ] && [ -x "$real" ] || return 1
  _action_trusted_path "$real" || {
    echo "updatebtw: refusing to run '$cmd': executable or its directory is writable by an unprivileged user" >&2
    return 1
  }
  printf '%s\n' "$real"
}

# Resolve a command for a non-root user using that user's login shell PATH.
# The lookup itself runs as the user, never as root.
_action_resolve_user_exec() {
  local user="$1" cmd="$2" resolved output runuser_bin env_bin timeout_bin setsid_bin shell_bin

  _action_load_user "$user" || {
    echo "updatebtw: user '$user' does not exist" >&2
    return 1
  }

  case "$cmd" in
    /*) resolved="$cmd" ;;
    *)
      runuser_bin="$(_action_resolve_exec runuser 2>/dev/null)" || {
        echo "updatebtw: runuser is required to resolve commands for user '$user'" >&2
        return 1
      }
      env_bin="$(_action_resolve_exec env 2>/dev/null)" || return 1
      timeout_bin="$(_action_resolve_exec timeout 2>/dev/null)" || return 1
      setsid_bin="$(_action_resolve_exec setsid 2>/dev/null)" || {
        echo "updatebtw: setsid is required to resolve commands for user '$user'" >&2
        return 1
      }

      shell_bin="$_ACTION_USER_SHELL"
      [ -x "$shell_bin" ] || {
        echo "updatebtw: login shell '$shell_bin' for user '$user' is not executable" >&2
        return 1
      }

      # Use the user's own login shell so its configuration (PATH,
      # fish_user_paths, aliases) is applied — a fish user's PATH is not
      # visible to bash. The script below is valid in bash, zsh, fish, and
      # POSIX sh: it prints markers around `command -v --`, with no
      # shell-specific syntax such as $(...). This runs as the target user,
      # never as root.
      #
      # Run under `setsid` so the shell has no controlling terminal: `timeout`
      # puts the command in its own background process group, and an
      # interactive shell that touches the controlling terminal would receive
      # SIGTTOU/SIGTTIN and stop, hanging the update. -k sends SIGKILL if the
      # command stops anyway; stdin comes from /dev/null so it never reads the
      # caller's terminal.
      # shellcheck disable=SC2016 # expanded by the target user's shell.
      output="$("$setsid_bin" "$timeout_bin" -k 5 15 "$runuser_bin" -u "$user" -- "$env_bin" -i \
        "HOME=$_ACTION_USER_HOME" \
        "USER=$user" \
        "LOGNAME=$user" \
        "SHELL=$shell_bin" \
        "PATH=$_ACTION_SAFE_PATH" \
        "UPDATEBTW_RESOLVE_CMD=$cmd" \
        "$shell_bin" -lic \
'printf "%s\n" "__UPDATEBTW_CMD__"
command -v -- "$UPDATEBTW_RESOLVE_CMD" 2>/dev/null
printf "%s\n" "__UPDATEBTW_END__"' \
        < /dev/null 2>/dev/null)" || true

      resolved=""
      case "$output" in
        *__UPDATEBTW_CMD__*__UPDATEBTW_END__*)
          resolved="${output#*__UPDATEBTW_CMD__}"
          resolved="${resolved%%__UPDATEBTW_END__*}"
          # Trim the newlines around the markers so only the path remains.
          resolved="${resolved#"${resolved%%[![:space:]]*}"}"
          resolved="${resolved%"${resolved##*[![:space:]]}"}"
          ;;
      esac

      [ -n "$resolved" ] || {
        echo "updatebtw: command '$cmd' not found in PATH for user '$user'" >&2
        return 1
      }
      ;;
  esac

  # Store the path as found rather than canonicalizing it. User actions run
  # with the user's own privileges, so following a symlink at run time is no
  # more powerful than the user running the same command; keeping the symlink
  # means tools that repoint a versioned binary (e.g. claude, opencode) keep
  # working after they self-update.
  case "$resolved" in
    /*) ;;
    *) return 1 ;;
  esac
  [ -f "$resolved" ] && [ -x "$resolved" ] || return 1
  printf '%s\n' "$resolved"
}

# Best-effort resolution for `custom remove`. Root commands are canonicalized;
# user commands keep the path as found (symlinks are not resolved). The binary
# may already be uninstalled, in which case the original path is kept.
_action_canonicalize_for_removal() {
  local user="$1" cmd="$2" resolved real
  case "$cmd" in
    /*) resolved="$cmd" ;;
    *)
      if [ "$user" = "root" ]; then
        resolved="$(PATH="$_ACTION_SAFE_PATH" type -P -- "$cmd" 2>/dev/null)" || resolved=""
      elif _action_load_user "$user" 2>/dev/null; then
        resolved="$(_action_resolve_user_exec "$user" "$cmd" 2>/dev/null)" || resolved=""
      else
        resolved=""
      fi
      ;;
  esac
  if [ -n "$resolved" ]; then
    real="$(readlink -f -- "$resolved" 2>/dev/null)" || real=""
    [ -n "$real" ] && resolved="$real"
  fi
  [ -n "$resolved" ] || resolved="$cmd"
  printf '%s\n' "$resolved"
}

# Parse the CLI command form into the global _ACTION_ARGS array.
#
# A single argument is word-split on whitespace (so `custom "opencode update"`
# works). Multiple arguments are stored exactly as supplied, which is the way
# to pass arguments containing spaces. No shell quoting or expansion occurs.
_action_parse_command() {
  _ACTION_ARGS=()
  if [ "$#" -eq 0 ]; then
    echo "updatebtw: custom action command required" >&2
    return 1
  fi

  local -a argv=()
  if [ "$#" -eq 1 ]; then
    read -r -a argv <<< "$1"
  else
    argv=("$@")
  fi

  _action_validate_argv "${argv[@]}" || return 1
  _ACTION_ARGS=("${argv[@]}")
}

_action_ensure_dir() {
  local dir="$UPDATERBTW_ACTIONS_DIR"

  [ -L "$dir" ] && { echo "updatebtw: actions directory is a symlink, refusing" >&2; return 1; }

  if [ ! -d "$dir" ]; then
    mkdir -p -- "$dir" || return 1
  fi

  [ -L "$dir" ] && { echo "updatebtw: actions directory is a symlink, refusing" >&2; return 1; }
  [ -d "$dir" ] || { echo "updatebtw: actions path is not a directory" >&2; return 1; }

  chmod 700 -- "$dir" || return 1

  local uid
  uid="$(stat -c '%u' -- "$dir" 2>/dev/null)" || return 1
  [ "$uid" = "0" ] || { echo "updatebtw: actions directory is not owned by root" >&2; return 1; }

  _action_trusted_path "$dir" || {
    echo "updatebtw: actions directory is not in a root-owned, non-writable location" >&2
    return 1
  }

  return 0
}

_action_display() {
  local out="" arg
  for arg in "$@"; do
    out="${out}$(printf '%q' "$arg") "
  done
  printf '%s\n' "${out% }"
}

# Load an action file into _ACTION_RUN_AS and _ACTION_ARGS. Rejects symlinks,
# unsafe ownership or permissions, oversized files, malformed fields, and
# content whose digest does not match the filename.
_action_load() {
  local file="$1"
  _ACTION_ARGS=()
  _ACTION_RUN_AS=""

  case "$file" in
    *.action) ;;
    *) return 1 ;;
  esac
  local base="${file##*/}"
  local id="${base%.action}"
  [[ "$id" =~ ^[0-9a-f]{64}$ ]] || return 1

  [ -L "$file" ] && { echo "updatebtw: custom action $file is a symlink, refusing" >&2; return 1; }
  # Refuse FIFOs, devices, and directories before opening: reading a FIFO can
  # block the update indefinitely.
  [ -f "$file" ] || { echo "updatebtw: custom action $file is not a regular file" >&2; return 1; }
  # Scope the stderr redirect to the group: `exec 9< file 2>/dev/null` alone
  # would redirect this shell's stderr permanently.
  if ! { exec 9< "$file"; } 2>/dev/null; then
    return 1
  fi

  local fd_target real_path perms uid size
  if [ ! -f /proc/self/fd/9 ]; then
    echo "updatebtw: custom action $file is not a regular file" >&2
    exec 9<&-
    return 1
  fi
  fd_target="$(readlink /proc/self/fd/9 2>/dev/null)" || { exec 9<&-; return 1; }
  real_path="$(readlink -f /proc/self/fd/9 2>/dev/null)" || { exec 9<&-; return 1; }
  if [ "$fd_target" != "$real_path" ]; then
    echo "updatebtw: custom action $file is a symlink, refusing" >&2
    exec 9<&-
    return 1
  fi

  perms="$(stat -L -c '%a' /proc/self/fd/9 2>/dev/null)" || { exec 9<&-; return 1; }
  case "$perms" in
    600|400) ;;
    *)
      echo "updatebtw: custom action $file has unsafe permissions ($perms), expected 600 or 400" >&2
      exec 9<&-
      return 1
      ;;
  esac

  uid="$(stat -L -c '%u' /proc/self/fd/9 2>/dev/null)" || { exec 9<&-; return 1; }
  if [ "$uid" != "0" ]; then
    echo "updatebtw: custom action $file is not owned by root" >&2
    exec 9<&-
    return 1
  fi

  size="$(stat -L -c '%s' /proc/self/fd/9 2>/dev/null)" || { exec 9<&-; return 1; }
  case "$size" in
    ''|*[!0-9]*) exec 9<&-; return 1 ;;
  esac
  if [ "$size" -gt "$_UPDATERBTW_ACTION_MAX_BYTES" ]; then
    echo "updatebtw: custom action $file is too large" >&2
    exec 9<&-
    return 1
  fi

  local field
  local -a fields=()
  while IFS= read -r -d '' field <&9; do
    fields+=("$field")
  done
  exec 9<&-

  if [ "${#fields[@]}" -lt 2 ]; then
    echo "updatebtw: custom action $file is malformed" >&2
    return 1
  fi

  _ACTION_RUN_AS="${fields[0]}"
  _ACTION_ARGS=("${fields[@]:1}")

  _action_validate_run_as "$_ACTION_RUN_AS" || {
    echo "updatebtw: custom action $file has an invalid run-as user" >&2
    _ACTION_ARGS=()
    _ACTION_RUN_AS=""
    return 1
  }
  _action_validate_argv "${_ACTION_ARGS[@]}" || return 1

  local actual
  actual="$(_action_digest "${fields[@]}")" || return 1
  if [ "$actual" != "$id" ]; then
    echo "updatebtw: custom action $file failed integrity check" >&2
    _ACTION_ARGS=()
    _ACTION_RUN_AS=""
    return 1
  fi

  return 0
}

custom_add() {
  _action_parse_command "$@" || return 1

  local run_as resolved
  run_as="$(_action_run_as_identity)" || return 1
  _action_validate_run_as "$run_as" || {
    echo "updatebtw: invalid custom action identity: $run_as" >&2
    return 1
  }

  if [ "$run_as" = "root" ]; then
    resolved="$(_action_resolve_exec "${_ACTION_ARGS[0]}")" || return 1
  else
    resolved="$(_action_resolve_user_exec "$run_as" "${_ACTION_ARGS[0]}")" || return 1
  fi
  _ACTION_ARGS[0]="$resolved"
  # Re-validate the resolved path: for user actions it comes from the user's
  # login shell and could contain control characters.
  _action_validate_argv "${_ACTION_ARGS[@]}" || return 1

  local id target tmp
  id="$(_action_digest "$run_as" "${_ACTION_ARGS[@]}")" || return 1
  [[ "$id" =~ ^[0-9a-f]{64}$ ]] || return 1

  _action_ensure_dir || return 1
  target="$UPDATERBTW_ACTIONS_DIR/$id.action"

  [ -L "$target" ] && { echo "updatebtw: $target is a symlink, refusing" >&2; return 1; }
  if [ -e "$target" ]; then
    [ -f "$target" ] || { echo "updatebtw: $target is not a regular file, refusing" >&2; return 1; }
    echo "Custom action already exists for $run_as: $(_action_display "${_ACTION_ARGS[@]}")"
    return 0
  fi

  tmp="$(mktemp "$UPDATERBTW_ACTIONS_DIR/.action.XXXXXX")" || return 1
  if [ -L "$tmp" ] || [ ! -f "$tmp" ]; then
    rm -f -- "$tmp"
    echo "updatebtw: temp action file is not a regular file" >&2
    return 1
  fi
  if ! chmod 600 -- "$tmp"; then
    rm -f -- "$tmp"
    return 1
  fi
  if [ "$(id -u)" -eq 0 ]; then
    if ! chown root:root -- "$tmp"; then
      rm -f -- "$tmp"
      echo "updatebtw: failed to set ownership on temp action file" >&2
      return 1
    fi
  else
    rm -f -- "$tmp"
    echo "updatebtw: custom actions require root" >&2
    return 1
  fi

  local arg
  {
    printf '%s\0' "$run_as"
    for arg in "${_ACTION_ARGS[@]}"; do
      printf '%s\0' "$arg"
    done
  } > "$tmp" || { rm -f -- "$tmp"; return 1; }

  local size
  size="$(stat -c '%s' -- "$tmp" 2>/dev/null)" || { rm -f -- "$tmp"; return 1; }
  case "$size" in
    ''|*[!0-9]*) rm -f -- "$tmp"; return 1 ;;
  esac
  if [ "$size" -gt "$_UPDATERBTW_ACTION_MAX_BYTES" ]; then
    rm -f -- "$tmp"
    echo "updatebtw: custom action is too large" >&2
    return 1
  fi

  mv -f -- "$tmp" "$target" || { rm -f -- "$tmp"; return 1; }
  echo "Added custom action for $run_as: $(_action_display "${_ACTION_ARGS[@]}")"
}

# Find action files matching a run-as identity, command basename (or path),
# and arguments. Used to remove actions after the executable is gone.
_action_find_matching_files() {
  local run_as="$1" want_cmd="$2"
  shift 2
  local -a want_args=("$@")
  _ACTION_MATCHES=()

  [ -d "$UPDATERBTW_ACTIONS_DIR" ] || return 0
  [ -L "$UPDATERBTW_ACTIONS_DIR" ] && return 0

  local f i ok
  for f in "$UPDATERBTW_ACTIONS_DIR"/*.action; do
    [ -e "$f" ] || continue
    [ -L "$f" ] && continue
    _action_load "$f" 2>/dev/null || continue
    [ "$_ACTION_RUN_AS" = "$run_as" ] || continue
    [ "${#_ACTION_ARGS[@]}" -eq $(( ${#want_args[@]} + 1 )) ] || continue
    case "$want_cmd" in
      /*) [ "${_ACTION_ARGS[0]}" = "$want_cmd" ] || continue ;;
      *) [ "${_ACTION_ARGS[0]##*/}" = "$want_cmd" ] || continue ;;
    esac
    ok=true
    for i in "${!want_args[@]}"; do
      if [ "${_ACTION_ARGS[$((i + 1))]}" != "${want_args[$i]}" ]; then
        ok=false
        break
      fi
    done
    $ok || continue
    _ACTION_MATCHES+=("$f")
  done
  return 0
}

custom_remove() {
  if [ "$#" -eq 1 ] && [[ "$1" =~ ^[0-9a-f]{64}$ ]]; then
    local id="$1"
    _action_ensure_dir || return 1
    local target="$UPDATERBTW_ACTIONS_DIR/$id.action"
    [ -L "$target" ] && { echo "updatebtw: $target is a symlink, refusing" >&2; return 1; }
    [ -f "$target" ] || { echo "updatebtw: custom action not found: $id" >&2; return 1; }
    rm -f -- "$target" || return 1
    echo "Removed custom action: $id"
    return 0
  fi

  _action_parse_command "$@" || return 1

  local run_as
  run_as="$(_action_run_as_identity)" || return 1
  _action_validate_run_as "$run_as" || {
    echo "updatebtw: invalid custom action identity: $run_as" >&2
    return 1
  }
  if [ "$run_as" != "root" ] && ! _action_load_user "$run_as"; then
    echo "updatebtw: user '$run_as' does not exist" >&2
    return 1
  fi

  local original_cmd="${_ACTION_ARGS[0]}"
  local display
  display="$(_action_display "${_ACTION_ARGS[@]}")"

  local resolved id target
  resolved="$(_action_canonicalize_for_removal "$run_as" "$original_cmd")"
  [ -n "$resolved" ] || resolved="$original_cmd"
  _ACTION_ARGS[0]="$resolved"
  id="$(_action_digest "$run_as" "${_ACTION_ARGS[@]}")" || return 1
  [[ "$id" =~ ^[0-9a-f]{64}$ ]] || return 1

  _action_ensure_dir || return 1
  target="$UPDATERBTW_ACTIONS_DIR/$id.action"
  [ -L "$target" ] && { echo "updatebtw: $target is a symlink, refusing" >&2; return 1; }

  if [ -f "$target" ]; then
    rm -f -- "$target" || return 1
    echo "Removed custom action for $run_as: $(_action_display "${_ACTION_ARGS[@]}")"
    return 0
  fi

  # Fallback for uninstalled executables: match by basename and arguments.
  _action_find_matching_files "$run_as" "$original_cmd" "${_ACTION_ARGS[@]:1}"
  case "${#_ACTION_MATCHES[@]}" in
    0)
      echo "updatebtw: custom action not found for $run_as: $display" >&2
      return 1
      ;;
    1)
      rm -f -- "${_ACTION_MATCHES[0]}" || return 1
      echo "Removed custom action for $run_as: $display"
      ;;
    *)
      echo "updatebtw: multiple custom actions match; remove by id:" >&2
      local f
      for f in "${_ACTION_MATCHES[@]}"; do
        printf '  %s\n' "${f##*/}" >&2
      done
      return 1
      ;;
  esac
}

custom_list() {
  if [ -L "$UPDATERBTW_ACTIONS_DIR" ]; then
    echo "updatebtw: actions directory is a symlink, refusing" >&2
    return 1
  fi
  if [ ! -e "$UPDATERBTW_ACTIONS_DIR" ]; then
    echo "No custom actions configured."
    return 0
  fi
  if [ ! -d "$UPDATERBTW_ACTIONS_DIR" ]; then
    echo "updatebtw: actions path is not a directory" >&2
    return 1
  fi

  local found=false f
  for f in "$UPDATERBTW_ACTIONS_DIR"/*.action; do
    [ -e "$f" ] || continue
    if ! _action_load "$f"; then
      echo "warning: skipping invalid custom action: ${f##*/}" >&2
      continue
    fi
    found=true
    printf '%s\t%s\t%s\n' "${f##*/}" "$_ACTION_RUN_AS" "$(_action_display "${_ACTION_ARGS[@]}")"
  done

  if ! $found; then
    echo "No custom actions configured."
  fi
}

custom_clear() {
  local assume_yes=false arg
  for arg in "$@"; do
    case "$arg" in
      -y|--yes) assume_yes=true ;;
      *) echo "updatebtw: unknown option: $arg" >&2; return 1 ;;
    esac
  done

  if [ -L "$UPDATERBTW_ACTIONS_DIR" ]; then
    echo "updatebtw: actions directory is a symlink, refusing" >&2
    return 1
  fi
  if [ ! -e "$UPDATERBTW_ACTIONS_DIR" ]; then
    echo "No custom actions configured."
    return 0
  fi
  if [ ! -d "$UPDATERBTW_ACTIONS_DIR" ]; then
    echo "updatebtw: actions path is not a directory" >&2
    return 1
  fi

  if ! $assume_yes; then
    if [ -t 0 ]; then
      printf "Remove all custom actions? [y/N] "
      local answer
      read -r answer
      case "$answer" in
        y|Y|yes|YES) ;;
        *) echo "Aborted."; return 1 ;;
      esac
    else
      echo "updatebtw: refusing to remove all custom actions without --yes" >&2
      return 1
    fi
  fi

  local count=0 f
  for f in "$UPDATERBTW_ACTIONS_DIR"/*.action; do
    [ -e "$f" ] || continue
    [ -L "$f" ] && { echo "updatebtw: $f is a symlink, refusing" >&2; return 1; }
    rm -f -- "$f" || return 1
    count=$((count + 1))
  done
  echo "Removed $count custom action(s)."
}

custom_main() {
  local subcmd="${1:-list}"
  case "$subcmd" in
    list|--list)
      custom_list
      ;;
    add|--add)
      shift
      custom_add "$@"
      ;;
    remove|rm|--remove)
      shift
      custom_remove "$@"
      ;;
    clear|--clear)
      shift
      custom_clear "$@"
      ;;
    -h|--help|help)
      cat << 'HELP'
usage: updatebtw custom <command...>
       updatebtw custom list
       updatebtw custom remove <command...>
       updatebtw custom clear [--yes]

Custom actions run after every successful system update. Commands are executed
directly (not through a shell); pass arguments separately when they contain
spaces. Actions added through sudo run as the invoking user; actions added by
root run as root. Bare command names are resolved using the target identity's
login PATH. User actions run with that user's own privileges, so they are not
restricted to trusted paths. Root actions must resolve to root-owned
executables that unprivileged users cannot modify.
HELP
      ;;
    *)
      custom_add "$@"
      ;;
  esac
}

# Execute a loaded action as a non-root user with a minimal, fixed environment.
_action_run_user_command() {
  local user="$1" timeout_secs="$2"
  shift 2

  local runuser_bin env_bin timeout_bin
  _action_load_user "$user" || {
    echo "updatebtw: user '$user' no longer exists" >&2
    return 1
  }
  runuser_bin="$(_action_resolve_exec runuser 2>/dev/null)" || return 1
  env_bin="$(_action_resolve_exec env 2>/dev/null)" || return 1
  timeout_bin="$(_action_resolve_exec timeout 2>/dev/null)" || return 1

  local -a envargs=(
    "HOME=$_ACTION_USER_HOME"
    "USER=$user"
    "LOGNAME=$user"
    "SHELL=$_ACTION_USER_SHELL"
    "PATH=$_ACTION_SAFE_PATH"
  )
  local runtime="/run/user/$_ACTION_USER_UID"
  if [ -d "$runtime" ] && [ ! -L "$runtime" ]; then
    envargs+=("XDG_RUNTIME_DIR=$runtime")
    if [ -S "$runtime/bus" ]; then
      envargs+=("DBUS_SESSION_BUS_ADDRESS=unix:path=$runtime/bus")
    fi
  fi

  # stdin from /dev/null so an interactive action cannot stop on the terminal.
  "$runuser_bin" -u "$user" -- "$env_bin" -i "${envargs[@]}" \
    "$timeout_bin" -k 5 "$timeout_secs" "$@" < /dev/null
}

run_custom_actions() {
  local dir="$UPDATERBTW_ACTIONS_DIR"

  [ -e "$dir" ] || return 0
  if [ -L "$dir" ]; then
    echo "updatebtw: actions directory is a symlink, refusing" >&2
    return 1
  fi
  [ -d "$dir" ] || return 0

  local timeout_secs="$_UPDATERBTW_ACTION_TIMEOUT"
  case "$timeout_secs" in
    ''|*[!0-9]*) timeout_secs=600 ;;
  esac
  if ! [ "$timeout_secs" -gt 0 ] 2>/dev/null; then
    timeout_secs=600
  fi

  local failed=0 seen=0 f
  for f in "$dir"/*.action; do
    [ -e "$f" ] || continue
    seen=$((seen + 1))

    if ! _action_load "$f"; then
      _notify error "Custom Action Invalid" "Skipped ${f##*/}"
      failed=$((failed + 1))
      continue
    fi

    local run_as="$_ACTION_RUN_AS"
    local -a cmd=("${_ACTION_ARGS[@]}")

    if [ "$run_as" = "root" ]; then
      if ! _action_verify_exec_path "${cmd[0]}"; then
        _notify error "Custom Action Unsafe" "Refusing to run ${cmd[0]}"
        failed=$((failed + 1))
        continue
      fi
    else
      if ! _action_verify_user_exec_path "${cmd[0]}"; then
        _notify error "Custom Action Missing" "Cannot run ${cmd[0]} for $run_as"
        failed=$((failed + 1))
        continue
      fi
    fi

    _notify info "updatebtw" "Running custom action for $run_as: $(_action_display "${cmd[@]}")"

    local rc
    if [ "$run_as" = "root" ]; then
      # Run from / with a fixed system PATH so child processes and `env`
      # shebangs cannot be hijacked by an unprivileged user's PATH entry.
      # stdin from /dev/null so an interactive action cannot stop on the
      # terminal; -k sends SIGKILL if it ignores SIGTERM.
      ( cd / && PATH="$_ACTION_SAFE_PATH" HOME="/root" \
          timeout -k 5 "$timeout_secs" "${cmd[@]}" < /dev/null )
      rc=$?
    else
      _action_run_user_command "$run_as" "$timeout_secs" "${cmd[@]}"
      rc=$?
    fi

    if [ "$rc" -ne 0 ]; then
      _notify error "Custom Action Failed" "$(_action_display "${cmd[@]}") for $run_as (exit $rc)"
      failed=$((failed + 1))
    fi
  done

  if [ "$failed" -gt 0 ]; then
    _notify error "Custom Actions" "$failed of $seen custom action(s) failed or were skipped"
  fi
  return 0
}
