# Design

**Status: accepted.** The owner accepted the five recommendations below on 2026-12-30 by merging [upmaru/macus#186](https://github.com/upmaru/macus/pull/186). How an agent gets a project, and what it may do there without a question, is in [`add-agent-repo-projects`](../add-agent-repo-projects/design.md).

Facts are from upmaru/macus at [`35ff9e6`](https://github.com/upmaru/macus/tree/35ff9e6), upmaru/exos at [`3d76c74`](https://github.com/upmaru/exos/tree/3d76c7461fb823b17ed93aa04ce303e17852affa), upmaru/macus-appliance at [`c7553da`](https://github.com/upmaru/macus-appliance/tree/c7553da), the planner in opsmaru_incus and the source of [Incus 7.0.1](https://github.com/lxc/incus/tree/v7.0.1). They were read, not run.

## What the owner chooses

| # | Question | Recommendation | What it costs |
| --- | --- | --- | --- |
| 1 | Which images may agents use? | **The ones you pick by name,** such as `debian/13`. None at first | Agents can create nothing until you pick one. **The server on your Mac then connects to `images.linuxcontainers.org` itself,** only when you run one of the image commands |
| 2 | What happens when an image has a new version? | **Nothing, until you run one command.** It takes the new versions for all agents that you have already allowed | Agents work with an older version until then. [More below](#images-in-practice) |
| 3 | How much may all containers of your agents have together? | **The memory of the VM without 1 GiB, and three quarters of its data disk.** In the default setting that is 3 GiB and 24 GiB. It is counted from the limits of the containers. Up to there you decide. Above it exOS refuses, because Incus and exOS could stop | Many containers that need little can still be too many. Then you stop or delete one, or give the VM more. The 1 GiB is an estimate until the hardware test. [More below](#size-in-practice) |
| 4 | May agents make virtual machines too? | **No, only containers** | An agent that needs a virtual machine has to ask you |
| 5 | May you allow more while agents work, for example another image? | **Yes, after you confirm it.** exOS does not restart, and waiting requests stay | **Your confirmation also counts as your agreement for the agents that it names, so they need no new tokens.** Until now you had to connect each agent again. A new kind of operation still needs that |

What an agent gets without asking you is not decided here. That is its [approved normal](../add-agent-repo-projects/design.md#6-what-is-normal-for-an-agent).

### Images in practice

exOS knows no "all images" and no names. Its policy lists exact versions.

| Image | New version, judged by the dates listed on 29 December 2026 |
| --- | --- |
| Debian, Ubuntu, NixOS, Arch Linux | Every day |
| Fedora | Every day for current releases |
| Alpine | Every few days |

`images.linuxcontainers.org` keeps a version for about three days. A version that Incus has already copied stays on your Mac and keeps working. The Incus of Macus never updates images by itself, because that is turned off in the appliance.

So you never have to update. You do it when you want newer packages in new instances, for example once a month. Existing instances do not change.

| | If you pick exact versions | **Recommended: you pick names** |
| --- | --- | --- |
| Pick an image | 1 command to get it for each project, 1 to pick it, 1 for each agent that may create | **1 command** |
| Take a new version | The same again. With one project and three agents: 5 commands | **1 command for all images, projects and agents** |

**More projects need almost no more space.** Incus keeps the file of an image once. In each further project it only notes that the image is there too.

**A new version asks you once more.** An approved normal lists exact versions. So the next create with the new version waits for you, once for each agent and project.

**Why names are safe:**

- You agree to a name on one server. Macus itself asks that server over a verified HTTPS connection which exact version it is. No agent, no alias in the VM and nothing in exOS can answer that question.
- Incus copies exactly that version and checks its hash.
- Only the exact version stands in the policy. If somebody moves the alias in Incus to another image, exOS refuses the create.
- You see the image in each request that you decide on.
- Macus never takes a new version without your command.

What remains is trust in the people who run the image server. That is the same if you pick versions by hand.

### Size in practice

**4 CPUs, 4 GiB of memory and a data disk of 32 GiB are the default setting of the VM,** the same on every Mac, also on the smallest one with 8 GB. The owner can change it. What follows is about this setting.

| A create | What happens |
| --- | --- |
| Small, inside what you approved as normal | Runs without a question, once you have turned that on |
| Larger, for example 2 GiB | You are asked |
| Its memory and that of all running agent containers would be more than 3 GiB | Refused, and nobody is asked. The agent and you see why |

- **Why 1 GiB stays free:** in a [measurement](../../../docs/zfs-qualification.md) with 4 GiB, about 2.2 GiB were free while one virtual machine with 1 GiB ran. So Linux and Incus needed up to 0.8 GiB. That would leave 0.2 GiB for exOS, which was not in the appliance then. **So 1 GiB is tight and may turn out to be too little.** The hardware test repeats the measurement (task 4.1), and choice 3 is corrected if it is not enough.
- A VM with less than 2 GiB keeps half of its memory free.
- **The limits count, not the present use.** A container with a limit of 1 GiB counts as 1 GiB while it runs, also if it uses little. A stopped one counts for the disk only.
- **CPUs have no sum.** Too much work makes the VM slow and does not stop it. One container gets at most the CPUs of the VM.
- **What exOS cannot count:** Docker in the VM and containers that you make outside the agents' projects. exOS has no access to them. So it also looks at the memory and the disk that are free in the whole VM at that moment. If less than 512 MiB or 4 GiB would be left, it asks you. That is a sign and no guarantee.

## Decisions

### 1. The baseline is made from the store

The server's store is the only source. From the agent projects it makes three things: the list for the Incus certificate ([`add-exos-incus-certificate`](../add-exos-incus-certificate/design.md)), the owner grants, and the baseline. The baseline names every agent project. The owner grants give each agent only its own. exOS needs no other list.

| Field | Value |
| --- | --- |
| `format`, `kind`, `issuer` | `exos-policy/1`, `baseline`, `macus` |
| `target` | The **host ID** of the seed |
| `owners` | `macus:owner` |
| `approvers` | `macus:owner`, for the create, the target and the agent projects as `namespaces` |
| `operator_readers` | `macus:owner`, for the target and for the host ID. Macus needs the second to check the journal |
| `capacity` | For the target: the memory and disk of choice 3, and 512 MiB and 4 GiB that should stay free. exOS defines the field in its change `add-approved-normals` |
| `not_before`, `expires_at` | Left out. A baseline that ends would stop all agents while the Mac is off |

| | Grant `reads` | Grant `creates` |
| --- | --- | --- |
| `principals` | None | None |
| `new_principals` | `agent:` of the gateway | The same |
| `targets` | The target that agents use | The same |
| `operations` | `incus_instance_list`, `incus_instance_get`, `incus_instance_state_get` | `incus_instance_create` |
| `namespaces` | The names of the agent projects | The same |
| `approval` | `restricted`. exOS refuses a read that asks for an approval | `always`. Later `normal`, [when the test with a real agent has passed](../add-agent-repo-projects/design.md#6-what-is-normal-for-an-agent) |
| `limits` | None. exOS uses no grant with limits for a read | For one container: `cpu` as many as the VM has, `memory_bytes` and `disk_bytes` as in `capacity` |
| `images`, `image_remotes` | | The exact versions, `local` |
| `instance_types` | | `container` |
| `profiles`, `networks` | | `default`, `incusbr0` |
| `device_types` | | `disk`, `nic` |
| `config_keys` | | `limits.cpu`, `limits.memory` |

- **`namespaces` are the Incus projects.** The policy of exOS has this general word, because other providers have no projects. exOS compares it with the field that the contract of the operation declares. For Incus that is `project`. The field was called `projects` before. exOS refuses the old name, and Macus never writes it (task 0.4). The list for the Incus certificate keeps `projects`, and the owner always reads "project".
- **No host path and no restricted setting,** such as `security.nesting` or `raw.lxc`. exOS refuses what is not listed.
- **The limits follow the VM.** Macus writes them again when the owner has changed its CPUs, memory or data disk and it has started. The data disk is limited here because the profile gives 2 GiB, but an agent can ask for more.
- **With no agent project** the lists `namespaces` are empty. Nothing is allowed then, and the owner still sees how earlier requests ended.
- **Owner grants follow at once,** also without any agent, because exOS counts an approver or reader only if both documents name them. That is task 2.20 of `route-workloads-through-exos`.
- **The seed lists the target and the host ID** as targets if they differ. The server has done this since it makes the host ID. The guest helper refuses a seed whose list lacks the host, because exOS would then refuse every request about the policy and the journal. exOS itself takes such a seed.

### 2. What a profile adds to a create

The planner of opsmaru_incus expands the profiles before the policy decides. It counts each config key and device of the result, and each network that a device names in `network` or `parent`.

| Profile | Config keys | Devices |
| --- | --- | --- |
| `default` in the project `default`, as the appliance makes it | None | `root`: `disk`, pool `default`, 2 GiB. `eth0`: `nic`, network `incusbr0` |
| `default` in a new project | None | **None.** Incus gives a new project its own empty profile, unless `features.profiles=false` |

What follows:

- **A new project is not ready for creates.** Without a root disk and a network in its profile, no useful container can be made. Macus sets both up in the [projects that it makes](../add-agent-repo-projects/design.md#4-opening-a-project). When the owner names a project that they made themselves, Macus checks the profile and shows the commands that are missing:

  ```text
  incus profile device add macus:default root disk path=/ pool=default size=2GiB --project agents
  incus profile device add macus:default eth0 nic network=incusbr0 name=eth0 --project agents
  ```

  `macus:` is the remote of this Macus. Without it, the commands would go to whichever Incus the owner chose as default.

- **All three limits have to be known.** exOS refuses a create that does not say how much CPU, memory and disk it needs. The agent names them, or the profile has them. opsmaru_incus states the size of the disk since 0.2.15. The provider of exOS makes the plan that counts. **Until the exOS in the appliance has that release too, it refuses every create.**
- **A profile with other keys** makes every create in that project fail. The check names the key.
- **The project has its own list of images,** unless `features.images=false`. So Macus adds each image to every agent project. The file is there once.
- **A restricted project** allows managed disks and networks by default, which is what this profile has. Its owner can also limit image servers with `restricted.images.servers`. **Then agents cannot create there at all,** whatever servers are in it: a create from an image that the project has names no server, so its host is empty and never on the list. Macus says so, and that the setting has to be removed. This was read in the source of Incus 7.0.1 (`AllowInstanceCreation`) and not tried. In the project `default`, if it is not for agents, the image server on the list is enough, because only the download counts there (`AllowImageDownload`).

### 3. The way into the VM

```text
server ──► daemon ──► guest helper ──► /var/lib/exos-policy/baseline.json ──► exOS, read-only
                                   ◄── /run/exos/policy.json (report) ◄──────
```

exOS defines the directory and the report in its change `deliver-deployment-policy`. **It takes a new file within five seconds, without a restart.** Macus adds the way there.

| Step | Request |
| --- | --- |
| Server to daemon, on the private `runtime.sock` | `PUT /exos/policy` with the exact bytes. `GET /exos/policy` reads the state |
| Daemon to helper, vsock port 8449, only for the Mac | `PUT /policy HTTP/1.1` and `GET /policy HTTP/1.1` |

The answer to each is the same object:

```json
{"state": "installed", "sha256": "…", "report": {"format": "exos-policy-report/1"}}
```

| `state` | Meaning |
| --- | --- |
| `installed` | The file has these bytes. `report` says whether exOS has read them |
| `missing` | There is no file |
| `unsupported` | This appliance has no directory for it, or its helper is from before this change. Nothing was sent or written |

- **The state counts and not the status code.** An `unsupported` answer has the code 200 too, also for a `PUT`. Only `installed` with the hash of the sent bytes means that they are there.
- **`report`** is the object of exOS, unchanged and complete, or `null` if exOS has written none. The example shortens it. What is no JSON object, or longer than 64 KiB, counts as none.
- **The helper** checks the size (256 KiB) and that the body is one JSON object. exOS checks the rest. It writes a temporary file on the same disk, gives it to `root` and the group `exos` with the mode `0640`, syncs it and renames it. If the file already has these bytes, it changes nothing. The same bytes in a file with another owner or mode are written again, because exOS refuses such a file as `document_unreadable`. The helper never makes the directory.
- **It never restarts exOS.** If exOS does not run yet, it finds the file at its start.
- **The daemon refuses** both requests while the runtime is not ready, or an upgrade, a rollback or a reset runs. A root that is being replaced says nothing about the next one. The gateway publishes neither route.
- **Before a `PUT` the daemon asks the helper with `GET`.** An earlier helper answers 404 and closes the connection without reading the body, so its answer to a large `PUT` can be lost. The daemon says `unsupported` then and sends no baseline.
- **The daemon sends a baseline once.** Without a valid answer it gives an error, and it is not known whether the baseline is there. The server reads the state then.
- **Public health does not change.** The report is only on the private route.
- **On a new root** the server sends the baseline before the seed, because exOS starts with the seed.

**No signature.** Only the owner's account on the Mac and root in the VM can use this way. Both can already do everything in Incus. The gateway's key must not be enough to replace the baseline: whoever has it can sign as the owner, and only the baseline limits that.

### 4. The revision

It is one more than the highest that Macus knows, and at least the present time in seconds. This is the rule that owner grants already have. It rises only when the content changes. The same content is sent with the same revision and the same bytes.

The server reads the state at intervals, as for the list of the certificate, and compares.

| Case | What Macus does |
| --- | --- |
| The store is lost | Writes a new baseline. The time is above every earlier revision. The images have to be chosen again. Macus finds the projects that it made by their mark, but opens none before the owner says so |
| The data disk of the VM is restored | Keeps the baseline. exOS activates the present file at its start, so a project that was closed since stays closed. The owner grants are old, and Macus [replaces what goes too far](#old-owner-grants) |
| An old store of the Mac is restored, or the clock was once far ahead | exOS reports `policy_older` or `policy_revision_conflict`. Macus writes a revision above `highest_revision`. Projects and images are those of the restored store |
| The VM has a new root | Sends the same bytes again |
| The host ID changes | Writes a baseline for the new host and sends it before the seed. New owner grants follow |
| An answer is lost | Reads the state, and sends again only if the bytes differ |

- **The report counts only for this host and exactly these bytes.** After a changed host ID, exOS still has the earlier seed and reports `policy_wrong_target` for the earlier host. That is no refusal.
- **A higher revision is tried only if it can help.** Another refusal, or a `highest_revision` below the refused one, would only repeat itself. The baseline stays refused until its content changes, the file is gone or exOS says something else. A missing report says nothing: it goes whenever exOS stops. `policy_unavailable` is no refusal, because exOS tries again by itself.
- **The seed waits for the baseline** as long as it is not known whether it is there. It does not wait if the appliance takes none or exOS refuses it. exOS then goes on with the baseline that it has stored.

### 5. More and less

| Change | Order |
| --- | --- |
| **More:** another image or version, another project, a larger VM | Baseline, wait until the report names its hash and says `active`, then the owner grants |
| **Less:** a project closed, an image removed, a smaller VM | Owner grants at once. **Only after exOS has confirmed them,** the shorter baseline |
| **Both,** for example a new version of an image that replaces the oldest one | Baseline with the old and the new, then the owner grants, then the baseline without the old |

- **A change that allows more needs a confirmation** once agents use exOS. Macus shows what will be allowed and for which agents. Without a terminal it needs `--confirm`. For a project, the owner's answer to the request is the confirmation. For a larger VM it is the change of the VM.
- **That confirmation is the agreement** for the agents that it names. Their tokens stay the same. Until now a wider baseline gave no agent more, and each one had to be connected again. This stays so for a new operation.
- **If a step fails,** the agents keep what they had. Macus says which step is missing and goes on when the VM answers again.
- **Waiting requests stay,** except those that the change itself forbids.
- **"Closed" does not wait for the baseline.** The owner grants and the certificate close a project first.

#### Why the baseline gets shorter last

exOS keeps owner grants that go beyond a narrower baseline. It ignores what is too much and lists those entries under `not_permitted`. It also refuses every new document in which one entry is too much, with `policy_outside_baseline`. That holds for each kind of entry, also for `approvers`.

Today Macus ends the **whole** access of an agent whose entry is listed there, in every project (`Macus.ExOS.OwnerGrantsDelivery`). The owner would have to agree to changes again. So one rule decides about every project and image version:

> Something gets into the baseline only because the owner chose it. It leaves the baseline only when the owner no longer wants it **and** exOS has confirmed owner grants without it.

- **The VM can start again at any time.** Until exOS has confirmed, the file in the VM still has the project that is closing. The agent keeps its changes in the other projects. The closed one stays closed, because Macus signs nothing for the agent until exOS has confirmed, and the certificate no longer covers the project.
- **"Confirmed" means the whole document in exOS,** not only the entries of Macus. It can have entries that the owner made in another way, and `approvers` or `operator_readers`. Macus does not change those to make its baseline fit. While one of them names the project, the project stays in the baseline.
- **What the owner sees then:** "`builds` is closed to your agents. It stays on the list of exOS, because your own entry `NAME` still names it." To finish, the owner takes the project out of that entry in the way in which it was made. Nothing is urgent. Macus looks again at intervals and shortens the baseline then.

#### How Macus knows when

- **What was in the baseline** is in its record: the projects and the limits. A closed project is then still known, and a new root gets the same bytes. Versions of images have states of their own, and one stays on the list until it is `dropped`.
- **What the owner's document in exOS names** is in its record too. There is one record for each document that Macus sent or saw in exOS, and the one that exOS has now is `active`. The process for the owner grants reads the whole document and notes the projects, versions and limits in it, and which entry that Macus did not write names them.
- **Something that the owner no longer wants leaves the baseline** if that document does not name it and no document of Macus can still arrive. If Macus does not know the document yet, everything stays. Before agents have ever used exOS there is none, and the baseline changes at once.
- **Nothing gets in because an entry names it.** A name in the owner's document only keeps what the last baseline already had.
- **Something new gets into the owner grants** only while exOS uses the last baseline that Macus made, by its hash. If exOS has refused that one, the earlier one goes on to count, and nothing may be in the owner grants that the owner no longer wants. Without this, a project that is closed and opened again could be named by the owner grants while a baseline without it is on its way.
- **"Not yet" is not "no".** While a baseline is on its way, or a new project is in none yet, nothing is called refused. Reads and another project of an agent wait, and the owner's status says `waiting`. An owner who agrees to an agent's changes at that moment waits with the command: Macus wakes the delivery and asks exOS once a second, for about 14 seconds at most. If exOS does not use the baseline by then, the agreement ends with `policy_baseline_pending`, no token is issued, and the message says to try again in a few seconds. It never comes into force later by itself. What has to go still goes at each of these looks. `policy_outside_baseline` stays for a baseline that is in force or refused.
- **Limits:** if the VM gets smaller, `capacity` is that of the present VM at once, because no owner grant names it. Only the limits for one container wait. If the VM gets larger, the limits in the entries of agents rise with it, because the change of the VM is the confirmation.
- **Images:** an entry gets the present versions of the names in its agreement, once the baseline has them. A version that is replaced stays in the entry until then, so the agent always has one. A version of an image that the owner removed goes at once. An agreement without names, as all are before the command for images, only loses versions.

#### The approver entries of Macus

An approver entry has no ID, and exOS refuses unknown fields. So the entry itself cannot say who wrote it, and the owner may have written the same one.

**Decision:** Macus writes one entry for each project. Before it sends a document, it records in which projects the approver entry in exactly this document is its own, with the document's revision and hash. When a project closes, it takes its own entry out, once.

- If exOS has a document that Macus did not send, **every approver entry in it counts as the owner's.** So Macus never takes away what the owner wrote. The price is that a project from an earlier entry of Macus then stays in the baseline after it is closed, until the owner corrects the entry. Status names it.
- If the owner's entry already covers a project, Macus adds none.
- A restored data disk with an earlier document of Macus is recognized by its hash.
- With a lost store, all entries count as the owner's. An entry for a project that is not open then goes beyond the new baseline, and exOS takes no document until the owner corrects the entry or opens the project again.
- An approver entry names only the owner, so one that stays gives no agent anything.

Rejected: *telling them by their form,* because the owner can write the same. *One entry for all projects,* because closing one would mean changing an entry that may also be the owner's. *A list of written entries without the document,* because the owner may since have replaced the entry with one of the same text.

#### Old owner grants

A restored data disk brings back owner grants from an earlier day. They can name a project that was closed since, versions of images that Macus no longer lists, or limits of a larger VM.

Macus compares each of its entries with **what the owner agreed to for that agent, as the store has it,** and not only with the baseline. If an entry goes further, or the baseline does not allow it, Macus replaces it with a narrower one. The agent keeps its token and its agreement.

| Part of the new entry | Value |
| --- | --- |
| `principals` | The agent of the agreement, and nobody else. The old entry has to name the same one, and the baseline has to allow it under `new_principals`. The baseline's own `principals` are empty and do not count here |
| Projects | Those that the old entry, [the agent's own projects in the store](../add-agent-repo-projects/design.md#8-records) **and** the baseline have. If none is left, there is no new entry, and the agent keeps its agreement without a project |
| Images | For each version in the old entry, Macus looks up its name in the store. If the agreement has that name, the entry gets its present versions. A version that the store does not know is dropped |
| Limits | The smaller ones of the old entry and the baseline |
| All other lists | What both the old entry and the baseline have |
| Approval | `always` for changes. For reads as in the old entry |

**This is safe, because it can only take away:** no project, image name or higher limit gets in that the old entry did not have or the owner did not agree to. Only the version of an image can be newer. The owner has confirmed that version for this agent with `images add` or `images update`.

Macus does it only if all of this is true. Otherwise it ends the access, as today, and the owner has to agree again:

- The store has the agreement in force, for the present route, and the agent has a valid token for it.
- exOS still has an entry of that agreement, for the same agent. If the disk is from before the agreement, there is none, and Macus does not make one from memory.
- The entry has every operation of the agreement.

An agent without any image left keeps its agreement and can create nothing until the owner picks one.

**The narrower entry goes alone for this agent.** What the owner gave to it since then, such as another image or a larger VM, comes with the document after it, by the rules above. Changes in a project that the old entry does not have do not come back by themselves, although the agreement in the store has it. The owner agrees again to bring them back, with `macus mcp client add NAME --allow-changes`, which also replaces the token. Reads come back without the owner.

**Entries of the owner that are too much after a restore** make exOS refuse every document of Macus. The baseline does not grow because of them. Agents keep what both documents allow, and nothing more opens. Macus cannot narrow or end an agent's access in exOS in that time, so it signs nothing for an agent that needs it. Status says: "exOS takes no changes for your agents, because your own entry `NAME` goes beyond your list." The owner corrects that entry.

### 6. Images

| Command | What it does |
| --- | --- |
| `macus mcp client images` | Shows the names, the date and hash of the version in use, and whether there is a newer one |
| `macus mcp client images add debian/13` | Allows an image |
| `macus mcp client images update [NAME]` | Takes the newest versions |
| `macus mcp client images remove debian/13` | Takes it away. Instances made from it stay |

`add` and `update` work like this:

1. The server reads the catalog of `images.linuxcontainers.org` with a small reader of its own, and looks up the version for a container on ARM64.
2. The owner confirms.
3. Incus gets exactly this version and adds it to each agent project, with automatic updates off. If this fails in one project, nothing else changes.
4. The new baseline lists the new version and the one before it. So creates work all the time. An older version stays on the list until exOS has confirmed owner grants without it (decision 5).
5. The alias with the image's name, for example `debian/13`, moves to the new version in each project. Agents use that name.
6. The owner grants get the new versions.
7. Macus deletes versions that it copied itself and that no list names any more. It never deletes an image that the owner copied.

`remove` waits up to 10 seconds until the owner grants in exOS have no version any more that only this image needs. Otherwise it says that exOS has not confirmed it yet, and `images` shows the name until then. Two names can mean the same version. Then the command names the other one, which stays. While agents use the direct path, exOS confirms nothing, and the command says that.

An alias of the same name that Macus did not make is never moved. The command says so and stops. At most 16 names are possible. An alias of Macus has the description `Made by Macus for agents`.

**Incus has to keep each allowed version somewhere, also while there is no agent project,** for example in its project `default`. A project that is opened later takes its images only from another project and asks no image server ([opening a project](../add-agent-repo-projects/design.md#4-opening-a-project)). A project that is being opened while `add` or `update` runs needs the new version too. While Macus opens it, it gets the version that the name means at that time. Macus records for each version that exOS uses a baseline with it, and only then the name means it, in a project that is being opened too. Once the project is open, it gets what came since.

**The reader is part of Macus and not of opsmaru_incus,** because stage 3 of `route-workloads-through-exos` removes that library from the server, and the check of the release refuses it. The catalog is a public JSON file over HTTPS, so the reader needs no Incus client. It uses Mint, which the server already has, and the certificate authorities of macOS. It only reads this one server, follows no redirect to another one, and has a limit for the size and the time of an answer.

Macus asks Incus for copies and aliases on the path that the owner's requests take at that time. After stage 3 that is exOS. The lookup of the version stays in Macus, before and after stage 3.

### 7. The limits of the VM

There is no command for them. `macus mcp project list` shows how much the agents' containers have now and the most that they can have. Who wants more changes the VM. If the VM is made smaller than what its containers have, nothing is stopped. Until there is room again, exOS refuses each create.

### 8. What the owner sees

`macus runtime status` prints a line only if something is wrong. `macus doctor` also has one if all is well. Neither public health nor any answer to a token has these lines.

| Case | Text, in short | What the owner can do |
| --- | --- | --- |
| In force | "Agents can use exOS in: `agents`. Images: `debian/13`." | |
| An entry of the owner still names a closed project | "`builds` is closed to your agents. It stays on the list of exOS, because your own entry `NAME` still names it." | Take the project out of that entry |
| An entry of the owner goes beyond the baseline | "exOS takes no changes for your agents, because your own entry `NAME` goes beyond your list." | Correct that entry |
| Not in force for more than a minute | "Agents can do nothing in exOS yet, because it has not taken your list." | `macus runtime restart` |
| `refused`, and a higher revision did not help | "exOS refuses your list: REASON." | Look at the log of exOS |
| `unsupported` | "This appliance cannot take your list." | `macus runtime upgrade` |
| No image | "Agents can create nothing, because you have allowed no image." | `macus mcp client images add` |
| A project without a disk or network in its profile | "Agents cannot create in `agents`: its profile has no disk." | The commands of decision 2 |

**The switch** gets one more condition: the baseline that Macus wrote last is active in exOS and covers every agent project. An image is no condition, because agents can also only look.

### 9. What is recorded

Every state changes only through Eventful, with its events in the one table of the server ([`add-server-store`](../add-server-store/design.md#5-one-table-of-events), decision 5). An event names who did it: the owner or Macus.

| Record | States |
| --- | --- |
| **Baseline**: revision, hash, its projects and limits, and the limits that the present VM gives. The event `resize` changes only the last | `sent` → `stored` → `active` → `superseded`; `sent`, `stored` → `refused`, `superseded` |
| **Owner grants document**, by its revision and hash: whether Macus sent it, the projects whose approver entry in it is from Macus, and, once exOS had it, what it names and the entries that Macus did not write | `sent` → `active`, `refused`, `unanswered`; `unanswered` → `active`, `superseded`; `active` → `replaced`; `replaced`, `refused`, `superseded` → `active`. One that Macus did not send begins as `active` |
| **Image**: name | `active` → `removed` |
| **Version of an image**: hash, date, whether Macus copied it | `copying` → `current` → `previous` → `dropped`; `copying` → `failed` |
| **Agreement of an agent** (exists): also the image names that the owner agreed to. Its projects are [records of their own](../add-agent-repo-projects/design.md#8-records) | Its state does not change. The event `widen` records what the owner gave in addition, with a confirmation that names the agent, and `narrow` what was taken away. For another project `widen` is followed by `activate` once exOS has it. `see` records that exOS has the agreement in other projects than the record says, as after a restored data disk |

At most one owner grants document is `active`, and it is what exOS had when Macus looked last. Without one Macus has not looked yet. That exOS has no document is a record of its own, with the revision 0 and no hash. A document that exOS has again, for example from a backup, goes back to `active` in the same record.

### 10. Task for upmaru/macus-appliance

It is a proposal until that repository has it.

| ID | Task | Verification |
| --- | --- | --- |
| B1 | Set `services.exos.policy.mode` to `baseline`, `services.exos.policy.issuer` to `macus` and `services.exos.policy.directory` to `/var/lib/exos-policy`, on the root disk like the seed | The check of the image in CI fails for a fixture with one of the three missing, and if the image contains a policy. The VM test starts exOS without a file, with one, and after a new root |

## Alternatives considered

- *The owner picks exact versions.* Rejected as the default because of the table in [Images in practice](#images-in-practice). It needs one command more for each agent and is not safer.
- *Macus takes new versions by itself, for example each week.* Left out. It uses disk and network, and changes what agents may use without the owner. It can be added later without changing the policy.
- *Automatic updates of Incus.* Rejected. They are off in the appliance because of a fault in Incus 7.0.1, and Incus would delete the version that the policy names.
- *Exact versions from an alias in Incus.* Rejected, because everybody with access to the project can move an alias.
- *Restarting exOS for a new baseline.* Rejected: it ends the waiting requests of every agent. exOS now reads the file while it runs.
- *A fixed limit of 2 GiB for one container.* This was choice 3 of an earlier version of this plan. Rejected: the owner could not say yes to more, and two such containers could still use up the VM.
- *Limits on the Incus projects,* with `limits.memory` and `limits.disk`. Left out for now: the owner's "approve once" would first have to raise them. They can be added as a second wall.
- *Ending an agent's access after a restored data disk, as today.* Rejected: the owner would have to connect every agent again, although the store still has the agreement and the correction only takes away.

## Risks

- **The image server is trusted.** Whoever controls it can offer a bad version at the moment of `add` or `update`.
- **Copies use the data disk.** Macus keeps two versions of each name, and says how much space a new one needs.
- **A restored store of the Mac** brings back its own projects and images, also a project that was closed since. Agents get no changes there, because an entry in exOS never grows from that. But they can read there again. Status shows the projects.
- **`incusbr0` is fixed.** A project with another network cannot be used for creates until a later change allows it.
