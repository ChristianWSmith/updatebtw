load ../helpers/mocks.sh

setup_file() {
  export FIXTURES_DIR="$(cd "$(dirname "$BATS_TEST_FILENAME")/../fixtures" && pwd)"
}

setup() {
  mocks_setup
  unset UPDATEBTW_BOOT_ROOTS
  . "$UPDATERBTW_ROOT/backup.sh"
  . "$UPDATERBTW_ROOT/silent-boot.sh"
}

teardown() {
  mocks_teardown
}

@test "set_kernel_options removes existing options and adds new ones" {
  local testdir="$(mktemp -d /tmp/updatebtw-testboot.XXXXXX)"
  local entry="$testdir/arch.conf"
  cp "$FIXTURES_DIR/boot/loader/entries/arch.conf" "$entry"

  set_kernel_options "$testdir" "quiet loglevel=3 audit=0"

  grep "options" "$entry" | grep -v "^#" > /tmp/options_line.txt
  local opts="$(cat /tmp/options_line.txt)"

  # Should keep non-matching options (root= and rw not in new options)
  [[ "$opts" == *"root=PARTUUID"* ]]
  [[ "$opts" == *" rw "* ]]
  # Should remove old options that conflict with new ones (quiet, loglevel=3 appear only once)
  [[ "$opts" == *"quiet"* ]]
  [[ "$opts" == *"loglevel=3"* ]]
  # Should have the new options
  [[ "$opts" == *"audit=0"* ]]

  rm -rf "$testdir"
}

@test "set_kernel_options preserves entry structure" {
  local testdir="$(mktemp -d /tmp/updatebtw-testboot.XXXXXX)"
  local entry="$testdir/arch.conf"
  cp "$FIXTURES_DIR/boot/loader/entries/arch.conf" "$entry"

  set_kernel_options "$testdir" "quiet loglevel=3 audit=0"

  grep "^title " "$entry" >/dev/null
  grep "^linux " "$entry" >/dev/null
  grep "^initrd " "$entry" >/dev/null
  grep "^options " "$entry" >/dev/null

  rm -rf "$testdir"
}

@test "set_kernel_options creates backup" {
  local testdir="$(mktemp -d /tmp/updatebtw-testboot.XXXXXX)"
  local entry="$testdir/arch.conf"
  cp "$FIXTURES_DIR/boot/loader/entries/arch.conf" "$entry"

  set_kernel_options "$testdir" "quiet"

  local name="$(basename "$entry")"
  ls "$BACKUP_DIR/${name}."* >/dev/null 2>&1
  [ "$?" -eq 0 ]

  rm -rf "$testdir"
}

@test "set_kernel_options defaults to the Silent boot wiki parameters" {
  local testdir="$(mktemp -d /tmp/updatebtw-testboot.XXXXXX)"
  local entry="$testdir/arch.conf"
  cp "$FIXTURES_DIR/boot/loader/entries/arch.conf" "$entry"

  set_kernel_options "$testdir"

  local opts
  opts="$(grep "^options " "$entry")"
  [[ "$opts" == *"quiet loglevel=3"* ]]
  [[ "$opts" == *"vt.global_cursor_default=0"* ]]
  [[ "$opts" == *"systemd.show_status=auto"* ]]
  [[ "$opts" == *"rd.udev.log_level=3"* ]]
  [[ "$opts" == *"modprobe.blacklist=sp5100_tco"* ]]

  rm -rf "$testdir"
}

@test "set_printk writes correct content" {
  local dest="$(mktemp /tmp/updatebtw-printk.XXXXXX)"

  set_printk "$dest"

  grep "kernel.printk = 3 3 3 3" "$dest" >/dev/null
  rm -f "$dest"
}

@test "set_printk creates parent directory" {
  local dest="/tmp/updatebtw-printk-test/20-quiet-printk.conf"

  set_printk "$dest"

  [ -f "$dest" ]
  [ "$(cat "$dest")" = "kernel.printk = 3 3 3 3" ]
  rm -rf "/tmp/updatebtw-printk-test"
}

@test "patch_mkinitcpio replaces udev with systemd and removes fsck" {
  local testfile="$(mktemp /tmp/updatebtw-mkinitcpio.XXXXXX)"
  cp "$FIXTURES_DIR/etc/mkinitcpio.conf" "$testfile"

  patch_mkinitcpio "$testfile"

  # udev replaced with systemd; fsck dropped so systemd-fsck-root checks the
  # root filesystem quietly instead (Silent boot wiki)
  grep -E "HOOKS=\(base systemd autodetect modconf block filesystems keyboard\)" "$testfile" >/dev/null
  ! grep -q "fsck" "$testfile"
  rm -f "$testfile"
}

@test "patch_mkinitcpio creates backup" {
  local testfile="$(mktemp /tmp/updatebtw-mkinitcpio.XXXXXX)"
  cp "$FIXTURES_DIR/etc/mkinitcpio.conf" "$testfile"

  patch_mkinitcpio "$testfile"

  local name="$(basename "$testfile")"
  ls "$BACKUP_DIR/${name}."* >/dev/null 2>&1
  [ "$?" -eq 0 ]

  rm -f "$testfile"
}

@test "silent-boot module does not override systemd-fsck services" {
  # The wiki dropped the StandardOutput overrides: they were unnecessary and
  # could prevent the filesystems from being checked properly.
  ! grep -q "patch_fsck_services" "$UPDATERBTW_ROOT/silent-boot.sh"
}

@test "silent_boot_roots returns only the configured roots" {
  export UPDATEBTW_BOOT_ROOTS="/one /two"

  [ "$(silent_boot_roots)" = $'/one\n/two' ]
}

@test "silent_boot_entries_dirs finds entries under every boot root" {
  local esp xbootldr
  esp="$(mktemp -d /tmp/updatebtw-esp.XXXXXX)"
  xbootldr="$(mktemp -d /tmp/updatebtw-xbootldr.XXXXXX)"
  mkdir -p "$esp/loader/entries" "$xbootldr/loader/entries"
  touch "$esp/loader/entries/arch.conf" "$xbootldr/loader/entries/arch-zen.conf"
  export UPDATEBTW_BOOT_ROOTS="$esp $xbootldr"

  local dirs
  dirs="$(silent_boot_entries_dirs)"
  [[ "$dirs" == *"$esp/loader/entries"* ]]
  [[ "$dirs" == *"$xbootldr/loader/entries"* ]]

  rm -rf "$esp" "$xbootldr"
}

@test "kernel_image_present follows the boot root" {
  local root
  root="$(mktemp -d /tmp/updatebtw-kernel.XXXXXX)"
  export UPDATEBTW_BOOT_ROOTS="$root"

  ! kernel_image_present

  touch "$root/vmlinuz-linux-zen"
  kernel_image_present

  rm -rf "$root"
}

@test "detect_bootloader returns systemd-boot when loader.conf exists" {
  local testdir="$(mktemp -d /tmp/updatebtw-testboot.XXXXXX)"
  mkdir -p "$testdir/boot/loader"
  touch "$testdir/boot/loader/loader.conf"
  export UPDATEBTW_BOOT_ROOTS="$testdir/boot"

  [ "$(detect_bootloader /nonexistent/grub)" = "systemd-boot" ]

  rm -rf "$testdir"
}

@test "detect_bootloader returns systemd-boot from an entries directory alone" {
  local testdir="$(mktemp -d /tmp/updatebtw-testboot.XXXXXX)"
  mkdir -p "$testdir/boot/loader/entries"
  touch "$testdir/boot/loader/entries/arch.conf"
  export UPDATEBTW_BOOT_ROOTS="$testdir/boot"

  [ "$(detect_bootloader /nonexistent/grub)" = "systemd-boot" ]

  rm -rf "$testdir"
}

@test "detect_bootloader returns grub when grub config exists" {
  local testdir="$(mktemp -d /tmp/updatebtw-testboot.XXXXXX)"
  touch "$testdir/grub"
  export UPDATEBTW_BOOT_ROOTS="/nonexistent-boot-root"

  [ "$(detect_bootloader "$testdir/grub")" = "grub" ]

  rm -rf "$testdir"
}

@test "detect_bootloader returns unknown when neither exists" {
  export UPDATEBTW_BOOT_ROOTS="/nonexistent-boot-root"

  [ "$(detect_bootloader /nonexistent/grub)" = "unknown" ]
}

@test "set_grub_silent sets GRUB_DEFAULT=0" {
  local testfile="$(mktemp /tmp/updatebtw-grub.XXXXXX)"
  cp "$FIXTURES_DIR/etc/grub/grub" "$testfile"

  set_grub_silent "$testfile"

  grep "^GRUB_DEFAULT=0$" "$testfile" >/dev/null
  rm -f "$testfile"
}

@test "set_grub_silent sets GRUB_TIMEOUT=0" {
  local testfile="$(mktemp /tmp/updatebtw-grub.XXXXXX)"
  cp "$FIXTURES_DIR/etc/grub/grub" "$testfile"

  set_grub_silent "$testfile"

  grep "^GRUB_TIMEOUT=0$" "$testfile" >/dev/null
  rm -f "$testfile"
}

@test "set_grub_silent ties GRUB_RECORDFAIL_TIMEOUT to GRUB_TIMEOUT" {
  local testfile="$(mktemp /tmp/updatebtw-grub.XXXXXX)"
  cp "$FIXTURES_DIR/etc/grub/grub" "$testfile"

  set_grub_silent "$testfile"

  grep -F 'GRUB_RECORDFAIL_TIMEOUT=$GRUB_TIMEOUT' "$testfile" >/dev/null
  rm -f "$testfile"
}

@test "set_grub_silent writes GRUB_TIMEOUT before GRUB_RECORDFAIL_TIMEOUT" {
  local testfile="$(mktemp /tmp/updatebtw-grub.XXXXXX)"
  cp "$FIXTURES_DIR/etc/grub/grub" "$testfile"

  set_grub_silent "$testfile"

  local timeout_line recordfail_line
  timeout_line="$(grep -n '^GRUB_TIMEOUT=' "$testfile" | cut -d: -f1)"
  recordfail_line="$(grep -n '^GRUB_RECORDFAIL_TIMEOUT=' "$testfile" | cut -d: -f1)"
  [ -n "$timeout_line" ]
  [ -n "$recordfail_line" ]
  [ "$timeout_line" -lt "$recordfail_line" ]
  rm -f "$testfile"
}

@test "set_grub_silent does not reference GRUB_TIMEOUT before it is set" {
  local testfile="$(mktemp /tmp/updatebtw-grub-order.XXXXXX)"
  cat > "$testfile" << 'EOF'
GRUB_RECORDFAIL_TIMEOUT=30
GRUB_TIMEOUT=5
EOF

  set_grub_silent "$testfile"

  # The recordfail line precedes GRUB_TIMEOUT, so it must not expand it
  ! grep -q 'GRUB_RECORDFAIL_TIMEOUT=$GRUB_TIMEOUT' "$testfile"
  grep -q '^GRUB_RECORDFAIL_TIMEOUT=0$' "$testfile"
  grep -q '^GRUB_TIMEOUT=0$' "$testfile"
  rm -f "$testfile"
}

@test "set_grub_silent preserves other GRUB settings" {
  local testfile="$(mktemp /tmp/updatebtw-grub.XXXXXX)"
  cp "$FIXTURES_DIR/etc/grub/grub" "$testfile"

  set_grub_silent "$testfile"

  grep "^GRUB_DISTRIBUTOR=" "$testfile" >/dev/null
  grep "^GRUB_CMDLINE_LINUX_DEFAULT=" "$testfile" >/dev/null
  rm -f "$testfile"
}

@test "set_grub_silent creates backup" {
  local testfile="$(mktemp /tmp/updatebtw-grub.XXXXXX)"
  cp "$FIXTURES_DIR/etc/grub/grub" "$testfile"

  set_grub_silent "$testfile"

  local name="$(basename "$testfile")"
  ls "$BACKUP_DIR/${name}."* >/dev/null 2>&1
  [ "$?" -eq 0 ]

  rm -f "$testfile"
}

@test "set_grub_silent appends missing keys" {
  local testfile="$(mktemp /tmp/updatebtw-grub-minimal.XXXXXX)"
  cat > "$testfile" << 'EOF'
GRUB_DISTRIBUTOR="Arch"
EOF

  set_grub_silent "$testfile"

  grep "^GRUB_DEFAULT=0$" "$testfile" >/dev/null
  grep "^GRUB_TIMEOUT=0$" "$testfile" >/dev/null
  grep -F 'GRUB_RECORDFAIL_TIMEOUT=$GRUB_TIMEOUT' "$testfile" >/dev/null
  grep "^GRUB_CMDLINE_LINUX_DEFAULT=" "$testfile" >/dev/null
  rm -f "$testfile"
}

@test "set_grub_silent does not duplicate existing keys" {
  local testfile="$(mktemp /tmp/updatebtw-grub-dup.XXXXXX)"
  cat > "$testfile" << 'EOF'
GRUB_DEFAULT=5
GRUB_TIMEOUT=10
GRUB_RECORDFAIL_TIMEOUT=10
GRUB_TIMEOUT_STYLE=menu
GRUB_DISTRIBUTOR="Arch"
EOF

  set_grub_silent "$testfile"

  local count_default count_timeout count_recordfail count_style
  count_default="$(grep -c "^GRUB_DEFAULT=" "$testfile" || true)"
  count_timeout="$(grep -c "^GRUB_TIMEOUT=" "$testfile" || true)"
  count_recordfail="$(grep -c "^GRUB_RECORDFAIL_TIMEOUT=" "$testfile" || true)"
  count_style="$(grep -c "^GRUB_TIMEOUT_STYLE=" "$testfile" || true)"

  [ "$count_default" -eq 1 ]
  [ "$count_timeout" -eq 1 ]
  [ "$count_recordfail" -eq 1 ]
  [ "$count_style" -eq 1 ]
  rm -f "$testfile"
}

@test "set_grub_silent does not duplicate managed keys on re-run" {
  local testfile="$(mktemp /tmp/updatebtw-grub.XXXXXX)"
  cp "$FIXTURES_DIR/etc/grub/grub" "$testfile"

  set_grub_silent "$testfile"
  set_grub_silent "$testfile"

  local count
  count="$(grep -c "^GRUB_TIMEOUT_STYLE=" "$testfile" || true)"
  [ "$count" -eq 1 ]
  count="$(grep -c "^GRUB_CMDLINE_LINUX_DEFAULT=" "$testfile" || true)"
  [ "$count" -eq 1 ]
  rm -f "$testfile"
}

@test "set_grub_silent sets GRUB_TIMEOUT_STYLE=hidden" {
  local testfile="$(mktemp /tmp/updatebtw-grub.XXXXXX)"
  cp "$FIXTURES_DIR/etc/grub/grub" "$testfile"

  set_grub_silent "$testfile"

  grep "^GRUB_TIMEOUT_STYLE=hidden$" "$testfile" >/dev/null
  rm -f "$testfile"
}

@test "set_grub_silent adds the wiki kernel parameters to GRUB_CMDLINE_LINUX_DEFAULT" {
  local testfile="$(mktemp /tmp/updatebtw-grub.XXXXXX)"
  cp "$FIXTURES_DIR/etc/grub/grub" "$testfile"

  set_grub_silent "$testfile"

  local cmdline
  cmdline="$(grep "^GRUB_CMDLINE_LINUX_DEFAULT=" "$testfile")"
  [[ "$cmdline" == *"quiet loglevel=3"* ]]
  [[ "$cmdline" == *"vt.global_cursor_default=0"* ]]
  [[ "$cmdline" == *"systemd.show_status=auto"* ]]
  [[ "$cmdline" == *"rd.udev.log_level=3"* ]]
  [[ "$cmdline" == *"modprobe.blacklist=sp5100_tco"* ]]

  # The fixture already sets loglevel=3 — it must be replaced, not repeated
  local count
  count="$(grep -o "loglevel=3" "$testfile" | wc -l)"
  [ "$count" -eq 1 ]
  rm -f "$testfile"
}
