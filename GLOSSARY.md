# KioskCTL

KioskCTL turns a Linux machine into a remotely managed kiosk: it runs one full-screen application and lets an operator control the machine over the network.

## Language

### The machine

**Kiosk**:
The managed Linux machine that shows one **Kiosk Application** full-screen.
_Avoid_: Device, machine, host

**Agent**:
The root `kioskctl` service that manages a **Kiosk** and serves the **Management API**.
_Avoid_: Daemon, server, backend

**Session**:
The graphical Cage/Wayland session in which the **Kiosk Application** runs, as an unprivileged user.
_Avoid_: Desktop, display server

### What the kiosk shows

**Kiosk Application**:
The single full-screen program a **Kiosk** displays, either a **Browser** or a **Launcher App**.
_Avoid_: App, payload, workload

**Browser**:
The default **Kiosk Application**: Chromium.
_Avoid_: Chromium kiosk, web mode

**Launcher App**:
A local graphical program used as the **Kiosk Application** in place of the **Browser**.
_Avoid_: Native app, local app

**Input Suppression**:
The state of touch, pointer and touchpad input being disabled at the compositor level.
_Avoid_: Input lock, input block, input disable

### Idle behaviour

**Idle Policy**:
The set of rules governing the **Kiosk**'s behaviour when it is not in use: dimming, panel power, and waking.
_Avoid_: Power saving, sleep

**Screensaver**:
Whatever the **Kiosk** shows while idle, supplied by a **Slideshow** or a **Plugin** such as Digital Signage or Immich.
_Avoid_: Idle screen

**Slideshow**:
The **Screensaver** consisting of a sequence of local images.
_Avoid_: Image screensaver, gallery

### Plugins

**Plugin**:
An extension of the **Agent**, either a **Built-in Plugin** or an **External Plugin**.
_Avoid_: Addon, extension, integration

**Built-in Plugin**:
A **Plugin** shipped inside the **Agent**: Home Assistant, Digital Signage, or Immich.
_Avoid_: Native plugin, core plugin

**External Plugin**:
A **Plugin** installed as a separate executable and described by a **Manifest**.
_Avoid_: Third-party plugin, custom plugin

**Manifest**:
The `plugin.yaml` file that identifies an **External Plugin** and lists the **Permissions** it requests.

**Permission**:
A named capability an **External Plugin** requests in its **Manifest**, such as `status.read`.
_Avoid_: Scope, privilege

**Grant**:
The **Operator**'s approval, recorded in configuration, of a **Permission** for a **Plugin**. A **Plugin** cannot start without a **Grant** for every **Permission** it requests.
_Avoid_: Allow, authorization

### Accounts and installation

**Kiosk Account**:
The unprivileged `kiosk` system user and group that runs the **Session** and owns kiosk-written state.
_Avoid_: Kiosk user, service account

**Legacy Account**:
The retired `kioskctl` system user and group, renamed to the **Kiosk Account** when the installer finds it.
_Avoid_: Old user

**Fresh Install**:
Running the installer on a machine that has neither account. It leaves the **Browser** inactive unless `--activate` is given.
_Avoid_: New install, first run

**Upgrade**:
Running the installer on a machine that already has a **Kiosk Account** or **Legacy Account**, with a changed binary, assets or units. A rerun with unchanged inputs is not an **Upgrade**.
_Avoid_: Reinstall, update

### Hardware

**Driver**:
A hardware-facing package for GPU acceleration or audio on the **Kiosk**, distinct from the required runtime packages.

### Management

**Operator**:
The single person who manages a **Kiosk** and holds its **Admin Token**.
_Avoid_: User, admin, owner

**Admin Token**:
The bearer token that authenticates the **Operator** to the **Management API** and **Management UI**.
_Avoid_: API key, password

**Management API**:
The authenticated HTTP interface of the **Agent**.
_Avoid_: Admin API, REST API

**Management UI**:
The web dashboard for the **Management API**.
_Avoid_: Dashboard, admin panel, web UI
