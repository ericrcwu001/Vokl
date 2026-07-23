# Changelog

Notable changes to Vokl are documented here. This file describes individual releases; the [README](Readme.md) remains the general product overview.

## [0.1.1] - 2026-07-23

### Added

- A source-first semantic-editing pipeline (`prompt-v5-ops`) that turns host-detected transcript issues into source-anchored operations. Apple Foundation Models select among bounded candidates instead of supplying an unrestricted rewritten transcript.
- Independent selection and verification for optional removals, plus bounded verification for contextual ASR repairs. Disagreement, malformed output, missing evidence, and exhausted deadlines fail closed and preserve the source.
- Privacy-safe semantic diagnostics in recording history, including the pipeline outcome, applied and rejected operations, fallback reasons, timing, and replayable source snapshots without persisting model-generated prose.
- Recording run identity and settings snapshots. Regeneration can use the settings from the original run or the current app settings.
- Local shadow-evaluation records and a governed fixture workflow with sanitized-real and synthetic corpora, schema validation, deterministic gold materialization, release manifests, and text-free evidence reports.
- Dedicated history presentation for completed, degraded, restored, unchanged, and invalid diagnostic outcomes.

### Changed

- Made `prompt-v5-ops` the production semantic-editing default while retaining v4 as an explicit rollback path.
- Reworked filler, repetition, abandoned-start, correction, formatting, glossary, protected-span, and contextual-ASR handling around stable transcript snapshots and validated edit ledgers.
- Split long semantic-editing work into bounded selector and verifier batches with explicit retry, serialization, deadline, and partial-result behavior.
- Versioned recording mutations and made cancellation an absorbing persisted state, preventing delayed progress, pagination, or regeneration work from overwriting newer history.
- Captured the intended destination app and delivery preferences at recording time. If focus changes before completion, Vokl copies the transcript instead of pasting into the wrong app.
- Bound transcription-engine loading to the saved job configuration so queued and regenerated recordings use the intended Whisper or FluidAudio model.
- Updated the recording overlay and history UI to reflect cancellation, active editing mode, fallback state, and inspectable diagnostics.
- Bumped the app version to 0.1.1 (build 14).

### Fixed

- Cancellation races between live recording, queued work, progress persistence, and database deletion.
- Stale or duplicated history rows caused by asynchronous pagination and out-of-order database writes.
- Regeneration failures that could mutate a completed row before its source audio and settings were safely prepared.
- Unsafe paste delivery when the frontmost application changed or relaunched during transcription.
- Engine reuse across jobs configured for different engines or model versions.
- Semantic cleanup cases involving negation, uncertainty, numbers, URLs, paths, code, quotations, glossary terms, Unicode ranges, punctuation gaps, and incomplete model generations.

### Validation

- Added extensive Swift coverage for source-first operations, semantic selection and verification, ASR ownership, persistence and replay, deadlines and fallbacks, recording reliability, regeneration, cancellation, delivery targeting, and history presentation.
- Added Python coverage for corpus schemas, fixture imports, governance rounds, proposal binding, gold materialization, shadow reports, verification evidence, and release-manifest generation.

[0.1.1]: https://github.com/ericrcwu001/Vokl/compare/0.1.0...0.1.1
