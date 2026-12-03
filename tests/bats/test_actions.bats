load ../helpers/mocks.sh

setup_file() {
  export ACTION_BIN_DIR="/opt/updatebtw-actions-test-bin"
  export ACTION_STATE_BASE="/opt/updatebtw-actions-test-state"
  rm -rf "$ACTION_BIN_DIR" "$ACTION_STATE_BASE"
  mkdir -p "$ACTION_BIN_DIR" "$ACTION_STATE_BASE"
  chmod 755 "$ACTION_BIN_DIR"
  chmod 700 "$ACTION_STATE_BASE"
  cat > "$ACTION_BIN_DIR/logargs" << 'SCRIPT'
#!/bin/sh
{
  printf 'action-pwd=%s\n' "$PWD"
  printf 'action-argc=%s\n' "$#"
  i=0
  for arg in "$@"; do
    printf 'action-arg%s=%s\n' "$i" "$arg"
    i=$((i + 1))
  done
} >> "$MOCK_LOG"
case "${1:-}" in
  __fail__) exit 7 ;;
esac
exit 0
SCRIPT
  chmod 755 "$ACTION_BIN_DIR/logargs"
}

teardown_file() {
  rm -rf "$ACTION_BIN_DIR" "$ACTION_STATE_BASE"
}

setup() {
  mocks_setup
  unset SUDO_USER
  # The actions directory must live under a root-owned, non-writable parent,
  # so temp dirs under /tmp are rejected by design.
  export UPDATERBTW_ACTIONS_DIR="$(mktemp -d "$ACTION_STATE_BASE/run.XXXXXX")"
  chmod 700 "$UPDATERBTW_ACTIONS_DIR"
  . "$UPDATERBTW_ROOT/actions.sh"
  . "$UPDATERBTW_ROOT/updater.sh"
}

teardown() {
  rm -rf "$UPDATERBTW_ACTIONS_DIR"
  mocks_teardown
}

# Create an executable owned by $1 that logs its uid and arguments. Prints the
# path so tests can use it without repeating setup.
_make_user_bin() {
  local user="$1" name="$2"
  local dir="/home/$user/.local/bin"
  local bin="$dir/$name"
  mkdir -p "$dir"
  cat > "$bin" <<'SCRIPT'
#!/bin/sh
printf 'user-action uid=%s args=%s\n' "$(id -u)" "$*" >> "$HOME/updatebtw-user-action.log"
SCRIPT
  chmod 755 "$bin"
  chown -R "$user:$user" "/home/$user/.local"
  printf '%s\n' "$bin"
}

@test "custom_add stores an action and custom_list shows it" {
  run custom_add "$ACTION_BIN_DIR/logargs" alpha beta
  [ "$status" -eq 0 ]
  [[ "$output" == *"Added custom action"* ]]

  run custom_list
  [ "$status" -eq 0 ]
  [[ "$output" == *"$ACTION_BIN_DIR/logargs"* ]]
  [[ "$output" == *"alpha beta"* ]]
}

@test "custom_add accepts a single quoted command string" {
  run custom_add "$ACTION_BIN_DIR/logargs alpha beta"
  [ "$status" -eq 0 ]

  run custom_list
  [[ "$output" == *"$ACTION_BIN_DIR/logargs"* ]]
  [[ "$output" == *"alpha beta"* ]]
}

@test "custom_add writes a root-owned 600 action file in a 700 directory" {
  custom_add "$ACTION_BIN_DIR/logargs" alpha

  local file base
  file="$(ls "$UPDATERBTW_ACTIONS_DIR"/*.action)"
  base="${file##*/}"
  [[ "$base" =~ ^[0-9a-f]{64}\.action$ ]]
  [ "$(stat -c '%a' "$file")" = "600" ]
  [ "$(stat -c '%u' "$file")" = "0" ]
  [ "$(stat -c '%a' "$UPDATERBTW_ACTIONS_DIR")" = "700" ]
}

@test "custom_add is idempotent" {
  custom_add "$ACTION_BIN_DIR/logargs" alpha
  custom_add "$ACTION_BIN_DIR/logargs" alpha

  local count
  count="$(ls "$UPDATERBTW_ACTIONS_DIR"/*.action | wc -l)"
  [ "$count" -eq 1 ]
}

@test "custom_add rejects a missing executable" {
  run custom_add "definitely-not-a-real-command-xyz" alpha
  [ "$status" -ne 0 ]
  [ -z "$(ls "$UPDATERBTW_ACTIONS_DIR"/*.action 2>/dev/null)" ]
}

@test "custom_add rejects executables in world-writable directories" {
  local evil="/tmp/updatebtw-actions-evil.$$"
  cat > "$evil" << 'SCRIPT'
#!/bin/sh
exit 0
SCRIPT
  chmod 755 "$evil"

  run custom_add "$evil" alpha
  [ "$status" -ne 0 ]
  [[ "$output" == *"writable by an unprivileged user"* ]]

  rm -f "$evil"
}

@test "custom_add rejects control characters in arguments" {
  run custom_add "$ACTION_BIN_DIR/logargs" $'bad\x01arg'
  [ "$status" -ne 0 ]
}

@test "custom_add rejects too many arguments" {
  local -a many=()
  local i
  for i in $(seq 1 65); do
    many+=("arg$i")
  done

  run custom_add "$ACTION_BIN_DIR/logargs" "${many[@]}"
  [ "$status" -ne 0 ]
}

@test "run_custom_actions executes action with literal arguments from /" {
  custom_add "$ACTION_BIN_DIR/logargs" alpha "beta gamma"

  run run_custom_actions
  [ "$status" -eq 0 ]
  grep -F "action-pwd=/" "$MOCK_LOG" >/dev/null
  grep -F "action-argc=2" "$MOCK_LOG" >/dev/null
  grep -F "action-arg0=alpha" "$MOCK_LOG" >/dev/null
  grep -F "action-arg1=beta gamma" "$MOCK_LOG" >/dev/null
}

@test "run_custom_actions does not interpret shell metacharacters" {
  custom_add "$ACTION_BIN_DIR/logargs" '$(touch /tmp/updatebtw-actions-pwned)' '; rm -rf /'

  run run_custom_actions
  [ "$status" -eq 0 ]
  [ ! -e /tmp/updatebtw-actions-pwned ]
  grep -F 'action-arg0=$(touch /tmp/updatebtw-actions-pwned)' "$MOCK_LOG" >/dev/null
  grep -F 'action-arg1=; rm -rf /' "$MOCK_LOG" >/dev/null
}

@test "run_custom_actions continues after a failing action" {
  custom_add "$ACTION_BIN_DIR/logargs" __fail__
  custom_add "$ACTION_BIN_DIR/logargs" after

  run run_custom_actions
  [ "$status" -eq 0 ]
  grep -F "action-arg0=after" "$MOCK_LOG" >/dev/null
  [[ "$output" == *"Custom Action Failed"* ]]
}

@test "run_custom_actions refuses a tampered action file" {
  custom_add "$ACTION_BIN_DIR/logargs" alpha
  local file
  file="$(ls "$UPDATERBTW_ACTIONS_DIR"/*.action)"
  printf '%s\0' "$ACTION_BIN_DIR/logargs" tampered > "$file"

  run run_custom_actions
  [ "$status" -eq 0 ]
  ! grep -F "action-arg0=tampered" "$MOCK_LOG" >/dev/null
  [[ "$output" == *"Custom Action Invalid"* ]]
}

@test "run_custom_actions refuses a non-regular action file" {
  local id file
  id="$(printf 'a%.0s' {1..64})"
  file="$UPDATERBTW_ACTIONS_DIR/$id.action"
  mkfifo "$file"
  chmod 600 "$file"

  run timeout 5 bash -c '. "$1/actions.sh"; _action_load "$2"' \
    bash "$UPDATERBTW_ROOT" "$file"
  [ "$status" -ne 0 ]
  [ "$status" -ne 124 ]
  [[ "$output" == *"not a regular file"* ]]
}

@test "run_custom_actions refuses a symlinked action file" {
  custom_add "$ACTION_BIN_DIR/logargs" alpha
  local file
  file="$(ls "$UPDATERBTW_ACTIONS_DIR"/*.action)"
  mv "$file" "$file.real"
  ln -s "$file.real" "$file"

  run run_custom_actions
  [ "$status" -eq 0 ]
  ! grep -F "action-arg0=alpha" "$MOCK_LOG" >/dev/null
  [[ "$output" == *"symlink"* ]]
}

@test "run_custom_actions refuses an action file with unsafe permissions" {
  custom_add "$ACTION_BIN_DIR/logargs" alpha
  local file
  file="$(ls "$UPDATERBTW_ACTIONS_DIR"/*.action)"
  chmod 666 "$file"

  run run_custom_actions
  [ "$status" -eq 0 ]
  ! grep -F "action-arg0=alpha" "$MOCK_LOG" >/dev/null
  [[ "$output" == *"unsafe permissions"* ]]
}

@test "run_custom_actions refuses an executable that became unsafe" {
  cp "$ACTION_BIN_DIR/logargs" "$ACTION_BIN_DIR/swap"
  chmod 755 "$ACTION_BIN_DIR/swap"
  custom_add "$ACTION_BIN_DIR/swap" alpha

  local evil="/tmp/updatebtw-actions-swapped.$$"
  cat > "$evil" << 'SCRIPT'
#!/bin/sh
echo "swapped-action-ran" >> "$MOCK_LOG"
SCRIPT
  chmod 755 "$evil"
  rm -f "$ACTION_BIN_DIR/swap"
  ln -s "$evil" "$ACTION_BIN_DIR/swap"

  run run_custom_actions
  [ "$status" -eq 0 ]
  ! grep -F "swapped-action-ran" "$MOCK_LOG" >/dev/null
  [[ "$output" == *"Custom Action Unsafe"* ]]

  rm -f "$ACTION_BIN_DIR/swap" "$evil"
}

@test "custom_remove removes an action by command" {
  custom_add "$ACTION_BIN_DIR/logargs" alpha

  run custom_remove "$ACTION_BIN_DIR/logargs" alpha
  [ "$status" -eq 0 ]
  [ -z "$(ls "$UPDATERBTW_ACTIONS_DIR"/*.action 2>/dev/null)" ]
}

@test "custom_remove removes an action by id" {
  custom_add "$ACTION_BIN_DIR/logargs" alpha
  local id
  id="$(basename "$(ls "$UPDATERBTW_ACTIONS_DIR"/*.action)" .action)"

  run custom_remove "$id"
  [ "$status" -eq 0 ]
  [ -z "$(ls "$UPDATERBTW_ACTIONS_DIR"/*.action 2>/dev/null)" ]
}

@test "custom_remove fails for an unknown action" {
  run custom_remove "$ACTION_BIN_DIR/logargs" nope
  [ "$status" -ne 0 ]
}

@test "custom_clear requires --yes when non-interactive" {
  custom_add "$ACTION_BIN_DIR/logargs" alpha

  run custom_clear
  [ "$status" -ne 0 ]
  [ -n "$(ls "$UPDATERBTW_ACTIONS_DIR"/*.action 2>/dev/null)" ]

  run custom_clear --yes
  [ "$status" -eq 0 ]
  [ -z "$(ls "$UPDATERBTW_ACTIONS_DIR"/*.action 2>/dev/null)" ]
}

@test "custom_list handles an empty actions directory" {
  run custom_list
  [ "$status" -eq 0 ]
  [[ "$output" == *"No custom actions configured"* ]]
}

@test "SUDO_USER actions are stored and run as that user" {
  id test_user >/dev/null 2>&1 || skip "test_user not available"
  local bin
  bin="$(_make_user_bin test_user ua-log)"
  rm -f /home/test_user/updatebtw-user-action.log
  export SUDO_USER=test_user

  run custom_add "$bin" "hello world"
  [ "$status" -eq 0 ]
  [[ "$output" == *"for test_user"* ]]

  run custom_list
  [ "$status" -eq 0 ]
  [[ "$output" == *"test_user"* ]]
  [[ "$output" == *"$bin"* ]]

  run run_custom_actions
  [ "$status" -eq 0 ]
  grep "user-action uid=$(id -u test_user) args=hello world" /home/test_user/updatebtw-user-action.log >/dev/null

  rm -f /home/test_user/updatebtw-user-action.log "$bin"
}

@test "SUDO_USER custom_add resolves a bare command from the user's login PATH" {
  id test_user >/dev/null 2>&1 || skip "test_user not available"
  local bin profile backup=""
  bin="$(_make_user_bin test_user ua-bare)"
  profile="/home/test_user/.bash_profile"
  if [ -e "$profile" ]; then
    backup="$(mktemp)"
    cp -p "$profile" "$backup"
  fi
  printf '%s\n' 'export PATH="$HOME/.local/bin:$PATH"' > "$profile"
  chown test_user:test_user "$profile"
  export SUDO_USER=test_user

  run custom_add ua-bare alpha
  [ "$status" -eq 0 ]

  run custom_list
  [ "$status" -eq 0 ]
  [[ "$output" == *"$bin"* ]]

  if [ -n "$backup" ]; then
    cp -p "$backup" "$profile"
    rm -f "$backup"
  else
    rm -f "$profile"
  fi
  rm -f "$bin"
}

@test "SUDO_USER custom_add keeps a symlinked user command path" {
  id test_user >/dev/null 2>&1 || skip "test_user not available"
  local target bin
  target="$ACTION_BIN_DIR/logargs"
  bin="/home/test_user/.local/bin/ua-symlink"
  mkdir -p /home/test_user/.local/bin
  ln -sfn "$target" "$bin"
  chown -h test_user:test_user "$bin" 2>/dev/null || true
  export SUDO_USER=test_user

  run custom_add "$bin" alpha
  [ "$status" -eq 0 ]

  run custom_list
  [ "$status" -eq 0 ]
  [[ "$output" == *"$bin"* ]]

  rm -f "$bin"
}

@test "user command resolution does not hang on a controlling terminal" {
  id test_user >/dev/null 2>&1 || skip "test_user not available"
  command -v script >/dev/null 2>&1 || skip "script not available"
  # Regression: `timeout` runs the resolution shell in a background process
  # group; an interactive bash with a controlling terminal stops with SIGTTOU,
  # hanging `custom add`. Resolution must detach via setsid.
  run command timeout 20 script -qec \
    "bash -c '. \"$UPDATERBTW_ROOT/actions.sh\"; _action_resolve_user_exec test_user env >/dev/null'" \
    /dev/null
  [ "$status" -eq 0 ]
}

@test "root custom_add rejects a user-owned executable" {
  id test_user >/dev/null 2>&1 || skip "test_user not available"
  local bin
  bin="$(_make_user_bin test_user ua-root-reject)"
  unset SUDO_USER

  run custom_add "$bin"
  [ "$status" -ne 0 ]
  [[ "$output" == *"writable by an unprivileged user"* ]]

  rm -f "$bin"
}

@test "SUDO_USER custom_add allows executables in world-writable directories" {
  id test_user >/dev/null 2>&1 || skip "test_user not available"
  local evil="/tmp/updatebtw-user-evil.$$"
  cat > "$evil" <<'SCRIPT'
#!/bin/sh
printf 'user-action uid=%s args=%s\n' "$(id -u)" "$*" >> "$HOME/updatebtw-user-action.log"
SCRIPT
  chmod 755 "$evil"
  chown test_user:test_user "$evil"
  rm -f /home/test_user/updatebtw-user-action.log
  export SUDO_USER=test_user

  run custom_add "$evil" hi
  [ "$status" -eq 0 ]

  run run_custom_actions
  [ "$status" -eq 0 ]
  grep "user-action uid=$(id -u test_user) args=hi" /home/test_user/updatebtw-user-action.log >/dev/null

  rm -f "$evil" /home/test_user/updatebtw-user-action.log
}

@test "custom_add rejects a mismatched SUDO_USER and SUDO_UID" {
  id test_user >/dev/null 2>&1 || skip "test_user not available"
  export SUDO_USER=test_user
  export SUDO_UID=424242

  run custom_add /bin/true
  [ "$status" -ne 0 ]
  [[ "$output" == *"do not match"* ]]
}

@test "custom_add rejects an out-of-range SUDO_UID" {
  export SUDO_USER=test_user
  export SUDO_UID=18446744073709551616

  run custom_add /bin/true
  [ "$status" -ne 0 ]
  [[ "$output" == *"invalid SUDO_UID"* ]]
}

@test "custom_add rejects an actions directory under a world-writable parent" {
  local untrusted="/tmp/updatebtw-actions-untrusted.$$"
  rm -rf "$untrusted"
  export UPDATERBTW_ACTIONS_DIR="$untrusted"

  run custom_add "$ACTION_BIN_DIR/logargs" alpha
  [ "$status" -ne 0 ]
  [[ "$output" == *"root-owned, non-writable location"* ]]

  rm -rf "$untrusted"
}

@test "custom_remove removes the invoking user's action" {
  id test_user >/dev/null 2>&1 || skip "test_user not available"
  local bin
  bin="$(_make_user_bin test_user ua-remove)"
  export SUDO_USER=test_user

  custom_add "$bin" alpha
  run custom_remove "$bin" alpha
  [ "$status" -eq 0 ]
  [ -z "$(ls "$UPDATERBTW_ACTIONS_DIR"/*.action 2>/dev/null)" ]

  rm -f "$bin"
}

@test "custom_remove finds an action by basename after the executable is removed" {
  local bin="$ACTION_BIN_DIR/remove-me"
  cp "$ACTION_BIN_DIR/logargs" "$bin"
  chmod 755 "$bin"
  custom_add "$bin" alpha
  rm -f "$bin"

  run custom_remove "remove-me" alpha
  [ "$status" -eq 0 ]
  [ -z "$(ls "$UPDATERBTW_ACTIONS_DIR"/*.action 2>/dev/null)" ]
}

@test "actions directory override is ignored when SUDO_USER is set" {
  run env SUDO_USER=someone UPDATERBTW_ACTIONS_DIR=/tmp/evil \
    bash -c '. "$1/actions.sh"; printf "%s\n" "$UPDATERBTW_ACTIONS_DIR"' bash "$UPDATERBTW_ROOT"
  [ "$status" -eq 0 ]
  [ "$output" = "/etc/updatebtw/actions.d" ]
}
