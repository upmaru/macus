# Design

**Status: proposed.** Merging this plan accepts the recommendations below. Nothing of it was run. What it says about Incus is from the source of [Incus 7.0.1](https://github.com/lxc/incus/tree/v7.0.1).

## What the owner chooses

| # | Question | Recommendation | What it costs |
| --- | --- | --- | --- |
| 1 | Which agents may ask for a project? | **Those to which you allowed changes** | An agent that may only look has to be added by you |
| 2 | What does an agent see that has no project? | **Nothing.** That holds for all agents after the switch, also for those that may only look | "List my instances" gives an agent an empty answer at first. You add each agent that should only look to a project yourself |
| 3 | What is the project called? | **Like the repository.** If the name is taken, `owner-repository`, then with a number | The name stays forever, also if the repository gets another one. Macus shows the address beside it |
| 4 | How often can an agent ask? | **At most three requests wait for each agent, each for a day. After a no, the same address is not asked again for a day** | If you say no by mistake, you open the project yourself with one command |
| 5 | Which total does Macus suggest for a new normal? | **Three containers of the size that you are approving.** You can change each number | It is a guess. With three you are asked again at the fourth container, also if you have deleted none |
| 6 | Can containers of different projects reach each other over the network? | **In the first version yes.** All use the network `incusbr0` | A project separates what agents can see and change through exOS, but not the network. A service in one container that asks for no password is open to the containers of other agents. A network for each project would be a change of its own |
| 7 | What happens to the containers when you close a project? | **They stay,** as today, and go on using memory and disk | You delete them yourself. Agents cannot delete anything yet |

## Decisions

### 1. The flow

```text
agent ── macus_project_request ──► Macus ── "macus for upmaru/macus, to claude?" ──► owner
                                     │ yes
                                     ├─ 1 note the project and its name in the store
                                     ├─ 2 make it in Incus: disk, network, images
                                     ├─ 3 longer list for the certificate, wait
                                     ├─ 4 baseline with the project, wait
                                     ├─ 5 owner grants for this agent, wait
                                     └─ 6 "you can use macus" ──► agent
```

**Macus carries it out, not exOS.** The certificate of exOS is restricted and cannot make a project. exOS also has no way to give work to the Mac. exOS still records the opening in its journal, because it writes an entry for each project that a new baseline opens, and one for each project whose agents change, with the owner as principal. **A request that the owner denied is only in Macus's store,** because exOS never hears of it.

### 2. Asking for a project

`macus_project_request` has exactly one of two inputs:

| Input | Example | Rule |
| --- | --- | --- |
| `repository` | `upmaru/macus`, `gitlab.example.com/team/tools/api` | A host, then two or more parts. Without a host it is `github.com`. The first part is a host if it has a dot |
| `folder` | `notes` | For a folder without a repository: its own name only, never the path |

- **Only the address, no link.** Macus refuses `://`, `@`, a question mark and everything beyond ASCII letters, digits, `.`, `_` and `-` in a part. A link from a Git configuration can have a password in it. So a refused input appears in no answer, no log and no record. The description of the operation tells agents what to send.
- At most 255 bytes. A `.git` at the end is dropped. Capital letters become small, so two repositories that differ only in that count as one.
- **The answer** is `active` with the project's name, `waiting` or `denied`. The same call can be repeated at any time and never makes a second request. An agent finds its project this way after a restart too.
- **It is `waiting` until the agent can use the project,** so also after the owner's yes, until exOS has confirmed the access. If the owner denied a request and then opens the project by themselves, the project counts.
- **A fourth request is refused** with `too_many_requests` while three wait. Those that wait still answer.
- **It never says that a project of another agent exists.** For the agent that is `waiting`, like any other.
- **It is offered on the exOS route only,** to agents with changes allowed. The operation cannot approve, and no scope of a token can.
- **So it is in no operation document.** Those hold for both routes, and what an agent may find there follows from the scopes of its token alone. `Macus.MCP.ExOS` adds it to a search and runs it, and both ask the store what the token may do now. It needs no answer from exOS.
- **The switch waits for it.** Until the owner can answer (task 3.1), the switch to exOS is refused with `project_requests`. So no agent is offered what cannot work.
- **A bare token looks like the name of a folder,** and Macus cannot tell. The description says never to send one. If an agent does, it is in the record of the request, and the owner sees it.
- A request ends with the token of its agent. If the owner does not answer for a day, it expires.

**A create without a project** is refused before anything is sent, and its idempotency key stays free. The answer names the operation.

### 3. The address is a claim

Macus cannot see in which folder an agent works. **An agent can name any repository.** So the request says: "claude says that it works in `upmaru/macus`. Macus cannot check this."

| If the claim is wrong | What follows |
| --- | --- |
| The repository has no project | The agent gets an empty project with a wrong name |
| It has one, and another agent uses it | The owner is asked whether this agent may **join.** The request names the agents that have it and says that it can then see their containers |

**exOS enforces the project, and never the repository.** Nothing in a policy, the certificate or the journal has the address.

### 4. Opening a project

| Step | What | If it is interrupted |
| --- | --- | --- |
| 1 | The project is stored as `opening`, with its final name, address and agent, together with the owner's answer | Macus goes on after its start, without asking again |
| 2 | Macus makes the project in Incus, restricted, with the mark `user.macus.agent-project` and its own number. It sets the profile and adds the images that the owner allows | It finds the project by the mark and adds what is missing |
| 3 | The longer list goes to the program for the certificate | Wait until its report has it. The project has to be there and restricted by then. Otherwise the program leaves it out and looks again only after up to 50 seconds |
| 4 | The baseline with the project goes to exOS | Wait until exOS reports it as active |
| 5 | The owner grants name this agent for this project | The rules for a lost answer are those that exist |
| 6 | The project is `active`, and the agent's access too | |

- **The order matters.** Nothing is allowed before everything is there: the certificate covers the project before exOS can admit a create, and exOS refuses owner grants that go beyond its baseline.
- **The settings of the project:** its own images and profiles, `restricted=true`, and only the network `incusbr0`. The profile `default` gets a root disk of 2 GiB in the pool `default` and a network card, as in the [baseline](../deliver-exos-baseline/design.md#2-what-a-profile-adds-to-a-create).
- **If a project of that name is there without the mark,** Macus does not touch it. The opening ends, and the owner is asked again with another name.
- **It takes some seconds.** If a step does not succeed, the owner sees which one. They can cancel. Then Macus goes back in the opposite order, and a project in Incus with nothing of the owner in it is deleted.
- **If the agent loses its access meanwhile,** the opening is cancelled.
- **Several openings at once** follow each other from step 3 on, because each list and each policy is one document.

Building step 2 showed these rules:

- **Macus looks before each request and after it.** It never sends one again without having looked first. Incus makes a project with all its settings in one step, so there is no half-made one.
- **Images are copied only inside Incus.** The new project gets the version in use of each image that the owner allows, from any other project that has it. The file is there once. No image server is asked, so opening a project makes no connection that the owner did not ask for. If no project has the image, the opening stops there and says so.
- **The project also needs the name of the image.** Aliases of Macus have the description `Made by Macus for agents`. Only those are moved to a newer version. If the owner has an alias of that name for another image, the opening stops and names it.
- **A project that is opened again keeps what is in it,** also a larger disk, and limits for CPUs and memory in its profile. What is missing is added. If a setting that restricts the project was changed, or the profile has another key or device, Macus overwrites nothing. It stops and names the setting.
- **Without an allowed image** the project is made all the same.
- **After a cancelled opening** the project still has the images that Macus added, and Incus deletes no project with an image. So Macus first takes those with its own mark out, and then deletes the project. It never forces Incus. If anything else is in it or was changed, such as an instance, a volume, an image or an alias of the owner, everything stays. If that comes in between, an image of Macus can be gone already. Only an opening that was cancelled is taken back. A project that the owner closed always stays.

Building the other steps showed these rules:

- **Each step is in the store,** and only that lets the next document have the project. So no process has to know where another one is, and each goes on by itself after a stop.
- **The certificate is checked twice,** before the baseline gets the project and again before it is `active`. The VM can start again in between, and then it covers nothing until it has the list again.
- **exOS can allow a create a moment before the project is `active`,** because it confirms the owner grants first. Macus sends none until then, and tells only the agent that is to have the project.
- **A name is final once Macus has made the project.** Before that no document had it, so the address can still get another name when somebody else's project is in the way. If somebody replaced a project that Macus had made, the opening stays and says so.
- **If a project of that name is in the way,** the request of each agent waits again. An agent that may not ask, and any agent on the direct path, has no request. Then only the status shows it.
- **An opening also ends if nobody is left who would use it:** the owner took out the last agent, or on the exOS route no agent of it has a valid token.

**Why this widens nothing by itself.** Each step comes from the stored answer of the owner, which only the control socket can write. An agent has no way to it. No step gives another agent more, because owner grants are written for each agent by itself.

**After a restored data disk** a project that was opened since is gone from Incus, with its containers, and exOS has no entry for it. Macus makes nothing again by itself. Status names the project, and the owner opens it again with one command.

**Before the switch** the same commands work. Steps 3 and 4 also run then, and step 5 follows with the switch. The switch no longer needs a project.

### 5. Names

Incus allows up to 64 characters in a name of a project, but no spaces, no `_`, `/`, `'`, `"`, `*`, `$`, `?`, `&` or `+`, and the first and last have to be a letter or a digit. Macus takes less, so that the name also works as a part of a host name:

1. The last part of the address, in small letters. Everything but `a` to `z`, `0` to `9` and `-` becomes `-`. Several `-` become one, and those at the ends go away. At most 63 characters. If nothing is left, `project`.
2. If that is taken: the part before it, `-`, and the name, shortened in the same way.
3. If that is taken too, or both were shortened to the same: `-2`, `-3` and so on at the end, within 63 characters.

| Case | Result |
| --- | --- |
| `upmaru/macus`, then `other/macus` | `macus`, `other-macus` |
| `a/my.app` and `a/my_app` | `my-app`, `a-my-app` |
| Taken from the start | `default`, `macus-docker`, `macus-containers`, and **every project that Incus has,** whoever made it |
| A folder `notes` of `claude`, then one of `codex` | `notes`, `codex-notes`. A folder belongs to its agent, because two folders of the same name can be different ones |
| A closed project, and its address asks again | The same name and the same project in Incus, with what is still in it. The request says so |
| A repository that was renamed or moved | Macus cannot know. It asks about a new address. The owner opens a new project, or gives the existing one the new address with `macus mcp project address`. The name stays |

**A name is never given to another address,** also not after the project was closed or deleted. The journal has only the name, and old entries must not seem to belong to another repository.

### 6. What is normal for an agent

exOS keeps the approved normals, compares, and counts. **Macus stores none of them,** so there are no two answers to what is normal. Macus shows and decides:

| The owner sees | From |
| --- | --- |
| The agent, the project and its address, marked as a claim | Macus's store |
| Image by name and date, CPUs, memory, disk, network, and names of settings whose value is hidden | The preview, and the name of the image from the store |
| **Only what differs:** "Memory: 2 GiB. Normal: 1 GiB" | `differs` of the preview |
| Why there is a question if nothing differs, for example too little free memory | `asks_because` |
| What the project has now, and the total of the normal | `use` |

| Choice | What Macus sends |
| --- | --- |
| Deny | `deny` |
| Approve once | `approve` |
| Approve and make this the new normal | `approve` with the normal that was shown |

- **For the third choice Macus shows the new normal in full** before the owner confirms: what would then run without a question. It is what exOS suggests for one container, and for the project three of them (choice 5), but never less than the normal so far.
- If exOS says `normal_not_possible`, that choice is not offered, for example for a create with a hidden value. If it says `normal_changed`, Macus shows the request again with the present normal.
- **Later changes:** `macus mcp project normal PROJECT --agent NAME` shows the normal, makes it smaller or larger, or takes it away.
- **When an agent loses the project,** exOS withdraws the normal. If it comes back, its first create asks. A new token for the same access changes nothing.

**Automatic approval** needs `normal` in the baseline and in the owner grants.

1. Until the test with a real agent has passed, Macus writes `always` in both. The owner sees "would have run without a question" at each such request. The command that turns it on says that it is not available yet.
2. After that, a version of Macus writes `normal` in the baseline. The owner grants keep `always`.
3. The owner turns it on for a project with `macus mcp project automatic PROJECT on`. It holds for every agent there that has a normal. Off is always possible, and then every create asks again.

**What ran without a question** stays visible: `macus mcp project list` counts it, and each entry in the history says "approved by your normal, version 3" and never by a person.

### 7. The history of a project

An entry in exOS's journal can have a `namespace`. exOS gives this word no meaning. **For Macus it is the name of the project in Incus,** because the operations of the Incus provider declare their input `project` as the namespace. The policy uses the same word: an agent's projects are the `namespaces` of its entry in the owner grants. It counts only within the target, so Macus asks for the target and the name together. It shows the address from its own store beside the name. **To check the journal, Macus still reads everything,** because a filtered view cannot show that nothing is missing. Its check has to know the new field in the hash (task 2.22 of `route-workloads-through-exos`).

### 8. Records

Every state changes only through Eventful, with its events in the one table of the server ([`add-server-store`](../add-server-store/design.md#5-one-table-of-events), decision 5). An event names who did it.

| Record | States |
| --- | --- |
| **Request:** agent, address, what it asks for | `waiting` → `approved`, `denied`, `expired`, `withdrawn` |
| **Agent project** (exists): also address, name, number for the mark | `opening` → `active` → `removed`; `opening` → `removed`; `removed` → `opening` for the same address |
| **Access:** one agent in one project. Once exOS has confirmed its end, also the revision of the owner grants that ended it | `granting` → `active` → `ended`; `granting` → `ended` |

- The database allows one waiting request for each agent and address, one project for each name and for each address, and one access that has not ended for each agent and project.
- **A project also has a `revision`.** It counts what the owner agrees to: opening, closing, the address, and which agents are in it. [Decision 8 of `allow-app-agent-requests`](../allow-app-agent-requests/design.md#8-which-project-is-meant) says what it is for, and why the number alone does not tell a project from the same one after closing and opening.
- **An ended access keeps the revision of the owner grants** with which exOS confirmed its end. The same agent gets a new access to a project of this name only after that. So a create from before the closing is told from a later one ([the same decision 8](../allow-app-agent-requests/design.md#8-which-project-is-meant)).
- **An access says what the owner gave.** It becomes `active` when exOS has confirmed it for the first time. It ends when the owner takes the agent out, closes the project or removes the agent. An agent that is added later under the same name starts without a project.
- **The grant** (exists, `Macus.Access.Grant`) says what exOS was asked for and has now.
- **The agreement of an agent stays what it was:** which operations it may ask for. Where it may ask comes from its accesses. So a new project needs no new token.

**The code was built for one set of projects for all agents.** Task 1.1 turned it around:

| Before | Since task 1.1 |
| --- | --- |
| `Macus.Access.Grants.wanted/2` gives each new grant **all** agent projects | It gives the projects of this agent's own accesses |
| So an agent would get the projects of all others when it is connected again, gets a new token, or has its reads written again (`ensure!/3`, `prepare!/1`) | In each of these cases it gets its own projects and no other |
| A grant keeps the projects with which it was made, and can only be narrowed | An agent with active access can get another project. The grant is widened with the event `widen`, only from an access that the owner gave. The new project is in the field `asked` until exOS has it, and then `activate` moves it to `projects`. The earlier projects keep working meanwhile |
| `agree!/2` compares the operations, and answers `:active` if only the projects differ | It compares the projects too, and asks exOS for the missing ones |
| An agent has a grant in any case | Without a project there is nothing to ask exOS for. The agreement holds in the store, also after the last project closed, and the next project makes the grant at exOS |
| `macus mcp client list` shows all agent projects for every agent, in `projects` and `project_access` | It shows each agent's own projects |

**No agent may move to exOS without this.** The switch is refused with `own_projects` if a grant has a project that is not its agent's own, and it stays off for its other conditions.

Building it showed four more rules:

- **The reads that exOS was asked for and has not confirmed are widened too,** because they need no answer of the owner. An agreement that is still being made is not. It says what the owner has just been asked, and the new project follows once it is in force.
- **The owner can have named several agents in one entry of the owner grants.** If one of them loses a project, only this agent leaves the entry, and the others keep it.
- **An access that exOS never had ends at once.** Its revision is the one after the last document that Macus sent, because no later document has a lower one.
- **A project that is `opening` is in no list, baseline or grant** until its steps are recorded. Steps 3 to 5 of decision 4 need it in each of them before it is `active`, one after the other.

A request has a `revision` of its own. It goes up when the request is about something else than before: joining instead of opening, or a project with another revision. An approval names the revision that the owner saw.

### 9. The owner's commands

| Command | What it does |
| --- | --- |
| `macus mcp project list`, `list PROJECT` | Projects with address, agents, use, and what is not finished. With a name, also its normals and how its requests ended |
| `macus mcp project requests`, `requests ID` | Requests that wait, for projects and containers. With an ID, everything about one |
| `macus mcp project approve ID`, `deny ID` | Answers one. `approve` shows what will happen and needs [Touch ID or the password](../allow-app-agent-requests/design.md#9-the-owners-confirmation). So do `open`, `add`, `address` and a larger normal |
| `macus mcp project open ADDRESS --agent NAME` | Opens one without a request |
| `macus mcp project add PROJECT --agent NAME`, `remove` | Lets another agent in, or takes one out |
| `macus mcp project close PROJECT` | Closes it for all agents, as [`add-exos-incus-certificate`](../add-exos-incus-certificate/design.md#3-closing-a-project-while-requests-run) describes. While Macus still opens it, this cancels the opening, as [decision 4](#4-opening-a-project) describes |
| `macus mcp project address PROJECT ADDRESS` | Another address for the same project |
| `macus mcp project normal`, `automatic` | [Decision 6](#6-what-is-normal-for-an-agent) |

`macus mcp client projects` stays for restricted projects that the owner made themselves. They have no address, and naming one gives no agent anything: the owner adds agents with `macus mcp project add`. **An agent's request never leads to a project that Macus did not make.**

**This command no longer touches projects that Macus made.** It closes every project that it does not name. Today that would include one that the owner approved a moment ago. So from now on:

- `macus mcp client projects a b` and `--none` close only projects that the owner made themselves. The output says so, and names how many others stay open.
- If it names a project that Macus made, it changes nothing and points to `macus mcp project`.
- A project that Macus made closes only with `macus mcp project close PROJECT`, one at a time and by name.

The server keeps this rule, and not only the command. *Rejected: naming the projects that would close, and asking for a confirmation.* A list can have 64 names, a script passes the confirmation along, and a project can be opened between the question and the answer. With the limit, there is nothing to overlook.

All of them go over the control socket. None is a route of the gateway or an operation for agents. The app uses some of them with `--json`, in the form that [`allow-app-agent-requests`](../allow-app-agent-requests/design.md#3-the-form-with---json) describes.

### 10. Limits

| Limit | Value | Why |
| --- | --- | --- |
| Open projects | 64 | The list for the certificate takes no more. A policy could have 256 |
| Waiting requests of one agent | 3 | So that an agent cannot flood the owner |
| Projects named in one refusal of the switch or in the status | 32, and the number of the others | Answers stay readable |

When 64 are open, Macus tells the owner so when they answer the request, and they have to close one first. The agent is only told that it waits, because the number would say something about other agents. Nothing is closed automatically.

## Alternatives considered

- *One project for all agents,* as planned before. Rejected by the owner: agents would see each other's containers, and a total or a history for one repository would not be possible.
- *Give every agent every project.* Rejected for the same reason.
- *Let agents open projects without a question.* Rejected: each one is a new place with access for an agent.
- *Take the address from the Git configuration.* Macus has no access to the agent's folder, and should have none.
- *Put the address into the name.* Rejected: names would be long, and a moved repository would have a wrong one.
- *Opening as an operation of exOS that the owner approves there.* Rejected: exOS cannot carry it out, and would record a success that it does not know.
- *Keep the normals in Macus.* Rejected: exOS decides, and two copies can differ.

## Risks

- **The whole server on the Mac is trusted.** Whoever takes it over can open projects and answer as the owner. Whoever has only its signing key cannot, because the baseline comes over the private way into the VM.
- **An owner who says yes to a wrong address** lets an agent see the containers of another repository. That is why joining is a request of its own kind with its own words.
- **Containers pile up,** because agents can make them and not delete them. The total of the normal and the limits of the VM stop that. The list shows how much each project has.
- **A project deleted by hand in Incus** makes every request there fail. Status names it. Closing and opening it makes it again.
