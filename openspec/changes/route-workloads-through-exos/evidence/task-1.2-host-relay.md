# Task 1.2: the daemon's exOS side

Fixture evidence only. The guest is the real guest helper (`Integration/guest/bridge.py`) with Unix sockets in place of vsock, over a fixture Incus and a fixture router. No appliance, VM, exOS process or real Incus took part. No surface uses `exos.sock`. Task 1.2 stays open because of the point below.

| Part of the task | Tests (`Tests/MacusTests/ExosRelayTests.swift`) |
| --- | --- |
| `exos.sock` on the flow-controlled relay, half-close | `exosSocketRelaysBinaryAndHalfCloseToTheRouter` |
| A stalled stream holds up no other stream, status or health | `stalledExosStreamHoldsUpNothingElse` |
| Private status names `exos.sock`, and health, progress, capabilities and events name no socket | `runtimeRoutesPublishExosReadinessBesideTodaysFields` |
| No answer of the public `/runtime` or of the runtime operations on `/mcp` names a private socket | every request in `runtime_test.exs` and `dex/runtime_test.exs` |
| An old appliance, or one with another relay version | `applianceWithoutThisRelayIsIncompatibleAndGetsNoRequest` |
| Owner-only socket. Failing to create it leaves today's sockets serving | `exosSocketIsPrivateAndOptional` |
| No router, and a stream from an earlier boot | `exosSocketClosesWithoutAnAnswerWhileNoRouterServes`, `exosStreamOfAnEarlierBootIsRefused` |
| The four readiness states | `exosReadinessFollowsTheRouterAndNeverTheRuntime`, `exosThatNeverAnswersStopsCountingAsStarting`, `silentRouterDelaysStatusOnceAndBriefly`, `exosProbeBoundsTheConnectionAttemptToo` |
| Status and health routes, and CLI text as before | `runtimeRoutesPublishExosReadinessBesideTodaysFields`, `exosReportNeverFailsGuestHealth`, `healthIsRefusedWhenTheGuestStopsWhileTheRouterIsAsked`, `upgradeAvailabilityIsShownInStartAndStatus` |
| Upgrade inventory from the helper without a router, and from an older appliance over the Incus relay. An upgrade ends open exOS streams | `helperAndRelayListTheSameNames`, `upgradeReadsNamesFromTheHelperAndEndsExosStreams`, `malformedHelperInventoryIsRefused` |

## Open

- **A run on a real appliance with a real router.** exOS serves the [readiness route](https://github.com/upmaru/exos/blob/2907257894ef03ae7efde2b8863ea046ab02ebda/docs/router.md#readiness) of design decision 13 since, with the answers that the fixture router gives here. Only the fixture has been asked so far.

## For later stages

- Whether Incus still runs operations is read through `RelayIncusQuery`. Design decision 13 proposes a count from the guest helper before stage 3 removes that relay.
- The writer of the exOS seed record is missing (task 1.1). Nothing in this task needs it, because the readiness check is not signed.
