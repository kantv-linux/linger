# Linger Integration Checklist (linger-for-kanlinux)

> Rewritten 2026-12-10. The previous route — "integrate only the official
> signed release package, never rebuild from source" — is superseded by a
> **self-maintained trimmed build**. This document is aligned with the current
> trimming decisions (A–E) and the build pipeline. The file name keeps
> `LINGER_INTEGRATION_0.3.5` so README links stay valid.

## Background & Decision

- **Integration route (2026-12-10, supersedes the old route):** do not
  integrate the official signed release package. Instead ship a
  **self-maintained trimmed Linger** — built from upstream source (`main` sync,
  already includes the close-button fix `775d6584`) with trimming and
  customization on the `linger-trim` / `linger-for-kanlinux` branches, and
  baked into the kan-linux image as a kan-agent-style release tree:
  `prebuilts/linger` → `/opt/linger` + `/usr/local/bin/linger`.
- **Target form:** official Linger capabilities plus the old kan-agent (now
  `kan-agent.bk`) system-orchestration capabilities in one product — "fold
  kan-agent's functionality into Linger". Baking window: kan-linux
  v0.3.6 / v0.3.7 (depending on progress).
- **Division of labor:** human/agent collaboration (Rooms, Computer Use,
  memory) plus system orchestration (build / audit / rollback, root gate) in
  the same product. Root operations still go through a narrow privilege gate
  with per-operation confirmation.
- **Security audit (2026-12-04, source-based):** no telemetry / analytics /
  crash reporting; no home-directory data collection; no keyboard logging.
  Diagnostics upload is per-file consent-gated and multi-layer redacted. The
  audit's update-chain finding (Ed25519-signed manifests) changes with §4;
  everything else stands.

## 1. Release Package Shape (trimming decisions A–E)

Trimming baseline: official `Linger-0.1.14-linux-x64` is **661M** unpacked
(319M tarball) — "this is far too large". Main weights: Electron shell ~273M,
bundled Node runtime 142M, voice-tools 41M, node-services production tree
~153M unpacked, teamhub Go binaries 72M, computer-use 52M, localmodels-kit
21M, bundled PG 12M.

| Decision | Content                                                                                                                                                                                                                                                                                                               | Size effect |
| -------- | --------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- | ----------- |
| A        | **The Electron desktop shell stays out of the release package.** Step-by-step: ship without it first (Web opens in the system browser), then build trimming and customization on that route. Browser-based use was found hard in the 2026-12-09 evaluation — accept the risk for now, revisit the desktop shell later | saves ~273M |
| B        | **Use the kan-linux system `/opt/node`**; never ship a second Node in the OS                                                                                                                                                                                                                                          | saves 142M  |
| C        | **Cut voice for now** (livekit + ffmpeg voice-tools and voice native deps; can return later if needed)                                                                                                                                                                                                                | saves ~68M  |
| D        | **Keep computer-use** (daemon + computer tools) — the final form includes the old kan-agent capabilities                                                                                                                                                                                                              | keeps 52M   |
| E        | **Keep localmodels-kit for now**; measure the final package size after trimming and customization                                                                                                                                                                                                                     | keeps 21M   |

Settled items (outside A–E):

- [ ] Drop the bundled PostgreSQL; use system PG 17.10 + pgvector 0.8.6
      (already baked into the kan-linux image).
- [ ] Build Go binaries with `-ldflags="-s -w"` stripping (match the official
      teamhub 52M / migrate 11M / account 9.5M; unstripped local builds are
      72/16/15M).
- [ ] The release tree is kan-agent-style: `bin/` (teamhub, migrate, account) + `services/` (Node Services production tree: `dist/`, `prompts/`,
      production `node_modules`) + `web/` + launcher + `config/`; the launcher
      runs `bin/migrate` and owner-account ensure before starting services.
- [ ] `scripts/build.sh` verbs `preflight`/`build`/`run`/`stop`/`clean`
      already exist; **add the `package` verb last** — only after local
      trimming is fully done.
- [ ] License compliance (modified Apache 2.0): keep the LOGO and copyright
      notices intact; ship the NOTICE file with the package; do not offer
      Linger as a hosted/managed service to third parties. Brand, logo and
      license stay identical to upstream.
- [ ] (Optional) Desktop entry / icons follow kan-linux conventions (browser
      opens the local Web).

Note: the 0.1.14 close-button / residual-process bug (fix `775d6584`, shipped
in >= 0.1.16) does not apply without an Electron shell; our source baseline
already includes the fix, which must be kept if a desktop shell returns.

## 2. Local-Model Route (customization)

- [ ] **Relax the gate:** official managed local models hard-require an NVIDIA
      GPU or Apple Silicon (when `hasSupportedGpuHardware` is false the reason
      is rewritten to `gpu-unsupported`, `packages/local-installation/src/setup-plan.ts`
      around line 670); and the model picker only lists the localmodels-kit's
      plan — no plan, no list. This is the root cause of "users cannot pick a
      local model"; customize it.
- [ ] **User-selectable local models:** gemma4-e2b or future in-house /
      fine-tuned models become first-class sources in the model picker.
- [ ] **kan-agent model service as a first-class source:** `kan-agent.bk`-style
      llama.cpp / OpenAI-compatible endpoints are a supported path (BYOM —
      bring your own model and engine, no hardware gate).
- [ ] Escape hatch available today (no code change): BYOK "existing local
      server" (base URL + key + model) against gemma4-e2b's OpenAI-compatible
      endpoint.
- [ ] Default to local inference; cloud runtimes (MiMo / BYOK, etc.) are an
      explicit choice in setup. US subscription models (Codex / Claude) are
      unusable and stay off the default path.
- [ ] The first-run flow states where inference happens: local vs cloud.

(The voice cloud-ASR items move out with decision C; restore them if voice
returns.)

## 3. Privilege Boundary

- [ ] Keep system defaults: `/opt` is root-owned and root-writable only
      (`root:root 755`). Any user-writable system directory is treated as a
      distro defect to fix. (A test machine where `/opt` had been chowned to
      the user allowed a Linger agent to replace Firefox without root — a
      configuration accident, not an agent capability.)
- [ ] Linger and its local daemons run as a regular user. No sudoers, pkexec or
      polkit rules are granted by default; explicit elevation requests are
      approved by the user case by case.
- [ ] All system-level install / upgrade / rollback goes through the product's
      narrow privilege gate (the old kan-agent capabilities, now part of the
      same product): declarative operations (install/upgrade/rollback) with an
      allowlist and per-call confirmation. Never pass through an arbitrary
      root shell.
- [ ] Regression test: replay the Firefox-upgrade scenario on the fixed
      permission model. The agent must fail to write `/opt` and be routed to
      the privilege gate instead.

## 4. Updates & Trust

- [ ] **Drop the official Ed25519 update chain** (once built from source, the
      baked-in public key no longer matches upstream-signed manifests; this is
      an accepted trade-off). Release artifacts are built by this repository's
      pipeline and maintained/distributed through kan-linux channels.
- [ ] Auto-update: the trimmed package ships without auto-update by default and
      upgrades with kan-linux release cadence; (optional) keep a user-toggleable
      switch.
- [ ] Upstream changelog / what's-new is for reference; cross-reference it in
      kan-linux release notes.
- [ ] (Optional) Supply-chain watch: subscribe to upstream releases/security
      advisories; validate major versions in a kan-linux test channel before
      merging them into the trim branch.

## 5. Upstream Collaboration Agreement

- [ ] Branch discipline (see README): `main` only tracks `upstream` and is
      pushed to the public `linger` repo; `linger-trim` / `linger-for-kanlinux`
      carry private customization and are pushed only to the private
      `kan-agent` repo. Private code must never leak into the public repo.
- [ ] Customization (local-model gate, kan-agent capability merge, UI/UX, etc.)
      lands on internal branches only; periodically rebase/merge `main` into
      them.
- [ ] Release cadence: the trimmed version numbers its own releases, aligned
      with kan-linux release windows; the "pin official >= x.y.z" phrasing is
      retired.
- [ ] Branding & attribution: keep Linger's brand, logo and license unchanged;
      kan-linux materials describe it as "the native agent subsystem of
      Kan-Linux, powered by Linger and the local AI community".

## Appendix: Audit Summary (2026-12-04)

| Question                                | Verdict                                                                                                                                                       |
| --------------------------------------- | ------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| Telemetry / analytics / crash reporting | None. Only silent traffic: hourly signed-manifest update check (gone with §4 dropping the official update chain)                                              |
| Uploads of user home data               | None. Diagnostics = Linger's own logs only, per-file consent, redacted, credentials excluded                                                                  |
| Keyboard monitoring / keylogging        | None. Only synthetic key injection during agent tasks; typed payloads never persisted                                                                         |
| Network egress                          | User-initiated (attachments -> own TeamHub; voice -> cloud ASR only with user keys, cut by decision C; updates -> signed feeds, dropped by §4)                |
| Update integrity                        | At audit time: Ed25519-signed manifests with per-artifact SHA-256; after self-maintained builds, artifact integrity is the kan-linux channel's responsibility |
