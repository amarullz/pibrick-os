# piBrick Wi-Fi TUI

A small menu-driven Wi-Fi manager for piBrick OS. It uses NetworkManager's
`nmcli` backend and `whiptail` dialogs, so users can scan and connect without
remembering long command-line options.

## Features

- Scan nearby Wi-Fi networks and select an SSID from a menu.
- Connect to password-protected or open networks.
- Connect to hidden SSIDs.
- List, activate and forget saved NetworkManager connection profiles.
- Enable or disable the Wi-Fi radio.
- Show device and active-connection status.
- Automatically requests root privileges through `sudo` when needed.

## Dependencies

Install the packages listed in `packages.txt`:

- `network-manager`
- `whiptail`

NetworkManager must be enabled and running. The Wi-Fi adapter must have a
working kernel driver and firmware.

## Install

From this directory:

```bash
sudo bash install.sh
```

Or install into an image root filesystem from the builder:

```bash
DESTDIR="/path/to/rootfs" bash install.sh
```

## Run

```bash
sudo pibrick-wifi
```

The utility deliberately uses `nmcli` rather than parsing NetworkManager's
D-Bus API directly. It does not configure Wi-Fi regulatory domains, install
firmware, or repair missing kernel drivers; those remain OS/hardware setup
responsibilities.
