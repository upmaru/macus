## Context

The reference is the Macus Miro board uXjVEEZoHtM=, including the Agents and Network HTML frames. Use system type at compact Mac sizes, semantic colors, native split navigation, grouped data surfaces and Liquid Glass for floating controls. Preserve the system toolbar and sidebar affordances.

## Decisions

Keep SwiftUI in MacusUI and MacusApp. Pass immutable data and explicit action closures to views. MacusAppCore owns gateway state and decoding. MacusUI has no service, storage or VM dependencies. Only a separate design review entry point supplies illustrative records and previews of planned flows. Production never substitutes those records for a failed or unavailable feed.

Draw graph edges in Canvas and expose nodes as keyboard-accessible controls with stable identifiers distinct from display names. Fit around controls at first display. Network has project filters, route details and zoom over its map. Agents has a selection inspector with activity, direct external callers and optional delegation. Preserve user selection through updates where possible.

## Boundaries

Use the existing owner's pinned runtime connection and access records. Respect directory selection, freshness and the lifetime of visible views. An unavailable integration must say what is missing. Future agent, network, owner decision and provider APIs, identity enrollment and terminal transport remain under their respective capability contracts. No shell, enrollment, workload configuration or approval is triggered by viewing a design.

## Verification

Validate both schemes through SwiftPM, exercise offline, unavailable and populated states, and inspect native window renders at desktop and narrow sizes. Test record handling and graph identities. Keep hardware qualification separate.
