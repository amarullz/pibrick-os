# piBrick OS

piBrick OS is a Raspberry Pi OS-based operating system for piBrick
handheld computers. It combines the Raspberry Pi OS foundation with
piBrick hardware drivers, device configuration and utilities.

Available editions:

-   **Minimal** --- lightweight console-based system with piBrick
    drivers and hardware support.
-   **GNOME** --- a complete but lean GNOME desktop with essential
    applications, themes, wallpapers and piBrick customizations.

piBrick OS retains the underlying Raspberry Pi OS/Debian package
identity and repositories. Its own release version is reported
separately.

## Default user and password

  Setting    Value
  ---------- ---------
  Username   `pi`
  Password   `brick`

Change the default password after the first login:

``` bash
passwd
```

## Installation guide

1.  Download the piBrick OS image for the edition you want.
2.  Write the `.img.xz` image directly to your storage device using
    Raspberry Pi Imager, Balena Etcher or another image-writing utility.
3.  Insert the storage device or connect the CM5 eMMC as appropriate.
4.  Power on the piBrick and allow the first-boot setup to finish. During initial configuration, the device may reboot several times automatically as different setup stages are completed. This is normal. Wait until the setup is fully complete and the system reaches the login screen or desktop before using your piBrick.

Do not copy the `.img.xz` file onto the storage device as an ordinary file;
use an image-writing utility.

### Install to CM5 eMMC

Follow the piBrick wiki guide:

**[Installing CM5 eMMC
OS](https://github.com/amarullz/piBrick/wiki/Installing-CM5-eMMC-OS)**

The recommended method is browser-based RPIBoot:

**[Recommended: Use Web-based
RPIBoot](https://github.com/amarullz/piBrick/wiki/Installing-CM5-eMMC-OS#-2-recommended-use-web-rpiboot)**

Follow the wiki for current browser, USB connection and boot-mode
instructions.

## Serial debugging

piBrick provides a USB serial console through the bottom USB-C
connection. It is useful for boot troubleshooting and accessing the
console when the display or normal input is unavailable.

**[USB Serial Console
Guide](https://github.com/amarullz/piBrick/wiki/USB-Serial-Console-Guide)**

------------------------------------------------------------------------

# piBrick OS Builder

The piBrick OS Builder creates flashable Raspberry Pi OS-based images
for piBrick. It uses a two-stage build process and separates host image
preparation from guest installation scripts.

## Project layout

``` text
pibrick-os/
├── apps/                       # Optional piBrick apps installed into the image
├── config/                     # Package lists and boot configuration
├── firstboot/
│   ├── minimal-firstboot.sh
│   ├── gnome-firstboot.sh
│   └── firstboot-runner.template
├── guest/
│   ├── minimal-install.sh
│   └── gnome-install.sh
├── container/
│   ├── Dockerfile
│   └── build-image.sh
├── images/                     # Source Raspberry Pi OS images
├── output/                     # Uncompressed .img build results
├── work/                       # Resumable workspaces
├── pibrick-os.ini              # OS version and base-image download URL
├── prepare.sh
├── build.sh
├── compress-images.sh          # Separate interactive .xz utility
└── stop-build.sh               # Stop the piBrick builder container
```

## Versioning

Edit `pibrick-os.ini` before building:

``` ini
VERSION=0.1.0-BETA
RPIOS_LITE_ARM64_IMAGE_URL=https://downloads.raspberrypi.com/raspios_lite_arm64/images/raspios_lite_arm64-2026-12-16/2026-12-16-raspios-trixie-arm64-lite.img.xz
```

Accepted examples: `0.1.0`, `0.1.0-BETA`, `0.1.0-RC1`.

Every build reads this file and writes the selected version into:

-   `/etc/pibrick-os/version` --- authoritative piBrick OS version.
-   `/etc/os-release` --- `PIBRICK_VERSION`, `PIBRICK_BASE`, and
    `PIBRICK_BASE_VERSION`; `PRETTY_NAME` identifies piBrick OS while
    original Raspberry Pi OS distribution identifiers and release fields
    remain unchanged.
-   `/etc/lsb-release` --- `DISTRIB_DESCRIPTION` identifies piBrick OS
    and `PIBRICK_VERSION` exposes its version. Existing `DISTRIB_ID`,
    `DISTRIB_RELEASE`, and `DISTRIB_CODENAME` are preserved.

The original `/etc/rpi-issue`, APT sources, Debian/Raspberry Pi package
identity, and kernel release are left unchanged. `uname -r` continues to
report the actual kernel version.

Image names use the version and Jakarta build date:

``` text
pibrick-os-0.1.0-BETA-minimal-20261217-1.img
pibrick-os-0.1.0-BETA-gnome-20261217-1.img
```

The date is `YYYYMMDD`; only the per-day counter is separated by a
hyphen.

## Build

Requirements: Ubuntu 24.04 / WSL2 Ubuntu 24.04, Docker Engine, internet
access, and sufficient free disk space (50 GB recommended).

Keep the project inside the WSL Ubuntu filesystem, for example
`~/pibrick-os`, not `/mnt/c`.

Prepare the container (run again only if the Dockerfile or build
environment changes):

``` bash
bash prepare.sh
```

Run the interactive build wizard:

``` bash
bash build.sh
```

If both `images/` and `output/` contain no usable source image, the
builder offers to download the configured Raspberry Pi OS Lite 64-bit
ARM64 image into `images/`. Change `RPIOS_LITE_ARM64_IMAGE_URL` in
`pibrick-os.ini` to use another release. The download is checked with
`xz -t` before acceptance.

The wizard supports:

-   Clean Raspberry Pi OS `.img` or `.img.xz` from `images/`.
-   Existing minimal piBrick `.img` from `output/minimal/`.
-   Minimal-only build or GNOME desktop.
-   Beta or Stable Raspberry Pi OS channel and driver ref when starting
    from a clean image.
-   Resumable workspaces after a failed build.

A clean Raspberry Pi OS source selected for a GNOME build goes through
the Minimal stage first. The minimal image is exported and then used as
the base for the GNOME stage. Selecting an existing minimal image skips
the Minimal stage.

Minimal and desktop builds are exported as raw `.img` files. The build
never compresses images.

## First boot

The build stages install a one-shot systemd service that runs after
`multi-user.target` and `cloud-final.service`.

-   **Minimal:** installs and enables the persistent
    `pibrick-console-setup.service`, which applies the configured
    Terminus console font on every boot. Firstboot also disables further
    cloud-init provisioning after initial provisioning and cleans
    cloud-init state.
-   **GNOME:** runs minimal firstboot tasks, sets `graphical.target`,
    enables GDM3 and NetworkManager, and compiles the GNOME extension
    defaults.
After successful execution, the firstboot runner removes
`/root/firstboot`, its one-shot service unit and enablement symlink,
then reboots. The persistent console font service remains installed.
Firstboot scripts run only once; the console font service runs on every
boot.

## Compress selected images

Compression is separate from image building:

``` bash
bash compress-images.sh
```

The tool finds `output/**/*.img` without a matching adjacent `.img.xz`,
lets you select one or more images, compresses with two threads,
verifies the result, and writes a SHA-256 file.

## Stop a running build

``` bash
bash stop-build.sh
```

This stops only the piBrick builder container.

## Notes

-   Minimal source images remain separate from full desktop outputs.
-   GNOME builds operate on an independent copy of the minimal image.
-   GNOME uses `--no-install-recommends` and omits optional applications
    such as LibreOffice, Evolution, Maps, Weather, Rhythmbox, Help and
    Tour while retaining the core desktop, settings, file manager,
    terminal, software manager, themes, wallpapers and extensions.
-   The minimal stage removes obsolete versioned CM5 kernel and header
    packages while preserving the selected kernel, matching headers and
    Raspberry Pi kernel metapackages.
-   Full images are expanded to 8 GiB; minimal images retain their
    smaller root partition.
-   Do not delete `work/` if you need to resume a failed build.
