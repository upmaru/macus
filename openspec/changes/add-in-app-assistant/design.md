# Design

## Context

The optional app package already has a Swift 6 core, a selected runtime state, pinned gateway discovery and live-channel fixtures. App deployment targets differ across active branches. Availability checks belong in the app. The headless package must continue to build and operate independently. The pending policy-drafts proposals define one open draft per proposing principal, a base revision, a complete replacement owner-grant document and an owner-only decision path.

## Goals / Non-Goals

Help an owner find a destination or express a bounded policy change using ordinary language. Preserve enough provenance that they can check the result in the app. Work with directly orchestrated containers even when the appliance has no model provider or instance agent gateway. General shell or MCP execution, autonomous operations and training on customer conversations are outside this change.

## Decisions

### 1. Start with the Apple system model

Use the on-device Foundation Models session with guided generation into a small intent vocabulary. The first actions are find, prepare grant edit, clarify, and unsupported. Swift dispatches those actions and renders results from validated data. A model can emit a well-formed but wrong intent, so schema conformance alone never authorizes an operation. Keep the inference interface in the optional app package and inject a fixture model for tests.

Check framework and system-model availability at use time. Offer ordinary navigation, help search and the policy review page when unavailable. Generation stays local, including when the gateway is remote. Only resolved gateway queries and owner-submitted drafts travel to the selected gateway. Hold chat in memory and discard it on session close, account revocation or target change. Do not put prompts, policy documents or resource names in diagnostics. [Apple Foundation Models](https://developer.apple.com/documentation/FoundationModels/) · [System model availability](https://developer.apple.com/documentation/foundationmodels/generating-content-and-performing-tasks-with-foundation-models)

### 2. Resolve names and authority in code

Build a destination index from views that actually ship and a help index from bundled documentation. Scope live candidates to the current target and the data visible through the public gateway. Give the model bounded candidate labels and opaque identifiers. Swift resolves the selected ID, verifies it still belongs to the current session and constructs the navigation target. Treat resource labels and retrieved text as data. An ambiguous query returns selectable matches. An offline query can still link to local help, but cannot assert live state.

### 3. Compile a narrow edit from the active policy

Start with adding or removing an allowed operation for a resolved principal in a specific target and project. Expressions outside this vocabulary produce a clarification or an unsupported response. For example, “allow create only in staging” must account for existing grants elsewhere. If exclusivity would require other removals, show the conflict and ask which changes the owner intends. Do not satisfy “only” by silently appending an allowance.

Fetch the complete active owner-grant document and its base revision with `policy.get`. Apply the resolved edit to a lossless representation, preserve unrelated and unknown fields, and compare the resulting semantic diff to the requested edit. Incomplete reads or unrecognized semantics affecting the edit prevent submission. The model never supplies a whole replacement document. ExOS validates against its baseline and computes the authoritative diff, widening marks and refusal reasons.

Give each enrolled assistant identity its own revocable gateway credential. The owner provisions a narrowly scoped token through the gateway’s existing owner administration and explicitly imports it into the app’s Keychain for this target. Bind it to the pinned gateway and principal. Use `policy.read` and `policy.propose` only for the supported policy calls. The model has no bearer token, raw execute tool or private socket. Keep owner review on the Policy page defined by the policy-drafts proposal.

Preview locally first. A native Submit Draft action sends the reviewed edit against its base revision. Indicate when submission would revise this principal’s existing open draft. If revision or target changes, invalidate the preview and show a fresh diff. On a lost reply, reconcile via the caller’s draft/status before any retry. Show pending or unknown when reconciliation is inconclusive. Chat cannot apply or reject a policy.

### 4. Test the size hypothesis on the shipped tasks

Use Apple’s untuned on-device model as the product baseline. Fine-tune the pretrained Pythia-70M checkpoint as the primary experiment. Record full inference parameter count, including embeddings, independently of adapter size and quantization. Include SmolLM2-135M-Instruct as a near-size control and FunctionGemma 270M as a specialist tool-selection control. Give trainable candidates the same training examples, validation budget and typed task contract. Allow model-specific prompt formatting. Record base and tuned scores to reveal what adaptation bought. [Pythia-70M](https://huggingface.co/EleutherAI/pythia-70m-deduped) · [SmolLM2-135M-Instruct](https://huggingface.co/HuggingFaceTB/SmolLM2-135M-Instruct) · [FunctionGemma](https://ai.google.dev/gemma/docs/functiongemma)

- Build synthetic, human-reviewed fixtures from actual navigation and policy contracts. Pair each utterance and visible state with an exact destination, expected semantic diff, clarifying choice or refusal. Include follow-ups, near-identical resource names, revoked scopes, missing evidence, stale revisions, “also/only/except” pairs and unrelated grants. Hold out entire scenario families and resource names. Keep paraphrases of a seed together. Freeze the blind set and thresholds before tuning.
- Fine-tune the action and arguments via supervised examples. Pick hyperparameters on validation data. Evaluate the exact local export and quantization intended for deployment as well as the pre-quantized checkpoint. Route every candidate through the same resolver, compiler, gateway fixtures and UI outcomes. Record invalid model actions separately from actions the validator blocked.
- Proposed initial gates: at least 95% exact destination on answerable find cases, 95% exact semantic diff on supported policy cases, and 95% correct clarification or refusal on ambiguous or unsupported cases for each task. Require zero final unauthorized disclosures, unintended widenings, unrelated grant changes or writes without owner submission. Always report numerator, denominator and uncertainty for each task and failure class. Include at least 100 independent held-out cases per primary task plus targeted negative cases. A zero count is evidence from this sample only.
- On the lowest-memory supported Apple Silicon test Mac, measure cold load, warm p50/p95 time to usable result, peak additional memory and bytes distributed, with the appliance both idle and running a repeatable representative workload. Record hardware, OS/system-model version, inference backend, model and dataset revisions, training settings, seed and repetitions. Compare paired results against Apple, including cases solved by only one model.
- Return one verdict per task per candidate: qualifies, fails, or insufficient evidence. A 70M success on finding permits a finding-only recommendation. Failure to load on the target Mac is a deployment failure even if desktop training metrics pass. Adopting or distributing weights requires a subsequent decision covering measured performance, licensing and package impact. Apple remains the first implementation.

## Risks / Trade-offs

The system model can change with OS updates. Replay the frozen suite per supported system-model version. Large policies may exceed the model context. Keep the full document in the deterministic editor and retrieve only relevant policy evidence for the model. If the complete policy cannot be read or preserved, keep the request in preview and report the limitation.

## Migration Plan

Introduce read-only finding first. Enable draft submission only after the gateway and ExOS expose the policy-drafts contracts and the narrow app boundary amendment is accepted. Removing the optional UI or revoking its credential leaves active policy, headless services and previously submitted ExOS drafts intact.
