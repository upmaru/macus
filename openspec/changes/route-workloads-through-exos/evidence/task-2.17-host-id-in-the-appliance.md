# Tasks 2.17 and 2.18: the host ID in the appliance, and the command line

Recorded on 30 December 2026. **Fixture evidence only.** No appliance, VM, real ZFS, exOS or installed Macus took part. A script stands in for ZFS, and the real guest helper runs on the Mac. No released appliance keeps the exOS state on its data disk, so nothing changes for an installed Macus.

| Requirement | Test |
| --- | --- |
| The host is on the data disk before any exOS state | `test_a_new_pool_gets_the_host_of_the_seed_before_any_state` |
| A stop at each of the 10 steps never leaves state without a host | `test_a_stop_after_any_step_never_leaves_state_without_a_host` |
| An installed seed for another host does not open the state | `test_the_seed_of_another_host_finds_no_state` |
| A seed that is missing, damaged or without a valid host does not open it either, and is not reported as another host | `test_a_seed_without_a_valid_host_is_not_taken_for_another_host` |
| No host without a valid ID, and no state without a host | `test_a_pool_that_cannot_get_a_host_gets_no_state` |
| A disk without a host is `null`, also on a new root | `test_a_new_data_disk_has_no_host_until_exos_has_state_on_it`, `test_a_host_is_reported_although_exos_did_not_start` |
| A host that is not known is never reported as none, and no seed is installed | `test_a_host_that_is_not_known_is_never_a_disk_without_one` |
| A seed for another host changes nothing and restarts nothing | `test_a_seed_for_another_host_changes_nothing` |
| ext4, and an image without exOS state on the data disk | `test_ext4_gets_the_seed_so_that_the_refusal_of_its_state_is_seen`, `test_an_image_that_keeps_no_state_on_the_data_disk_reports_no_host` |
| The daemon keeps no field, `null` and an ID apart | `diskWithoutAHostIsNotAnApplianceThatDoesNotSay`, `healthNamesTheHostOfTheDataDiskAndAnotherHostIsRefused` |
| Status and doctor say what is wrong, and nothing without exOS | `statusAndDoctorSayWhatIsWrongWithTheHostOrTheReaderKey`, `onlyDoctorNamesTheHostAndAWaitingKey`, `nothingIsShownWithoutExos`, `anUnknownIdentityIsNotShownAsWorking` |
| Replacing needs a confirmation, and a loss its own option | `anotherReaderKeyNeedsAConfirmation`, `aLostKeyIsGivenUpOnlyInItsOwnWords`, `givingUpALostKeyNeedsAConfirmationToo`, `anotherConflictDoesNotOfferToLoseAnything` |
| A lost answer is not a failure, and nothing is sent twice | `aLostAnswerIsNotTakenForAFailure` |

The tests are in `Integration/tests/test_storage_exos.py`, `Integration/tests/test_exos_bridge.py`, `Tests/MacusTests/ExosRelayTests.swift` and `Tests/MacusTests/ExosReaderKeyTests.swift`.

Each of 30 guards was broken once, one at a time. Tests failed every time.

## Choices

- **Only the state step writes the host.** It runs before exOS at each start, also when nobody delivers a seed. The helper reads the host and compares.
- **State without a host is refused, not adopted.** Only an unreleased build can have made it.
- **ext4 is reported as a disk without a host.** exOS never has state there. The seed still arrives, so the owner sees `unsupported_storage`.

## Open

- A run on a real appliance.
