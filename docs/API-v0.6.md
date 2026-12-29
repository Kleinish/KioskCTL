# Management API v0.6

The API and UI are served over HTTPS (`https://KIOSK-IP:2324`, self-signed certificate; see [INSTALLATION](INSTALLATION.md#management-api-and-ui-over-https)). Plain HTTP is served only to loopback clients on the Kiosk, such as the kiosk Browser at `http://127.0.0.1:2324`; plain-HTTP connections from other addresses are closed without a response.

`GET /api/health` is unauthenticated. Other `/api` routes require `X-API-Key: TOKEN` unless authentication is disabled, over HTTPS and loopback alike. Requests and responses use JSON.

Stable groups are `/api/status`, `/api/diagnostics`, `/api/browser/*`, `/api/display/*`, `/api/input/*`, `/api/idle/*`, `/api/screensaver/*`, `/api/mqtt/*`, and `/api/plugins/*`. v0.6 retains v0.5.2 route names for UI compatibility.

External plugin calls use `POST /api/plugins/{id}/call` with `{"method":"status","params":{}}`. The host verifies manifest permissions against `plugins.{id}.granted_permissions`.

Errors use an appropriate status and `{"detail":"message"}`. Do not expose the API to the public Internet.
