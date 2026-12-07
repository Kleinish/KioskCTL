# Disable input at the compositor, not in the browser

Touch, pointer and touchpad suppression is done at the Wayland compositor/session level (Cage), not by filtering events in Chromium or the page. Compositor-level disable works for the optional native launcher as well as Chromium, and the page cannot bypass it. Browser-level blocking would only cover Chromium.

## Consequences

- The behaviour depends on what the compositor exposes, so the supported compositor is part of the contract.
- The existing suppression code (`input` config section) should be checked against this decision.
