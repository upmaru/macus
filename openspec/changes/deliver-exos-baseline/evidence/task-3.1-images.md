# Task 3.1 — The images for agents

The checks use fixtures. The image server is a script on the same Mac with a certificate made in the test, and so are Incus, the appliance and the policy of exOS. Nothing connected to `images.linuxcontainers.org`, and no real Incus, exOS, VM or installation is involved.

## How it works

- `Macus.Access.Images.Catalog` reads the public catalog with Mint and looks up the newest container for ARM64. Nothing else of Macus and nothing of opsmaru_incus is in it.
- `Macus.Incus.Images` is one process for each served state. It makes the plan that the owner is shown, and does only that plan. Later it moves the names, and deletes what nobody needs any more. `Macus.Incus.Image` has its requests to Incus.
- `Macus.Access.Images` has the records. A version counts only after each project has it.
- `macus mcp client images` asks in a terminal. Without one, or with `--json`, it needs `--confirm`.
- Macus keeps each version in the project `default` of Incus, with the mark `user.macus.agent-image` and without a name. `Macus.Incus.Project` finds it there when it makes a project.

**It is not published.** The help does not have the command (task 3.5). Before the switch to exOS, which Macus still refuses, no agent gets anything by it.

## The reader

All in [`catalog_test.exs`](../../../../server/test/macus/access/images/catalog_test.exs).

| Case | Result |
| --- | --- |
| A certificate of another authority, or for another name | Refused. The server sees no request. |
| A redirect with 301, 302, 307 or 308, to another server or the same one | Refused. The other server sees no request. |
| An index that names a file elsewhere | Refused. |
| More than 32 MiB in the two files together, also without a length | Ends at the limit. |
| More than 30 seconds for the two files together, although each part comes in time | Ends at the limit. |
| HTML, no HTTP, other JSON, 404, 503, a connection that ends | An error with its own reason. |
| A name without a container for ARM64, and a name that is not there | Two different answers. |
| A version to which the server still adds files | The one before it counts. |
| The reader refers to no module of opsmaru_incus or Macus | Checked in the compiled module. |

## Design decision 6

All in [`images_test.exs`](../../../../server/test/macus/incus/images_test.exs).

| Step | What the tests see |
| --- | --- |
| 1, 2 | The plan has the exact version, its date and size, and the agents. Nothing was written, and nothing is without `confirm`. A plan works once. It ends if an image, a version or the agents that may create changed. |
| 3 | `default` and three projects have the version, and its file came from the server once. Automatic updates are off. |
| 3, a failure in the second of two projects, or for the second of two images | All projects are as before, and nothing counts in the store. The same command works afterwards. |
| 3, the version is gone from the server | The same, and the message says so. |
| 4 | The baseline has the new version and the one before it. |
| 5 | The name moves only after exOS uses that baseline. Until then it means the old version. |
| 6 | The owner grants get the new version after that. Once both steps are done, the name means a version that exOS allows for the agent, also after two updates in a row. |
| 7 | A version goes after exOS confirmed owner grants without it. An image of the owner stays, and so does one on which the owner put a name. |

| Case | Result |
| --- | --- |
| A name in a project that Macus did not make: before the question, after it, or after the copies | The command stops with the name of the project, or the status names the project. The name is never moved. |
| A restricted agent project with anything in `restricted.images.servers`, before or after the question | The command stops, says that agents cannot create there, and shows how to remove the setting. |
| The same in `default`, if it is not for agents | The command stops only if the image server is not on the list. |
| Two agents, one of which only looks | The question names the other one, and only its agreement changes. Both keep their tokens. |
| No agent project, and one that is made, named or opened later | It gets the version from `default`, without the image server. |
| The server stops while Incus copies | Nothing counts, nothing goes on by itself, and what was copied is deleted. |
| A lost answer of Incus | Macus looks and does not ask again. |
| Connections to the image server | Only for `add`, `update` and the list, and for the list only if there is an image. |
| An image is removed | exOS is asked at once. The answer says whether it confirmed that within 10 seconds, and the list shows the name until it did. |
| A document without an answer, or no document of exOS at all | "Not confirmed", because exOS could have the image. |
| The owner allows a removed image again | It is in the list once, as an allowed one. |
| The removed version has another name too | The answer has that name. Only versions that no allowed image has are waited for. |
| An image is removed on the direct path | The answer says that exOS confirms nothing there. |
| The owner removes the image while an update runs | The update ends, and the image stays removed. |
| The image server or Incus does not answer | The list still shows the images, and "not known" instead of "no newer version". |
| 17 names | The last one is refused. |
| A plan that is too old, or an agent that may create only since the copies began | The command stops, and nothing counts. |

### With an opening

In [`opening_test.exs`](../../../../server/test/macus/access/opening_test.exs), with `Macus.Access.Opening` and all that takes part in it. After every step, each name of an image in each project means a version that exOS has in its baseline.

| Case | Result |
| --- | --- |
| A project is opened | It gets the allowed versions from `default`, and nothing asks the image server. Once it is open, the comparison sends no write. |
| An update is confirmed after 0 to 14 steps of an opening, with the steps in both orders | The project is opened, and then has the new version with its name. Only `default` asked the image server. |
| An opening is cancelled after Macus added images | The project goes, and `default` keeps its images. |
| A project is opened while a new image waits for the baseline, and Incus refuses the copy once | The list names the project until it has the image. |

[`AgentImagesTests.swift`](../../../../Tests/MacusTests/AgentImagesTests.swift) has what the owner reads, in a terminal, without one and as JSON. A new image and an update of all images are one command each. While something is missing, the text says what, and not that agents can use the image. A lost answer is called not known.

## Results

- The whole server suite, in eight parts: 2300 tests, no failure, with 1 skipped and 9 excluded because they need the source of exOS. Of these, 13 are for the reader, 48 for decision 6 and 33 for an opening at the same time. This was with the changes of `add-agent-repo-projects` for opening and closing projects.
- The whole Swift suite: 649 tests, no failure, 13 of them for this command. The release build has no warning. The app was not built, and it did not change.
- 31 guards of the server and 8 of the command were broken one at a time, and a test failed each time. The same was done with 24 and 9 more after the review. Eight of all needed a further test first.
- The test of the list without the image server failed once in 160 runs. The registry can still have the process that looks after the images for a moment after it ended, and the command then gave half an answer. It now says that the server is still starting. After the change it passed 252 of 252 runs.
- Format and strict OpenSpec validation pass.

## Repeat with local dependencies

```sh
cd server
MIX_ENV=test HEX_OFFLINE=1 mix test --warnings-as-errors test/macus/access/images test/macus/incus/images_test.exs
cd ..
swift test --filter AgentImagesTests
```

## Found on the way

- **The owner confirmation of `allow-app-agent-requests` does not say anything about images.** Its list of actions that need the macOS confirmation has no command for images, and neither has the list of those that need none. `add` and `update` give more to agents that may already create. Until that is decided, design decision 5 holds: a question in the terminal, or `--confirm`.
- **A project with `restricted.images.servers` cannot be used for creates at all.** By the source of Incus 7.0.1 (`AllowInstanceCreation`), Incus compares the server of each create with that setting, and a create from an image in the project names none. So it is refused also if the image server is on the list. Design decision 2 now says so. Not tried on a real Incus.
- **A project that was being opened could get a name too early.** `Macus.Incus.Project` gave it the newest version, also if exOS did not have that in a baseline yet, and the project could then be opened at once. `Macus.Access.Images.allowed/0` now has the version that the name means. That is recorded with each version.
- **`macus mcp client images` does not see a list of image servers that the owner sets later.** Only `add` and `update` look at the setting, and the [profile check](task-3.3-profile-check.md) when the owner names the projects.
- **Between the steps 5 and 6 a new version is refused for a moment.** The name can already mean the new version while the owner grants still have only the old one. This lasts until exOS has the next owner grants, which Macus sends at once. For a new name there is nothing before it either.

## Still open

- **The real image server, its certificate, its speed and the size of its catalog.** The format follows the source of Incus 7.0.1 and the fixtures of opsmaru_incus.
- **The copies on a real Incus,** above all that the file is loaded once and that an image keeps the marks of Macus.
- **Task 2.5** came since, with [a data disk from before an update](task-2.5-narrower-entries.md).
- **Task 3.4:** the condition of the switch that an image is allowed, and the text in status and doctor.
- **Task 3.5:** the documentation.
