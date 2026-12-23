# reboot-into (piBrick OS app)

## Install into a running piBrick OS

Run from the desktop user's login session:

```bash
sudo bash install.sh
```

The installer installs `zenity` and `sudo`, installs the CLI and GUI files,
validates a narrowly scoped sudoers rule for the invoking desktop user, and
enables/starts the systemd oneshot service. The GUI never asks for a password.

## Install during piBrick OS image build

The builder invokes the app installer with `DESTDIR` pointing to the target
root filesystem:

```bash
DESTDIR="$ROOTFS" bash install.sh
```

In this mode, dependencies are installed by the builder from `packages.txt`;
the script stages application files, the sudoers rule for the image's default
`pi` user, and the systemd enablement symlink. It does not run apt or start
systemd in the build container.

## Dependencies (`packages.txt`)

```text
zenity
sudo
```

## GUI

The launcher provides **Reboot Into NVMe**, **Reboot Into eMMC/microSD**, and
**Cancel** buttons. It uses `sudo -n`, so it never prompts for a password.
Passwordless sudo is limited to these exact commands:

```text
/usr/bin/reboot-into -r nvme
/usr/bin/reboot-into -r mmc
```

## CLI

```bash
reboot-into nvme
reboot-into -r nvme
reboot-into mmc
reboot-into emmc
reboot-into sdcard
reboot-into --sync-current
```

The systemd service synchronizes the one-time boot order with the current root
disk during boot. It does not modify persistent EEPROM `BOOT_ORDER`.

## Boot order

- NVMe: `0xf16`
- eMMC/microSD: `0xf61`

The CLI uses `vcmailbox 0x0003808b 4 4 "$boot_order"`.

## Notes

- MMC detection covers `/dev/mmcblkN`, including eMMC and microSD.
- NVMe detection confirms a namespace exists, not that it contains a bootable OS.
- Validate both boot paths on target CM5 hardware and firmware.
