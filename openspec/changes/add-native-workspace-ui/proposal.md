# Add the native Macus workspace and a separate design review app

## Why

The gateway client has a runtime overview. The Macus board defines a larger workspace whose content, typography, navigation and graph interactions should be shared between the shipping client and design review.

## What Changes

- Add a native SwiftUI presentation target in App with compact navigation, data tables, status panels, graph inspection and workflow sheets.
- Connect the application to existing public data sources and keep review fixtures out of the production executable. Expose design states through a separate review entry point.
- Use the production gateway and runtime for Network. Keep project filtering and agent graphs in Design Review until corresponding feeds exist.
- Preserve the client restrictions of add-native-app. A design for a future operation grants no new permission.

## Capabilities

### New Capabilities

- `native-workspace-ui` — presentation and navigation of the optional macOS client.

### Modified Capabilities

None.

## Impact

The App package and its isolation checks change. Existing server protocols, authorization and runtime installation are unaffected.
