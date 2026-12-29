# Task 4.2: each guard broken once

Recorded on 29 December 2026, with fixtures only. No VM, real ZFS, real exOS or installed Macus was used.

Each guard was removed or reversed on its own, the tests ran, and the code was restored. A guard counts only if a test failed. An earlier run counts only if the code of the guard is the same today.

| Task | Earlier run that still holds | Broken now | Without a test at first |
| --- | --- | --- | --- |
| 1.1 Storage step | 17, for `bfee2db` in [upmaru/macus#173](https://github.com/upmaru/macus/pull/173). One belongs to 1.2. `storage.sh` has not changed since | 38 more | 6 |
| 2.1 Guest health | None. Parts of the code changed after the first run | 24, of which 14 again | 0 |
| 3.2 Record on the Mac | 15, for `4625f5f` in [upmaru/macus#177](https://github.com/upmaru/macus/pull/177). 4 of them belong to 3.1 | 15, of which 14 again because their code, or code beside it, changed since | 0 |
| 3.3 Upgrade and rollback | 22, for `e200478` in [upmaru/macus#179](https://github.com/upmaru/macus/pull/179). That code has not changed since | 7, of which one again, because it had only made the test run crash | 1 |

These guards had no failing test. Each has one now, and the same break makes it fail:

| Guard | Test |
| --- | --- |
| A record of the pool with two lines is refused | `test_a_record_that_cannot_be_read_is_not_an_empty_one` |
| A mount that reports success and did not happen is not believed | `test_a_mount_that_did_not_happen_is_not_believed` |
| A refused provider that cannot be unmounted stops all of exOS | `test_a_refused_provider_that_cannot_be_unmounted_stops_exos` |
| A directory gets mode 0700 again | `test_a_directory_that_others_could_open_is_closed_again` |
| The record of the pool is never replaced by an unusable one | `test_a_record_is_never_replaced_by_an_unusable_one` |
| New directories are synced to disk before the record names them | `test_new_directories_are_on_disk_before_the_record_names_them` |
| A rollback does not use a later data copy of another Incus package | `rollbackNeverPairsARootWithACopyOfAnotherIncusPackage` |

Only tests were added. The guards themselves were right.
