# Tasks

The owner approved the desktop plan by merging upmaru/opsmaru-desktop#78 on 26 December 2026. The desktop starts to build only after sections 1 and 2 are merged.

## 1. Rules

- [x] 1.1 Apply the texts of the design to `AGENTS.md` and to the other changes it lists. Verify that start, stop and restart keep all their limits, that no task of `add-first-run-onboarding` is ticked or cleared, and that strict OpenSpec validation passes.
- [x] 1.2 Search the guides and the open changes for other sentences that say what the app may change. Verify that each is true before and after the desktop builds the form.
  - One more needed a change: the design of `add-model-providers`.

## 2. Server checks, fixtures only

- [x] 2.1 Verify through the gateway that a certificate with the `incus` scope may send `POST /1.0/instances` with a named image server, that the request reaches Incus once and unchanged, and that a `docker` certificate, a bearer token and a client with neither are refused.
  - `app_instance_creation_test.exs` is new and covers all of this. Before it, `gateway_test.exs` sent a creation with other content through the gateway and compared the bytes, and `identity_trust_test.exs` refused reads without a trusted certificate.
- [x] 2.2 Verify that the gateway offers `instance_create_start` to the app when Incus reports it.
  - `gateway_test.exs` already pins it in the configuration and in the answer to a client without a certificate. The new file adds the answer to a trusted one, which is what the app reads.
- [x] 2.3 Verify over `/mcp` that an agent with changes allowed is refused a named image server before Incus is asked, also after a creation by the app, and that it can use an image that Macus holds.
  - `incus_host_test.exs` and `shared_client_test.exs` already refuse a remote that is not approved, and a server in the input, below `/mcp`. The new file does it over `/mcp`, with the scopes of `macus mcp client add --allow-changes` and the default configuration.
- [x] 2.4 Break each guarded behavior once, see the test fail, and restore it.
  - Done in copies of the server: creation refused to the app, a `docker` certificate accepted, a client without a certificate accepted, another image server in the body, the extension not offered, an image server approved by default, and one approved by a creation. The access breaks were noticed only once both `authorize/2` and `valid?/3` were broken, because the gateway checks the certificate in both.

## 3. Documentation

- [x] 3.1 Say in `docs/server.md` what the access log shows for a creation, and that the approved image servers do not apply to native clients.
- [ ] 3.2 Add the creation and its limits to the application guide planned in `add-native-app` section 8, once the pinned desktop has the form.

## 4. Packaged application, without a real runtime

- [ ] 4.1 When Macus pins a desktop revision with the form, assemble the development bundle and record that it starts with an empty state directory, offers no creation and leaves that directory unchanged.

## 5. Isolated Macus, only with the owner's explicit OK

- [ ] 5.1 On an isolated state directory, do section 6 of the desktop tasks with the pinned pair. It downloads images. Compare the access log rows with the design. Record hardware, OS, revisions and results in the acceptance record, apart from sections 2 and 4.

## 6. Archive

- [ ] 6.1 Archive after `add-native-app` and `allow-app-instance-actions`, and check that the archived requirement holds every exception that other changes added.
