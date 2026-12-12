# Native workspace design

## Context

The reference is the Macus Miro board uXjVEEZoHtM=, including the Agents and Network HTML frames. Use system type at compact Mac sizes, semantic colors, grouped data surfaces and Liquid Glass for floating controls and the sidebar. Preserve the system toolbar.

## Decisions

Keep SwiftUI in MacusUI and MacusApp. Pass immutable data and explicit action closures to views. MacusAppCore owns gateway state and decoding. MacusUI has no service, storage or VM dependencies. Only a separate design review entry point supplies illustrative records and previews of planned flows. Production never substitutes those records for a failed or unavailable feed.

The sidebar is a Liquid Glass panel floating over the page, inset from the window's edges as in the board, rather than a split view column. On current macOS the system draws its split view sidebar as a flush column and SwiftUI cannot inset it. Pages lay out beside the panel and their backgrounds run beneath it, and the workspace draws the page title in the toolbar's row beside it. The sidebar keeps a system list, so selection, keyboard navigation and accessibility stay native; resizing and collapsing the sidebar are not offered.

Draw graph edges in Canvas and expose nodes as keyboard-accessible controls with stable identifiers distinct from display names. Fit around controls at first display. Production Network shows the published gateway and adds the appliance only while runtime observations are current. In Design Review, Network has project filters, route details and zoom over its map. Agents has a selection inspector with activity, direct external callers and optional delegation. Preserve user selection through updates where possible.

## Boundaries

Use the existing owner's pinned runtime connection and access records. Respect directory selection, freshness and the lifetime of visible views. An unavailable integration must say what is missing. Future agent, network, owner decision and provider APIs, identity enrollment and terminal transport remain under their respective capability contracts. No shell, enrollment, workload configuration or approval is triggered by viewing a design.

## Risks and trade-offs

- Illustrative workflows can be mistaken for available operations. Link fixture data only into Design Review and explain missing capabilities in the client.
- A live join can race the file writer. Keep one rotation cursor for the visible log and follow through the handoff defined by add-native-app decision 9. Merge by gateway ID, preserve legacy file positions and cap the table at 50,000 rows after the initial 5,000-line read.
- Both the menu and the window can display runtime status. Track their visibility independently and leave the topic only when both are hidden.

## Verification

Validate both schemes through SwiftPM, exercise offline, unavailable and populated states, and inspect native window renders at desktop and narrow sizes. Test record handling and graph identities. Keep hardware qualification separate.
