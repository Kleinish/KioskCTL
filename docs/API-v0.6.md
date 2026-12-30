# Management API v0.6

The API and UI are served over HTTPS (`https://KIOSK-IP:2324`, self-signed certificate; see [INSTALLATION](INSTALLATION.md#management-api-and-ui-over-https)). Plain HTTP is served only to loopback clients on the Kiosk, such as the kiosk Browser at `http://127.0.0.1:2324`; plain-HTTP connections from other addresses are closed without a response.

`GET /api/health` is unauthenticated. Other `/api` routes require `X-API-Key: TOKEN` unless authentication is disabled, over HTTPS and loopback alike. Requests and responses use JSON.

Stable groups are `/api/status`, `/api/diagnostics`, `/api/browser/*`, `/api/display/*`, `/api/input/*`, `/api/idle/*`, `/api/screensaver/*`, `/api/mqtt/*`, and `/api/plugins/*`. v0.6 retains v0.5.2 route names for UI compatibility.

`GET /api/status` includes the real Input Suppression state, read from udev and the running Cage on each request: `input_devices`, `touch_pointer_suppression`, `touchpad_suppression`, `touch_mapping` and `input_suppression`. `POST /api/input/config` (and `POST /api/display/config`, whose `rotate_touch_with_display`, `ignore_touch_mouse_emulation` and `disable_touchpad_in_kiosk` fields are saved under `input`) applies the input rules and returns `session_restarted` plus that state under `input`. See [CONFIGURATION](CONFIGURATION.md#input-settings) for the fields, the `state` values and what stock Cage cannot suppress.

External plugin calls use `POST /api/plugins/{id}/call` with `{"method":"status","params":{}}`. The host verifies manifest permissions against `plugins.{id}.granted_permissions`.

Errors use an appropriate status and `{"detail":"message"}`. Do not expose the API to the public Internet.
