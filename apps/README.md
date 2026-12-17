# piBrick OS custom applications

This directory contains piBrick-maintained applications and their installation
metadata. Keep each application in its own subdirectory:

```text
apps/
├── README.md
└── pibrick-wifi/
    ├── pibrick-wifi
    ├── install.sh
    ├── packages.txt
    └── README.md
```

New piBrick-specific utilities should be added here rather than mixed into the
image builder's orchestration scripts. The minimal/full image stages can select
which app installers and package lists to apply.
