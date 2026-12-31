# Task 0.4 — exOS policy namespaces

[Macus #194](https://github.com/upmaru/macus/issues/194) pairs the policy change in [exOS #141](https://github.com/upmaru/exos/pull/141) with Macus. The checks below used Macus `7df1cab9683e4c6ef76f9c31ec927834dd0e1fa8` and [exOS `94af842`](https://github.com/upmaru/exos/tree/94af842504395a3aa001210948234360c1f2f422).

## What passed

The [policy check](../../../../Integration/scripts/check-exos-policy.exs) loads the parser, containment check and evaluator from trusted exOS source in the test VM. Neither application starts. Both cases passed.

- The [recovery fixture](../../../../server/test/support/exos_core.ex) names host `vz` in policy settings and documents. Its grants and approver name target `vz-1`. The second case widens the baseline to three projects.
- exOS accepted the initial documents and the replacement that Macus wrote. The digest matched, the grants fit within the baseline and the owner remained an approver of creates in `agents`. Both implementations reported only `agents` for all three reads and for submitting a create. The other agent got no projects.
- Replacing `namespaces` with `projects` in either a grant or an approver failed parsing in both documents.

The focused Macus suite passed 270 tests. These cover malformed or mixed fields on read and before signing, the requirement for `restricted` on unattended reads, narrowing grants on closure, native Incus `project` input and owner-facing project names.

The signed Incus list keeps `projects`. Its encoder, tests and [wire fixture](../../../../server/test/fixtures/access-list-v1.json) are unchanged from Macus `a90fba0`. The fixture matched the exOS file byte for byte. The access-list tests matched the canonical payloads of all three accepted vectors and verified their signatures. Newly generated signatures can vary.

## Repeat with local dependencies

From the Macus root, set `EXOS_CHECKOUT` to a trusted checkout of that exOS revision.

```sh
cmp server/test/fixtures/access-list-v1.json "$EXOS_CHECKOUT/providers/exos-incus-access/test/fixtures/access-list-v1.json"
cd server
export MIX_ENV=test HEX_OFFLINE=1 EXOS_SOURCE="" EXOS_ACCESS_SOURCE=""
mix compile --no-deps-check --warnings-as-errors
mix run --no-start --no-deps-check --no-compile ../Integration/scripts/check-exos-policy.exs "$EXOS_CHECKOUT"
mix test --no-deps-check --warnings-as-errors --max-cases 1 --seed 194 \
  test/macus/exos/agent_access_test.exs test/macus/exos/closing_test.exs \
  test/macus/exos/access_list_test.exs test/macus/exos/agent_test.exs \
  test/macus_web/mcp_exos_test.exs test/macus/control_test.exs \
  test/macus/exos/access_delivery_test.exs test/macus/exos/incus_access_test.exs
```

## Still open

Task 0.4 needs the matching appliance image. Rerun the [real-core activity suite](../../../../Integration/scripts/check-real-exos.sh) against the new pair and record both revisions and exactly one create after recovery. The [earlier run](../../route-workloads-through-exos/evidence/real-exos-activity-gap.md) covered older revisions. Image and hardware checks remain separate under [Macus #146](https://github.com/upmaru/macus/issues/146).
