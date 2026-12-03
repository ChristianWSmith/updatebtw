# updatebtw

Unofficial automatic update utility for Arch Linux and compatible distributions.
Not affiliated with or endorsed by the Arch Linux project.

## Install

```sh
curl -sSfL -o /tmp/updatebtw-installer.sh \
  https://raw.githubusercontent.com/ChristianWSmith/updatebtw/main/installer.sh &&
echo "8e2fc9570e3774bef4dc347da637439c8fec6f5de81d254a25076ae687958eb5  /tmp/updatebtw-installer.sh" | sha256sum -c - &&
sudo bash /tmp/updatebtw-installer.sh
```

This launches a TUI wizard that walks you through configuring AUR helper, update
schedule, mirrorlist refreshing, and more. No manual setup required.

After install, automatic updates are enabled by default on your chosen schedule
(daily, weekly, or monthly). You can also run an update at any time:

```sh
sudo updatebtw update
```

## Commands

| Command | Description |
|---------|-------------|
| `updatebtw update` | Run system update now (inhibits shutdown) |
| `updatebtw install` | Re-run the installer wizard |
| `updatebtw status` | Show current configuration |
| `updatebtw on` | Enable automatic updates |
| `updatebtw off` | Disable automatic updates |
| `updatebtw reflector` | Refresh mirrorlist via reflector now |
| `updatebtw custom <command>` | Add a command to run after every update |
| `updatebtw custom list` | List custom actions |
| `updatebtw custom remove <command>` | Remove a custom action |
| `updatebtw custom clear [--yes]` | Remove all custom actions |
| `updatebtw backup list` | List available backups |
| `updatebtw backup restore <path>` | Restore latest backup of a file |
| `updatebtw uninstall` | Remove updatebtw (keeps backups) |

## How it works

When `updatebtw update` runs, it:

1. Refreshes the mirrorlist via reflector (if enabled, respects interval)
2. Updates system packages via `yay -Syyuu --noconfirm` (or `paru`)
3. Runs `flatpak update --noninteractive` if flatpak is installed
4. Runs any configured custom actions

Custom actions are added with `sudo updatebtw custom "<command>"`, for example:

```sh
sudo updatebtw custom "opencode update"
```

Actions added through `sudo` run as the invoking user; actions added by actual
root run as root. Commands are executed directly, not through a shell, so
arguments are passed literally. Actions run with a minimal environment
(`HOME`, `USER`, `LOGNAME`, `SHELL`, and a fixed system `PATH`) and read from
`/dev/null`, not the user's interactive shell environment. User actions are not
restricted to trusted paths because they run with that user's own privileges;
root actions must resolve to root-owned executables that unprivileged users
cannot modify. A failing action does not mark the package update as failed; it
is reported in the update log and through desktop notifications.

Updates run as an unprivileged AUR user (`aur_builder` by default) with
passwordless sudo scoped only to `/usr/bin/pacman`. Shutdown is blocked
during updates via `systemd-inhibit` with a desktop notification.

## Configuration

Edit `/etc/updatebtw/updatebtw.conf` or re-run `sudo updatebtw install`.

| Option | Default | Description |
|--------|---------|-------------|
| `AUR_HELPER` | `yay` | AUR helper to use (`yay` or `paru`) |
| `UPDATE_FREQUENCY` | `weekly` | Schedule (`daily`, `weekly`, `monthly`) |
| `UPDATE_TIME` | `06:00` | Time of day for scheduled updates |
| `RUN_AT_BOOT` | `false` | Also update on every boot |
| `ENABLE_REFLECTOR` | `true` | Refresh mirrorlist via reflector |
| `REFLECTOR_COUNTRY` | `United States` | Country for mirror selection |
| `REFLECTOR_INTERVAL` | `30` | Days between mirrorlist refreshes |
| `SILENT_BOOT` | `false` | Configure silent boot |
| `BLACKLIST_MODULES` | `sp5100_tco` | Kernel modules to blacklist for silent boot |
| `AUR_USER` | `aur_builder` | Unprivileged user for AUR updates |
| `FLATPAK_USER` | (install user) | User for flatpak updates |

## Security

- Config file (`/etc/updatebtw/updatebtw.conf`) is validated before sourcing:
  permissions must be `600` or `400`, owned by `root`, and only contain
  recognized keys. Dangerous syntax (`$()`, backticks, `;`, `&`, `|`) is
  rejected.
- AUR helper installation uses scoped sudoers rules (`NOPASSWD: /usr/bin/pacman,
  /usr/bin/makepkg`) instead of full unrestricted access.
- Backup files are stored with `600` permissions in a `700` directory, owned by
  `root`.
- Update commands are properly escaped when falling back to `su -c`.
- The installer includes a `--verify` flag for source integrity checking.
- Updates are rate-limited (default 5 min minimum interval) and timeout after
  2 hours to prevent indefinite shutdown blocking.
- Custom actions are stored as NUL-separated files in a root-owned `700`
  directory (`/etc/updatebtw/actions.d`), with `600` files. Each file records
  the run-as identity and argv array, and is executed directly, never through a
  shell. Actions added through `sudo` run as the invoking user, so user-installed
  tools never execute as root; actions added by actual root run as root. Each
  executable is resolved to an absolute path at add time and re-validated at
  run time. Root actions require the executable and every parent directory to
  be root-owned and not writable by unprivileged users; user actions instead
  run with the same trust level as that user's own shell. Each action has a
  10-minute timeout and is capped at 64 arguments.

## Uninstall

```sh
sudo updatebtw uninstall
```

This removes binaries, libraries, config, systemd units, sudoers rules, and the
AUR user. Backups in `/var/lib/updatebtw/backups` are left intact.
