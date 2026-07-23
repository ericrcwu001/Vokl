# Semantic-editing release evidence

This document describes the engineering release gate for Vokl's source-first semantic-editing pipeline. For the product overview, see the [README](../Readme.md). For the release summary, see the [changelog](../CHANGELOG.md).

`prompt-v5-ops` is the production default under an explicit exact-output gate waiver. v4 remains available as an explicitly selected rollback path. A v5 release manifest can be created only from the exact editor, reviewer, and, when applicable, third-reviewer proposals named by governance. The tool verifies the committed cohort manifest, replays same-round governance, deterministically rematerializes gold, and requires the supplied gold corpus to match both each governed fixture and the complete canonical corpus. It also accepts only the canonical committed sanitized and synthetic corpus paths and their current privacy policies.

Fresh release governance uses proposal/ballot v2 and governance v3.1. Each fixture's `expected.candidateBallots` maps every host candidate operation ID to separate `eligibility` and `selection` decisions whose values are `accept`, `reject`, or `abstain`; required and parent-activated derived effects must abstain from optional selection. Release-bound editor and reviewer ballots must cover the complete candidate universe. Gold is materialized from accepted effects, exact same-round stage/fallback contract quorum, and the deterministic union of all safety annotations; whole-fixture byte equality is not used as a substitute for effect voting. V1 artifacts are classified as `legacy-two-of-three-unverified` and cannot approve a release.

Governance rounds use sequential IDs (`round-1`, `round-2`, …). Any round after the first is valid only when its self-hashed artifact binds a material source, policy, schema, or curator-clarification change, the direct prior round, distinct prior/current state hashes, and supporting evidence hashes. Opening another round solely to seek a different consensus is rejected.

Release evidence requires shadow report v2.2. Each report binds `prompt-v5-ops-selector-3.7.0`, separates selector and blind-verifier effect counts, and carries corpus-bound per-fixture decision traces. The fixture tool rejects legacy shadow versions and any trace containing transcript text, replacement or output text, protected literals, free prose, or unknown fields.

```sh
python3 Scripts/semantic_fixtures.py release-manifest \
  --governance "$VOKL_PRIVATE_FIXTURES_PATH/rounds/<round>/governance.json" \
  --gold "$VOKL_PRIVATE_FIXTURES_PATH/rounds/<round>/gold.json" \
  --editor-proposal "$VOKL_PRIVATE_FIXTURES_PATH/rounds/<round>/editor.json" \
  --reviewer-proposal "$VOKL_PRIVATE_FIXTURES_PATH/rounds/<round>/reviewer.json" \
  --cohort-manifest VoklTests/Fixtures/SemanticEditing/manifest.json \
  --evidence "$VOKL_PRIVATE_FIXTURES_PATH/reports/release-evidence.json" \
  --output "$VOKL_PRIVATE_FIXTURES_PATH/reports/release-manifest.json"
```

Add `--third-proposal` when the governance artifact names a third reviewer. The canonical private shadow corpus is `$VOKL_PRIVATE_FIXTURES_PATH/real-private-v1-gold.json`; materialized private gold should be copied there only after the cohort-atomic 13/13 governance gate passes. Verification v2.1 also binds each fixture, Swift, unsafe-output, and deadline-fallback component report to a reproducible artifact ID, report hash, and source commit; changing a count without rebuilding that component binding invalidates the release evidence.

Deadline-fallback evidence must be the self-hashed, text-free report emitted by the table-driven fallback runtime XCTest through `VOKL_FALLBACK_RUNTIME_EVIDENCE_PATH`; a hand-authored aggregate cannot satisfy the gate. The report contains exactly `unavailable`, `invalidGeneration`, `oversizedInput`, `timeout`, and `partialGeneration` and reconciles source-first contract, residual-work, preservation, single-finalization, and 46-second latency metrics.

Exact transcripts and proposals must remain under `VOKL_PRIVATE_FIXTURES_PATH`; do not commit them.

The hashes in these artifacts provide deterministic integrity and linkage, not independent attestation. They are not digital signatures, and the source commit, test reports, OS/build/model identity, local filesystem, and machine executing the checks remain trusted inputs. The manifest does not prove that a reported binary was built from the named commit or that Apple model execution occurred on specific hardware. External signing, reproducible-build provenance, and hardware-backed attestation would be required to close those trust gaps.
