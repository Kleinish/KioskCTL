# Drivers are the Operator's responsibility

Installing a default GPU or audio stack on every Kiosk can conflict with the Operator's existing choices. The installer installs the required runtime packages and leaves Drivers to the Operator; a Fresh Install does not require a Driver. `kioskctl doctor` warns about missing Drivers and suggests a remedy without installing anything or failing on those warnings alone.

## Consequences

- The Operator selects hardware packages appropriate to the Kiosk. See [Recommended hardware packages](../INSTALLATION.md#recommended-hardware-packages).
- Doctor can give a generic hint on an unknown distribution, but the installer remains Arch-only under [ADR-0001](0001-arch-linux-only.md).
