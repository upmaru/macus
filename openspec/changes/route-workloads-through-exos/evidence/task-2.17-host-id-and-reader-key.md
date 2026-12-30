# Tasks 2.17 and 2.18: the host ID and the reader key, on the server

Recorded on 30 December 2026. **Fixture evidence only.** No appliance, VM, exOS or installed Macus took part. A stand-in reports what the guest helper would, including `host_id`, which today's helper does not report. **So no installed Macus makes an ID or a key or delivers a seed yet**, and no request changes its path.

| Requirement | Test |
| --- | --- |
| The ID is generated, never changes and reaches the seed with both names in `targets` | `is generated once, names nobody and reaches the seed with the fixed names`, `another installation has another one`, `lists the host beside another target` |
| Twelve starts at once make one ID, one signing key and one reader key | `many starts at once make one ID, one signing key and one reader key` |
| A stop between the record and its event leaves neither | `a stop before its event is written leaves none, and the next start makes one` |
| The database itself refuses another ID, a second record and a deletion | `the database refuses another ID, a second one and a deletion` |
| New store, existing data disk | `a new store takes the ID of the disk, and says that the key is gone`, `a new store beside the kept key files needs no decision` |
| Kept store, new data disk | `a new disk gets the same ID and the same keys` |
| Store and data disk of different installations | `the disk of another installation gets nothing, and nothing is changed` |
| No list of agent projects for the disk of another installation, before the comparison, or for an appliance that cannot name the host | `of another installation: nothing is asked, recorded or sent until it is gone`, `is compared before the first request, also right after a start`, `whose host the appliance does not name gets nothing`, `a release compares the host` |
| A lost or damaged reader key: a closed project leaves the VM, and no seed goes | `of this host: with a deleted reader key a closed project leaves the VM, and no seed goes`, and the same with a `damaged` one |
| Without the signing key, or if nothing compared the host, no list goes | `of this host gets nothing without the signing key`, ``gets nothing if only `settle` is configured, because nothing compared the host`` |
| A seed that exOS does not take does not stop the list | `of this host gets its list also if exOS does not take the seed` |
| An appliance that cannot name the host | `nothing is made for an appliance that cannot name the host` |
| First key: on disk and tried before it is recorded, a stop at each step | `are on disk and work before exOS can learn them`, `a stop after the file and before the record leads to no second key`, `a stop before delivery sends the same key` |
| Missing, damaged and unsafe files, and a key that only the appliance knows | `a deleted file is reported, and no other key is made`, `an unsafe file is refused and left alone, also by a replacement`, `a key that only the appliance knows is missing until its file is back` |
| Without the key exOS gets no search and no submission. Host operations go on | `exOS gets no search and no submission, and host operations go on` |
| Replacement: confirmation, the separate option after a loss, a stop at each step, several commands at once | the tests under `a replacement` |
| Two retired keys and the current one each open their own content | `keeps every earlier key, and each opens its own content` |
| No byte of a private key in the log, the database, an answer, the seed or a forced crash | `is made, delivered, replaced and reported without a byte of a key` |
| The switch to exOS waits for the key | `the switch waits for the key` |
| It names a foreign or unknown disk, or a missing signing key, as what it is | `the switch names another problem than the key as what it is` |

The tests are in `server/test/macus/exos/identity_test.exs`, `seed_test.exs` and `server/test/macus_web/mcp_exos_test.exs`. The checks of a key file are in `reader_key_test.exs`, and those of the list of agent projects in `access_delivery_test.exs`.

Each of 46 guards was broken once, one at a time. Tests failed every time.

## Choices

- **Nothing is made unless the appliance says that its disk has no host.** The seed file is on the root disk, so `absent` alone can also mean a new root beside an old data disk.
- **A key that only the appliance names is recorded as current.** exOS seals to it, whatever older key Macus still has.
- **A missing signing key is made only while no disk names this host.** Later it is reported as `signing_key_missing`.
- **Receipts are still read without the key.** They are not sealed. Everything else of an agent stops, also `GET /catalog`, which only prepares a submission.
- **The owner's part on the control socket** is `GET /control/exos` and `POST /control/exos/reader-key`.

## Open

- **Guest helper and daemon:** keep the host ID with the data disk, report it as `exos_seed.host_id`, `null` for a disk without one, and refuse a seed for another host.
- **CLI:** `macus exos reader-key replace`, and the report in `macus runtime status` and `macus doctor`.
- A run on a real appliance.
