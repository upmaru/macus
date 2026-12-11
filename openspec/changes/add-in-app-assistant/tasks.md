# Tasks

## 1. Apple-backed finding

- [ ] 1.1 Add typed assistant intents, session cancellation and a fixture backend in MacusAppCore. Verify strict Swift 6 builds and tests for unknown IDs, ambiguity and target changes with an outstanding request.
- [ ] 1.2 Add the Apple on-device backend in the optional app package. Verify availability, model-not-ready, unsupported OS, refusal and cancellation with injected states. Verify the headless dependency graph contains no assistant runtime.
- [ ] 1.3 Index shipped destinations and bundled help. Resolve live resource candidates against authorized gateway state. Test offline help, duplicate names in two projects, deleted resources, instruction-like labels and a plain container with no instance agent gateway.
- [ ] 1.4 Add chat, follow-up choices and navigable results to MacusApp. Document fallback navigation. Verify clear-session behavior and that prompts, resource names and policy contents stay out of diagnostics.

## 2. Policy drafts

- [ ] 2.1 Reconcile the app’s write boundary with the accepted policy-drafts dependency before enabling submission. Document owner provisioning, import and revocation of a target-bound assistant credential. Test pin mismatch, missing capabilities and revoked grants.
- [ ] 2.2 Implement the bounded grant edit and lossless draft compiler against policy fixtures shared with the gateway contract. Verify the complete document and exact semantic diff for additions, removals, ambiguous restrictions, unknown fields and incomplete reads.
- [ ] 2.3 Add local preview, explicit submission, open-draft replacement notice and the handoff to Policy review. Test stale bases, refusal, widening, duplicate clicks and lost-reply reconciliation. Verify chat cannot apply or reject drafts or issue general MCP execution.

## 3. Comparative evaluation

- [ ] 3.1 Build a versioned, human-reviewed fixture corpus and scoring harness. Freeze the held-out cases, split by scenario family, labels and design thresholds before tuning. Verify that a wrong destination, an unrelated permission change and an unnecessary abstention each fail their relevant score.
- [ ] 3.2 Record Apple’s system-model baseline and pretrained controls. Fine-tune Pythia-70M on the training split and compare tuned SmolLM2-135M-Instruct and FunctionGemma 270M under the same task contract. Record model revisions, parameter counts, training recipe and validation selections. Verify a rerun can reproduce the evaluated exports.
- [ ] 3.3 Score the deployment-quantized and pre-quantized candidates on the frozen suite. Report counts, uncertainty and example failures per task, including model errors blocked by Macus. Verify that success on finding cannot mask a failed policy gate.

## 4. Integration and hardware evidence

- [ ] 4.1 Run the app suite, `Integration/scripts/check.sh` and strict OpenSpec validation. Record portable results separately from on-device behavior.
- [ ] 4.2 With explicit opt-in and isolated runtime state, find a plain container using Apple’s model and submit a scoped staging draft using a test principal. Inspect the ExOS diff and verify the active revision is untouched. Record model-unavailable behavior and recovery after a target change.
- [ ] 4.3 On the lowest-memory supported test Mac, run matched idle and appliance-load trials for all available arms and record the design’s latency, memory and size measurements. Publish a per-model, per-task decision with reproducible run metadata. Mark missing hardware evidence explicitly and keep alternate model rollout a separate decision.
