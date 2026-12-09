# Agent runs as root, Browser runs as the Kiosk Account

The **Agent** runs as `User=root`, `Group=kiosk`. The **Browser** session runs as `kiosk`. This is an owner-approved exception to the earlier criterion that all systemd units run as `kiosk` (issue #18).

The Agent performs privileged management work: service control, config and TLS handling, and system changes. Running it as `kiosk` would need a privileged helper or polkit rules, a large change with its own security surface, for a machine with a single **Operator**. The `kiosk` group gives the Agent read access to what the session shares, and the unprivileged account still runs everything that touches web content.

## Consequences

- The Agent inherits root privileges. External plugins are trusted local programs (see `docs/PLUGINS.md`), so the plugin trust boundary is unchanged.
- Every management operation must still be verified to work under this identity (spec #25).
- Config, TLS material and application files stay root-owned. Only kiosk-written state belongs to the **Kiosk Account**.
- Revisit if a sandboxed plugin host or a privileged-helper design is ever adopted.
