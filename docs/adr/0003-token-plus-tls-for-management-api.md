# Management API uses token authentication over TLS

The management API and UI currently serve plain HTTP on port 2324, protected only by the bearer token in `admin.auth.token`. We keep token authentication and require TLS on top of it, so the token and the remote-input and config traffic are not sent in clear text on the network. Mutual TLS or user accounts were not chosen: a kiosk has one operator and the token already models that.

## Consequences

- The agent needs certificate and key configuration and a story for provisioning them. The design for this belongs in the spec.
- Existing plain-HTTP installs need a migration path.
