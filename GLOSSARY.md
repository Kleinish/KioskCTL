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
The default **Kiosk Application**: Chromium, which the **Operator** can navigate and control remotely.
_Avoid_: Chromium kiosk, web mode

**Launcher App**:
A local graphical program that runs as the **Kiosk Application** instead of the **Browser**.
_Avoid_: Native app, local app

**Input Suppression**:
Disabling touch, pointer and touchpad input at the compositor level so it cannot reach the **Kiosk Application**.
_Avoid_: Input lock, input block, input disable

### Idle behaviour

**Idle Policy**:
The rules for dimming, turning off the panel, and waking the **Kiosk** when it is not in use.
_Avoid_: Power saving, sleep

**Screensaver**:
Whatever the **Kiosk** shows while idle, supplied by a **Slideshow** or a **Plugin** such as Digital Signage or Immich.
_Avoid_: Idle screen

**Slideshow**:
The **Screensaver** that cycles through local images.
_Avoid_: Image screensaver, gallery

### Plugins

**Plugin**:
An extension of the **Agent**, either a **Built-in Plugin** or an **External Plugin**.
_Avoid_: Addon, extension, integration

**Built-in Plugin**:
A **Plugin** shipped inside the **Agent**: Home Assistant, Digital Signage, or Immich.
_Avoid_: Native plugin, core plugin

**External Plugin**:
A **Plugin** installed as a separate executable that the **Agent** runs on request, described by a **Manifest**.
_Avoid_: Third-party plugin, custom plugin

**Manifest**:
The `plugin.yaml` file that identifies an **External Plugin** and lists the **Permissions** it requests.

**Permission**:
A named capability an **External Plugin** requests in its **Manifest**, such as `status.read`.
_Avoid_: Scope, privilege

**Grant**:
The **Operator**'s approval, recorded in configuration, of a **Permission** for a **Plugin**. A **Plugin** cannot start without a **Grant** for every **Permission** it requests.
_Avoid_: Allow, authorization

### Management

**Operator**:
The single person who manages a **Kiosk** and holds its **Admin Token**.
_Avoid_: User, admin, owner

**Admin Token**:
The bearer token that authenticates the **Operator** to the **Management API** and **Management UI**.
_Avoid_: API key, password

**Management API**:
The authenticated HTTP interface through which the **Operator** controls the **Agent**.
_Avoid_: Admin API, REST API

**Management UI**:
The web dashboard the **Operator** uses, which drives the **Management API**.
_Avoid_: Dashboard, admin panel, web UI
