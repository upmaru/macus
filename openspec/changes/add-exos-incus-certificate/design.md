# Design

**Status: accepted. The owner accepted the five choices below as recommended by merging [the pull request that added this change](https://github.com/upmaru/macus/pull/182).** [`add-incus-access-program`](https://github.com/upmaru/exos/pull/130) in upmaru/exos is merged too. That one is called "the exOS plan" here, and its program "the program".

Facts are from upmaru/exos at [`663c38a`](https://github.com/upmaru/exos/tree/663c38a0229a2a8053cd326914a171ccaf949f26), upmaru/macus-appliance at [`b5ee1e8`](https://github.com/upmaru/macus-appliance/tree/b5ee1e8b2807a91a8afc7b64132f79f20a474e43) and the source of [Incus 7.0.1](https://github.com/lxc/incus/tree/v7.0.1). They were read, not run.

## What the owner accepted

Settled: the certificate works only in the projects that the owner opened to agents, Incus accepts it only from inside the Macus VM, and the VM makes it itself. The private key never leaves the data disk and its backups.

What happens after a start, with a change by hand and with damaged files is a choice in the exOS plan. These were open here:

| # | Question | Recommendation | What it costs |
| --- | --- | --- | --- |
| 1 | Can you close a project while agents use exOS? | **Yes, at any time.** Opening one was possible only before the switch when you accepted this. [`add-agent-repo-projects`](../add-agent-repo-projects/design.md) now plans it for any time | Nothing any more |
| 2 | What happens to a create that Incus has already started when you close its project? | **It finishes.** Everything later is refused. The instance stays, and it is yours | A create can still appear a moment after you closed the project, and exOS cannot report how it ended. You look for the instance in Incus |
| 3 | The certificate nears its end after ten years | **Macus warns 90 days before, and you run one command** | Somebody has to act once in ten years |
| 4 | You have given Incus a network address of its own | **Macus leaves it alone, and exOS stays out** until you remove it | You cannot use both |
| 5 | May agents move to exOS before this works? | **No.** The switch waits until exOS can reach every project that is open | The switch can be later |

## Who does what

| Repository | Part |
| --- | --- |
| upmaru/exos | The program, the certificate, its entry in Incus, the format and the check of the list, the module, the package of the provider |
| upmaru/macus | Where the list comes from, its signature, its way into the VM, the commands, status, doctor and records |
| upmaru/macus-appliance | Turning on the program and the provider, their order at the start, the state directory, and the listener of Incus |

## Decisions

### 1. The list comes from the server's store

The owner names the agent projects with `macus mcp client projects`. The server keeps them already, at most 64, as records with events. That is the most that the list can have. [`add-agent-repo-projects`](../add-agent-repo-projects/design.md) adds projects that agents ask for. They are the only source. Nothing else is one, neither the seed nor the policy or what Incus has now.

The server signs the list with the key with which it signs requests for exOS. The VM knows its public half from the seed. The format is that of the exOS plan: a number that rises (`revision`), the projects, the certificate that Macus wants (`generation`), the fingerprints of earlier certificates that must not work any more (`revoked`), and the value of the present start of the VM (`start`).

- **`revision`** goes up when the projects, `generation` or `revoked` change, and only then. A new `start` is no change. If the server's store is new, it goes on above the number that the VM reports.
- **`generation`** goes up only with the owner's command (decision 5). A new store goes on with the one that the VM reports, at the top of its report and not at the certificate, so nothing is replaced without need. A list always asks for a higher one than that of every certificate that the owner replaced. So a replacement that was recorded while the VM was off is not lost if a restored backup then brings an older certificate of the same generation.
- **`revoked`** has every certificate that the VM has named before and that is not the present one, at most the newest 64 by last use. A certificate that returns from a backup counts from its return. So a certificate whose files were lost in the VM cannot stay in Incus.
- **`start`** comes from the same report. The program makes a new one at each start of the VM and takes only a list that names it. So the server signs again after each start, and a list from before a restored backup is never valid. The number stays the same.

The list does not depend on the path of agents. It is also in force before the switch, so that the switch can check it, and after going back, when exOS has no grants.

### 2. The way into the VM

```text
server ── signed list ──► daemon ──► guest helper ──► control socket of the program ──► Incus
          runtime.sock     vsock 8449, only for the Mac       root only
```

- The daemon gets a private route like the one for the seed. It refuses it while the runtime is not ready, or an upgrade, a rollback or a reset runs. The gateway does not publish it.
- The helper takes it on the port of the seed and hands the exact bytes to the program. Neither the daemon nor the helper reads or changes the list. **If one of them changed it, the signature would be wrong.**
- The helper asks the program for its status once a minute and after each list, and puts it into health as `incus_access`. An image without the program gives `absent`. Without a seed the program does not run, and health says `waiting`. Doctor then speaks only of the missing seed. A program that should run and does not answer gives `unavailable`, and before the first check it is `unknown`. An earlier report never stays when a check fails.
- **Runtime health of the daemon has only the state and the reason**, as `exos_incus_access`. The gateway and `/mcp` pass this health on to every token with `runtime.read`. The daemon builds the field from its own fixed words and copies nothing from the guest: an unknown state becomes `unavailable`, and an unknown reason `other`. So a field that is added to the report later cannot come through.
- **The server reads the full report** with `GET` on the same private route. The helper then asks the program at that moment, because the server decides from the answer. A report that is up to a minute old would not do. An appliance without the feature answers `absent`. While the runtime is not ready, an operation runs or the guest does not answer, there is an error and no report.
- A list is in force when the report has its `revision` and the state is not `waiting`. The program reports the highest `revision` and `generation` that it accepted while it waits, too.
- The server compares the report with its list at intervals, as it does for the seed, and sends again if they differ. So a lost answer needs nothing special. The answer to a list is a full report too. If another list follows from it, for example one that revokes the certificate that was just replaced, the server sends that one at once.

`incus.sock` is not used. It goes away in stage 3 of `route-workloads-through-exos`, and a list over it would need no signature.

### 3. Closing a project while requests run

Today `route-workloads-through-exos` refuses every change of the projects while agents use exOS. The reason was right for opening, as long as every agent got every project: an agent would have reached more than the owner agreed to. With [projects for each agent](../add-agent-repo-projects/design.md#4-opening-a-project) opening gets its own order. The reason is wrong for closing. This change allows it, with the same command: `macus mcp client projects agents` closes every other project. `--none` closes all. Once Macus makes projects itself, [both leave those alone](../add-agent-repo-projects/design.md#9-the-owners-commands), and `macus mcp project close` closes them.

1. The server records the closing and withdraws the grants there, in one transaction. What an agent may do in the other projects stays, without a new agreement.
2. It sends the shorter list to the VM and the new grants to exOS, both at once. Neither waits for the other. From here on the rule for ended access holds: until exOS has confirmed, Macus signs no request for the agents concerned. They wait for that moment in their other projects too.
3. The command waits up to 10 seconds. "Closed" means that Incus **and** exOS have confirmed. For Incus, the number of the list is not enough: exOS names it as soon as it has the list, and answers after a while even if Incus does not. So the report must have the present `revision`, no project that the list does not have, and another reason than `incus_unavailable`. Otherwise it says which one has not. The server keeps trying, and `macus mcp client list` shows it as outstanding.

| A request in that project | What happens |
| --- | --- |
| A read that Incus is answering | It finishes, and the agent can get this one answer |
| A create that waits for approval | It cannot be approved any more, and nothing is made |
| A create that was approved and has not reached Incus | The provider or Incus refuses it: `not_submitted` |
| A create that Incus has accepted | It finishes, with its start if that was part of the plan. exOS can no longer follow it, so its execution ends as `indeterminate`, unless exOS learned the end before |
| Anything later | Refused by exOS, by the provider and by Incus |

**Why exOS does not learn the end.** Incus also refuses the question about an operation that it has accepted, once the project is off the certificate. The test of upmaru/exos with a real Incus 7.0.2 found that. Only a question that waits already can still bring the end. That the instance is also started was read in the source of Incus 7.0.2, where the start is the last step of the same operation. Task 4.2 tests it. Closing has to hold at once, so it does not wait for running creates. `indeterminate` claims nothing false: the instance can be there. The command therefore says that exOS cannot report the end, and names `incus list` with the project as the place to look.

Instances in a closed project keep running and belong to the owner. If the VM is off, there is nothing to confirm: the certificate covers nothing after a start until the new list arrives.

### 4. Order

| Case | What happens |
| --- | --- |
| **First start** | Storage, Incus and the bridge start as today, and the Mac sends the seed. exOS and the program start, and health says `waiting`. The server sends the list, the program makes the certificate, and the provider starts |
| **Normal start** | The program takes all projects away before the provider starts. The server then sends the list again, with the same number |
| **The server does not run** | The certificate covers nothing. No request of an agent could reach exOS then either |
| **Upgrade** | The new root has no seed before the upgrade is committed, so the program does not run and gets no list. Afterwards it is a normal start with the same certificate |
| **Failed upgrade, or rollback of the root alone** | The old root finds the same certificate. An image from before this change does not use it. Its entry stays in Incus, and nobody in that image has the key |
| **Restore of an old backup with its data** | Certificate and Incus come back from one moment. What was closed since stays closed, because only today's list counts. If the owner has replaced the certificate since, the list asks for a higher generation, and the program replaces the old one before it covers a project |
| **Runtime reset** | A first start. The list is on the Mac and stays |

### 5. Replacing the certificate

`macus exos incus-certificate replace` is for a certificate near its end, a damaged, exchanged or removed one, and a key that somebody else may have read. It shows why it is needed, says that a create that is running can end as "not known", and asks for a confirmation. `--json` needs `--confirm` instead.

It raises `generation` by one and sends the list. The program does the rest. The command waits until the full report names another fingerprint, and until Incus has the list that revokes the old one, by the rule of decision 3. exOS names the new certificate as soon as it has made the files, and Incus can still have the old one then. While the old one is still to be removed, a report with `listener_unavailable` or `listener_conflict` does not count either. That can be the reason of the list before, and with these two the old one keeps its projects. If the VM is off, the replacement is recorded and happens at the next start. A second call while one is outstanding changes nothing.

A certificate that was lost can come back from a backup. The confirmation of its earlier removal no longer counts. When the VM names a different certificate, Macus records the last list revision as `after_revision` in the old certificate's `confirm` event. Incus must confirm a later list that revokes that fingerprint.

A backup can also bring back a certificate that the owner already replaced, together with its trust entry in Incus. The certificate stays `replaced`. One `restore` event records the last list revision as `after_revision` and counts this use among the newest 64. Repeated reports of the same return change nothing. The existing generation makes the VM replace it again. Only a later confirmed list revoking it proves removal.

The owner report, replacement, projects shown to agents' owners and the switch follow the same host comparison as delivery. A different or unverified data disk cannot supply a report. While the runtime is stopped, the owner can record a request locally. Delivery still waits for the comparison after startup. A gap in host verification invalidates answers still in flight and restarts the minute before a warning about `waiting` or `unavailable`. This holds even if the gap falls between two checks of Incus access.

**If the VM has named no certificate,** there is none to mark as `replacing`. This is so with a new store and damaged files in the VM, which only a higher generation can end. The request then is a record of its own, `ExOSReplacement`.

- **Its generation is the time in Unix seconds**, or one more than the highest number that Macus knows if that is higher. The damaged files can have any earlier generation, and the VM does not report which. The time is above all that were counted up. It is used once for each request of the owner. Later replacements go on from there by one.
- **The present list goes first.** If nothing in the VM says a generation, the program takes the one of the first list after its start as the one to exceed. So Macus asks for the higher one only when the present list is in force.
- If the VM restarts between the two lists, such a VM can stay damaged. While no certificate has been named, the owner can therefore ask again, and that raises the generation once more. Nothing works then that this could interrupt.
- The same way is open if the certificate is `replacing` already, and the VM lost the files of the next one before Macus saw it. The present list is then in force, asks for no higher generation, and the VM reports `state_damaged` and no certificate. Only in this case does a further request of the owner raise the generation, as an `ExOSReplacement` beside the `replacing` certificate.
- If the VM names an older certificate after all, for example because it was only off, that one becomes `replacing`, with the owner as the one who did it.

### 6. The listener of Incus

The image sets `core.https_address` of Incus to `127.0.0.2:18443` after Incus has started, if it has no value. It never changes another value. The program compares and reports a conflict.

- **Another address than 127.0.0.1**, because the port relay of Macus, with which the Mac reaches published ports, connects only to 127.0.0.1 of the VM. So the Mac cannot reach Incus this way, and no rule about ports has to be right for that.
- **An unusual port**, because a container that publishes port 8443 on all addresses of the VM could otherwise not start.

| Who | Reaches the address | What they can do without the private key |
| --- | --- | --- |
| The Mac, the network, other machines | No | Nothing |
| An instance on the bridge | No. It has its own loopback, and Linux drops such packets from outside | Nothing |
| An instance with a proxy device that connects from the VM's side, or one that shares the VM's network | Yes. Only the owner can set that up. A restricted project blocks proxy devices unless its owner allows them, as Macus does in its own project for containers. exOS's policy lists the devices that agents may use | What Incus tells everybody: its version, images marked as public, and the use of a one-time token or operation secret that they already have |
| exOS core, the router, other providers, other services of the VM | Yes | The same |

A firewall rule for users was considered and left out. It would stop only those who can do nothing there anyway, and not a proxy device, which runs as root.

**The key in a backup** is worth nothing outside: Incus listens only inside the VM, and the gateway on the Mac has a list of its own and does not know this certificate.

**Side effect.** Incus now names this address among its own. An `incus` client that copies between two servers can try it and fails, before or after the address that works. Task 3.2 checks that such a copy still succeeds.

### 7. What the owner sees

`macus runtime status` prints a line only if something is wrong. `macus doctor` also has one if all is well.

| Case | Text, in short | What the owner can do |
| --- | --- | --- |
| `ready` | "exOS can use Incus in: `agents`." | |
| `waiting` for more than a minute | "exOS can use no project yet, because Macus has not sent your list." | Check with `macus services inspect` that Macus's server runs |
| `missing`, `unrestricted` | "exOS cannot use `builds`: there is no such project", or "… it is not restricted" | Make or restrict the project, or close it |
| `state_damaged`, `entry_removed`, `entry_exchanged` | "exOS cannot use Incus: its certificate is damaged / was removed from Incus / was exchanged in Incus." | `macus exos incus-certificate replace` |
| `not_valid`, or soon | "… its certificate has expired, or the clock of the VM is wrong", "… ends on DATE" | The same |
| `listener_conflict` | "… Incus has the network address ADDRESS, which Macus did not set." | `incus config unset core.https_address` with their own Incus client, then restart the runtime |
| `listener_unavailable` | "… Incus does not answer on its address in the VM, or another program uses it." | Stop publishing port 18443, then restart the runtime |
| `unavailable` for more than a minute | "… its program in the VM does not answer." | `macus runtime restart` |
| `incus_unavailable`, `no_authority` | "… Incus does not answer", "… the VM does not have Macus's key" | As for Incus and for the seed today |
| `corrected` | "Somebody changed the rights of exOS in Incus on DATE. They are back to your list." | |
| A new certificate without a command | "exOS has a new certificate for Incus since DATE, because the old one was missing." | |
| `absent` | "This appliance does not let exOS use Incus." | `macus runtime upgrade`, once the exOS route is offered |

`entry_exchanged` also says that somebody inside the VM may have the old key, because only its holder or an administrator can do that.

- **Agents never see this.** Public health, `GET /runtime/health`, has only the state and the reason. Public status, `GET /runtime/status`, says nothing about this access. Neither has a project, a fingerprint, an address or a text of the guest about it, because a look-only agent can read both. `macus runtime status` and `macus doctor` therefore get the details from the server, for the owner only, and not from public health or status. The gateway refuses the private route for every token, and no MCP operation uses it.
- **Access shown for each agent.** `project_access` calls a project `working` only if the certificate covers it too. A project that was left out is `refused`, one that the list has not reached yet is `waiting`, and one that the VM does not report is `unknown`. The four words and the JSON output stay as they are, so the app needs no change.
- **The switch** gets one more condition: `incus_access` is `ready` and every agent project is in force.

### 8. What is recorded

On the Mac, in the server's store. Every state changes only through Eventful, with its events in the one table of the server ([`add-server-store`](../add-server-store/design.md#5-one-table-of-events), decision 5), and an event names who did it: the owner or Macus.

| Record | States | Written when |
| --- | --- | --- |
| Agent project (exists) | `active` → `removed` | The owner opens or closes a project |
| Agent grant (exists) | as today | Its projects get fewer |
| **Project list**: revision, generation, projects, revoked fingerprints | `sent` → `confirmed` or `superseded`; `confirmed` → `altered` → `confirmed`; `confirmed`, `altered` → `superseded` | Before it is sent, when the VM confirms it, and when the program had to correct Incus |
| **Request for a certificate** while the VM names none: generation | `asked` → `sent` → `done`; `sent` → `asked`; `asked` → `done` | When the owner asks, when a list asks for it, and when the VM names a certificate |
| **Certificate**: fingerprint, generation, end | `current` → `replacing` → `replaced`, `current` → `gone` → `current`, `replaced` → `replaced` (restore) | When the full report first names it, when the owner replaces it, and when a reset, lost files or a restored backup bring another one |

A start of the VM sends the same number again, signed for that start, and makes no record. No record has a key. If the store is lost, the server no longer knows earlier certificates and revokes none, the same as for its other records. Task 2.5 says that in the guide.

### 9. Tasks for upmaru/macus-appliance

They are proposals until that repository has them.

| ID | Task | Verification |
| --- | --- | --- |
| P1 | Turn on `services.exos.incusAccess` and `exos-incus`, with a state directory `incus-access` in the dataset of the checkpoint key. The program starts after Incus and the storage step, and only if the seed exists. exOS core, Incus and the bridge do not wait for it | The check of the image in CI fails for a fixture with one of these missing, and if a key is in the image |
| P2 | Set the listener as in decision 6, in a unit of its own | P3 |
| P3 | Extend the NixOS test of `keep-exos-state-on-data-disk` (A3) with the points of task 3.2 | The test itself |

Order: the exOS plan first. Tasks 1 and 2 here need only its format and its status, so they can be built beside it. Then P1 to P3, an image, its entry in the catalog, and the hardware test. All of it comes after the image work of `keep-exos-state-on-data-disk`.

## Risks

- **The certificate protects the other projects, not the instances in an open one.** What a taken-over exOS or provider could still do is in decision 3 of the exOS plan. That is why agents get a project of their own.
- **The key of the server signs two things now**, requests and this list. Whoever has it could already ask exOS for anything the owner may. With this, they could also open other restricted projects.
- **Closing was one-way until the direct path is used again.** [`add-agent-repo-projects`](../add-agent-repo-projects/design.md) is the plan for opening on the exOS route. Until it is built, this stays so.
- **The certificate is not post-quantum**, because Incus takes none. The exOS plan names the exception, and `docs/server.md` repeats it. The list itself has an ML-DSA-65 signature.
