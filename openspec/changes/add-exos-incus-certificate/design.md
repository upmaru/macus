# Design

**Status: proposed. Nothing is built before the owner merges this change.**

Facts about other repositories are from upmaru/exos at [`663c38a`](https://github.com/upmaru/exos/tree/663c38a0229a2a8053cd326914a171ccaf949f26), upmaru/macus-appliance at [`b5ee1e8`](https://github.com/upmaru/macus-appliance/tree/b5ee1e8b2807a91a8afc7b64132f79f20a474e43) and the source of [Incus 7.0.1](https://github.com/lxc/incus/tree/v7.0.1). They were read, not run. Task 5.3 checks those about Incus against a real one.

## What the owner accepts by merging

Three points are settled and the plan builds on them:

- The certificate works only in the projects that the owner opened to agents, and Macus updates that list when it changes.
- Incus accepts these connections only from inside the Macus VM.
- The VM makes the certificate itself. The private key never leaves the VM's data disk and its backups.

These choices are open. Each has a recommendation, and the plan is written as if it were accepted:

| # | Question | Recommendation | What it costs |
| --- | --- | --- | --- |
| 1 | What may exOS do right after the VM starts? | **Nothing, until Macus has sent today's list.** So an old backup never brings back access that you have taken away | Agents wait a few seconds longer after a start |
| 2 | Can you close a project while agents use exOS? | **Yes, at any time.** Opening one stays possible only before the switch, as today | To open a project again you have to go back to the direct path first |
| 3 | What happens to a create that Incus has already started when you close its project? | **It finishes.** Everything later is refused. The instance stays, and it is yours | A create can still appear a moment after you closed the project |
| 4 | Somebody changes the certificate's rights by hand in Incus | **Macus puts its own list back within a minute and tells you.** If somebody removed the certificate, it stays removed and exOS stays out | A change by hand does not last. Use Macus's command |
| 5 | The certificate's files are damaged or were exchanged | **exOS stays out until you run one command.** If they are simply gone, the VM makes new ones and says so | Agents stop until you have run it |
| 6 | When is the certificate replaced? | **Only when you say so.** It is valid for ten years, and Macus warns 90 days before the end | Somebody has to act once in ten years |
| 7 | You have given Incus a network address of its own | **Macus leaves it alone, and exOS stays out** until you remove it | You cannot use both |
| 8 | May agents move to exOS before this works? | **No.** The switch waits until exOS can reach every project that you named | The switch can be later |
| 9 | Incus does not accept post-quantum certificates | **Use the normal kind, ECDSA P-384,** for this one connection, which never leaves the VM | One more named exception to the post-quantum rule |

## Context

| Fact | Where |
| --- | --- |
| The provider takes an HTTPS address, the fingerprint of Incus's certificate and a pair of files. It has no setting for the Unix socket | exOS `docs/incus-provider.md` |
| Before every plan, create and read it checks that its certificate is restricted, that it covers the project and that the project is restricted too | exOS `providers/exos-incus/lib/exos/incus/backend.ex` |
| A restricted certificate without a project can use no project. It still sees the server's versions and hardware, the list of certificates, the storage pools, and the images, profiles, networks and volumes of `default`, all read-only | Incus `internal/server/auth/driver_tls.go` |
| A change to the list holds from the next request on, when Incus answers it. An operation can be followed with any trusted certificate, whatever its project is | Incus `cmd/incusd/certificates.go`, `operations.go` |
| Incus refuses a list with a project that does not exist. If a project is deleted, Incus takes it off every list. If it is renamed, the list follows the new name | Incus `cmd/incusd/certificates.go`, `internal/server/db/cluster/schema.go` |
| If Incus cannot listen at its start, it logs that, tries once more after 30 seconds and runs on without | Incus `internal/server/endpoints/endpoints.go` |
| `incus remote generate-certificate` makes a pair with ECDSA P-384, valid for ten years. The image has this program | Incus `cmd/incus/remote.go`, `shared/tls/cert.go` |
| Incus keeps its certificates and its address in its database, on the data disk | `Integration/guest/storage.sh` |
| The Mac's gateway has its own list of trusted certificates and never reads the one of Incus. `incus config trust` on the Mac shows the gateway's list | `Macus.Proxy.Trust` |
| The owner names the agent projects with `macus mcp client projects`. The server keeps them, at most 16, as records with events | `Macus.Store.AgentProjects` |

## Goals

- exOS can do nothing in a project that is not on the owner's list, even if exOS, its policy or the provider has a mistake.
- Trouble with the certificate stops only the provider. exOS itself, Incus and the workloads run on.
- No private key, and no administrator's access to Incus, reaches exOS core, another provider or the Mac's agents.

## Decisions

### 1. Three walls, and what this one adds

| Wall | Who holds it | What it knows |
| --- | --- | --- |
| Policy | exOS core | Which agent may do what, in which project, with whose approval |
| The provider's own check | `exos-incus` | Whether its certificate and the project are restricted |
| **The certificate** | Incus | In which projects exOS may do anything at all |

The third one holds even if exOS does not. It is coarse: in an open project the certificate could also stop or delete instances, although exOS offers agents no such operation. Only the policy says so.

### 2. Where the list comes from and who changes it

There is one list, the agent projects in the server's store on the Mac. Nothing else is a source, neither the seed nor the policy, a file in the image or what Incus has now.

```text
owner ── macus mcp client projects ──► server (store, events)
                                         │  list and its number
                                         ▼  private runtime.sock
                                       daemon (passes it on, reads only size and state)
                                         │  vsock 8449, only for the Mac
                                         ▼
                                       guest helper ── Unix socket ──► Incus
                                         │
exOS core ── provider ── certificate ── 127.0.0.2:18443 ──────────────► Incus
```

**Only the guest helper changes the entry in Incus.** It runs as root and uses the administrator's socket already.

- The message is `{"revision": 12, "projects": ["agents"]}`: a number that only rises, and the whole list. The helper refuses a lower number than the last one in this start of the VM, and the same number with another list. So a late message never brings an old list back. If the server's store is new, it goes on above the number that health reports.
- The helper checks each name, that the project exists and that it has `restricted=true`. It leaves out a project that fails, reports it as `missing` or `unrestricted`, and covers the others. It checks again every minute, so a project that the owner repairs is covered without a new message.
- It writes the list with the ETag that it read, reads it back and answers with what is in force.
- The server compares health with its list at intervals, as it does for the seed, and sends again if they differ.
- The list does not depend on the path of agents. It is also in force before the switch, so that the switch can check it, and after a rollback, when exOS has no grants.

**Alternatives considered:**

- *The server changes Incus through `incus.sock`.* Rejected: that socket goes away in stage 3 of `route-workloads-through-exos`, and the helper is there without it.
- *The list in the seed.* Rejected: exOS restarts for each new seed, and closing a project would interrupt all agents.
- *exOS changes its own certificate.* Rejected: it would need the right that this wall takes away.
- *Take the projects from exOS's policy.* Rejected: a mistake there would then open both walls.

### 3. The pair of files

The pair lies in the directory `incus-client` below `/var/lib/tama-exos`, beside the checkpoint key. That dataset is for root only. systemd hands the two files to the provider with `LoadCredential=`, as the provider module already can.

A unit of the image, `tama-exos-incus.service`, runs a guest script of Macus as root. It starts after Incus, the storage step of exOS and the bridge, and before the provider. The provider requires it. exOS core, Incus and the bridge do not. Like everything of exOS it has the condition that the seed exists.

| The step finds | What it does |
| --- | --- |
| No directory `incus-client`, and no replacement under way (decision 8) | Makes a pair, and removes earlier entries with Macus's name from Incus |
| A good pair that Incus has never accepted, and Incus does not know it | Adds it. This is the first start, or one that was interrupted |
| A good pair and its entry | Goes on |
| A good pair that Incus once accepted, and the entry is gone | Refuses with `entry_removed` |
| A file is missing, cannot be read, has another owner or mode, is a link or does not load, or key and certificate do not belong together | Refuses with `pair_damaged` and leaves everything as it is |
| Another fingerprint than the one that was noted when the pair was made, or Incus knows it as something else than a client | Refuses with `pair_foreign` and leaves everything as it is |
| A certificate that is not valid at this time | Refuses with `not_valid` |

**Making a pair.** The step makes it in a new directory beside the final one and notes the fingerprint there. It loads both files together, syncs them and renames the directory. A rename onto a directory with files fails, so it never replaces a pair. A start first removes what an earlier one left half done. After Incus has accepted the certificate, the step adds a mark to the directory. Only with this mark does a missing entry mean that somebody removed it.

**Why a missing pair is made new and a damaged one is not.** Nothing is lost with this key: unlike the checkpoint key it proves no history, and Incus only has to learn the new one. So a missing pair needs nobody's decision. A damaged or exchanged file on this disk means that a program or a person wrote there, and the owner should hear of it. If the whole dataset is gone, the storage step has already refused with `state_missing`, and nothing is made.

**The entry in Incus** has the name `macus-exos-incus`, the type `client`, `restricted: true`, and at first no project. The name is reserved: Macus removes other entries that have it.

**The private key appears nowhere else**: not in health, a log, an error, an argument or an environment variable. A backup of the data disk contains it, as it contains the checkpoint key. Whoever has such a copy can do nothing with it on the Mac or in a network, because Incus listens only inside the VM and the gateway does not know this certificate.

### 4. The listener

The step sets `core.https_address` of Incus to `127.0.0.2:18443`.

- **Another address than 127.0.0.1**, because the port relay of Macus, with which the Mac reaches published ports, connects only to 127.0.0.1 of the VM. So the Mac cannot reach Incus this way, and no rule about ports has to be right for that.
- **An unusual port**, because a container that publishes port 8443 on all addresses of the VM could otherwise not start.
- **The step then connects once** and compares the certificate that it gets there with the one that Incus names on its Unix socket. So no other program can sit on this address unnoticed. It writes the address and the fingerprint for the provider to a file in `/run`. Both are public.
- The helper checks the fingerprint every minute. If Incus gets a new certificate, it writes the new value and restarts the provider.
- If `core.https_address` already has another value, somebody chose it. The step leaves it and refuses with `listener_conflict`. If the port is taken, it refuses with `listener_unavailable` and tries again every minute.

**Who can reach it:**

| Who | Reaches the address | What they can do without the private key |
| --- | --- | --- |
| The Mac, the network, other machines | No | Nothing |
| An instance on the bridge | No. It has its own loopback, and Linux drops such packets from outside | Nothing |
| An instance with a proxy device that connects from the VM's side, or one that shares the VM's network | Yes. Only the owner can set that up. A restricted project blocks proxy devices unless its owner allows them, as Macus does in its own project for containers. exOS's policy lists the devices that agents may use | What Incus tells everybody: its version, images marked as public, and the use of a one-time token or operation secret that they already have |
| exOS core, the router, other providers, other services of the VM | Yes | The same |

A firewall rule for users was considered and left out. It would stop only those who can do nothing there anyway, and not a proxy device, which runs as root.

**Side effect.** Incus now names this address among its own. An `incus` client that copies between two servers can try it and fails, before or after the address that works. Task 5.3 checks that such a copy still succeeds.

### 5. Order

**First start.** Storage, Incus and the bridge start as today. The Mac records the state versions and sends the seed. Then:

1. The datasets are mounted, the checkpoint key is made, and exOS starts.
2. The step makes the pair, adds it to Incus without a project, sets the listener and writes the file for the provider.
3. The provider starts. It answers every request with a refusal, because its certificate covers nothing.
4. Health says `waiting`. The server sends the list, the helper applies it, and health says `ready`.

**Every other case:**

| Case | What happens |
| --- | --- |
| **Normal start** | The same without making anything. The step first empties the list in Incus, before the provider can run. The list comes back when the server has sent it |
| **Restart of exOS alone**, for example for a new seed | The helper still has the list of this start in `/run` and applies it at once |
| **The server does not run** | The list stays empty after a start of the VM. No request of an agent could reach exOS then either |
| **Upgrade** | The new root gets no seed and no list before the upgrade is committed, so the step does not run and changes nothing. Afterwards it is a normal start with the same pair |
| **Upgrade that fails, or rollback of the root alone** | The old root finds the same pair and entry. An image from before this change does not use them. Entry and listener stay in Incus, and nobody holds the key, because that image does not mount the dataset for it |
| **Restore of an old backup with its data** | Pair, entry, listener and Incus come back together, from one moment. The old list is in the backup too, but the step empties it, and the Mac then sends today's. So a project that was closed since stays closed |
| **Restore of a backup from before the first pair** | A first start. The Mac notes the new fingerprint |
| **Restore of a backup with a certificate that was replaced** | The server knows its fingerprint as replaced and sends no list. exOS reaches nothing until the owner replaces it again. Otherwise a key that somebody else may have read would work again |
| **Runtime reset** | The disks are gone. The next start is a first start with a new pair. The list is on the Mac and stays |
| **Two changes at once** | The step and the helper use one lock. Each writes with the ETag that it read, and reads again if Incus refuses it |

### 6. Closing a project while requests run

Today `route-workloads-through-exos` refuses every change of the projects while agents use exOS. The reason is right for opening: an agent would reach more than the owner agreed to. It is wrong for closing. This change allows it, with the same command: `macus mcp client projects agents` closes every other project. `--none` closes all.

1. The server records the closing and withdraws the grants there, in one transaction. What an agent may do in the other projects stays, without a new agreement.
2. It sends the shorter list to the appliance and the new grants to exOS, both at once. Neither waits for the other. From here on the rule for ended access holds: until exOS has confirmed, Macus signs nothing for the agents concerned. They wait for that moment in their other projects too.
3. The command waits up to 10 seconds. "Closed" means that Incus **and** exOS have confirmed. Otherwise it says which one has not. The server keeps trying, and `macus mcp client list` shows it as outstanding.

| A request in that project | What happens |
| --- | --- |
| A read that Incus is answering | It finishes, and the agent can get this one answer |
| A create that waits for approval | It cannot be approved any more, and nothing is made |
| A create that was approved and has not reached Incus | The provider or Incus refuses it: `not_submitted` |
| A create that Incus has accepted | It finishes, with its start if that was part of the plan. exOS still learns the end, because following an operation needs no project |
| Anything later | Refused by exOS, by the provider and by Incus |

Instances in a closed project keep running and belong to the owner. If the VM is off, there is nothing to confirm: it starts with an empty list.

### 7. When something was changed by hand

The helper compares Incus with its list at each start, after each message and once a minute.

| It finds | What it does |
| --- | --- |
| `restricted` is off, or a project too many | Puts it back. Until then exOS's policy still refuses other projects, and the provider refuses an unrestricted certificate |
| A project too few, or another name of the entry | Puts it back. The owner's list is the one in Macus |
| A project was renamed | Takes the new name off, because nobody opened it, and reports the old one as `missing` |
| The entry is gone | Stops the provider and reports `entry_removed`. Macus does not add it again: removing it can be the way in which somebody stopped exOS |
| The address of Incus was changed or removed | Changed: stops the provider and reports `listener_conflict`. Removed: sets it again |

For each correction health has the time and the kind until the next start, and the server records it.

### 8. Expiry and replacement

The certificate is valid for ten years. From 90 days before its end, status and doctor warn. After its end Incus refuses it, and health says `not_valid`. A wrong clock in the VM looks the same, and the text says that too.

`macus exos incus-certificate replace` is the one way to a new pair while there is one. It is for a certificate near its end, a damaged, exchanged or removed one, and a key that somebody else may have read. It shows why it is needed, says that a create that is running can end as "not known", and asks for a confirmation. `--json` needs `--confirm` instead.

The request names the fingerprint that it replaces, as health gives it, or says that there is none if the pair is too damaged for that. So repeating it after a lost answer does not replace the new one. In the appliance:

1. Make the new pair beside the old one.
2. Add the new certificate to Incus, without a project.
3. Stop the provider.
4. Remove the old entry from Incus. From here on the old key is worthless.
5. Put the new directory in the place of the old one, and delete the old files.
6. Start the provider and apply the list.

A stop at any point is finished at the next start: a complete new pair beside the old one means that a replacement was under way.

A new certificate of Incus itself needs no command (decision 4).

### 9. What the owner sees

Health has a part `incus_access` beside the exOS state: `state` (`absent`, `waiting`, `ready` or `refused`), `reason`, the fingerprint, the end of validity, the number and projects of the list in force, projects that were left out with the reason, and the last correction. It never decides whether the guest is healthy.

`macus runtime status` prints a line only if something is wrong. `macus doctor` also has one if all is well.

| Case | Text, in short | What the owner can do |
| --- | --- | --- |
| All is well | "exOS can use Incus in: `agents`." | |
| `waiting` for more than a minute | "exOS can use no project yet, because Macus has not sent your list." | Check with `macus services inspect` that Macus's server runs |
| `missing`, `unrestricted` | "exOS cannot use `builds`: there is no such project", or "… it is not restricted" | Make or restrict the project, or close it |
| `pair_damaged`, `pair_foreign`, `entry_removed` | "exOS cannot use Incus: its certificate is damaged / was exchanged / was removed from Incus." | `macus exos incus-certificate replace` |
| A replaced certificate came back | "exOS cannot use Incus: the restored backup has a certificate that you had replaced." | The same |
| `not_valid`, or soon | "… its certificate has expired, or the clock of the VM is wrong", "… ends on DATE" | The same |
| `listener_conflict` | "… Incus has the network address ADDRESS, which Macus did not set." | `incus config unset core.https_address` with their own Incus client |
| `listener_unavailable` | "… another program in the VM uses its address." | Stop publishing port 18443 |
| `incus_unavailable` | "… Incus does not answer." | As for Incus today |
| A missing pair was made new | "exOS has had a new certificate for Incus since DATE, because the old one was missing." | |
| Corrected | "Somebody changed the rights of exOS in Incus on DATE. Macus has put them back." | |
| Image without this step | "This appliance does not let exOS use Incus." | `macus runtime upgrade`, once the exOS route is offered |

- **Agents never see this.** The public `/runtime` status has only the state and the reason, no project, no fingerprint and no address, because a look-only agent can read it.
- **Access shown for each agent.** `project_access` calls a project `working` only if the certificate covers it too. A project that was left out is `refused`, one that the list has not reached yet is `waiting`, and one that the appliance does not report is `unknown`. The four words and the JSON output stay as they are, so the app needs no change.
- **The switch** gets one more condition: `incus_access` is `ready` and every agent project is in force.

### 10. What is recorded

On the Mac, in the server's store. Every state changes only through Eventful, each kind with its own table of events, and an event names who did it: the owner or Macus.

| Record | States | Written when |
| --- | --- | --- |
| Agent project (exists) | `active` → `removed` | The owner opens or closes a project |
| Agent grant (exists) | as today | Its projects get fewer |
| **Project list**: number, projects | `sent` → `confirmed` or `superseded`; `confirmed` → `altered` → `confirmed`; `confirmed`, `altered` → `superseded` | Before it is sent, when the appliance confirms it, and when the helper had to correct Incus |
| **Certificate**: fingerprint, end of validity | `current` → `replacing` → `replaced`; `current` → `gone` → `current` | When health first names it, when the owner replaces it, and when a reset or a restored backup brings another one |

- A start of the VM sends the same number again and makes no record.
- `replacing` becomes `replaced` as soon as health names another certificate.
- `replaced` is final. That is how the server recognizes a replaced certificate in an old backup. `gone` is not: a backup may bring back a certificate that nobody had replaced.
- The records have no key and not the certificate itself.
- If the store is lost, the server knows no replaced certificate any more. That is the same as for its other records, and task 4.1 says it in the guide.

In the appliance, the step and the helper write one line for each change to the system log: made, added, list applied with its number, corrected, replaced, refused. Incus also reports each change of a certificate as an event of its own.

### 11. Which repository does what

| Repository | Part |
| --- | --- |
| upmaru/macus | The guest script, the helper, both private routes, the store, the commands, the texts, the hardware test |
| upmaru/macus-appliance | The unit and its order, turning on the provider, the test with a real Incus |
| upmaru/exos | The package of the provider for NixOS, and reading address and fingerprint from a file |

The other two get these tasks. They are proposals until those repositories have them.

| ID | Repository | Task | Verification |
| --- | --- | --- | --- |
| E1 | exos | Package `exos-incus` for NixOS with its bundle, as for other providers. Its guide says today that this is missing | The NixOS provider test starts it with a pair made for the test |
| E2 | exos | Take the address and the fingerprint from a file that exists when the unit starts, because the image cannot know the fingerprint. Without the file the provider does not start | The same test, with a missing and with a changed file |
| E3 | exos | Show that a create which Incus has accepted is followed to its end after its project was taken off the certificate, and that a create before that ends as `not_submitted` | A test with the scripted Incus. P3 repeats it with a real one |
| E4 | exos | Link this change from decision 5 of `add-host-state-contract`, which lists the open points | Strict validation |
| P1 | macus-appliance | Add `tama-exos-incus.service` with its order and conditions to the unit contract | P2 and P3 |
| P2 | macus-appliance | Turn on the provider with a fixed user ID, the two credentials, the file for address and fingerprint, and network access to 127.0.0.2 only | The check of the image in CI fails for a fixture with one of these missing, and if a pair is in the image |
| P3 | macus-appliance | Extend the NixOS test of `keep-exos-state-on-data-disk` (A3) with a real Incus and the points of task 5.3 | The test itself |

Order: the tasks of Macus can come first, because no image calls them yet. Then E1 and E2, then P1 to P3, then an image, its entry in the catalog and the hardware test. All of it comes after the image work of `keep-exos-state-on-data-disk`.

### 12. No post-quantum certificate

Macus uses post-quantum cryptography where it chooses the cryptography. Here Incus does. It is written in Go, whose TLS takes no ML-DSA certificate in the version that Incus 7.0.1 is built with, and the tool of Incus makes ECDSA P-384. The connection stays inside the VM, so there is no traffic to record today and break later. Only the proof of identity is of the older kind. When Incus accepts ML-DSA certificates, `replace` can bring one. `docs/server.md` names the exception.

## Risks

- **In an open project the certificate can do more than exOS offers.** It could stop, delete or run commands in every instance there. That is why agents get a project of their own, and why the provider alone holds the key.
- **The certificate sees a little of everything**: names of certificates, networks, pools, and the profiles and images of `default`. Incus has no way to turn that off. exOS offers no operation that shows it to agents.
- **A minute in which a change by hand holds.** The policy and the provider's own check stand in that time.
- **Closing is one-way until the direct path is used again.** Choice 2. If that turns out to be a burden, opening on the exOS route gets its own plan.
- **Facts read and not run.** If P3 finds that Incus behaves differently, for example when an operation is followed after closing, the design changes before an image is made.

## Open questions

None that stop the work. How Macus provides the baseline policy, which must also name the projects, belongs to `route-workloads-through-exos`.
