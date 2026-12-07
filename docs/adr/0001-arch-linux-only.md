# Arch Linux is the only supported platform

kioskctl 0.6 was exercised on Ubuntu, Debian, Arch, Fedora and Alpine, with both systemd and OpenRC packaging. We now support Arch Linux only. One target keeps the install path, the Cage/Wayland session dependencies and the test matrix small, and it stops distro quirks (for example the Fedora D-Bus behaviour worked around in `src/hardware.rs`) from shaping the design.

## Consequences

- Other distributions and OpenRC packaging are unsupported. Removing them from the installer, docs and test matrix is follow-up work.
