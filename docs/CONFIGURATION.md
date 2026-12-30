# Configuration reference

The default is `/etc/kioskctl/config.yaml`; override it with `--config` or `KIOSKCTL_CONFIG`.

| Section | Purpose |
|---|---|
| `device` | Friendly kiosk name |
| `browser` | URL, executable/profile, tabs, zoom, touch UI, prompts |
| `launcher` | Optional native/local application launched instead of Chromium |
| `admin` | Bind address, port, API-token authentication, and the TLS certificate and key. Served over HTTPS only, with the generated `/etc/kioskctl/tls/server.{crt,key}` unless `admin.tls` names your own pair (see [TLS certificate and key](#tls-certificate-and-key)); plain HTTP from loopback only (see [INSTALLATION](INSTALLATION.md#management-api-and-ui-over-https)) |
| `system` | User, TTY/session service, power-action policy |
| `display` | Output, mode, refresh, scale, transform, brightness |
| `input` | Input Suppression (touchscreen-emulated pointer, touchpad) and touch rotation, enforced at the compositor (see [Input settings](#input-settings)) |
| `monitoring` | CPU, memory, disk, temperature thresholds |
| `idle` | Dimming, panel-off, wake policy |
| `screensaver` | Local image slideshow |
| `mqtt` | Broker credentials and base topic |
| `plugins` | Built-ins, external directory, permission grants |

Secrets remain in the root-owned config. API responses reveal only whether a secret is set. Empty password/API-key updates preserve the stored value.

Use `kioskctl --config ./config.yaml check-config` to validate, or `print-config` for a redacted merged view.

`version` is the config schema; this release uses 13. The Agent and `check-config` accept a file with an older schema and migrate it in memory. `kioskctl migrate-config` writes that migration back to the file, keeping its owner and mode; settings the file leaves out are not added, so their defaults keep applying. The installer runs it on every Upgrade and Legacy Account migration, after it has backed up the config. A schema newer than the binary supports is rejected. Schema 13 is the HTTPS-only schema; a schema-12 config is from a plain-HTTP install (see [Upgrading a plain-HTTP install to HTTPS](INSTALLATION.md#upgrading-a-plain-http-install-to-https)).

## TLS certificate and key

The Agent serves the Management API and UI over HTTPS only. By default it uses
the self-signed pair the installer generates, `/etc/kioskctl/tls/server.crt`
and `server.key`. To use a certificate from a CA you already trust, set both
paths in `admin.tls`:

```yaml
admin:
  host: 0.0.0.0
  port: 2324
  auth:
    enabled: true
    token: CHANGE_ME
  tls:
    certificate: /etc/kioskctl/tls/kiosk.example.pem   # PEM; server certificate first, then any intermediates
    key: /etc/kioskctl/tls/kiosk.example.key           # PEM private key (PKCS#8, PKCS#1 RSA or SEC1 EC)
```

| Key | Default | Meaning |
|---|---|---|
| `admin.tls.certificate` | `""` | Absolute path of a PEM certificate file. The first certificate is the server's; any that follow (intermediates) are sent with it, so a "full chain" file works. Empty: use the generated pair. |
| `admin.tls.key` | `""` | Absolute path of the PEM private key for that certificate. Empty: use the generated pair. |

- Set **both** or **neither** (empty or `null` both count as not set).
  Setting only one, a relative path, a non-string value, or `admin.tls` to
  something other than a mapping makes the config invalid: `check-config` and the Agent
  report it, for example
  `Error: admin.tls.certificate is set but admin.tls.key is empty. Set both to use your own certificate and key, or leave both empty to use the generated pair`.
- The Agent reads the pair once, at startup, so restart it after changing the
  settings or replacing the files (`sudo systemctl restart kioskctl-agent`).
  The Agent runs as root, so the key can be root-owned with mode 0600.
- If the configured certificate or key cannot be read, contains no PEM
  certificate or usable private key, or the key does not belong to the
  certificate, the Agent **does not start**. It never falls back to the
  generated pair or to plain HTTP. The error names the file and the setting,
  for example:

  ```text
  Error: TLS certificate /etc/kioskctl/tls/kiosk.example.pem (admin.tls.certificate) cannot be read. The Agent serves the Management API over HTTPS only and does not start without a valid certificate and key; it does not fall back to the generated self-signed pair

  Caused by:
      No such file or directory (os error 2)
  ```

  ```text
  Error: TLS certificate /etc/kioskctl/tls/kiosk.example.pem (admin.tls.certificate) and key /etc/kioskctl/tls/server.key (admin.tls.key) cannot be used together: keys may not be consistent: KeyMismatch. The Agent serves the Management API over HTTPS only and does not start without a valid certificate and key; it does not fall back to the generated self-signed pair
  ```

- On startup the Agent prints the certificate it serves and its SHA-256
  fingerprint to its journal:

  ```text
  kioskctl 0.6.20 listening on https://0.0.0.0:2324 (plain HTTP from loopback only); certificate SHA-256 fingerprint D9:83:…:80:1A (/etc/kioskctl/tls/kiosk.example.pem)
  ```

- The installer still generates and keeps `/etc/kioskctl/tls/server.{crt,key}`
  and prints *that* certificate's fingerprint; with `admin.tls` set, the
  Agent's journal line above is the one that matches what clients see.
- Plain HTTP from loopback (the kiosk Browser) and the Admin Token work the
  same with either pair.

## Input settings

Input Suppression is done at the compositor (ADR-0004), never in the page, so
it covers Chromium and a Launcher App alike. Stock Cage (Arch `cage` 0.3.1) has
no input settings, config or IPC of its own. What it honours are libinput's
udev properties, read when libinput adds a device and before it opens it:

- `LIBINPUT_IGNORE_DEVICE=1`: libinput never opens the device, so Cage, and
  every application in the session, gets no events from it. When no pointer is
  left, Cage also hides the cursor.
- `LIBINPUT_CALIBRATION_MATRIX`: the touchscreen's default calibration.

The Agent turns the settings below into one managed rule file,
`/etc/udev/rules.d/99-kioskctl-input.rules`. It writes the file only when it
must change (or removes it when no rule is needed). It then runs `udevadm
control --reload`, `udevadm trigger --action=change --subsystem-match=input`
and `udevadm settle`, and restarts a running session with `systemctl
try-restart kioskctl-browser.service`. libinput reads the properties only when
it adds a device, so every change restarts Chromium or the Launcher App. A
hot-plugged touchpad is covered as soon as it appears. The Agent does this at
startup, on `POST /api/input/config` and `POST /api/display/config`, and when
kiosk mode is enabled or disabled. If `udevadm` fails, the previous rule file is
put back, the request fails with the error, and the session is not restarted.

| Key | Default | What it does |
|---|---|---|
| `input.ignore_touch_mouse_emulation` | `true` | Ignores the mouse nodes that share a touchscreen's `phys` (the compatibility pointer some touchscreens expose next to their touch node, which keeps a cursor on screen). Real mice, touchpads and the touch node itself are not matched. The rule names the `phys` values found when it is written; a touchscreen plugged in later is covered at the next apply (for example the next Agent start). A `phys` with characters that are not a plain literal in a udev match (`*?[]\|"`, spaces) is not written and the device is reported as not suppressed. |
| `input.disable_touchpad_in_kiosk` | `false` | Ignores every touchpad (`ID_INPUT_TOUCHPAD=1`) **while kiosk mode is enabled** (`/etc/kioskctl/kiosk.enabled`). Disabling kiosk mode removes the rule. udev properties apply to the whole Kiosk, so while the rule is in place no other libinput compositor on the machine gets the touchpad either. |
| `input.rotate_touch_with_display` | `true` | Gives touchscreens the calibration matrix for `display.transform`: `90` → `0 -1 1 1 0 0`, `180` → `-1 0 1 0 -1 1`, `270` → `0 1 0 -1 0 1` (wlroots' own touch transform). `normal` needs no rule. Cage only maps touch to an output when wlroots knows the output's name, which its libinput backend never sets, so without this a rotated display gets unrotated touch. The rule replaces any calibration matrix from hwdb for that touchscreen. |

All three must be `true` or `false`; anything else is rejected (`input.<key>
must be true or false`) and nothing is saved. The Management UI's
**Display & Input** form sends these keys with the display settings, and they
are saved under `input`. The 0.6 UI saved them under `display`; a value found
there is read as the input setting and moves to `input` at the next save.

The uninstall scripts do not remove the rule file. To remove it by hand after
an uninstall:

```bash
sudo rm /etc/udev/rules.d/99-kioskctl-input.rules
sudo udevadm control --reload
sudo udevadm trigger --action=change --subsystem-match=input
```

Then restart whatever compositor uses the devices.

### What the status reports

`GET /api/status` reads the state back from the Kiosk on every request rather
than echoing the config:

- `input_devices`: every `/dev/input/event*` node with its name, `phys`, udev
  class (`touchscreen`, `touchpad`, `tablet`, `mouse`, `keyboard`, `other`),
  `ignored_by_libinput`, `calibration_matrix`, and `open_in_compositor`
  (whether the running Cage holds the node open, from `/proc/<pid>/fd`; `null`
  when Cage is not running).
- `touch_pointer_suppression` and `touchpad_suppression`: `enabled`, the
  `candidates` (each with `ignored_by_libinput`, `open_in_compositor` and
  `suppressed`), `active_count`, `rule_installed` and `state`. The touchpad
  entry also has `configured` and `kiosk_enabled`.
- `touch_mapping`: `enabled`, `transform`, the wanted `matrix`, the
  `touchscreens`, the matrices udev has applied (`active_matrices`) and `state`.
- `input_suppression`: whether Cage is running, the rule file, and
  `not_enforced` (below).

| `state` | Meaning |
|---|---|
| `active` | Every candidate is ignored by udev **and** not open in the running Cage. For touch mapping: every touchscreen has the matrix, and the running Cage was not already running when the Agent wrote the rule. If the Agent restarted since, it goes by start times instead: a rule file written more than a second after Cage started means `pending_restart`. |
| `pending_restart` | udev has the property, but the running Cage opened the device before that. It applies when the session restarts. |
| `not_applied` | The mode is on but udev does not have the property for every candidate (the rule did not take, or a `phys` could not be matched safely). |
| `waiting_for_compositor` | udev has the property; Cage is not running. |
| `unknown` | Cage is running but its open devices cannot be read. |
| `suppressed_outside_kioskctl` | The mode is off but udev still ignores a candidate, for example because of a rule left by an older release (`99-kioskctl-touch-pointer.rules`, `99-kioskctl-touchpad.rules`). |
| `off`, `no_devices`, `not_needed` | The mode is off; it is on but there is no such device; no matrix is needed (`display.transform: normal`). |

### What stock Cage cannot suppress

Input Suppression covers physical devices handled by libinput. It does not
cover:

- **Virtual pointers and keyboards.** Cage 0.3.1 always offers
  `zwlr_virtual_pointer_manager_v1` and `zwp_virtual_keyboard_manager_v1`, and
  no option turns them off. A Wayland client in the session, such as a Launcher
  App or a tool it starts, can create a pointer that libinput never sees. A
  Chromium page cannot use these protocols.
- **Reading `/dev/input` directly.** The installer adds the `kiosk` account to
  the `input` group, so a Launcher App can open an event node itself and read a
  suppressed touchpad (it cannot pass those events to other applications).

The status lists both under `input_suppression.not_enforced`, and `active`
never covers them.

## Native application launcher

By default, kioskctl starts Chromium and exposes the screenshot, remote input, page, and CDP controls in the dashboard. To run a local graphical application instead, set an absolute executable path in `launcher.command`:

```yaml
launcher:
  command: /opt/my-kiosk-app/my-kiosk-app
  args: ["--fullscreen"]
  working_directory: /opt/my-kiosk-app
  environment:
    APP_THEME: dark
```

The command runs inside the same Cage/Wayland session as Chromium would. An empty `launcher.command` restores the Chromium kiosk. Native applications do not provide Chromium DevTools, so the dashboard's screenshot, remote browser input, navigation, and configured-page controls are unavailable; hardware controls, diagnostics, plugins, and the management API remain available.
