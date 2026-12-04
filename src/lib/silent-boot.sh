# updatebtw silent boot module
#
# Implements https://wiki.archlinux.org/title/Silent_boot : quiet kernel
# parameters, kernel.printk sysctl, mkinitcpio hooks, boot loader
# configuration and ~/.hushlogin.
#
# SECURITY (inherent — issue #12: broad filesystem modifications):
# This module modifies boot loader entries, GRUB config, mkinitcpio hooks,
# sysctl settings, and kernel module blacklists. Any of these modifications
# could inadvertently break the boot process or reduce system security.
# Dropping the mkinitcpio fsck hook does not disable filesystem checks: the
# root filesystem is then checked by systemd-fsck-root.service, which is
# quiet — the method the Arch wiki recommends for silent boot. The changes
# are irreversible without restore from backup. This is inherent to the
# scope of the silent boot feature. Mitigations: backup before every
# modification, restore on mkinitcpio failure, bootloader detection to
# avoid unsupported configurations.

BLACKLIST_MODULES="${BLACKLIST_MODULES:-sp5100_tco}"

# Partition type GUIDs of the EFI system partition (ESP) and of a Linux
# extended boot (XBOOTLDR) partition. systemd-boot reads loader/ from the ESP
# it was launched from and from an XBOOTLDR partition on the same disk, so
# boot entries can live under either mount point.
_SILENT_BOOT_ESP_PARTTYPE="c12a7328-f81f-11d2-ba4b-00a0c93ec93b"
_SILENT_BOOT_XBOOTLDR_PARTTYPE="bc13c2ff-59e6-4262-a352-b275fd6f7172"

# Print the mount points that may hold a loader/ directory (ESP and
# XBOOTLDR), one per line. UPDATEBTW_BOOT_ROOTS (space separated) replaces
# discovery, so tests and unusual layouts can pin the roots.
silent_boot_roots() {
  if [ -n "${UPDATEBTW_BOOT_ROOTS:-}" ]; then
    printf '%s\n' "$UPDATEBTW_BOOT_ROOTS" | tr ' ' '\n' | awk 'NF && !seen[$0]++'
    return 0
  fi

  local roots="" parttype mountpoint
  if command -v lsblk >/dev/null 2>&1; then
    while read -r parttype mountpoint; do
      case "$parttype" in
        "$_SILENT_BOOT_ESP_PARTTYPE"|"$_SILENT_BOOT_XBOOTLDR_PARTTYPE") ;;
        *) continue ;;
      esac
      [ -n "$mountpoint" ] || continue
      roots="$roots$mountpoint
"
    done <<EOF
$(lsblk -rno PARTTYPE,MOUNTPOINT 2>/dev/null)
EOF
  fi

  # bootctl probes /efi, /boot and /boot/efi for the ESP; keep those as
  # fall backs for systems where partition probing is unavailable.
  local candidate
  for candidate in /boot /efi /esp /boot/efi; do
    roots="$roots$candidate
"
  done

  printf '%s' "$roots" | awk 'NF && !seen[$0]++'
}

# Print the directories holding Boot Loader Specification entry files
# (*.conf), one per line.
silent_boot_entries_dirs() {
  local root conf found
  silent_boot_roots | while IFS= read -r root; do
    [ -n "$root" ] || continue
    found=false
    for conf in "$root"/loader/entries/*.conf; do
      [ -f "$conf" ] || continue
      found=true
      break
    done
    if $found; then
      printf '%s\n' "$root/loader/entries"
    fi
  done
}

# Unified kernel images carry their own embedded command line, and ignore
# any options passed alongside when Secure Boot is active, so their kernel
# parameters cannot be changed from here.
warn_unified_kernel_images() {
  local root image
  silent_boot_roots | while IFS= read -r root; do
    [ -n "$root" ] || continue
    for image in "$root"/EFI/Linux/*.efi; do
      [ -f "$image" ] || continue
      echo "Warning: unified kernel image found ($image) — its kernel parameters are not managed by silent boot" >&2
      break
    done
  done
}

# Kernels are installed next to the loader, so the image follows the ESP
# mount point (e.g. /efi/vmlinuz-linux) and may carry a custom name
# (e.g. vmlinuz-linux-zen).
kernel_image_present() {
  local root image
  while IFS= read -r root; do
    [ -n "$root" ] || continue
    for image in "$root"/vmlinuz-*; do
      [ -f "$image" ] && return 0
    done
  done <<EOF
$(silent_boot_roots)
EOF
  return 1
}

detect_bootloader() {
  local grub_cfg="${1:-/etc/default/grub}"
  local root

  while IFS= read -r root; do
    [ -n "$root" ] || continue
    if [ -f "$root/loader/loader.conf" ]; then
      echo "systemd-boot"
      return 0
    fi
  done <<EOF
$(silent_boot_roots)
EOF

  # loader.conf is optional (defaults ship with systemd); an entries
  # directory identifies systemd-boot too.
  if [ -n "$(silent_boot_entries_dirs)" ]; then
    echo "systemd-boot"
    return 0
  fi

  if [ -f "$grub_cfg" ]; then
    echo "grub"
    return 0
  fi

  echo "unknown"
  return 0
}

# Kernel parameters recommended by the Silent boot wiki. `quiet` must come
# before `loglevel=`.
silent_kernel_options() {
  local options="quiet loglevel=3 vt.global_cursor_default=0 systemd.show_status=auto rd.udev.log_level=3"
  if [ -n "$BLACKLIST_MODULES" ]; then
    options="$options modprobe.blacklist=$BLACKLIST_MODULES"
  fi
  printf '%s' "$options"
}

# Merge the options in $2 into the option string $1: existing tokens whose
# key (the part before "=") also occurs in $2 are dropped, then $2 is
# appended, so no option ends up set twice.
merge_kernel_options() {
  local existing="$1"
  local additions="$2"
  local add_keys=() out=()
  local addition_tokens=() existing_tokens=()
  local token key matched k

  read -ra addition_tokens <<< "$additions"
  for token in "${addition_tokens[@]}"; do
    add_keys+=("${token%%=*}")
  done

  read -ra existing_tokens <<< "$existing"
  for token in "${existing_tokens[@]}"; do
    key="${token%%=*}"
    matched=false
    for k in "${add_keys[@]}"; do
      if [ "$key" = "$k" ]; then
        matched=true
        break
      fi
    done
    if ! $matched; then
      out+=("$token")
    fi
  done

  local result=""
  for token in "${out[@]}"; do
    result="$result$token "
  done
  printf '%s%s' "$result" "$additions"
}

set_kernel_options() {
  local entries_dir="${1:-/boot/loader/entries}"
  local kernel_options="$2"
  [ -n "$kernel_options" ] || kernel_options="$(silent_kernel_options)"

  [ -d "$entries_dir" ] || return 0

  local work_dir
  work_dir="$(mktemp -d)"
  chmod 700 "$work_dir"

  local entry
  for entry in "$entries_dir"/*; do
    [ -f "$entry" ] || continue
    backup_file "$entry" 2>/dev/null || true

    local tmpfile
    tmpfile="$work_dir/entry"
    : > "$tmpfile"
    chmod 644 "$tmpfile"
    chown root:root "$tmpfile"
    local line line_tokens=()

    while IFS= read -r line || [ -n "$line" ]; do
      read -ra line_tokens <<< "$line"
      if [ "${line_tokens[0]}" = "options" ]; then
        printf 'options %s\n' "$(merge_kernel_options "$line" "$kernel_options")" >> "$tmpfile"
      else
        printf '%s\n' "$line" >> "$tmpfile"
      fi
    done < "$entry"

    local orig_perms orig_owner orig_group
    orig_perms="$(stat -c '%a' "$entry" 2>/dev/null || echo "644")"
    orig_owner="$(stat -c '%u' "$entry" 2>/dev/null || echo "0")"
    orig_group="$(stat -c '%g' "$entry" 2>/dev/null || echo "0")"
    chmod "$orig_perms" "$tmpfile"
    chown "$orig_owner:$orig_group" "$tmpfile"
    mv -f "$tmpfile" "$entry"
  done

  rm -rf "$work_dir"
}

set_grub_silent() {
  local grub_cfg="${1:-/etc/default/grub}"
  [ -f "$grub_cfg" ] || return 0

  backup_file "$grub_cfg" 2>/dev/null || true

  local work_dir
  work_dir="$(mktemp -d)"
  chmod 700 "$work_dir"

  local tmpfile
  tmpfile="$work_dir/grub"
  : > "$tmpfile"
  chmod 644 "$tmpfile"
  chown root:root "$tmpfile"

  local has_default=false has_timeout=false has_recordfail=false
  local has_style=false has_cmdline=false
  local seen_timeout=false
  local line

  while IFS= read -r line || [ -n "$line" ]; do
    local key="${line%%=*}"
    key="${key## }"
    case "$key" in
      GRUB_DEFAULT)
        printf 'GRUB_DEFAULT=0\n' >> "$tmpfile"
        has_default=true
        ;;
      GRUB_TIMEOUT)
        printf 'GRUB_TIMEOUT=0\n' >> "$tmpfile"
        has_timeout=true
        seen_timeout=true
        ;;
      GRUB_RECORDFAIL_TIMEOUT)
        has_recordfail=true
        if $seen_timeout; then
          printf "GRUB_RECORDFAIL_TIMEOUT=\$GRUB_TIMEOUT\n" >> "$tmpfile"
        else
          # GRUB_TIMEOUT is forced to 0, so expand it here instead of
          # referencing a variable that is set further down the file.
          printf 'GRUB_RECORDFAIL_TIMEOUT=0\n' >> "$tmpfile"
        fi
        ;;
      GRUB_TIMEOUT_STYLE)
        printf 'GRUB_TIMEOUT_STYLE=hidden\n' >> "$tmpfile"
        has_style=true
        ;;
      GRUB_CMDLINE_LINUX_DEFAULT)
        # Kernel parameters belong here; merge so options we set are
        # replaced rather than duplicated.
        local value="${line#*=}"
        value="${value#\"}"
        value="${value%\"}"
        value="${value#\'}"
        value="${value%\'}"
        value="$(merge_kernel_options "$value" "$(silent_kernel_options)")"
        printf 'GRUB_CMDLINE_LINUX_DEFAULT="%s"\n' "$value" >> "$tmpfile"
        has_cmdline=true
        ;;
      *)
        printf '%s\n' "$line" >> "$tmpfile"
        ;;
    esac
  done < "$grub_cfg"

  # Silent boot settings from the Silent boot wiki; keys missing from the
  # file are appended. GRUB_RECORDFAIL_TIMEOUT expands GRUB_TIMEOUT when
  # grub-mkconfig sources this file, so it always follows it here. The
  # hidden style keeps the menu from appearing if the timeout is raised
  # later.
  if ! $has_default; then
    printf 'GRUB_DEFAULT=0\n' >> "$tmpfile"
  fi
  if ! $has_timeout; then
    printf 'GRUB_TIMEOUT=0\n' >> "$tmpfile"
  fi
  if ! $has_recordfail; then
    printf "GRUB_RECORDFAIL_TIMEOUT=\$GRUB_TIMEOUT\n" >> "$tmpfile"
  fi
  if ! $has_style; then
    printf 'GRUB_TIMEOUT_STYLE=hidden\n' >> "$tmpfile"
  fi
  if ! $has_cmdline; then
    printf 'GRUB_CMDLINE_LINUX_DEFAULT="%s"\n' "$(silent_kernel_options)" >> "$tmpfile"
  fi

  local orig_perms orig_owner orig_group
  orig_perms="$(stat -c '%a' "$grub_cfg" 2>/dev/null || echo "644")"
  orig_owner="$(stat -c '%u' "$grub_cfg" 2>/dev/null || echo "0")"
  orig_group="$(stat -c '%g' "$grub_cfg" 2>/dev/null || echo "0")"
  chmod "$orig_perms" "$tmpfile"
  chown "$orig_owner:$orig_group" "$tmpfile"
  mv -f "$tmpfile" "$grub_cfg"

  if command -v grub-mkconfig >/dev/null 2>&1; then
    if ! grub-mkconfig -o /boot/grub/grub.cfg 2>/dev/null; then
      echo "ERROR: grub-mkconfig failed — restoring backup of $grub_cfg" >&2
      restore_file "$grub_cfg" 2>/dev/null || true
      rm -rf "$work_dir"
      return 1
    fi
  fi

  rm -rf "$work_dir"
}

set_printk() {
  local dest="${1:-/etc/sysctl.d/20-quiet-printk.conf}"
  local dest_dir
  dest_dir="$(dirname "$dest")"
  # SECURITY: check for symlinks BEFORE mkdir. mkdir -p succeeds on a
  # symlink-to-directory, and the subsequent write would follow it.
  if [ -L "$dest_dir" ]; then
    echo "updatebtw: sysctl.d directory is a symlink, refusing" >&2
    return 1
  fi
  if [ -L "$dest" ]; then
    echo "updatebtw: $dest is a symlink, refusing" >&2
    return 1
  fi
  mkdir -p "$dest_dir"
  if [ -L "$dest_dir" ] || [ -L "$dest" ]; then
    echo "updatebtw: sysctl path is a symlink, refusing" >&2
    return 1
  fi
  backup_file "$dest" 2>/dev/null || true
  printf 'kernel.printk = 3 3 3 3\n' > "$dest"
}

patch_mkinitcpio() {
  local src="${1:-/etc/mkinitcpio.conf}"
  [ -f "$src" ] || return 0
  backup_file "$src" 2>/dev/null || true

  local work_dir
  work_dir="$(mktemp -d)"
  chmod 700 "$work_dir"

  local tmpfile
  tmpfile="$work_dir/mkinitcpio"
  : > "$tmpfile"
  chmod 644 "$tmpfile"
  chown root:root "$tmpfile"
  local line

  while IFS= read -r line || [ -n "$line" ]; do
    local key="${line%%=*}"
    key="${key## }"
    if [ "$key" = "HOOKS" ]; then
      local result="" trailing_paren="" token
      for token in $line; do
        local base="$token" has_paren=false
        case "$token" in
          *")")
            base="${token%)}"
            has_paren=true
            ;;
        esac
        $has_paren && trailing_paren=")"
        case "$base" in
          udev)
            # systemd replaced udev as the initramfs hook; keep the
            # substitution for setups that still use udev.
            result="$result systemd"
            ;;
          fsck)
            # Removed per the Silent boot wiki: the root filesystem is then
            # checked by systemd-fsck-root.service, which does not print to
            # the console.
            ;;
          *)
            result="$result $base"
            ;;
        esac
      done
      line="${result# }${trailing_paren}"
      printf '%s\n' "$line" >> "$tmpfile"
    else
      printf '%s\n' "$line" >> "$tmpfile"
    fi
  done < "$src"

  local orig_perms orig_owner orig_group
  orig_perms="$(stat -c '%a' "$src" 2>/dev/null || echo "644")"
  orig_owner="$(stat -c '%u' "$src" 2>/dev/null || echo "0")"
  orig_group="$(stat -c '%g' "$src" 2>/dev/null || echo "0")"
  chmod "$orig_perms" "$tmpfile"
  chown "$orig_owner:$orig_group" "$tmpfile"
  mv -f "$tmpfile" "$src"

  rm -rf "$work_dir"
}

silent_boot() {
  local bootloader
  bootloader="$(detect_bootloader)"
  case "$bootloader" in
    systemd-boot)
      local entries_dirs dir
      entries_dirs="$(silent_boot_entries_dirs)"
      if [ -z "$entries_dirs" ]; then
        echo "Warning: No systemd-boot entries found — skipping kernel option changes" >&2
      else
        while IFS= read -r dir; do
          [ -n "$dir" ] || continue
          set_kernel_options "$dir"
        done <<EOF
$entries_dirs
EOF
      fi
      warn_unified_kernel_images
      ;;
    grub)
      if [ ! -f /etc/default/grub ]; then
        echo "Warning: GRUB config not found — skipping GRUB changes" >&2
      else
        set_grub_silent
      fi
      ;;
    unknown)
      echo "Warning: Unknown bootloader — skipping bootloader-specific changes" >&2
      ;;
  esac

  set_printk
  patch_mkinitcpio

  if [ -f /etc/mkinitcpio.conf ] && kernel_image_present; then
    mkinitcpio -P || {
      echo "ERROR: mkinitcpio failed — restoring backup of mkinitcpio.conf" >&2
      restore_file /etc/mkinitcpio.conf 2>/dev/null || true
      return 1
    }
  fi

  touch ~root/.hushlogin
  local _hush_user="${SUDO_USER:-$(id -un)}"
  local _hush_home
  _hush_home="$(getent passwd "$_hush_user" 2>/dev/null | cut -d: -f6)"
  [ -n "$_hush_home" ] && touch "$_hush_home/.hushlogin" 2>/dev/null || true
}
