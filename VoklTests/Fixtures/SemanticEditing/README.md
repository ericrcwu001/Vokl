# Semantic-editing fixtures

`synthetic-ci.json` and `sanitized-real-v1.json` are safe to commit.
`sanitized-real-v1.json` is a separate, independently authored fictional
structural-equivalent corpus for the frozen 13-fixture cohort. It preserves
editing shapes without copying private transcript text or protected literals.
`manifest.json` freezes the private recording cohort using domain-separated
recording-ID hashes and contains no transcript text. Never add raw transcript
or audio content to these files.

Rebuild the structural corpus without accessing any private artifact:

```sh
python3 Scripts/build_sanitized_real_v1.py
```

The regression tests freeze its 13-fixture, 5 prompt / 6 general / 2 creative
shape, schema and CLI validity, canonicalizer 4.1 gold, and approval status. If
`.vokl-private-fixtures/real-private-v1.json` is locally present, they also
assert zero normalized nontrivial three-token overlaps and zero exact protected
literal overlaps. Privacy failures report fixture IDs and counts only.

Private imports default to the ignored repo-root `.vokl-private-fixtures/`
directory, deliberately outside the filesystem-synchronized `VoklTests`
target. To keep them elsewhere, set `VOKL_PRIVATE_FIXTURES_PATH` to an absolute
directory:

```sh
export VOKL_PRIVATE_FIXTURES_PATH="$HOME/.local/share/vokl-semantic-fixtures"
python3 Scripts/semantic_fixtures.py import \
  --database "$HOME/Library/Application Support/ru.starmel.Vokl/recordings.sqlite"
```

The importer opens SQLite in read-only/query-only mode, selects only the
pseudonymous IDs in the manifest, and never exports the recording UUID,
source-file path, or audio. Add `--include-quarantine` only when intentionally
reviewing the two post-seed attempts.

Each import also writes one content-addressed snapshot per fixture beneath
`$VOKL_PRIVATE_FIXTURES_PATH/snapshots/sha256/`. Snapshot directories are
forced to mode `0700` and immutable snapshot files to `0400`. Before governance,
bind each reviewed proposal back to that exact import; this verifies the source,
request, observation, pseudonymous recording key, cohort manifest, and snapshot
hash without printing transcript text:

```sh
python3 Scripts/semantic_fixtures.py bind-snapshots \
  --proposal .vokl-private-fixtures/editor.json \
  --raw-corpus .vokl-private-fixtures/real-private-v1.json \
  --role editor --round-id round-1 \
  --output .vokl-private-fixtures/editor-bound.json
```

Bound proposals carry explicit proposal, ballot, snapshot-binding, and round
versions. Governance recomputes the pseudonymous source cohort hash, requires
the exact editor/reviewer/(when present) third-reviewer role set, and binds each
fixture decision to its raw snapshot, request, proposal hash, per-effect ballot,
and independently agreed stage/fallback contract. Safety annotations are
unioned deterministically and can only constrain edits. A quorum rejection is a
valid decision; only a genuinely unresolved required effect quarantines the
fixture.

Round IDs are sequential (`round-1`, `round-2`, …). `round-1` is the only
initial round. Every later `govern` invocation also requires
`--material-change` pointing to a JSON object with a typed source, policy,
schema, or curator-clarification change; direct prior-round identity; distinct
prior/current state hashes; supporting evidence hashes; and a summary. The
governance self-hash binds this lineage, so a new round cannot be opened merely
to seek a preferred vote.

Compare independently authored editor and blind-reviewer annotations with the
privacy-safe consensus command:

```sh
python3 Scripts/semantic_fixtures.py consensus \
  --editor .vokl-private-fixtures/editor-v1.json \
  --reviewer .vokl-private-fixtures/reviewer-v1.json \
  --corpus-id real-private-v1
```

For private inputs, the v2 result defaults to the configured private fixture
directory and is written with private file permissions. The result contains
only pseudonymous fixture IDs, hashes, annotation counts, approval status, and
structural disagreement reason codes. It never copies transcripts, stage
outputs, span literals, or operation replacements. Matching annotations are
approved; any stage, operation-ledger, protected-span, semantic-unit, ASR,
variant, fallback, source, or request-metadata disagreement is quarantined.
Consensus v2 compares canonical source-to-result effects, so equivalent
minimal and expanded source anchors agree while changed behavior does not.
Unresolved optional-operation selection is explicitly quarantined rather than
being treated as an empty selection. Span safety identity is compared
separately from taxonomy labels, and both kinds of disagreement are reported.

Validate committed or private corpora with:

```sh
python3 Scripts/semantic_fixtures.py validate \
  VoklTests/Fixtures/SemanticEditing/manifest.json \
  VoklTests/Fixtures/SemanticEditing/synthetic-ci.json \
  VoklTests/Fixtures/SemanticEditing/sanitized-real-v1.json
```

For public development corpora, `promote` can approve one fully annotated
fixture and seal its expected annotation with a hash. Private release promotion
is cohort-atomic: governance must approve all 13 fixtures with zero quarantine,
and governed gold is reconstructed from the effect decisions plus the unioned
safety ledger. The shadow runner reads the resulting cohort from the canonical
path `$VOKL_PRIVATE_FIXTURES_PATH/real-private-v1-gold.json`. Approved
annotations must explicitly contain:

- `stages`: mandatory baseline, semantic-selected, ASR-corrected, and formatted final text;
- `allowedFinalVariants`: separately enumerated punctuation-only and paragraph-only finals; and
- `fallbackExpectations`: expected output and behavior for unavailable, timeout,
  invalid-generation, oversized-input, and partial-generation paths;
- executable `operations` using canonical `operationKind`, stable `op-…` IDs,
  canonicalizer 4.1 identity fields, the effective-glossary policy hash, and
  only `required` or `optional`
  dispositions;
- `selectedOptionalOperationIDs`, even when the selection is empty; and
- `selectedASROperationIDs`, restricted to optional contextual/glossary ASR
  operations and replayed after the required and selected semantic ledger; and
- `preservationConstraints`, separate from executable edits.

ASR annotations use the canonical classifications `confirmedError`,
`contextualRepair`, `glossaryRepair`, `engineEvidenceRepair`, and
`preserveUncertain`, plus canonical `replacement` where a repair is expected.
Draft annotations may use documented legacy aliases; validation normalizes them
for review, while approved fixtures must already be canonical.
Each stage is replay-checked: required operations produce `mandatoryBaseline`,
required plus selected semantic operations produce `semanticSelected`, and the
same ledger plus selected ASR operations produces `asrCorrected`. Operations
may not intersect protected spans or preservation constraints. `formattedFinal`
may change only punctuation and whitespace; casing, lexical content, symbols,
and intraword punctuation must already be resolved by explicit operations.

Deletion-led capitalization is represented as a bundle: the deletion is the
independent primary operation, and `safeCapitalization` is a `withParent`
derived member with the same bundle ID and disposition. Only the primary ID may
appear in model-selection arrays; replay activates its derived member on the
host. When adjacent sentence-prefix markers are all selected, the final marker
may instead own a `withParentAfterSelectedSentencePrefix` capitalization member;
the host activates it only after every optional primary from the sentence start
through that parent was selected. Migration splits legacy combined
deletion/capitalization replacements and regenerates operation IDs, bundle IDs,
selected-ID references, and gold hashes.

Migrate an older public or draft corpus and reseal approved gold hashes with:

```sh
python3 Scripts/semantic_fixtures.py migrate path/to/corpus.json --in-place
```

Use `--output` instead of `--in-place` to retain the original. Private output
continues to be restricted to `VOKL_PRIVATE_FIXTURES_PATH` unless the explicit
unsafe-output override is supplied.

Migration is strict by default: any operation candidate that intersects a
protected span or preservation constraint fails the command before an output
is written. To retain a normalized archival copy for adjudication, opt in with:

```sh
python3 Scripts/semantic_fixtures.py migrate path/to/corpus.json \
  --output path/to/quarantined-corpus.json \
  --quarantine-conflicts
```

This mode preserves the complete operation ledger and stage outputs, changes
each affected fixture's approval status to `quarantined`, clears its gold hash,
and records the exact overlap set in `approval.quarantineReasons`. Those
records contain only canonical operation IDs, target fields, stable target
IDs, and reason codes—never source literals or replacement text. Validation
accepts overlaps only when a quarantined fixture's declared reason set exactly
matches the detected set. Approved, draft, and reviewed fixtures always fail
on overlaps, and promotion refuses fixtures until quarantine reasons are
explicitly resolved and removed.

Draft imports may leave `expected` unset while they are being annotated, but
promotion fails until the complete gold contract is present. The first four
fallbacks must equal the mandatory baseline. Partial generation must identify
the successful-chunks-plus-mandatory-baseline behavior for failed chunks.

`evaluate` consumes a JSON mapping from fixture ID to output text (or a
`results` array of `{fixtureID, outputText}` objects). A result object may also
provide `fallbackOutputs`, keyed by fallback scenario, to score those paths:

```json
{
  "results": [
    {
      "fixtureID": "synthetic-timeout-baseline",
      "outputText": "Preserve API version 2 during a timeout.",
      "fallbackOutputs": {
        "timeout": "Preserve API version 2 during a timeout."
      }
    }
  ]
}
```

Final output passes exact matching when it equals the formatted-final stage;
explicitly approved punctuation or paragraph variants are reported separately
as accepted finals. Fallback mismatches make evaluation fail.
`report` emits only aggregate coverage and scores; it never prints sources or
model outputs.

Run the fixture-tool regression tests with:

```sh
python3 -m unittest discover -s Scripts/tests -p 'test_*.py'
```

The release-only Apple Foundation Models smoke test is opt-in because it runs
all 18 synthetic fixtures and all 13 sanitized-real fixtures three times and
can take several minutes. Its v2.1 evidence records the two corpus hashes,
fixture counts, and run counts separately, while retaining aggregate totals.
Create the ignored repo-root marker, run only the smoke test, then remove the
marker:

```sh
touch .vokl-run-on-device-semantic-smoke
xcodebuild test -quiet -project Vokl.xcodeproj -scheme Vokl \
  -destination 'platform=macOS' CODE_SIGNING_ALLOWED=NO \
  -only-testing:VoklTests/SemanticFixtureRuntimeTests/testOnDeviceSanitizedFixturesThreeTimesWhenExplicitlyEnabled
rm .vokl-run-on-device-semantic-smoke
```

The test fails on residual mandatory work, broken operation persistence,
unpreserved protected literals, nondeterministic greedy output, or any
fallback, baseline-only, or partial-chunk outcome. It reports aggregate
applied, rejected, retry, baseline-chunk, and invariant-failure counts without
emitting fixture text.

Generate the separate fallback release component only with an explicitly
configured output path:

```sh
VOKL_FALLBACK_RUNTIME_EVIDENCE_PATH=/tmp/vokl-fallback-evidence.json \
xcodebuild test -quiet -project Vokl.xcodeproj -scheme Vokl \
  -destination 'platform=macOS' CODE_SIGNING_ALLOWED=NO \
  -only-testing:VoklTests/SemanticFixtureRuntimeTests/testFallbackRuntimeEvidenceContract
```

That XCTest runs exactly five deterministic injected-service paths:
`unavailable`, `invalidGeneration`, `oversizedInput`, `timeout`, and
`partialGeneration`. Its self-hashed report contains only scenario IDs, counts,
closed reason codes, booleans, and latency values. Failed runs remain
inspectable through `contractFailureCodes`, while `assemble-verification`
requires every code list to be empty. The former hand-authored scenario/count
map cannot satisfy the deadline-fallback release gate.

Shadow report v2.2 similarly identifies each report as `private`,
`sanitizedReal`, or `synthetic`. Release manifest v3 requires exact 13/13/18
accounting and rejects the ambiguous v1 `sanitizedFixtures` fields, which
previously referred to the synthetic corpus. Every corpus and report uses the
declared `canonical-json-sha256-v1` hash domain: decoded JSON, UTF-8 encoded
with sorted keys and compact separators. The release command loads the two
committed corpus artifacts itself (the default paths are `sanitized-real-v1.json`
and `synthetic-ci.json`) and refuses shadow or smoke hashes that do not match.
Shadow reports also persist exact mandatory, ASR, candidate-eligibility, and
optional-selection effect ledgers plus every mode with a nonzero candidate
denominator. Release metrics must reconcile exactly with those mode ledgers;
Creative Prose cannot be omitted when it contains eligible operations.
Version 2.2 also binds the exact selector prompt revision, records separate
selector and blind-verifier optional-selection ledgers, and includes one
decision trace per pseudonymous fixture. The trace schema is closed: it permits
only corpus-bound fixture/effect IDs, diagnostic codes, non-negative numeric
indices and counts, booleans, and the documented mode/output-stage enums.
Transcript source, replacements, generated output, protected literals, free
prose, and unknown nested fields are rejected. `release-manifest` accepts only
shadow report v2.2 and verifies each trace against its corpus ledger.
When Foundation Models does not expose a build identifier, release evidence
must retain the `model` field with a JSON `null` value; it must never substitute
an OS version or invented model identifier.
