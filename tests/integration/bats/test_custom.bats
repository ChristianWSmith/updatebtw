# Integration tests for custom actions

setup_file() {
  export INSTALLER="/opt/updatebtw/installer.sh"
  export LOG_FILE="/var/log/updatebtw-integration.log"
}

setup() {
  : > "$LOG_FILE"
  chmod 666 "$LOG_FILE"
  rm -f /var/lib/updatebtw/last_update
  rm -f /var/lib/updatebtw/update.lock
  rm -f /var/lib/updatebtw/pacman.lock
  sudo rm -rf /etc/updatebtw/actions.d
}

teardown() {
  sudo rm -rf /etc/updatebtw/actions.d
  sudo rm -f /tmp/updatebtw-user-action
}

@test "custom action can be added and listed" {
  sudo bash "$INSTALLER" --non-interactive

  run sudo updatebtw custom "updatebtw-custom-test hello"
  [ "$status" -eq 0 ]

  run sudo updatebtw custom list
  [ "$status" -eq 0 ]
  [[ "$output" == *"/usr/local/bin/updatebtw-custom-test"* ]]
  [[ "$output" == *"hello"* ]]
}

@test "custom action runs during update" {
  sudo bash "$INSTALLER" --non-interactive
  sudo updatebtw custom "updatebtw-custom-test hello"

  run sudo updatebtw update
  [ "$status" -eq 0 ]
  grep "custom-action hello" "$LOG_FILE" >/dev/null
}

@test "removed custom action does not run during update" {
  sudo bash "$INSTALLER" --non-interactive
  sudo updatebtw custom "updatebtw-custom-test hello"
  sudo updatebtw custom remove "updatebtw-custom-test hello"

  run sudo updatebtw update
  [ "$status" -eq 0 ]
  ! grep "custom-action hello" "$LOG_FILE" >/dev/null
}

@test "custom clear removes all actions" {
  sudo bash "$INSTALLER" --non-interactive
  sudo updatebtw custom "updatebtw-custom-test one"
  sudo updatebtw custom "updatebtw-custom-test two"

  run sudo updatebtw custom clear --yes
  [ "$status" -eq 0 ]

  run sudo updatebtw custom list
  [ "$status" -eq 0 ]
  [[ "$output" == *"No custom actions configured"* ]]
}

@test "custom action added by a user runs as that user from a world-writable directory" {
  sudo bash "$INSTALLER" --non-interactive
  # User actions have the same trust level as the user's own shell, so unlike
  # root actions they are allowed to live in a world-writable directory.
  local user_bin="/tmp/updatebtw-user-action"
  sudo tee "$user_bin" >/dev/null <<'EOF'
#!/bin/sh
printf 'user-action uid=%s args=%s\n' "$(id -u)" "$*" >> /var/log/updatebtw-integration.log
EOF
  sudo chmod 755 "$user_bin"
  sudo chown test_user:test_user "$user_bin"

  run sudo -u test_user sudo updatebtw custom "$user_bin hi"
  [ "$status" -eq 0 ]

  run sudo updatebtw update
  [ "$status" -eq 0 ]
  grep "user-action uid=$(id -u test_user) args=hi" "$LOG_FILE" >/dev/null
}

@test "custom rejects executables in world-writable directories" {
  sudo bash "$INSTALLER" --non-interactive
  local evil="/tmp/updatebtw-custom-evil.$$"
  printf '#!/bin/sh\nexit 0\n' > "$evil"
  chmod 755 "$evil"

  run sudo updatebtw custom "$evil"
  [ "$status" -ne 0 ]

  rm -f "$evil"
}
