# macus

Use `macus` to start Macus, check it, upgrade it and connect other tools to it. To manage containers and virtual machines, use `incus` or `docker`.

```sh
macus start
macus doctor
macus runtime stop
```

In this page, the *runtime* is the Linux system that Macus runs. The *server* is the part that other tools connect to.

## Commands

| Command | What it does |
| --- | --- |
| [`macus start`](#macus-start) | Start Macus and connect `incus` to it |
| [`macus runtime status`](#macus-runtime-status) | Show whether Linux is running |
| [`macus runtime start`](#macus-runtime-start) | Start Linux again after you stopped it |
| [`macus runtime stop`](#macus-runtime-stop) | Stop Linux |
| [`macus runtime restart`](#macus-runtime-restart) | Stop Linux and start it again |
| [`macus serve`](#macus-serve) | Run Macus in this terminal instead of in the background |
| [`macus doctor`](#macus-doctor) | Check that everything works |
| [`macus capabilities`](#macus-capabilities) | Show what your Mac supports |
| [`macus runtime upgrade`](#macus-runtime-upgrade) | Upgrade the Linux system, or go back to an earlier one |
| [`macus runtime backups`](#macus-runtime-backups) | List or remove backups |
| [`macus client setup`](#macus-client-setup) | Connect `incus` to Macus |
| [`macus docker setup`](#macus-docker-setup) | Connect `docker` to Macus |
| [`macus docker status`](#macus-docker-status) | Show the state of Docker |
| [`macus docker compose enroll`](#macus-docker-compose-enroll) | Get a name for a native Compose project |
| [`macus mcp client`](#macus-mcp-client) | Give an agent access, list agents or stop one |
| [`macus mcp`](#macus-mcp) | Connect an agent over MCP |
| [`macus server config`](#macus-server-config) | Change the server's address, port or certificate |
| [`macus server token`](#macus-server-token) | Manage tokens for agents and the API |
| [`macus server trust token`](#macus-server-trust-token) | Let another computer use Macus |
| [`macus server logs`](#macus-server-logs) | Show recent requests |
| [`macus services inspect`](#macus-services-inspect) | Show which installation runs in the background |
| [`macus services remove`](#macus-services-remove) | Stop Macus and remove its background services |

`macus` or `macus --help` prints the full list.

## Options for every command

| Option | What it does |
| --- | --- |
| `--state-dir PATH` | Use another state directory. See [below](#state-directory) |
| `--json` | Print the result as one JSON object |
| `--timeout SECONDS` | Give up after this time, from 1 to 3600 seconds. See [below](#timeouts) |

You can put these before or after the command. Four commands accept less:

- `macus capabilities` accepts only `--json`.
- `macus serve` accepts only `--state-dir`, after `serve`.
- `macus mcp` accepts only `--state-dir` and its own `--token-file`.
- `macus mcp client ...` and `macus server ...` commands don't accept `--timeout`.

Every path you pass must be absolute. If an option doesn't fit the command, `macus` stops before it does anything.

### State directory

The state directory holds your containers, settings and tokens. Macus uses the first of these that is set:

1. `--state-dir`
2. `MACUS_STATE_DIR`
3. `TIM_STATE_DIR`, an older name
4. `~/.tama/incus-mac`

Each state directory is a separate Macus with its own Linux system. Choosing one doesn't create it. `macus start` does.

### Timeouts

| Default | Commands |
| --- | --- |
| 10 seconds | `runtime status`, `runtime backups`, `doctor`, `docker status`, `services inspect` |
| 650 seconds | `runtime start`, `runtime stop`, `runtime restart`, `runtime upgrade --dry-run`, `runtime upgrade --rollback`, `runtime backups prune`, `client setup`, `docker setup`, `docker compose enroll`, `services remove` |
| 1800 seconds | `start`, `runtime upgrade` |

For `start`, the time covers everything: the download, starting Linux and connecting `incus`. If your connection is slow, use a larger `--timeout`.

### Results and errors

| Exit status | Meaning |
| --- | --- |
| 0 | It worked |
| 1 | It failed |
| 2 | The command or an option is wrong |
| 130 | You interrupted `start` or `server logs --follow` |

With `--json`, the result goes to standard output. Errors go to standard error:

```json
{"error":{"code":"unavailable","message":"..."}}
```

Codes include `conflict`, `timeout`, `unavailable`, `invalid_configuration`, `invalid_request`, `not_found`, `interrupted` and `io`.

## Start and stop

### macus start

Starts Macus. Run it the first time you use Macus, after you restart your Mac, and any time something isn't running.

```sh
macus start
```

The first time, it downloads and checks the Linux image, sets up the background services, starts Linux, and connects `incus`. Later it reuses all of that. It never replaces your disks or changes your settings.

| Option | What it does |
| --- | --- |
| `--remote NAME` | The name `incus` uses for Macus. The default is `macus` |
| `--set-default` | Make Macus the default server for `incus` |
| `--incus PATH` | Use this `incus` program. Macus then doesn't look for another one or use Homebrew |
| `--without-client` | Don't set up `incus` or Docker, and leave what you set up earlier as it is. You don't need Homebrew. You can't combine it with the `incus` or Docker options |
| `--docker` | Also [set up Docker](#docker-client-setup). Import the engine image first |
| `--docker-cli PATH` | As for [`docker setup`](#macus-docker-setup) |
| `--docker-context NAME` | As for `docker setup` |
| `--docker-set-default` | As for `docker setup` |
| `--plan` | Show the download, the resources and the stages, and change nothing. See [Setup plan](setup-progress.md#the-plan) |
| `--progress MODE` | `auto`, `plain`, `none` or `json`. See [Progress](#progress) |
| `--progress-file PATH` | With `--progress json`, write progress into this private file. See [The progress file](setup-progress.md#the-progress-file) |

What to expect:

- If `incus` is missing, Macus installs it with Homebrew. Macus doesn't install Homebrew and doesn't use `sudo`.
- If the name in `--remote` already belongs to another server, start stops and changes nothing.
- If you press Ctrl-C, the command stops waiting. Linux keeps running if it has already started.
- If connecting `incus` fails, run `macus start` again. Linux isn't restarted.
- If the installation is incomplete, start stops with `invalid_configuration` before it downloads anything. Install Macus again.
- After you have set up Docker once, a normal `macus start` sets it up again. Repeat your own `--docker-cli` or `--docker-context` if you use them. `--without-client` skips it for this start and leaves your Docker settings, engine and containers as they are. If Docker then doesn't answer, run `macus docker setup`.

The result looks like this:

```text
Macus is ready

Runtime
  Status: Ready
  State directory: /tmp/macus-demo

Client
  Connection: Connected
  Remote: macus
  Executable: /opt/homebrew/bin/incus
  Installation: Reused existing client

Service
  Ownership: Foreground
  Closing the owning terminal stops the daemon.

Server
  Ownership: Launchd
  Label: com.upmaru.macus.server
  Endpoint: https://127.0.0.1:8443

Next steps
  incus list macus:
```

In this example, Linux runs from a terminal with [`macus serve`](#macus-serve). Normally both parts run in the background and show `Launchd`.

With `--json`, the result has these fields:

| Field | Meaning |
| --- | --- |
| `ready` | Linux and Incus are ready |
| `connected` | `incus` is connected to Macus |
| `remote`, `incus`, `installed` | The name, the `incus` program, and whether Macus installed it |
| `client_setup` | `skipped`, only with `--without-client`. `remote` and `incus` are then left out |
| `state_directory` | The state directory in use |
| `service_ownership`, `service_label` | How the runtime service runs: `launchd` with its label, or `foreground` |
| `server_ownership`, `server_label` | The same for the server |
| `server_endpoint` | The server's `url` and `certificate_fingerprint` |
| `capabilities` | What Linux and your Mac support |
| `upgrade_available` | Whether a newer Linux system is available, when known |
| `docker` | The Docker result, when Docker was set up |
| `path_guidance` | How to put `incus` on your `PATH`, when needed |
| `next_commands` | What you can run next |

### Progress

`macus start` and `macus runtime upgrade` show progress on standard error.

| `--progress` | What you see |
| --- | --- |
| `auto` | Live progress in a terminal, plain lines elsewhere. This is the default |
| `plain` | Plain lines |
| `none` | Nothing |
| `json` | One JSON object per line, for another program. Only for `macus start`. See [Setup plan and progress for programs](setup-progress.md) |

`--json` always uses plain lines, unless you choose `none` or `json`. Set `NO_COLOR` to turn off colors.

```text
✔︎ Host checked [0.1s]
⠋ Downloading appliance 128.0 MiB / 785.4 MiB, 16% (3s)
⠋ Provisioning Linux (1m 12s) | Verifying installed appliance image
```

### macus runtime status

Shows whether Linux is running. It never starts anything.

```sh
macus runtime status
```

```text
Macus runtime: Stopped

Runtime
  Status: Stopped
  Uptime: 1m 12s
  Server: https://127.0.0.1:8443

Next steps
  macus --state-dir /tmp/macus-demo runtime start
```

It also tells you when an [appliance upgrade](#appliance-upgrade) is available.

### macus runtime start

Starts Linux after you stopped it. If you have never run Macus, or its background services aren't running, use `macus start` instead.

### macus runtime stop

Stops Linux and all your containers and virtual machines. Your data is kept.

| Option | What it does |
| --- | --- |
| `--force` | Stop at once, without shutting down cleanly. Use it only when a normal stop doesn't work |

If a normal stop takes too long, Linux keeps running. The background services keep running after a stop, so other `macus` commands still work.

### macus runtime restart

Stops Linux cleanly and starts it again. The time limit covers both. Use a larger `--timeout` if you need one.

#### What starts again

When Linux restarts, all your containers and virtual machines stop. This also happens during an [appliance upgrade](#appliance-upgrade). Incus then decides what to start from each one's `boot.autostart` setting:

| `boot.autostart` | After Linux restarts |
| --- | --- |
| Not set | Starts if it was running before |
| `true` | Always starts |
| `false` | Stays stopped. Start it yourself with `incus start macus:NAME` |

If you connected `incus` under another name, use that name instead of `macus:`.

Docker containers follow their restart policy instead. If you want one to start again, run it with a policy such as `--restart unless-stopped`. Without a policy, it stays stopped.

### macus serve

Runs the runtime service in this terminal. Most people don't need it, because `macus start` runs it in the background.

```sh
macus serve
```

It doesn't start Linux by itself. Closing the terminal stops the service, and Linux with it.

## Check Macus

### macus doctor

Checks Linux, Incus, your Mac and Docker. Run it when something doesn't work. It changes nothing.

```sh
macus doctor
```

You see `Macus is healthy`, or `Macus needs attention` with a diagnosis and the next command to run. When Macus isn't ready, the exit status is 1.

*Unavailable* means Macus couldn't check something, for example because Linux is stopped. *Unsupported* means it checked and your system can't do it. `--json` adds the full list of Incus API extensions.

If exOS or one of its providers can't use its state on your data disk, an *exOS* line says why and what you can do. `macus runtime status` shows the same line. Your containers and virtual machines keep running, so Macus can still be healthy.

**Not available yet:** once Macus supports exOS, the *exOS* lines will also flag a data disk from another installation, a missing key or a problem using Incus in a project. With `--json`, `exos_identity` reports the host and reader key, and `exos_incus_access` reports certificate and project access. See [macus exos incus-certificate replace](#macus-exos-incus-certificate-replace).

### macus capabilities

Shows what your Mac supports, such as virtual machines inside Linux. It works before you start Macus.

```sh
macus capabilities
```

It only checks your Mac. It doesn't say that Linux or your containers are ready. In scripts, use `macus capabilities --json`.

## Appliance upgrade

The *appliance* is the Linux system that Macus runs. A new Macus version can bring a newer one. `macus start` and `macus runtime status` tell you when an upgrade is available. If your current appliance is too old for this Macus, `macus start` stops and tells you to upgrade. Your data is kept.

These commands don't update Macus itself. For that, see [Update Macus](../README.md#update-macus).

### macus runtime upgrade

```sh
macus runtime upgrade --dry-run
macus runtime upgrade
```

| Option | What it does |
| --- | --- |
| `--dry-run` | Show the plan. Download and stop nothing |
| `--rollback [ID]` | Go back to the latest backup, or to the one you name |
| `--discard-data-since-upgrade` | Accept that a rollback also restores older data. Only with `--rollback` |
| `--progress MODE` | `auto`, `plain` or `none`. See [Progress](#progress) |

You can't use `--dry-run` and `--rollback` together.

The upgrade shows its plan first. Then it:

1. Downloads and checks the new appliance.
2. Closes Incus to other tools and notes what you have.
3. Stops Linux cleanly.
4. Keeps the old system in a backup.
5. Starts the new system with your existing data.
6. Checks that your instances, volumes, networks and profiles are still there.

**Everything stops during the upgrade.** Some containers and virtual machines may stay stopped afterward. See [What starts again](#what-starts-again).

**Run `macus start` first.** If Linux isn't ready before the upgrade, Macus can't compare what you had with what you have now. It says so, and you need to check yourself.

**If the upgrade fails**, Macus puts the old system back. If it is interrupted, Macus does this the next time its background service starts.

The plan shows one of two kinds of upgrade:

| Kind | What it means |
| --- | --- |
| Reversible | Incus and the state of exOS stay at the same version. Your data stays in place. A rollback keeps your newest data |
| Migrating | Incus or the state of exOS gets a new version, or Macus doesn't know the current one. Macus copies your data first, because Incus or exOS may change its database |

Macus refuses to upgrade when:

- your data isn't stored on ZFS, which only affects old installations
- the new appliance has an older Incus version, or an older version of the exOS state
- Macus can't identify your data disk
- there isn't enough free space

It may also say that the runtime service runs from another Macus version. The message tells you which commands to run. Then try again.

#### Go back to an earlier appliance

```sh
macus runtime upgrade --rollback
macus start
```

A rollback leaves Linux stopped, so you start it yourself. The system you had becomes a new backup, so you can undo a rollback too.

An older system only runs with data from the same Incus version and the same version of the exOS state. If your data now belongs to another version, Macus also restores the copy it made at the time. **You then lose everything written since that copy.** Macus tells you when the copy was made and does nothing until you add `--discard-data-since-upgrade`. If there is no matching copy, Macus refuses the rollback.

### macus runtime backups

Lists your backups. For each one you see when it was made, its size, whether it includes a copy of your data, and whether you can restore it now.

```sh
macus runtime backups
```

Macus never removes a backup by itself. To remove one:

```sh
macus runtime backups prune ID
macus runtime backups prune ID --confirm
```

| Option | What it does |
| --- | --- |
| `--confirm` | Remove the backup. Without it, nothing is removed, and you see which other backups need this one |

### What your data disk and backups contain

Your *data disk* is one file on your Mac, `runtime/data.raw` in the [state directory](#state-directory). It holds everything you keep in Incus: containers, virtual machines, images, volumes, snapshots, networks and settings. The Linux system is on a disk of its own. An appliance upgrade replaces that one and keeps your data disk.

A backup with a copy of your data contains the whole data disk, with all passwords and keys in your containers. Macus doesn't encrypt it. Only your user account can open the files, but any program that you run can read them. Protect your own copies of the state directory in the same way.

**Not available yet:** a later appliance also keeps the state of exOS on the data disk: its journal, the key that signs the journal, and the records of its providers. From then on, each new copy of the data disk contains that signing key too. No appliance in a released Macus does this today.

The same goes for the certificate with which exOS will use Incus. Its private key is on the data disk, so each copy of the data disk contains it. Somebody who can read a copy has that key. If that may have happened, [replace the certificate](#macus-exos-incus-certificate-replace).

#### Delete everything

No `macus` command deletes your Linux system and data. `macus services remove` and uninstalling Macus keep them. A program or agent can delete them through the [runtime API](api.md) if you gave it the `runtime.delete` permission, but only while Linux is stopped.

| Deleted | Kept |
| --- | --- |
| The data disk, with all your containers, virtual machines and images | Backups, with their copies of your data |
| The Linux system and its settings, such as memory and disk size | Your Macus tokens and certificates, and the downloaded appliances |

This can't be undone. To delete the copies too, remove each backup with `macus runtime backups prune ID --confirm`.

## Outer runtime and the standard Incus CLI

### macus client setup

Connects the `incus` command to Macus. `macus start` already does this. Use it after `macus start --without-client`, or to add another name.

```sh
macus client setup
incus list macus:
```

Linux must be running. Setup doesn't start it.

| Option | What it does |
| --- | --- |
| `--remote NAME` | The name `incus` uses for Macus. The default is `macus` |
| `--set-default` | Make Macus the default server for `incus` |
| `--incus PATH` | Use this `incus` program, and don't use Homebrew |

What to expect:

- If `incus` is missing, setup installs it with Homebrew. If you don't have Homebrew, setup asks you to install it from [brew.sh](https://brew.sh).
- Your other Incus servers and settings stay as they are.
- If the name already belongs to another server, setup stops with `conflict`. Choose another name.
- An early version of Macus connected `incus` in a different way. If you still have that entry, choose another name, or remove it with `incus remote remove NAME` and run setup again.
- If you run setup again, it only checks the connection. If the check fails, setup tells you and changes nothing.

```text
Incus client is connected

Client
  Connection: Connected
  Remote: macus
  Endpoint: https://127.0.0.1:8443
  Executable: /opt/homebrew/bin/incus
  Installation: Reused existing client
  Default remote: Existing selection preserved

Next steps
  incus list macus:
```

## Docker client setup

Start Macus with `macus start`. Then set up Docker in three steps.

**1. Download the engine image and check it:**

```sh
curl -LO https://github.com/upmaru/macus-appliance/releases/download/docker-engine-29.10.0-2/docker-engine-29.10.0-2.incus.tar.xz
echo "2c6644521b5184dfe1452c876f6e2aebafd816a4a4acf70700d63f1830ce82ad  docker-engine-29.10.0-2.incus.tar.xz" | shasum -a 256 -c
```

Continue only if you see `OK`.

**2. Import it into Macus:**

```sh
incus image import docker-engine-29.10.0-2.incus.tar.xz macus: --project default
```

If you chose another name with `--remote`, use that name instead of `macus:`.

**3. Connect Docker:**

```sh
macus docker setup
docker --context macus version
```

You only do this once. Macus needs exactly this image, and setup fails without it. If setup fails, it names the step. Linux and `incus` keep working.

Next, read [Docker on Macus](docker.md).

### macus docker setup

Starts the Docker engine inside Macus and creates a Docker context named `macus`.

| Option | What it does |
| --- | --- |
| `--docker-context NAME` | Use another name for the context |
| `--docker-set-default` | Make it your default context |
| `--docker-cli PATH` | Use this `docker` program, and don't use Homebrew |
| `--forward-ports` | Also open published ports on your Mac. See [Shares and published ports](docker.md#shares-and-published-ports) |
| `--no-forward-ports` | Close those ports again. This does nothing else, so you can't combine it with `--docker-set-default` |

If `docker`, Compose or Buildx is missing, setup can install it with Homebrew. Macus uses your `DOCKER_CONFIG` folder if you set one.

Docker needs the server's normal connection setting, `teals`. See [`macus server config`](#macus-server-config).

### macus docker status

Shows the engine, its image, the context, the versions you have and the ports that are open on your Mac. It changes nothing.

| Option | What it does |
| --- | --- |
| `--docker-context NAME` | Check this context |
| `--docker-cli PATH` | Use this `docker` program |

With `--json`, you get the same details, including the ports. It also warns you when `DOCKER_HOST` or `DOCKER_CONTEXT` sends your commands somewhere else. `macus doctor` shows the same.

### macus docker compose enroll

Reserves a new Compose project that runs [natively](docker.md#native-compose), and prints its name.

```sh
macus docker compose enroll myapp
```

Use the exact name it prints with `docker compose -p NAME`. The prefix is optional. It can have 1 to 32 lowercase letters, digits, underscores or hyphens, and starts with a letter or digit. With `--json`, the name is in `project`.

## Connect an agent

### macus exos reader-key replace

**Not available yet:** no released Macus has exOS. Until then this command changes nothing and says so.

exOS will seal what agents send, its plans and its results with a key that only Macus can open. This command makes another one, for example because somebody else may have read the file, or because it is lost.

```sh
macus exos reader-key replace
macus exos reader-key replace --confirm
```

| Option | What it does |
| --- | --- |
| `--confirm` | Replace the key. Without it, you see what happens, and nothing is changed |
| `--lose-sealed-content` | Needed if the file of the key is missing or damaged. What was sealed to it can then never be opened again |

exOS restarts with the new key. Requests that wait for your approval end, and agents have to ask again. Macus keeps the earlier key, so what is recorded already stays readable. If the file is lost and you have it in a backup of your Mac, [bring it back](server.md#the-exos-host-id-and-the-reader-key) instead.

### macus exos incus-certificate replace

**Not available yet:** no released Macus lets exOS use Incus. Until then this command changes nothing and says so.

exOS will use Incus with a certificate of its own, which only covers the projects that you name for agents. Linux makes the certificate and keeps its private key on the data disk. Macus never renews it automatically. Replace the certificate in either of these cases.

- `macus doctor` tells you to, because the certificate is damaged, was removed or exchanged in Incus, or ends within 90 days
- somebody else may have read its key, for example in a copy of your data disk

```bash
macus exos incus-certificate replace
macus exos incus-certificate replace --confirm
```

| Option | What it does |
| --- | --- |
| `--confirm` | Replace the certificate. Without it, you see why a new one is needed, and nothing is changed |

The new certificate covers the same projects, and Incus stops accepting the old one. If exOS is creating an instance at that moment, the result can stay unknown. Look in Incus before you create it again.

If Macus cannot verify the running system's data disk, it refuses the request. Check `macus doctor` and make sure the data disk belongs to this installation. If the server lost its records, review [earlier certificates in Incus](server.md#the-certificate-of-exos-for-incus) too.

The command waits up to a minute. If Linux is stopped, the new certificate is made after its next start. Until then, `macus doctor` says that it is outstanding, and repeating the command changes nothing. With `--json`, `replaced` says whether exOS uses the new certificate and Incus does not have the old one any more, and `runtime_off` whether Linux is stopped.

### macus mcp client

Gives [agents](mcp.md#with-the-bridge) access to Macus. The server must be running.

```sh
macus mcp client add claude
macus mcp client add codex --allow-changes --expires-in 30d
macus mcp client list
macus mcp client remove claude
```

`add` makes a token, puts it in `clients/NAME.token` in the state directory and prints the command that connects the agent. A name has up to 63 lowercase letters, digits, `_` and `-`. It starts with a letter or digit.

| Option for `add` | What it does |
| --- | --- |
| `--allow-changes` | Lets the agent create, change and stop instances and run commands in them. Without it, the agent can only look |
| `--expires-in TIME` | When the token stops working, such as `90m`, `12h` or `30d`. The default is 90 days |

If you add a name again, the new token replaces the old one and has only the access you name this time. If Macus can't revoke the old token, the command fails and says so. Add the client again to finish.

`list` shows each agent's access, scopes and expiry. `remove` revokes the token and deletes its file. No command shows a token, also not with `--json`. With `--json`, `add` also gives the bridge's command as a list of arguments in `bridge`, and `list` says in `workload_route` how agents reach your instances: `direct`, `exos`, or `null` if the server is from an earlier version and doesn't say.

On the exOS route, `add` and `list` say when Macus cannot use its [reader key](server.md#the-exos-host-id-and-the-reader-key). This route is still under test. Installed agents use the direct route.

If the route changes during the check, Macus tries once more. If it changes again and agents now use exOS, run `macus mcp client list` again. Keep the token. In the JSON, `route_changed` is then `true` and `exos_answers` is `false` because Macus has no answer for the current route. exOS may have answered both earlier checks.

Even when `exos_answers` is `true`, Macus can block instance requests locally. With `--json`, check `access_blocked` for the reason.

- `reader_key_missing` means the reader key is missing or damaged. Restore the original file if possible. If you [replace the lost key](#macus-exos-reader-key-replace), anything sealed to it stays unreadable.
- `access_unavailable` means Macus could not check local access for another reason. Check `macus doctor` and try again. This message alone is no reason to replace a key.

In either case, a `look` or `create` that would otherwise be `working` is `blocked` in `project_access`. The projects, token scopes and your agreement to changes (`allow_changes`) stay in place. An expired token still shows the local warning. Its `project_access` stays empty and `allow_changes` stays false.

### macus mcp

Connects an agent that starts its MCP servers as commands. The agent runs this command, not you. See [Connect an agent over MCP](mcp.md#with-the-bridge).

```sh
macus mcp --token-file "$HOME/agent.token"
```

| Option | What it does |
| --- | --- |
| `--token-file PATH` | The file with the agent's token. Required, with its full path. Only you may be able to read it. If the file can't be used, the command keeps running and tells the agent what is wrong |

It ends with exit code 0 when the agent closes its input.

## Manage the server

These commands change only the server's own settings. They never start or restart anything, and they never print a token. The state directory must already exist.

[The server page](server.md) explains certificates, tokens and access from other computers.

### macus server config

```sh
macus server config show
macus server config set --port 9443
macus server config reset
```

`show` prints the settings. `reset` goes back to the defaults: only this Mac, at `https://127.0.0.1:8443`. `set` changes what you name and keeps the rest:

| Option | What it does |
| --- | --- |
| `--bind-address IP` | The address to listen on. It can't be `0.0.0.0` or `::` |
| `--port PORT` | The port, from 1 to 65535. The default is 8443 |
| `--advertised-url URL` | The `https://` address other computers use. Needed when you listen on anything but this Mac |
| `--certificate-file PATH` | Your certificate. Use it together with `--key-file` |
| `--key-file PATH` | The certificate's private key |
| `--transport MODE` | `teals`, the default, or `ssl`. `ssl` serves Incus but not Docker. Use it only for a [key that `teals` refuses](server.md#tls-implementation) |

Changes apply the next time the server starts. See [LAN or remote HTTPS](server.md#lan-or-remote-https) for the rules and an example.

### macus server token

Manages tokens for [agents](mcp.md) and the [runtime API](api.md). The server must be running.

```sh
macus server token issue --principal laptop --scope incus.read \
  --expires-in 30d --output "$HOME/laptop.token"
macus server token list
macus server token revoke ID
```

| Option for `issue` | What it does |
| --- | --- |
| `--principal NAME` | Who the token is for. Required |
| `--scope SCOPE` | What the token allows. Required. Repeat it for more. See [the list of scopes](mcp.md#scopes-decide-what-an-agent-sees) |
| `--output PATH` | A new file for the token. Required. Only you can read it |
| `--expires-in TIME` | When the token stops working, such as `90m`, `12h` or `30d`. From 1 minute to 3650 days. Without it, the token never expires |

`list` shows the tokens, but not their secrets. A revoked token stops working at the next request.

Macus keeps a token named `macus-local-cli` for its own commands. If you revoke it, the next `macus start` makes a new one.

### macus server trust token

Lets `incus` on another computer use Macus. First [set up an address](server.md#lan-or-remote-https) that computer can reach. The server must be running.

```sh
macus server trust token issue --name laptop --address macus.example.net:8443 \
  --server-certificate /Users/me/certs/macus.example.net.pem \
  --output "$HOME/laptop.trust-token"
macus server trust token list
macus server trust token revoke ID
```

| Option for `issue` | What it does |
| --- | --- |
| `--name NAME` | A name for the other computer. Required |
| `--address HOST:PORT` | Where that computer reaches Macus. Required without `--client-fingerprint`. Repeat it for up to 8 addresses |
| `--server-certificate PATH` | The server's certificate. Required without `--client-fingerprint` |
| `--client-fingerprint SHA256` | The SHA-256 fingerprint of the only client certificate that may use the token, as 64 lowercase hex characters. See [below](#for-one-client-certificate) |
| `--output PATH` | A new file for the token. Required. Only you can read it |
| `--expires-in TIME` | From 1 minute to 30 days. The default is 1 hour |

Move the file to the other computer and use it there:

```sh
incus remote add macus "$(cat laptop.trust-token)"
```

The token works once. **It gives that computer full access to Incus on Macus.** Revoking a used token doesn't remove that access. Remove the computer's certificate on your Mac instead:

```sh
incus config trust list macus:
incus config trust remove macus:FINGERPRINT
```

#### For one client certificate

If you know the client's certificate, you can issue a token that no other certificate can use. Macus fills in its current address and server certificate, so don't pass `--address` or `--server-certificate`:

```sh
macus server trust token issue --name my-client --client-fingerprint SHA256 \
  --expires-in 5m --output "$HOME/my-client.trust-token"
```

### macus server logs

Shows the most recent requests from Incus and Docker clients, newest last. It works while the server is stopped.

```sh
macus server logs --lines 200
```

| Option | What it does |
| --- | --- |
| `--lines N` | How many to show, from 1 to 100000. The default is 50 |
| `--follow` | Keep showing new ones until you press Ctrl-C |
| `--json` | Print the stored records, one JSON object per line |

Each line shows the time, who asked, the status, the request, the outcome when it isn't `ok`, how long it took, and the bytes in and out. If there is no log yet, the command prints nothing.

### Gateway access log

The records are in `STATE/logs/gateway-access.log`. The server writes one line when each request ends, so a long connection appears when it closes. Requests from agents (`/mcp`) and to the runtime API (`/runtime`) are not in this log.

```json
{"v":1,"id":"9c1f6a02b47de853-4127","time":"2026-11-23T10:15:02.412Z","protocol":"http","method":"GET","path":"/1.0/instances/web","project":"default","target":null,"all_projects":false,"operation":null,"peer":"192.168.1.20:51422","certificate":"3f9a…","admitted_as":"caller","status":200,"outcome":"ok","reason":null,"duration_ms":12,"request_bytes":0,"response_bytes":1834}
```

| Field | Meaning |
| --- | --- |
| `v` | The version of this format. New fields can appear without a new version |
| `id` | A unique ID for this request |
| `time` | When the request ended, in UTC |
| `peer` | The caller's address and port |
| `certificate` | The fingerprint of the caller's certificate, or `null` |
| `admitted_as` | How the caller was let in: `caller`, `anonymous`, `operation_peer`, `image_peer`, or `null` when it was refused |
| `project` | The Incus project, or `null` when the caller named none |
| `outcome` | `ok`, `not_sent`, `uncertain` or `sent`. `ok` means the request completed, even if Incus answered with an error |
| `reason` | Why it didn't complete, such as `unauthorized`, `capacity`, `revoked`, `idle`, `lifetime` or `caller_closed` |
| `duration_ms`, `request_bytes`, `response_bytes` | How long it took, and the bytes each way |
| `dropped_before` | How many records are missing before this one. Only there when some are |

The log never contains tokens, headers, query strings, content or keys. It uses at most about 60 MiB, and only you can read it.

It isn't an audit trail. A record can be missing after a crash or when the server is very busy. See [how the log is written](cli-internals.md#access-log).

## Background services

### Service pair

Macus runs two background services for you. Together they are one Macus.

| Service | Label | What it does |
| --- | --- | --- |
| Runtime service | `com.upmaru.macus` | Runs Linux |
| Server | `com.upmaru.macus.server` | Answers `macus`, `incus`, Docker and agents |

macOS starts them again when you log in. They don't start Linux until you run `macus start`. With another state directory, the labels get a suffix, and the services don't start when you log in.

`macus start` refuses to replace a service that belongs to another installation or another version. The error tells you what to do. Your data is kept. The services' own logs are in `STATE/logs`.

### macus services inspect

Shows which Macus installation the background services belong to. It changes nothing.

```sh
macus services inspect --json
```

The result has `state_directory`, `installation` and, when there is one, `executable`.

| `installation` | Meaning |
| --- | --- |
| `none` | No services are set up |
| `current` | They belong to the `macus` you just ran |
| `homebrew` | They belong to another version from Homebrew |
| `other` | They belong to another copy |
| `missing_bundle` | They belong to a Macus app that was moved or deleted |

If Macus can't tell, you get an error and no result.

### macus services remove

Stops Linux, stops both services and removes them. Run it before you update, move or uninstall Macus. Use the same `--state-dir` as for `macus start`.

```sh
macus services remove
```

It keeps your containers, settings, tokens and certificates. Run `macus start` to use them again, also from a new installation.

| Option | What it does |
| --- | --- |
| `--stale` | Remove the services of a Macus app that you moved, renamed or deleted. Run it from the new copy |

If the services belong to another installation, the error names it. Run the command from there. If Linux can't stop cleanly, nothing is removed. If there are no services, the command succeeds and changes nothing. With `--json`, the result has `removed` and `state_directory`.

## More

- [How the macus command works](cli-internals.md), for people who work on Macus
- [Setup plan and progress for programs](setup-progress.md), for people who write a program that runs `macus start`
- [Install Macus](../README.md#install-macus)
- [Stopping, upgrading and removing a Homebrew package](../Packaging/homebrew/README.md#upgrade-rollback-and-removal)
