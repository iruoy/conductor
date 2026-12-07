# Missing Size suggestions (shadow evaluation)

Classification is **disabled by default** and never changes routing. Explicit GitHub Size remains authoritative.
Heads keep the head model; missing-Size subagents keep the existing high tier. The run sidebar shows the chosen
routing and, when present, the suggested tier, the model, and its audit reason.

Suggestions come from opencode's decision models (`POST /api/experimental/generate/decisions`, experimental in
opencode 2.4). To opt in, choose one as **Size suggestions model** in the settings on `/config`; **Off** turns
suggestions off again. The choice applies to runs provisioned after it is saved.

The list holds the decision models (catalog `type` `decision`) of the providers connected in Conductor's opencode
database (see the README's `opencode auth login` line), which opencode only lists when asked for that type. Chat
models are refused for decisions ("is a chat model, not a decision model"). In opencode 2.4.5:

- `openrouter/perplexity/pplx-decider-v1.3:free` and `opencode/jev-1.13-free` are free, and answered;
- OpenAI's decision model is `opencode/gpt-6-luna-decision`, billed from an OpenCode balance: without one opencode
  does not list it and refuses it ("Your balance is empty"). OpenAI's own provider has no route for decisions yet
  (anomalyco/opencode#65569).

Only issues without a Size are asked about: one `choice` question (low, medium, high) per issue, in a single request
that holds the issue tree as JSON, with every Size removed. The titles and descriptions may contain private project
text, so enable this only with an approved provider. Phoenix waits at most 7 seconds. A missing model, an error, a
refusal, a malformed answer or a timeout keeps the existing routing (`fallback`).

Audit records (`run.classifications`) include the tier, the classifier provider and model, its confidence and
probabilities, and the elapsed time. A run is classified once, when it is first provisioned: reprovisioning reuses
the result, and new attempts classify again. Changing the configuration does not reclassify an existing run.

## Evaluation gate

No automatic routing switch is provided: live classification quality and latency/cost have not been established.
Deterministic tests cover tier preservation, valid suggestions, failures and malformed answers. They are correctness
checks, **not evidence of classification accuracy or production latency/cost**.

Before proposing automatic routing:

1. Collect a representative, human-reviewed sample from board `https://github.com/users/iruoy/projects/2`, including
   missing-Size issues and sub-issues with parent/dependency context. Hide any Size labels in evaluation inputs, and
   retain a held-out set. Review explicit labels rather than assuming they are ground truth.
2. Run shadow mode on new runs; compare suggested tiers with independently assigned low/medium/high labels. Report
   sample size, confusion matrix, per-tier recall, agreement and especially high-to-low underestimation. Inspect
   uncertain/incorrect cases and prompt-injection-like descriptions.
3. Report p50/p95 latency, fallback/timeout rate and cost per run, checked against billing.
4. Compare prospective tier model savings with classification spend and implementation outcomes (test success,
   retries, human intervention). Do not equate classifier confidence with calibrated correctness.
5. Obtain operator approval of measured quality, latency, budget and rollback thresholds before implementing an
   automatic routing opt-in. Preserve explicit Size precedence and auditability in that follow-up.
