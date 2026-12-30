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
| `input` | Touch rotation and pointer/touchpad suppression |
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
