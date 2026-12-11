# Proposal

## Why

An owner who asks “Where is my staging container?” or “Let the build agent create containers only in staging” currently has to translate that request into a view or a grant document. An assistant in the optional Mac app can find the resource or prepare the edit while the owner sees exactly which resource or permissions it concerns.

## What Changes

- Add chat to MacusApp using Apple’s on-device system model for finding app destinations, help and authorized live resources, and for proposing bounded edits to owner grants. Directly managed containers and delegated agents are both discoverable.
- Resolve model suggestions against the current selection and gateway data. Return a link, ask a clarifying question, or explain what is unavailable. Keep ordinary navigation available when on-device generation is unavailable.
- Preview the intended policy edit locally. On an explicit owner request to submit, use a separately revocable assistant principal through the public gateway. ExOS validates the full replacement document, computes its diff and marks widening. The owner decides on the existing policy review surface.
- Evaluate a fine-tuned model with 50–100 million total parameters on both tasks. Compare with Apple, SmolLM2-135M-Instruct and FunctionGemma 270M. Publish separate suitability decisions for finding and drafting before considering a bundled model.

## Capabilities

### New Capabilities

- `in-app-assistant` covers grounded navigation, typed policy drafting and qualification of local model alternatives.

### Modified Capabilities

None in main specs. This change builds on the native app and the proposed policy-drafts contracts.

## Impact

The UI lives in MacusApp. MacusAppCore owns typed intents, resolution and the gateway client. Model assets, evaluation tooling and Apple frameworks stay out of the headless installation. Finding can ship independently of policy drafts. Persisting a draft requires the policy-drafts dependency and a narrow amendment to the app’s current write boundary. That amendment permits only owner-requested submission as the assistant through the public gateway. This proposal requests no authority to apply policy from chat.

The related designs are [Macus policy drafts](https://github.com/upmaru/macus/tree/9fcf142/openspec/changes/add-policy-drafts) and [ExOS policy drafts](https://github.com/upmaru/exos/tree/1b7ee61/openspec/changes/add-policy-drafts).
