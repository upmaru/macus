# Tasks

Start after upmaru/exos#13 `add-policy-drafts` provides drafts in ExOS, after `add-server-store` provides the control socket, and after the later version of `add-first-run-onboarding` (its decision 11) provides the `delegation` profile. Tasks 2.2 and 3.1 also wait for the owner's answer to choice 1 of [`allow-app-agent-requests`](../allow-app-agent-requests/tasks.md) (its task 1.3) and, if it is as recommended, for its tasks 2.4 and 2.5. Unit, protocol and app tests do not establish guest behavior; hardware acceptance uses isolated state directories.

## 1. Rules

- [ ] 1.1 Add deciding policy drafts to the app's bundled-`macus` actions in `AGENTS.md`. Verification: strict OpenSpec validation passes.

## 2. Server and CLI

- [ ] 2.1 Index the ExOS policy operations for `/mcp` and add `policy.read` and `policy.propose` to the `delegation` profile. Verification: protocol tests for search visibility by scope.
- [ ] 2.2 Add `macus policy show` and `macus policy drafts list|show|apply|reject` over the server's control socket with owner assertions and digest binding. Applying a widening draft needs the owner's confirmation, if choice 1 is as recommended. Verification: tests against an ExOS fixture for apply, a widening draft that is confirmed, canceled and revised while macOS asks, one that only takes away and a rejection, which ask nothing, reject with a note, a changed digest, stale rejection even with an unchanged digest and `draft_stale`, and a test that no gateway route reaches the decision.
- [ ] 2.3 Serve the `policy` live topic. Verification: protocol tests for authorization and a pushed revision.

## 3. App and skill

- [ ] 3.1 Add the draft view, Apply and Reject to the Policy page, replacing its edit buttons. The app has a question of its own with LocalAuthentication only if the owner chooses that for choice 1. Verification: app tests for widening marks before explanations, a refused draft, a cancelled question, exactly one question for a widening draft, and the reviewed revision and digest passed to `macus` for both decisions.
- [ ] 3.2 Add the policy section to the delegation skill. Verification: the skill test that every operation it names is exposed by `search`.

## 4. Acceptance

- [ ] 4.1 On isolated appliance state, ask Claude Code to allow containers in a new project but never privileged ones, watch the draft appear and update in the app, apply it with Touch ID, and run ExOS acceptance 2.1's create and privileged create. Verification: hardware acceptance record.
