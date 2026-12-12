## 1. Native presentation

- [x] 1.1 Add the isolated MacusUI target, workspace navigation, overview and status surfaces. Verify the public client and headless package boundaries.
- [x] 1.2 In Design Review, build selectable, filterable graph surfaces and inspectors for direct, delegated and network relationships. Verify graph identity and filtering.
- [x] 1.3 Build shared tables, instance detail, policy, provider, review and setup surfaces. Supply a separate review entry point for all board states.

## 2. Integration and verification

- [x] 2.1 Wire supported gateway and access data into the production application, preserve offline and unavailable conditions and verify fixture isolation. Detailed log behavior and verification are tracked in add-native-app tasks 7.1 and 7.2.
- [x] 2.2 Verify strict planning, Swift builds, tests, packaging and native layouts. Record any outstanding release or hardware checks separately.

### Local verification

The initial SwiftPM build passed 67 App tests with warnings treated as errors. Both ad-hoc signed bundles built and passed signature verification. The production app launched against an absent isolated state directory and left it absent. The design-review app opened separately. Native views were rendered at 1344 × 800 and 920 × 580 points for layout review. Offscreen rendering does not reproduce the window compositor’s glass material. Hardware acceptance and live appliance qualification remain separate opt-in work under add-native-app.

## 3. Integrated page headers

- [x] 3.1 Pair the inset glass sidebar with a rounded page surface and inline headings in both clients. Keep maps immersive.
- [x] 3.2 Adopt the reviewed Policy layout, separate active and draft state, and verify compact layouts, light and dark appearances and app isolation.

SwiftPM passed all 70 app tests with warnings treated as errors. The app boundary check and signature verification passed for the updated build. Native window captures covered 920 and 1240 point widths in light and dark appearances. In the compact Policy view an edited sample rule showed both the active revision and unapplied changes. Graphs opened with the canvas clear of detail panels. Production used an isolated state directory and showed the unavailable Policy view.
