# Tasks

The owner approved this plan by merging upmaru/macus#125 on 25 December 2026. The desktop starts to build only after section 1 is merged.

## 1. Rules

- [x] 1.1 Apply the exact wording of the design to `AGENTS.md` and to the proposal, design and task 5.2 of `add-native-app`. Verify that nothing else in those files changes, that no text there still places the Docker engine in `macus-containers`, and that strict OpenSpec validation passes.
- [x] 1.2 Add a note to `add-app-distribution` task 1.2 that its modified "Read-only boundary" must keep the three actions. Do the same for any other open change that modifies this requirement by then.
- [x] 1.3 Add to `route-workloads-through-exos` stage 3: a start, stop and restart from the app after the move, the same with exOS stopped and no second request, and the use of `/1.0` for these actions beside decision 10. Add to stage 2 that the desktop must be told if the Docker project names change.

## 2. Server checks, fixtures only

- [x] 2.1 Verify with the existing gateway tests, adding one only if it is missing, that `PUT /1.0/instances/NAME/state` with an `incus` certificate is forwarded once, that a `docker` certificate is refused, and that the access record has the method, path, project, status and fingerprint and no body.
  - No existing test sent a state change, so `access_log_gateway_test.exs` has a new one that covers all of this with fixtures.
- [x] 2.2 Verify that the `/live` topics still refuse every client event.
  - The existing tests of the runtime, instances, instance and access channels each cover this. None was added.

## 3. Documentation

- [ ] 3.1 Say in `docs/server.md` what the access log shows for these actions and that it cannot tell them apart. Add the three actions and their limits to the application guide planned in `add-native-app` section 8.
  - `docs/server.md` is done. The guide (`docs/app.md`, `add-native-app` task 8.2) does not exist yet, so this task stays open until the three actions and their limits are in it.

## 4. Packaged application, without a real runtime

- [ ] 4.1 When Macus pins a desktop revision with these actions, assemble the development bundle and record that it starts with an empty state directory, offers no action and leaves that directory unchanged.

## 5. Isolated Macus, only with the owner's explicit OK

- [ ] 5.1 On an isolated state directory with test instances, do section 6 of the desktop tasks with the pinned pair. Compare the access log rows with the design. Record hardware, OS, revisions and results in the acceptance record, apart from sections 2 and 4.

## 6. Archive

- [ ] 6.1 Archive after `add-native-app`, and check that the archived requirement holds every exception that other changes added.
