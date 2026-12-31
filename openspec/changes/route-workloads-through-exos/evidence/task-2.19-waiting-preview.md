# Opening a waiting preview in the server

[Task 2.19](../tasks.md) remains open. The [preview helper](../../../../server/lib/macus/exos/preview.ex) has no caller in the product. It makes no request, signs nothing and records no decision.

## What must come from exOS

The owner’s control handler must supply a fresh, unambiguous pending item and the reply for its sequence from the same installation. Neither may come from the owner’s request body. The handler must check that the request still waits before offering an approval.

- The [pending item](https://github.com/upmaru/exos/blob/b6232326488481fff7797cbc230d5f2ab9eda9fb/lib/exos/executions/events.ex#L191-L215) names the execution, approval, step, operation, version, expiry and plan digest. For a governed write the [approval ID is the execution ID](https://github.com/upmaru/exos/blob/b6232326488481fff7797cbc230d5f2ab9eda9fb/lib/exos/dispatcher.ex#L98-L105). The server submits a single step named `1`.
- The [content reply](https://github.com/upmaru/exos/blob/b6232326488481fff7797cbc230d5f2ab9eda9fb/lib/exos/journal/reader.ex#L58-L76) carries the sequence, content reference, envelope and digest. Macus checks those fields and uses the installed host ID from its own store. It opens only with the named current or retired key.
- The [sealed document](https://github.com/upmaru/exos/blob/b6232326488481fff7797cbc230d5f2ab9eda9fb/lib/exos/capability/approvals.ex#L442-L480) names the gateway, target, principal, operation, version, approval and expiry. Macus checks the fixed gateway and target of this installation and matches the execution through the approval ID. It keeps omitted names and any comparison beside the preview. Only exOS can compute the plan digest. The helper carries it forward from the same waiting item.

## Offline checks

The [fixtures](../../../../server/test/macus/exos/preview_test.exs) use disposable stores and keys. They seal sample data with the journal context and test a pending create with and without a comparison. They cover a different host, sequence, content ID or key, expired and ended items, missing and ambiguous fields, removed content, an absent key file, a rotated key, a changed disk and refusal of public or bearer requests. The same sealed preview fails until the host is installed and its key is confirmed. Tests cover the content and reply size limits and reject floating-point and out-of-range numbers in the sealed comparison. [exOS usage amounts](https://github.com/upmaru/exos/blob/b6232326488481fff7797cbc230d5f2ab9eda9fb/lib/exos/providers/usage.ex#L121-L126) are integers.

An in-process request to the existing `GET /control/exos` status route confirms the router keeps the `control` path prefix and attaches the store. The test calls the helper separately.

The sample preview marker is absent from the database files, captured logs, inspected result, error, exit reason and OTP crash report. The test intercepts the two fixture processes’ raw `proc_lib` crash reports before log formatting. A harmless marker in the process dictionary appears in the control report and disappears after `Preview.open/3`. This checks dictionary protection only. Never put preview text in a log or an exception message.

The server’s 40 preview, seal and reader key tests passed locally on Apple Silicon macOS. The 15 preview tests also passed four consecutive runs. No appliance, control listener or live exOS was used.

## Still to verify

Owner-only fetching and signing, a no-store control response, the access log and a crash of the actual handler still need integration checks. The CLI must escape control characters and name omitted values. Test approval against the plan the owner saw and denial against the waiting item even when the preview cannot open. No agent, public route or bearer credential may fetch or open a preview.
