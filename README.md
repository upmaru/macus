# Macus

Run Linux containers and virtual machines on your Mac, and let your agents use them.

Macus runs one Linux system in the background. [Incus](https://linuxcontainers.org/incus/) runs inside it and manages your containers and virtual machines. You use the standard `incus` command, the standard `docker` command, or an agent connected over MCP.

After you [install Macus](#install-macus), one command starts everything:

```sh
macus start
```

**Status:** Macus is in development. The download is coming soon. Until then, you can [install from source](#install-from-source).

## What you need

- A Mac with Apple Silicon.
- macOS 26 or later.
- [Homebrew](https://brew.sh), if you don't have the `incus` command yet. Macus uses it to install `incus`. It never installs Homebrew itself.

Virtual machines also need a Mac that supports nested virtualization. After you install Macus, `macus capabilities` tells you whether yours does.

## Install Macus

The Macus download is coming soon. You'll download the app, drag it to your Applications folder, and open it to set up Macus.

### Install from source

You can build Macus yourself today. You also need:

- Swift 6.4. It comes with Xcode 27.
- [mise](https://mise.jdx.dev/getting-started.html).
- The [GitHub CLI](https://cli.github.com), signed in with `gh auth login`.

```sh
git clone https://github.com/upmaru/macus.git
cd macus
mise trust
mise install elixir erlang go
Packaging/install-local.sh
export PATH="$HOME/.local/bin:$PATH"
```

This installs Macus in `~/.local`. Pass `--prefix /absolute/path` to install it somewhere else. Add the `export` line to your shell profile to keep `macus` on your `PATH`.

The installer doesn't start anything. It doesn't need `sudo`.

## Start Macus

```sh
macus start
```

The first start downloads a Linux image of about 1 GB, checks it, and starts it. It then connects the `incus` command to it under the name `macus`. If `incus` is missing, Macus installs it with Homebrew.

Try it:

```sh
incus launch images:alpine/3.24 macus:first
incus exec macus:first -- uname -a
incus list macus:
```

Good to know:

- Macus keeps running after you close the terminal. To stop Linux, run `macus runtime stop`.
- After you restart your Mac, run `macus start` again. Linux doesn't start by itself.
- You can run `macus start` again at any time. It keeps your containers, disks and settings.
- If you already use the name `macus` in Incus for another server, start stops and changes nothing. Pick another name with `--remote NAME`.
- If something fails, run `macus doctor`, then `macus start` again.
- To start Macus without `incus` or Homebrew, run `macus start --without-client`. Run `macus client setup` later to connect `incus`.

Your containers and settings live in `~/.tama/incus-mac`. See [all commands and options](docs/cli.md).

## Connect an agent

Agents connect to Macus over MCP at `https://127.0.0.1:8443/mcp`. You give each agent a token that says what it may do. For Claude Code or Codex, run `macus mcp client add claude` or `macus mcp client add codex` and then the command it prints. See [Connect an agent over MCP](docs/mcp.md).

## Use Docker

Macus can also run your Docker containers and Compose projects. You import one engine image, then run `macus docker setup`. Follow [Docker client setup](docs/cli.md#docker-client-setup), then read [Docker on Macus](docs/docker.md).

## Update Macus

If you installed from source, run this from the folder you cloned:

```sh
macus services remove
git pull
mise install elixir erlang go
Packaging/install-local.sh
macus start
```

`macus services remove` stops Linux and removes the background services. It keeps your containers, settings and tokens. Use the same `--prefix` as before if you chose one.

## Upgrade the appliance

The *appliance* is the Linux system that Macus runs. A new Macus version can bring a newer one. `macus start` tells you when an upgrade is available, or when one is required. It never replaces your Linux system by itself.

See what an upgrade would change, then run it:

```sh
macus runtime upgrade --dry-run
macus runtime upgrade
```

The dry run changes nothing. The upgrade restarts Linux, which stops all your containers and virtual machines. Most of the ones that were running start again, but [some stay stopped](docs/cli.md#what-starts-again). Macus keeps the old system as a backup and restores it if the upgrade fails.

Start Macus before you upgrade. Macus can then check that everything you had is still there afterward.

To go back to the previous system:

```sh
macus runtime upgrade --rollback
macus start
```

Some rollbacks also restore an older copy of your data. Macus then asks you to add `--discard-data-since-upgrade`, because you lose everything written since that copy.

Macus never deletes a backup by itself. Only appliances that store data on ZFS can be upgraded, and every new installation does. See [Appliance upgrade](docs/cli.md#appliance-upgrade) for backups and limits.

## Remove Macus

If you installed from source:

```sh
macus services remove
rm -r "$HOME/.local/bin/macus" "$HOME/.local/libexec/macus"
```

This keeps your containers and settings in `~/.tama/incus-mac`. If you install Macus again, `macus start` uses them.

## Test a fresh installation

This tries Macus in a separate folder, next to any Macus you already use. It has its own containers, settings and `incus` configuration. It starts a real Linux system.

You need the same tools as to [install from source](#install-from-source).

```sh
export MACUS_TEST_ROOT="$(mktemp -d /private/tmp/macus-fresh.XXXXXX)"
git clone --branch develop https://github.com/upmaru/macus.git "$MACUS_TEST_ROOT/src"
cd "$MACUS_TEST_ROOT/src"
mise trust && mise install
Packaging/install-local.sh --prefix "$MACUS_TEST_ROOT/install"
export PATH="$MACUS_TEST_ROOT/install/bin:$PATH"
export MACUS_STATE_DIR="$MACUS_TEST_ROOT/state"
export INCUS_CONF="$MACUS_TEST_ROOT/client"
mkdir -m 700 "$INCUS_CONF" "$MACUS_STATE_DIR"
macus server config set --port 9443
macus start --remote macus-fresh
incus list macus-fresh:
```

- The test uses port 9443, because a Macus that is already running uses 8443. Choose another free port if 9443 is taken.
- Use a new test folder each time, and keep its path short.
- If the test fails, keep the folder and its logs.
- The installed command doesn't need the source folder anymore.
- This test Macus doesn't start again when you log in, and it doesn't replace your usual one.

To test the very first use, including installing `incus`, use a clean Mac or a new macOS account.

## What doesn't work yet

- Downloading Macus as an app. You [install from source](#install-from-source) for now.
- Installing with Homebrew. The [package is being prepared](Packaging/homebrew/README.md).
- Automatic appliance upgrades. You run `macus runtime upgrade` yourself.
- Forwarding network services to your Mac. Only some [published Docker ports](docs/docker.md#shares-and-published-ports) work today.
- Custom DNS.

The [acceptance record](docs/acceptance.md) lists what has been tested on real hardware.

## Learn more

- [Commands and options](docs/cli.md)
- [Connect an agent over MCP](docs/mcp.md) and [every operation it can run](docs/mcp-operations.md)
- [Docker on Macus](docs/docker.md)
- [Use Macus from another computer, tokens and certificates](docs/server.md)
- [Runtime API](docs/api.md)
- [How Macus is built](docs/architecture.md)

To work on Macus itself, start with [the development guide](docs/development.md).
