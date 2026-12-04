# Changelog

Every release ships to npm as `claude-usage-statusline` and updates in place with
`npx claude-usage-statusline@latest --update`.

## v1.0.5 — 2026-12-05

Local models, honest spend numbers, and a setup that asks how you use Claude Code.

**Spend is counted once per response.** Claude Code writes one transcript line per
content block (thinking, text, each tool call), and every line repeats the full usage
of the response. Earlier versions counted lines, which inflated `today`, `month`,
`eom` and `--report` 2–4×. Responses are now deduplicated by message id, so expect
noticeably lower numbers after upgrading — they match what the API actually billed.

**Local and third‑party models**
- Models that aren't Claude (a Qwen on oMLX, anything behind Ollama, LM Studio,
  llama.cpp, LiteLLM or claude‑code‑router) cost $0 and are no longer priced as Opus.
  Their tokens are counted separately.
- Such a session switches to its own layout by itself: a short model label with the
  quantization (`Qwen4 35B-A3B Q6`), a server badge (`⌂ oMLX`, `⌂ local :8080`,
  `via openrouter.ai`), `local … tok` today, tokens/s (exact from oMLX's usage
  database, estimated from transcript timing elsewhere), `saved ≈$… vs Sonnet`, and
  a `/compact soon` warning. Plan meters, the remote fetch and the "compact in"
  estimate are left out.
- New `local` segment for line 2 (also in the default config) and two settings:
  `PROVIDER` (`auto` · `local` · `anthropic`) and `LOCAL_REF` (`sonnet` · `opus` ·
  `haiku` · `fable` · `off`).
- `CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC` now also turns off the update check and
  the remote meter.

**Pricing**
- Fable 5.2: $8/$40 per Mtok, cache reads $0.20, fast mode $16/$80.
- Sonnet 5.5 cache reads at 0.05× ($0.10).
- Opus 4 and 4.1: $15/$75.
- Bedrock (including GovCloud), Vertex, OpenRouter and dated model ids all resolve to
  the right model.

**Setup and tools**
- The first run (or `--setup` any time) asks one question — Pro/Max subscription, API
  key or local models — with the detected answer preselected and a live preview.
  `Enter` opens the full editor, `s` saves and exits.
- In the editor, `v` switches the preview between a subscription, an API‑key and a
  local‑model sample; Ctrl‑C quits cleanly.
- `--preview [theme] [palette] [plan|api|local]`.
- `--doctor` shows where `ANTHROPIC_BASE_URL` points, which local models it has seen
  and whether `CLAUDE_CODE_MAX_CONTEXT_TOKENS` is set; `--net` also pings a local
  server.
- `--report` adds a `local_tokens` column and a local summary (`--json`: a `local`
  block).
- The subscription hint now reads `5h/7d after first reply` and only appears in a
  subscription session.
- `install.sh` never rewrites a `settings.json` it can't parse, and recognizes an
  existing registration however it is spelled.

**Fixes**
- One malformed transcript line no longer stops the rest of that file from being read.
- `--configure` without a terminal no longer overwrites an existing config.

The cost cache moves to v8: the first render after upgrading re‑reads every transcript
once (a few seconds on a large history).

## v1.0.4 — 2026-10-30

Opus 5.5 and Haiku 5.5 pricing.

- Opus 5.5 has its own rates: $4/$20 per Mtok, cache reads at 0.05× ($0.20), fast
  mode $8/$40. It was previously priced as Opus 5.
- Haiku 5.5 uses its two rate cards, picked by the whole prompt size: $0.10/$0.50 up
  to 100k tokens, $0.50/$2.50 above. It was previously priced as Haiku 4.5.
- Sample payloads and README examples use Opus 5.5.

The cost cache moves to v6, so already‑priced days are recomputed once.

## v1.0.3 — 2026-09-06

Fable 5.1 pricing and the Fable window label.

- Fable 5.1 / Mythos 5.1 read the prompt cache at $0.25 per Mtok (0.025× input) instead
  of 0.1×; the original Fable 5 / Mythos 5 keep 0.1×.
- Sonnet 5's launch price ($2/$10) is permanent; the scheduled switch to $3/$15 is gone.
- The per‑model weekly window from `/usage` is labelled **Fable**, as the endpoint names
  it (the shared Fable 5.x pool), not "Fable 5".

The cost cache moves to v5, so already‑priced days are recomputed once.

## v1.0.2 — 2026-07-27

- New `RESET` option for the 5h/7d/quota/budget meters: countdown on full bars
  (`auto`), countdown everywhere (`always`), the local clock time of the reset
  (`time`), or hidden (`off`).
- The `rainbow` theme joins its blocks like `powerline`: hard color edges, Nerd Font
  arrows instead of the slash.
- Meter bars inside colored blocks are drawn as dark filled/outline cells (▰▱), so a
  mostly empty meter no longer looks like a stray tick.
- The configurator nests the Rule line under Theme, and `--doctor` flags it as ignored
  with the `frame` theme.

## v1.0.1 — 2026-07-27

Packaging only.

- Normalized `bin` path in `package.json`.
- Releases publish through npm Trusted Publishing (OIDC) with provenance — no npm
  token stored in the repository.

## v1.0.0 — 2026-07-27

First public release, installable with `npx claude-usage-statusline`.

- **Two lines:** what's close to a limit on top (5h and 7d windows, context, budget),
  what it's costing underneath (session, today, month, month‑end forecast, burn rate,
  7‑day sparkline, cache hit rate, web searches, priciest project).
- **Spend reconstruction** from local transcripts — subagent and workflow transcripts
  included — with per‑model rates, fast mode, web searches and incremental parsing by
  byte offset.
- **Warnings** when a window is projected to run out before it resets, when the
  conversation nears auto‑compact, and when the month is heading over budget;
  optional desktop notifications.
- **Thirteen themes** (plain, boxed, frame, dots, prompt, gutter, mono, badge, soft,
  rainbow, powerline, slant, capsule), eight palettes, bar styles, tint, frame
  charsets and titles, and tofu‑free fallbacks when no Nerd Font is installed.
- **Full‑screen live configurator** (`--configure`) with a preview rendered from your
  real numbers, plus presets.
- **Opt‑in remote meter** for per‑model weekly quotas and usage credits.
- `--doctor`, `--report` (text, JSON, CSV, per project), `BUDGET_MONTH`/`BUDGET_DAY`,
  a custom command segment, git status, `MARGIN` against Claude Code's clipping, and
  a once‑a‑day update check.
