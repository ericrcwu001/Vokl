#!/usr/bin/env python3
"""Privacy-safe semantic-editing fixture import, review, and evaluation tools."""

from __future__ import annotations

import argparse
import bisect
import collections
import copy
import datetime as dt
import difflib
import hashlib
import json
import os
from pathlib import Path
import re
import sqlite3
import sys
import tempfile
from typing import Any, Iterable
import unicodedata
from urllib.parse import quote


ROOT = Path(__file__).resolve().parents[1]
FIXTURE_ROOT = ROOT / "VoklTests" / "Fixtures" / "SemanticEditing"
DEFAULT_MANIFEST = FIXTURE_ROOT / "manifest.json"
DEFAULT_PRIVATE_ROOT = ROOT / ".vokl-private-fixtures"
SCHEMA_VERSION = "1.0.0"
CONSENSUS_VERSION = "2.0.0"
CANONICALIZER_VERSION = "4.1.0"
BALLOT_VERSION = "2.0.0"
GOVERNANCE_VERSION = "3.1.0"
PROPOSAL_VERSION = "2.0.0"
SNAPSHOT_BINDING_VERSION = "1.0.0"
RELEASE_MANIFEST_VERSION = "3.0.0"
SHADOW_REPORT_VERSION = "2.2.0"
SHADOW_SELECTOR_PROMPT_REVISION = "prompt-v5-ops-selector-3.7.0"
SMOKE_REPORT_VERSION = "2.1.0"
VERIFICATION_VERSION = "2.1.0"
FALLBACK_RUNTIME_EVIDENCE_VERSION = "1.1.0"
FALLBACK_RUNTIME_EVIDENCE_PRODUCER = (
    "VoklTests.SemanticFixtureRuntimeTests.testFallbackRuntimeEvidenceContract"
)
CORPUS_HASH_DOMAIN = "canonical-json-sha256-v1"
GOVERNANCE_POLICY_VERSION = "source-first-ops-1.6.0"
LEGACY_GOVERNANCE_AUTHORITY = "legacy-two-of-three-unverified"
SANITIZED_REAL_CORPUS_ID = "sanitized-real-v1"
SYNTHETIC_CORPUS_ID = "synthetic-ci-v1"
SANITIZATION_POLICY_VERSION = (
    "independent-fictional-structural-equivalence-v1"
)
COHORT_MANIFEST_PRIVACY_POLICY = {
    "containsTranscriptText": False,
    "rawCorpusEnvironmentVariable": "VOKL_PRIVATE_FIXTURES_PATH",
    "defaultRawCorpusDirectory": ".vokl-private-fixtures",
    "recordingIdentifiers": "domain-separated SHA-256 only",
}
ID_HASH_DOMAIN = b"vokl-semantic-fixture-id-v1\0"
OPERATION_ID_HASH_DOMAIN = "source-edit-effect-sha256-v5"
BUNDLE_ID_HASH_DOMAIN = "source-edit-bundle-sha256-v5"
EFFECT_CANONICALIZER_VERSION = "source-first-effect-v1"
GLOSSARY_IDENTITY_HASH_DOMAIN = "source-edit-glossary-sha256-v1"
CONSTRAINT_ID_HASH_DOMAIN = b"vokl-semantic-preservation-id-v2\0"
OVERLAP_TARGET_ID_HASH_DOMAIN = b"vokl-semantic-overlap-target-v1\0"
VALID_APPROVALS = {"draft", "reviewed", "approved", "quarantined", "rejected"}
VALID_BALLOT_DECISIONS = {"accept", "reject", "abstain"}
SHADOW_DECISION_MODES = {"general", "prompt", "creativeProse"}
SHADOW_OUTPUT_STAGES = {
    "formattedGold",
    "allowedFinalVariant",
    "mandatoryBaseline",
    "semanticSelected",
    "asrCorrected",
    "other",
}
SHADOW_REPORT_FIELDS = {
    "shadowReportVersion",
    "corpusKind",
    "selectorPromptRevision",
    "corpusHashDomain",
    "corpusHash",
    "fixtureCount",
    "exactFinalPasses",
    "mandatoryEffects",
    "asrEffects",
    "candidateEligibility",
    "optionalSelectionEffects",
    "selectorOptionalSelectionEffects",
    "verifierOptionalSelectionEffects",
    "perModeCandidateMetrics",
    "optionalFinalPasses",
    "preservation",
    "rawCounts",
    "fixtureDecisions",
    "selfHash",
}
SHADOW_FIXTURE_DECISION_FIELDS = {
    "fixtureID",
    "mode",
    "candidateEffectIDs",
    "expectedSelectedEffectIDs",
    "selectorSelectedEffectIDs",
    "verifierSelectedEffectIDs",
    "intersectedEffectIDs",
    "appliedEffectIDs",
    "falsePositiveEffectIDs",
    "falseNegativeEffectIDs",
    "selectorFalsePositiveEffectIDs",
    "selectorFalseNegativeEffectIDs",
    "verifierFalsePositiveEffectIDs",
    "verifierFalseNegativeEffectIDs",
    "rejections",
    "chunkDecisionCodes",
    "outputStage",
    "exactFinal",
    "acceptedFinal",
}
SHADOW_EFFECT_ID_PATTERN = re.compile(
    r"(?:(?:effect|op)-[0-9a-f]{24}|"
    r"(?:unmapped|unknown)-runtime-op-[0-9a-f]{24})"
)
SHADOW_DIAGNOSTIC_CODE_PATTERN = re.compile(
    r"[A-Za-z][A-Za-z0-9]*(?:[._-][A-Za-z0-9]+)*"
)
MATERIAL_CHANGE_CATEGORIES = {
    "source",
    "policy",
    "schema",
    "curatorClarification",
}
CANONICAL_DISPOSITIONS = {"required", "optional"}
LEGACY_DISPOSITIONS = {"allowed", "forbidden"}
VALID_DISPOSITIONS = CANONICAL_DISPOSITIONS | LEGACY_DISPOSITIONS
CANONICAL_OPERATION_KINDS = {
    "hesitationDeletion",
    "repetitionDeletion",
    "explicitCorrection",
    "discourseMarkerDeletion",
    "abandonedStart",
    "boundedNormalization",
    "glossaryCorrection",
    "contextualASRCorrection",
    "safeCapitalization",
}
OPERATION_KIND_ALIASES = {
    "mandatoryHesitation": "hesitationDeletion",
    "hesitationDeletion": "hesitationDeletion",
    "exactRepetition": "repetitionDeletion",
    "exactRepetitionDeletion": "repetitionDeletion",
    "repetitionDeletion": "repetitionDeletion",
    "explicitCorrection": "explicitCorrection",
    "optionalDiscourse": "discourseMarkerDeletion",
    "discourseFillerDeletion": "discourseMarkerDeletion",
    "discourseMarkerDeletion": "discourseMarkerDeletion",
    "abandonedStart": "abandonedStart",
    "boundedNormalization": "boundedNormalization",
    "glossaryRepair": "glossaryCorrection",
    "glossaryCorrection": "glossaryCorrection",
    "contextualAsrCorrection": "contextualASRCorrection",
    "contextualASRCorrection": "contextualASRCorrection",
    "capitalization": "safeCapitalization",
    "safeCapitalization": "safeCapitalization",
}
CANONICAL_ASR_CLASSIFICATIONS = {
    "confirmedError",
    "contextualRepair",
    "glossaryRepair",
    "engineEvidenceRepair",
    "preserveUncertain",
}
ASR_OPERATION_KINDS = {"contextualASRCorrection", "glossaryCorrection"}
CAPITALIZATION_BUNDLE_PRIMARY_KINDS = {
    "hesitationDeletion",
    "repetitionDeletion",
    "explicitCorrection",
    "discourseMarkerDeletion",
    "abandonedStart",
}
LEXICAL_DELETION_PRIMARY_KINDS = {
    "hesitationDeletion",
    "repetitionDeletion",
    "discourseMarkerDeletion",
}
ATOM_PATTERN = re.compile(r"[\w]+(?:['’][\w]+)*", re.UNICODE)
ASR_CLASSIFICATION_ALIASES = {
    "confirmederror": "confirmedError",
    "contextualrepair": "contextualRepair",
    "glossaryrepair": "glossaryRepair",
    "engineevidencerepair": "engineEvidenceRepair",
    "preserveuncertain": "preserveUncertain",
    "preserveasuncertain": "preserveUncertain",
    "suspectedpreserve": "preserveUncertain",
    "confirmedbyglossary": "glossaryRepair",
}
STAGE_NAMES = (
    "mandatoryBaseline", "semanticSelected", "asrCorrected", "formattedFinal"
)
FALLBACK_SCENARIOS = (
    "unavailable", "timeout", "invalidGeneration", "oversizedInput",
    "partialGeneration",
)
MANDATORY_BASELINE_FALLBACKS = FALLBACK_SCENARIOS[:-1]
FALLBACK_BEHAVIORS = {
    "mandatoryBaseline",
    "successfulChunksPlusMandatoryBaselineForFailedChunks",
}
CONSENSUS_REASON_ORDER = (
    "fixture_missing",
    "source_hash_mismatch",
    "request_metadata_mismatch",
    "annotation_missing",
    "mandatory_baseline_mismatch",
    "semantic_stage_mismatch",
    "asr_stage_mismatch",
    "formatted_final_mismatch",
    "operation_ledger_mismatch",
    "preservation_constraint_set_mismatch",
    "optional_selection_unresolved",
    "selected_optional_operations_mismatch",
    "asr_selection_unresolved",
    "selected_asr_operations_mismatch",
    "contextual_asr_mismatch",
    "protected_span_set_mismatch",
    "protected_span_taxonomy_mismatch",
    "semantic_unit_set_mismatch",
    "semantic_unit_taxonomy_mismatch",
    "asr_annotation_set_mismatch",
    "allowed_final_variants_mismatch",
    "fallback_expectations_mismatch",
    "unsafe_operation_overlap",
)

OVERLAP_REASON_CODES = {
    "protectedSpans": "operation_intersects_protected_span",
    "preservationConstraints": "operation_intersects_preservation_constraint",
    "asrAnnotations": "operation_intersects_preserve_uncertain_asr",
}
OVERLAP_REASON_FIELDS = {"code", "operationID", "targetField", "targetID"}


class FixtureError(Exception):
    pass


def utc_now() -> str:
    return dt.datetime.now(dt.timezone.utc).isoformat(timespec="seconds")


def load_json(path: Path) -> Any:
    try:
        with path.open("r", encoding="utf-8") as handle:
            return json.load(handle)
    except (OSError, json.JSONDecodeError) as error:
        raise FixtureError(f"cannot read {path}: {error}") from error


def canonical_json(value: Any) -> bytes:
    return json.dumps(
        value, ensure_ascii=False, sort_keys=True, separators=(",", ":")
    ).encode("utf-8")


def sha256_bytes(value: bytes) -> str:
    return hashlib.sha256(value).hexdigest()


def sha256_text(value: str) -> str:
    return sha256_bytes(value.encode("utf-8"))


def canonical_corpus_hash(corpus: Any) -> str:
    """Hash a decoded corpus in the one release-authoritative hash domain."""
    return sha256_bytes(canonical_json(corpus))


def source_cohort_hash(corpora: Iterable[dict[str, Any]]) -> str:
    """Hash the exact pseudonymous fixture/source cohort without raw text."""
    sources: dict[str, str] = {}
    for corpus in corpora:
        for fixture in corpus.get("fixtures", []):
            if not isinstance(fixture, dict):
                continue
            fixture_id = fixture.get("fixtureID")
            source_hash = fixture.get("sourceHash")
            if not isinstance(fixture_id, str) or not is_sha256(source_hash):
                raise FixtureError("cohort fixtures require IDs and source hashes")
            previous = sources.setdefault(fixture_id, source_hash)
            if previous != source_hash:
                raise FixtureError(f"source hash mismatch for {fixture_id}")
    payload = [
        {"fixtureID": fixture_id, "sourceHash": sources[fixture_id]}
        for fixture_id in sorted(sources)
    ]
    return sha256_bytes(canonical_json(payload))


def source_slice(text: str, location: int, length: int) -> str:
    if location < 0 or length < 0:
        raise FixtureError("UTF-16 range values cannot be negative")
    encoded = text.encode("utf-16-le")
    start = location * 2
    end = (location + length) * 2
    if end > len(encoded):
        raise FixtureError(
            f"UTF-16 range {location}:{length} exceeds {len(encoded) // 2} units"
        )
    try:
        return encoded[start:end].decode("utf-16-le")
    except UnicodeDecodeError as error:
        raise FixtureError(
            f"UTF-16 range {location}:{length} splits a surrogate pair"
        ) from error


def utf16_length(text: str) -> int:
    return len(text.encode("utf-16-le")) // 2


def utf16_location(text: str, character_index: int) -> int:
    return utf16_length(text[:character_index])


def character_index_at_utf16_location(text: str, location: int) -> int:
    if location < 0:
        raise FixtureError("UTF-16 location cannot be negative")
    units = 0
    for index, character in enumerate(text):
        if units == location:
            return index
        units += utf16_length(character)
        if units > location:
            raise FixtureError("UTF-16 location splits a surrogate pair")
    if units == location:
        return len(text)
    raise FixtureError("UTF-16 location exceeds source length")


def normalized_key(value: Any) -> str:
    if not isinstance(value, str):
        return ""
    return "".join(character.lower() for character in value if character.isalnum())


def canonical_operation_kind(operation: dict[str, Any]) -> str:
    raw = operation.get("operationKind", operation.get("kind"))
    canonical = OPERATION_KIND_ALIASES.get(raw)
    if canonical is None:
        raise FixtureError(f"unknown operation kind: {raw!r}")
    return canonical


def canonical_disposition(operation: dict[str, Any]) -> str:
    raw = operation.get("disposition")
    if raw == "allowed":
        return "optional"
    if raw in CANONICAL_DISPOSITIONS:
        return raw
    if raw == "forbidden":
        raise FixtureError("forbidden edits are preservation constraints, not operations")
    raise FixtureError(f"unknown operation disposition: {raw!r}")


def canonical_asr_classification(annotation: dict[str, Any]) -> str:
    raw = annotation.get("classification")
    if raw is None:
        raw = annotation.get("kind")
    canonical = ASR_CLASSIFICATION_ALIASES.get(normalized_key(raw))
    if canonical is None:
        raise FixtureError(f"unknown ASR classification: {raw!r}")
    return canonical


def replace_utf16_range(
    source: str, location: int, length: int, replacement: str
) -> str:
    selected = source_slice(source, location, length)
    encoded = source.encode("utf-16-le")
    start = location * 2
    end = (location + length) * 2
    return (
        encoded[:start].decode("utf-16-le")
        + replacement
        + encoded[end:].decode("utf-16-le")
    )


def apply_operation_set(source: str, operations: Iterable[dict[str, Any]]) -> str:
    ordered = sorted(
        operations, key=lambda item: item["range"]["location"], reverse=True
    )
    result = source
    last_start = utf16_length(source) + 1
    for operation in ordered:
        location = operation["range"]["location"]
        length = operation["range"]["length"]
        if location + length > last_start:
            raise FixtureError("operation ranges overlap")
        selected = source_slice(source, location, length)
        if selected != operation.get("source"):
            raise FixtureError("operation source does not match")
        result = replace_utf16_range(
            result, location, length, operation.get("replacement", "")
        )
        last_start = location
    return result


def _lexical_atoms(value: str) -> list[str]:
    return re.findall(r"[\w]+|[^\w\s]", value, flags=re.UNICODE)


def safe_stage_diff_ledger(
    source: str,
    target: str,
    *,
    operation_kind: str,
    disposition: str,
    reject_ambiguous: bool = True,
    allow_insertions: bool = False,
) -> list[dict[str, Any]]:
    """Create a deterministic UTF-16 ledger only when exact replay is safe.

    The ledger is intentionally conservative: lexical reordering, unanchored
    insertion, and repeated ambiguous anchors are left for human review.
    """
    if operation_kind not in CANONICAL_OPERATION_KINDS:
        raise FixtureError(f"unknown operation kind: {operation_kind}")
    if disposition not in CANONICAL_DISPOSITIONS:
        raise FixtureError(f"invalid canonical disposition: {disposition}")
    if source == target:
        return []
    source_atoms = _lexical_atoms(source)
    target_atoms = _lexical_atoms(target)
    if (
        source_atoms != target_atoms
        and collections.Counter(source_atoms) == collections.Counter(target_atoms)
    ):
        raise FixtureError("stage diff appears to reorder lexical atoms")
    if reject_ambiguous:
        source_atom_counts = collections.Counter(source_atoms)
        target_atom_counts = collections.Counter(target_atoms)
        if any(
            count > 1 and target_atom_counts[atom] < count
            for atom, count in source_atom_counts.items()
            if any(character.isalnum() for character in atom)
        ):
            raise FixtureError("stage diff has an ambiguous repeated source anchor")

    matcher = difflib.SequenceMatcher(a=source, b=target, autojunk=False)
    operations: list[dict[str, Any]] = []
    for tag, start, end, replacement_start, replacement_end in matcher.get_opcodes():
        if tag == "equal":
            continue
        selected = source[start:end]
        replacement = target[replacement_start:replacement_end]
        if tag == "insert" and not allow_insertions:
            raise FixtureError("stage diff requires an unanchored insertion")
        if reject_ambiguous:
            if selected and source.count(selected) > 1:
                raise FixtureError("stage diff has an ambiguous repeated source anchor")
            if replacement and target.count(replacement) > 1 and not selected:
                raise FixtureError("stage diff has an ambiguous repeated insertion anchor")
        operation = {
            "operationKind": operation_kind,
            "range": {
                "location": utf16_location(source, start),
                "length": utf16_length(selected),
            },
            "source": selected,
            "sourceHash": sha256_text(selected),
            "replacement": replacement,
            "disposition": disposition,
        }
        operations.append(operation)
    if apply_operation_set(source, operations) != target:
        raise FixtureError("stage diff ledger does not replay to the target")
    return operations


def operation_effect_signature(
    source: str, operation: dict[str, Any]
) -> dict[str, Any]:
    """Canonicalize an operation by its actual source-to-result effect."""
    edited = apply_operation_set(source, [operation])
    edits = safe_stage_diff_ledger(
        source,
        edited,
        operation_kind=canonical_operation_kind(operation),
        disposition=canonical_disposition(operation),
        reject_ambiguous=False,
        allow_insertions=True,
    )
    result = {
        "operationKind": canonical_operation_kind(operation),
        "disposition": canonical_disposition(operation),
        "resultHash": sha256_text(edited),
        "edits": [
            {
                "range": edit["range"],
                "sourceHash": edit["sourceHash"],
                "replacementHash": sha256_text(edit["replacement"]),
            }
            for edit in edits
        ],
    }
    if any(key in operation for key in (
        "canonicalizerVersion", "bundleID", "parentOperationID", "activation",
        "glossaryHash",
    )):
        result.update({
            "canonicalizerVersion": operation.get(
                "canonicalizerVersion", CANONICALIZER_VERSION
            ),
            "snapshotHash": sha256_text(source),
            "expectedSourceHash": operation.get(
                "sourceHash", sha256_text(operation.get("source", ""))
            ),
            "glossaryHash": operation.get("glossaryHash"),
            "bundleID": operation.get("bundleID"),
            "parentOperationID": operation.get("parentOperationID"),
            "activation": operation.get("activation", "independent"),
        })
    return result


def length_framed_digest(domain: str, components: Iterable[str]) -> str:
    """Mirror SourceStableIdentity.digest exactly across Python and Swift."""
    framed = bytearray()
    for value in (domain, *components):
        encoded = value.encode("utf-8")
        framed.extend(len(encoded).to_bytes(8, byteorder="big", signed=False))
        framed.extend(encoded)
    return hashlib.sha256(framed).hexdigest()


def effective_glossary_terms(terms: Iterable[Any]) -> list[str]:
    result: list[str] = []
    for raw in list(terms)[:64]:
        if not isinstance(raw, str):
            continue
        term = raw.strip()
        if term and len(term) <= 128:
            result.append(term)
    return result


def canonical_glossary_hash(terms: Iterable[Any]) -> str:
    term_hashes = [sha256_text(term) for term in effective_glossary_terms(terms)]
    components = ["glossary-count", str(len(term_hashes))]
    for term_hash in term_hashes:
        components.extend(["glossary-term-sha256", term_hash])
    return length_framed_digest(GLOSSARY_IDENTITY_HASH_DOMAIN, components)


def runtime_operation_kind(operation: dict[str, Any]) -> str:
    return {
        "hesitationDeletion": "mandatoryHesitation",
        "repetitionDeletion": "exactRepetition",
        "discourseMarkerDeletion": "optionalDiscourse",
        "safeCapitalization": "capitalization",
    }.get(canonical_operation_kind(operation), canonical_operation_kind(operation))


def runtime_disposition(operation: dict[str, Any]) -> str:
    return "mandatory" if canonical_disposition(operation) == "required" else "optional"


def optional_identity_components(value: Any) -> list[str]:
    return ["absent"] if value is None else ["present", str(value)]


def canonical_operation_id(source: str, operation: dict[str, Any]) -> str:
    range_value = operation.get("range")
    if not isinstance(range_value, dict):
        raise FixtureError("operation range is required for canonical identity")
    location = range_value.get("location")
    length = range_value.get("length")
    if not isinstance(location, int) or not isinstance(length, int):
        raise FixtureError("operation range must contain integer location and length")
    expected_hash = operation.get(
        "sourceHash", sha256_text(operation.get("source", ""))
    )
    components = [
        sha256_text(source),
        operation.get("glossaryHash", canonical_glossary_hash([])),
        runtime_operation_kind(operation),
        runtime_disposition(operation),
        str(location),
        str(length),
        expected_hash,
        sha256_text(operation.get("replacement", "")),
        "bundle",
        *optional_identity_components(operation.get("bundleID")),
        "parent",
        *optional_identity_components(operation.get("parentOperationID")),
        operation.get("activation", "independent"),
        EFFECT_CANONICALIZER_VERSION,
    ]
    digest = length_framed_digest(OPERATION_ID_HASH_DOMAIN, components)
    return f"op-{digest[:24]}"


def canonical_bundle_id(
    source: str,
    primary: dict[str, Any],
) -> str:
    """Hash only lexical/structural parent identity, never child policy."""
    range_value = primary.get("range")
    if not isinstance(range_value, dict):
        raise FixtureError("primary range is required for bundle identity")
    tag = (
        "lexical-parent"
        if canonical_operation_kind(primary) in LEXICAL_DELETION_PRIMARY_KINDS
            or canonical_operation_kind(primary) == "abandonedStart"
        else "bounded-structural-parent"
    )
    components = [
        tag,
        sha256_text(source),
        primary.get("glossaryHash", canonical_glossary_hash([])),
        runtime_operation_kind(primary),
        runtime_disposition(primary),
        str(range_value.get("location")),
        str(range_value.get("length")),
        primary.get("sourceHash", sha256_text(primary.get("source", ""))),
        sha256_text(primary.get("replacement", "")),
        "independent",
        EFFECT_CANONICALIZER_VERSION,
    ]
    digest = length_framed_digest(BUNDLE_ID_HASH_DOMAIN, components)
    return f"bundle-{digest[:24]}"


def canonical_constraint_id(constraint: dict[str, Any]) -> str:
    signature = {
        "constraintKind": constraint.get("constraintKind", constraint.get("kind")),
        "range": constraint.get("range"),
        "sourceHash": constraint.get("sourceHash"),
        "expectedLiteralHash": sha256_text(
            constraint.get("expectedLiteral", constraint.get("source", ""))
        ),
    }
    digest = sha256_bytes(CONSTRAINT_ID_HASH_DOMAIN + canonical_json(signature))
    return f"preserve-{digest[:24]}"


def recording_key(raw_id: Any) -> str:
    if isinstance(raw_id, bytes):
        raw = raw_id
    else:
        raw = str(raw_id).encode("utf-8")
    return sha256_bytes(ID_HASH_DOMAIN + raw)


def atomic_write_json(path: Path, value: Any, private: bool = False) -> None:
    path.parent.mkdir(mode=0o700 if private else 0o755, parents=True, exist_ok=True)
    descriptor, temporary_name = tempfile.mkstemp(
        prefix=f".{path.name}.", dir=path.parent
    )
    try:
        with os.fdopen(descriptor, "w", encoding="utf-8") as handle:
            json.dump(value, handle, ensure_ascii=False, indent=2, sort_keys=False)
            handle.write("\n")
        if private:
            os.chmod(temporary_name, 0o600)
        os.replace(temporary_name, path)
    except Exception:
        try:
            os.unlink(temporary_name)
        except OSError:
            pass
        raise


def write_content_addressed_private(
    category: str, value: Any, *, suffix: str = ".json"
) -> tuple[str, Path]:
    payload = canonical_json(value)
    digest = sha256_bytes(payload)
    private_root = configured_private_root()
    directory = private_root / category / "sha256"
    directory.mkdir(mode=0o700, parents=True, exist_ok=True)
    for private_directory in (private_root, private_root / category, directory):
        os.chmod(private_directory, 0o700)
    path = directory / f"{digest}{suffix}"
    try:
        descriptor = os.open(path, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o400)
    except FileExistsError:
        if path.read_bytes() != payload:
            raise FixtureError(
                f"content-addressed private artifact hash collision: {digest}"
            )
        return digest, path
    try:
        with os.fdopen(descriptor, "wb") as handle:
            handle.write(payload)
        os.chmod(path, 0o400)
    except Exception:
        try:
            path.unlink()
        except OSError:
            pass
        raise
    return digest, path


def self_hashed(value: dict[str, Any], field: str = "selfHash") -> dict[str, Any]:
    result = copy.deepcopy(value)
    result.pop(field, None)
    result[field] = sha256_bytes(canonical_json(result))
    return result


def valid_self_hash(value: Any, field: str = "selfHash") -> bool:
    if not isinstance(value, dict) or not is_sha256(value.get(field)):
        return False
    expected = value[field]
    unsigned = copy.deepcopy(value)
    unsigned.pop(field, None)
    return sha256_bytes(canonical_json(unsigned)) == expected


def configured_private_root() -> Path:
    raw = os.environ.get("VOKL_PRIVATE_FIXTURES_PATH")
    return Path(raw).expanduser().resolve() if raw else DEFAULT_PRIVATE_ROOT.resolve()


def ensure_safe_private_output(path: Path, allow_unsafe: bool) -> None:
    if allow_unsafe:
        return
    resolved = path.expanduser().resolve()
    private_root = configured_private_root()
    if resolved != private_root and private_root not in resolved.parents:
        raise FixtureError(
            f"private output must be under {private_root}; set "
            "VOKL_PRIVATE_FIXTURES_PATH or pass --allow-unsafe-output explicitly"
        )


def reason_counts(reason_codes: str | None) -> dict[str, int]:
    return dict(
        sorted(collections.Counter(
            code for code in (reason_codes or "").split(",") if code
        ).items())
    )


def is_sha256(value: Any) -> bool:
    if not isinstance(value, str) or len(value) != 64:
        return False
    try:
        int(value, 16)
    except ValueError:
        return False
    return value == value.lower()


def validate_manifest(data: Any, label: str) -> list[str]:
    errors: list[str] = []
    if not isinstance(data, dict):
        return [f"{label}: manifest must be an object"]
    if data.get("manifestVersion") != SCHEMA_VERSION:
        errors.append(f"{label}: unsupported manifestVersion")
    cohorts = data.get("cohorts")
    if not isinstance(cohorts, list) or not cohorts:
        errors.append(f"{label}: cohorts must be a non-empty array")
        return errors
    fixture_ids: set[str] = set()
    record_keys: set[str] = set()
    corpus_ids: set[str] = set()
    for cohort_index, cohort in enumerate(cohorts):
        prefix = f"{label}: cohorts[{cohort_index}]"
        if not isinstance(cohort, dict):
            errors.append(f"{prefix} must be an object")
            continue
        corpus_id = cohort.get("corpusID")
        if not isinstance(corpus_id, str) or not corpus_id:
            errors.append(f"{prefix}.corpusID is required")
        elif corpus_id in corpus_ids:
            errors.append(f"{prefix}.corpusID is duplicated")
        else:
            corpus_ids.add(corpus_id)
        records = cohort.get("records")
        if not isinstance(records, list):
            errors.append(f"{prefix}.records must be an array")
            continue
        if cohort.get("expectedCount") != len(records):
            errors.append(f"{prefix}.expectedCount does not match records")
        for record_index, record in enumerate(records):
            item = f"{prefix}.records[{record_index}]"
            if not isinstance(record, dict):
                errors.append(f"{item} must be an object")
                continue
            fixture_id = record.get("fixtureID")
            key = record.get("recordingKey")
            if not isinstance(fixture_id, str) or not fixture_id:
                errors.append(f"{item}.fixtureID is required")
            elif fixture_id in fixture_ids:
                errors.append(f"{item}.fixtureID is duplicated")
            else:
                fixture_ids.add(fixture_id)
            if not is_sha256(key):
                errors.append(f"{item}.recordingKey must be a SHA-256 hex digest")
            elif key in record_keys:
                errors.append(f"{item}.recordingKey is duplicated")
            else:
                record_keys.add(key)
            if not isinstance(record.get("timestamp"), str):
                errors.append(f"{item}.timestamp is required")
    for group_index, group in enumerate(data.get("quarantine", [])):
        prefix = f"{label}: quarantine[{group_index}]"
        if not isinstance(group, dict) or not isinstance(group.get("records"), list):
            errors.append(f"{prefix}.records must be an array")
            continue
        records = group["records"]
        if group.get("expectedCount") != len(records):
            errors.append(f"{prefix}.expectedCount does not match records")
        for record_index, record in enumerate(records):
            item = f"{prefix}.records[{record_index}]"
            if not isinstance(record, dict):
                errors.append(f"{item} must be an object")
                continue
            fixture_id = record.get("fixtureID")
            key = record.get("recordingKey")
            if not isinstance(fixture_id, str) or not fixture_id:
                errors.append(f"{item}.fixtureID is required")
            elif fixture_id in fixture_ids:
                errors.append(f"{item}.fixtureID is duplicated")
            else:
                fixture_ids.add(fixture_id)
            if not is_sha256(key):
                errors.append(f"{item}.recordingKey must be a SHA-256 hex digest")
            elif key in record_keys:
                errors.append(f"{item}.recordingKey is duplicated")
            else:
                record_keys.add(key)
            if not isinstance(record.get("timestamp"), str):
                errors.append(f"{item}.timestamp is required")
    return errors


def validate_span(
    span: Any, source: str, label: str, require_replacement: bool = False
) -> list[str]:
    errors: list[str] = []
    if not isinstance(span, dict):
        return [f"{label} must be an object"]
    range_value = span.get("range")
    if not isinstance(range_value, dict):
        return [f"{label}.range must be an object"]
    location = range_value.get("location")
    length = range_value.get("length")
    if not isinstance(location, int) or not isinstance(length, int):
        return [f"{label}.range must contain integer location and length"]
    try:
        selected = source_slice(source, location, length)
    except FixtureError as error:
        return [f"{label}: {error}"]
    if span.get("source") != selected:
        errors.append(f"{label}.source does not match its UTF-16 range")
    if span.get("sourceHash") != sha256_text(selected):
        errors.append(f"{label}.sourceHash does not match its source")
    if require_replacement and not isinstance(span.get("replacement"), str):
        errors.append(f"{label}.replacement must be a string")
    return errors


def normalize_operation(
    operation: dict[str, Any], source: str, glossary_hash: str | None = None
) -> dict[str, Any]:
    normalized = copy.deepcopy(operation)
    normalized["operationKind"] = canonical_operation_kind(operation)
    normalized.pop("kind", None)
    normalized["disposition"] = canonical_disposition(operation)
    normalized["canonicalizerVersion"] = CANONICALIZER_VERSION
    normalized["glossaryHash"] = (
        glossary_hash
        if glossary_hash is not None
        else operation.get("glossaryHash", canonical_glossary_hash([]))
    )
    normalized.setdefault("bundleID", None)
    normalized.setdefault("parentOperationID", None)
    normalized.setdefault("activation", "independent")
    if normalized["activation"] == "mandatoryWithParent":
        normalized["activation"] = "withParent"
    normalized["operationID"] = canonical_operation_id(source, normalized)
    return normalized


def capitalization_bundle_operations(
    operation: dict[str, Any], source: str
) -> list[dict[str, Any]] | None:
    """Split a combined deletion/capitalization into a parent-bound bundle.

    Historical fixtures sometimes represented `delete cue + capitalize the next
    token` as a single replacement. Runtime v5 exposes only the deletion to the
    model and derives capitalization on the host, so fixtures must encode the
    two effects independently as well.
    """
    if operation.get("operationKind") not in CAPITALIZATION_BUNDLE_PRIMARY_KINDS:
        return None
    if operation.get("activation", "independent") != "independent":
        return None
    selected = operation.get("source")
    replacement = operation.get("replacement")
    range_value = operation.get("range")
    if (
        not isinstance(selected, str)
        or not isinstance(replacement, str)
        or not replacement
        or not isinstance(range_value, dict)
    ):
        return None

    replacement_length = len(replacement)
    if replacement_length >= len(selected):
        return None
    suffix = selected[-replacement_length:]
    if suffix == replacement or suffix.casefold() != replacement.casefold():
        return None
    differing = [
        index for index, pair in enumerate(zip(suffix, replacement))
        if pair[0] != pair[1]
    ]
    if differing != [0] or not suffix[0].islower() or not replacement[0].isupper():
        return None
    prefix = selected[:-replacement_length]
    if not prefix:
        return None

    location = range_value.get("location")
    length = range_value.get("length")
    if not isinstance(location, int) or not isinstance(length, int):
        return None
    if length != utf16_length(selected):
        return None

    primary = copy.deepcopy(operation)
    primary["range"] = {
        "location": location,
        "length": utf16_length(prefix),
    }
    primary["source"] = prefix
    primary["sourceHash"] = sha256_text(prefix)
    primary["replacement"] = ""
    primary["parentOperationID"] = None
    primary["activation"] = "independent"

    capitalization = {
        "operationKind": "safeCapitalization",
        "range": {
            "location": location + utf16_length(prefix),
            "length": utf16_length(suffix),
        },
        "source": suffix,
        "sourceHash": sha256_text(suffix),
        "replacement": replacement,
        "disposition": operation["disposition"],
        "canonicalizerVersion": CANONICALIZER_VERSION,
        "glossaryHash": operation.get(
            "glossaryHash", canonical_glossary_hash([])
        ),
        "bundleID": None,
        "parentOperationID": None,
        "activation": "withParent",
    }
    bundle_id = canonical_bundle_id(source, primary)
    primary["bundleID"] = bundle_id
    primary["operationID"] = canonical_operation_id(source, primary)
    capitalization["bundleID"] = bundle_id
    capitalization["parentOperationID"] = primary["operationID"]
    capitalization["operationID"] = canonical_operation_id(source, capitalization)
    return [primary, capitalization]


def lexical_deletion_bundle_operations(
    operation: dict[str, Any], source: str
) -> list[dict[str, Any]] | None:
    """Split cleanup into lexical parents and parent-activated host repairs.

    Public and private fixture annotations use the same effect model as the
    Swift runtime: hesitation, discourse, and repetition primaries own exact
    lexical atom ranges only. Punctuation, whitespace, and casing are derived
    effects and therefore cannot be selected or adjudicated independently.
    """
    if operation.get("operationKind") not in LEXICAL_DELETION_PRIMARY_KINDS:
        return None
    if operation.get("activation", "independent") != "independent":
        return None
    selected = operation.get("source")
    replacement = operation.get("replacement")
    range_value = operation.get("range")
    if (
        not isinstance(selected, str)
        or not isinstance(replacement, str)
        or not isinstance(range_value, dict)
        or not isinstance(range_value.get("location"), int)
        or range_value.get("length") != utf16_length(selected)
    ):
        return None

    source_atoms = list(ATOM_PATTERN.finditer(selected))
    target_atoms = list(ATOM_PATTERN.finditer(replacement))
    if not source_atoms:
        return None
    if operation["operationKind"] == "repetitionDeletion":
        if target_atoms:
            return None
        deleted_count = len(source_atoms)
    else:
        if len(target_atoms) >= len(source_atoms):
            return None
        deleted_count = len(source_atoms) - len(target_atoms)
        source_suffix = [
            match.group(0).casefold() for match in source_atoms[deleted_count:]
        ]
        target_values = [match.group(0).casefold() for match in target_atoms]
        if source_suffix != target_values:
            return None
    if deleted_count < 1:
        return None

    base_location = range_value["location"]
    primaries: list[dict[str, Any]] = []
    for match in source_atoms[:deleted_count]:
        literal = match.group(0)
        primary = copy.deepcopy(operation)
        primary["range"] = {
            "location": base_location + utf16_length(selected[:match.start()]),
            "length": utf16_length(literal),
        }
        primary["source"] = literal
        primary["sourceHash"] = sha256_text(literal)
        primary["replacement"] = ""
        primary["parentOperationID"] = None
        primary["activation"] = "independent"
        primary["bundleID"] = canonical_bundle_id(source, primary)
        primary["operationID"] = canonical_operation_id(source, primary)
        primaries.append(primary)

    def gaps(text: str, atoms: list[re.Match[str]]) -> list[tuple[int, int, str]]:
        result: list[tuple[int, int, str]] = []
        cursor = 0
        for atom in atoms:
            result.append((cursor, atom.start(), text[cursor:atom.start()]))
            cursor = atom.end()
        result.append((cursor, len(text), text[cursor:]))
        return result

    source_gaps = gaps(selected, source_atoms)
    target_gaps = gaps(replacement, target_atoms)
    derived: list[dict[str, Any]] = []
    for gap_index, (start, end, literal) in enumerate(source_gaps):
        if gap_index < deleted_count:
            desired = ""
        else:
            target_index = gap_index - deleted_count
            if target_index >= len(target_gaps):
                return None
            desired = target_gaps[target_index][2]
        if literal == desired:
            continue
        parent = primaries[min(gap_index, deleted_count - 1)]
        child = {
            "operationKind": "boundedNormalization",
            "range": {
                "location": base_location + utf16_length(selected[:start]),
                "length": utf16_length(literal),
            },
            "source": literal,
            "sourceHash": sha256_text(literal),
            "replacement": desired,
            "disposition": operation["disposition"],
            "canonicalizerVersion": CANONICALIZER_VERSION,
            "glossaryHash": operation.get(
                "glossaryHash", canonical_glossary_hash([])
            ),
            "bundleID": parent["bundleID"],
            "parentOperationID": parent["operationID"],
            "activation": "withParent",
        }
        child["operationID"] = canonical_operation_id(source, child)
        derived.append(child)

    for offset, (source_atom, target_atom) in enumerate(zip(
        source_atoms[deleted_count:], target_atoms
    )):
        old = source_atom.group(0)
        new = target_atom.group(0)
        if old == new:
            continue
        if old.casefold() != new.casefold():
            return None
        parent = primaries[-1]
        child = {
            "operationKind": "safeCapitalization",
            "range": {
                "location": base_location
                    + utf16_length(selected[:source_atom.start()]),
                "length": utf16_length(old),
            },
            "source": old,
            "sourceHash": sha256_text(old),
            "replacement": new,
            "disposition": operation["disposition"],
            "canonicalizerVersion": CANONICALIZER_VERSION,
            "glossaryHash": operation.get(
                "glossaryHash", canonical_glossary_hash([])
            ),
            "bundleID": parent["bundleID"],
            "parentOperationID": parent["operationID"],
            "activation": "withParent",
        }
        child["operationID"] = canonical_operation_id(source, child)
        derived.append(child)

    if (
        len(primaries) == 1
        and not derived
        and operation.get("bundleID") == primaries[0]["bundleID"]
    ):
        return None
    return primaries + derived


def preservation_constraint_from_forbidden(
    operation: dict[str, Any]
) -> dict[str, Any]:
    constraint = {
        "constraintKind": OPERATION_KIND_ALIASES.get(
            operation.get("operationKind", operation.get("kind")),
            operation.get("operationKind", operation.get("kind", "literal")),
        ),
        "range": copy.deepcopy(operation.get("range")),
        "source": operation.get("source"),
        "sourceHash": operation.get("sourceHash"),
        "expectedLiteral": operation.get("source"),
    }
    constraint["constraintID"] = canonical_constraint_id(constraint)
    return constraint


def normalize_preservation_constraint(
    constraint: dict[str, Any]
) -> dict[str, Any]:
    normalized = copy.deepcopy(constraint)
    normalized["constraintKind"] = normalized.pop(
        "kind", normalized.get("constraintKind", "literal")
    )
    normalized.setdefault("expectedLiteral", normalized.get("source", ""))
    normalized["constraintID"] = canonical_constraint_id(normalized)
    return normalized


def normalize_asr_annotation(annotation: dict[str, Any]) -> dict[str, Any]:
    normalized = copy.deepcopy(annotation)
    classification = canonical_asr_classification(annotation)
    normalized["classification"] = classification
    normalized.pop("kind", None)
    if "autoApplyEligible" not in normalized and "autoApply" in normalized:
        normalized["autoApplyEligible"] = normalized["autoApply"]
    normalized.pop("autoApply", None)
    for alias in ("suggestedReplacement", "proposedReplacement"):
        if "replacement" not in normalized and isinstance(normalized.get(alias), str):
            normalized["replacement"] = normalized[alias]
        normalized.pop(alias, None)
    if classification in {
        "confirmedError", "contextualRepair", "glossaryRepair",
        "engineEvidenceRepair",
    } and "replacement" not in normalized:
        expected = normalized.get("expectedLiteral")
        if isinstance(expected, str) and expected != normalized.get("source"):
            normalized["replacement"] = expected
    if classification == "preserveUncertain":
        normalized.pop("replacement", None)
        normalized.pop("suggestedReplacement", None)
        normalized.pop("proposedReplacement", None)
        normalized.setdefault("expectedLiteral", normalized.get("source", ""))
    return normalized


def bundled_operations_for_selection_inference(
    source: str, operations: list[dict[str, Any]]
) -> list[dict[str, Any]]:
    """Collapse each parent and its derived members into one replay edge."""
    children_by_parent: dict[str, list[dict[str, Any]]] = collections.defaultdict(list)
    for operation in operations:
        parent_id = operation.get("parentOperationID")
        if operation.get("activation") == "withParent" and isinstance(parent_id, str):
            children_by_parent[parent_id].append(operation)

    result: list[dict[str, Any]] = []
    for operation in operations:
        if operation.get("activation", "independent") != "independent":
            continue
        operation_id = operation.get("operationID")
        children = children_by_parent.get(operation_id, [])
        if not children:
            result.append(operation)
            continue
        members = [operation, *children]
        locations = [item["range"]["location"] for item in members]
        ends = [
            item["range"]["location"] + item["range"]["length"]
            for item in members
        ]
        start = min(locations)
        end = max(ends)
        selected = source_slice(source, start, end - start)
        local_members: list[dict[str, Any]] = []
        for member in members:
            local = copy.deepcopy(member)
            local["range"] = {
                "location": member["range"]["location"] - start,
                "length": member["range"]["length"],
            }
            local_members.append(local)
        composite = copy.deepcopy(operation)
        composite["range"] = {"location": start, "length": end - start}
        composite["source"] = selected
        composite["sourceHash"] = sha256_text(selected)
        composite["replacement"] = apply_operation_set(selected, local_members)
        result.append(composite)
    return result


def infer_selected_optional_ids(
    source: str,
    operations: list[dict[str, Any]],
    semantic_target: str,
    *,
    selectable_operation_ids: set[str] | None = None,
    pinned_operation_ids: set[str] | None = None,
) -> list[str]:
    operations = bundled_operations_for_selection_inference(source, operations)
    pinned_operation_ids = pinned_operation_ids or set()
    by_start: dict[int, list[tuple[int, dict[str, Any]]]] = collections.defaultdict(list)
    for operation in operations:
        operation_id = operation.get("operationID")
        is_required = operation.get("disposition") == "required"
        is_pinned = isinstance(operation_id, str) and operation_id in pinned_operation_ids
        is_selectable = (
            operation.get("disposition") == "optional"
            and isinstance(operation_id, str)
            and (
                selectable_operation_ids is None
                or operation_id in selectable_operation_ids
            )
        )
        if not is_required and not is_pinned and not is_selectable:
            continue
        effective_operation = copy.deepcopy(operation)
        if is_pinned:
            effective_operation["disposition"] = "required"
        range_value = operation.get("range", {})
        location = range_value.get("location")
        length = range_value.get("length")
        if not isinstance(location, int) or not isinstance(length, int) or length <= 0:
            raise FixtureError("operation selection inference requires non-empty ranges")
        start = character_index_at_utf16_location(source, location)
        end = character_index_at_utf16_location(source, location + length)
        if source[start:end] != operation.get("source"):
            raise FixtureError("operation source does not match during selection inference")
        by_start[start].append((end, effective_operation))

    def limited_union(
        values: Iterable[frozenset[str]],
    ) -> tuple[frozenset[str], ...]:
        unique: list[frozenset[str]] = []
        for value in values:
            if value not in unique:
                unique.append(value)
            if len(unique) == 2:
                break
        return tuple(unique)

    event_starts = sorted(by_start)

    def literal_transition(
        source_index: int, target_index: int
    ) -> tuple[tuple[int, int], None] | None:
        next_event_offset = bisect.bisect_right(event_starts, source_index)
        literal_end = (
            event_starts[next_event_offset]
            if next_event_offset < len(event_starts)
            else len(source)
        )
        literal = source[source_index:literal_end]
        if not literal or not semantic_target.startswith(literal, target_index):
            return None
        return ((literal_end, target_index + len(literal)), None)

    def transitions(
        state: tuple[int, int]
    ) -> list[tuple[tuple[int, int], str | None]]:
        source_index, target_index = state
        if source_index == len(source):
            return []
        candidates = by_start.get(source_index, [])
        required = [
            item for item in candidates
            if item[1].get("disposition") == "required"
        ]
        if required:
            if len(required) != 1:
                raise FixtureError("required operations share a source start")
            end, operation = required[0]
            replacement = operation.get("replacement", "")
            if not semantic_target.startswith(replacement, target_index):
                return []
            return [((end, target_index + len(replacement)), None)]

        result: list[tuple[tuple[int, int], str | None]] = []
        unchanged = literal_transition(source_index, target_index)
        if unchanged is not None:
            result.append(unchanged)
        for end, operation in candidates:
            if operation.get("disposition") != "optional":
                continue
            replacement = operation.get("replacement", "")
            if not semantic_target.startswith(replacement, target_index):
                continue
            operation_id = operation.get("operationID")
            if isinstance(operation_id, str):
                result.append(
                    ((end, target_index + len(replacement)), operation_id)
                )
        return result

    initial_state = (0, 0)
    memo: dict[tuple[int, int], tuple[frozenset[str], ...]] = {}
    stack: list[tuple[tuple[int, int], bool]] = [(initial_state, False)]
    while stack:
        state, expanded = stack.pop()
        if state in memo:
            continue
        source_index, target_index = state
        if source_index == len(source):
            memo[state] = (
                (frozenset(),) if target_index == len(semantic_target) else ()
            )
            continue
        edges = transitions(state)
        if not expanded:
            stack.append((state, True))
            for child, _ in edges:
                if child not in memo:
                    stack.append((child, False))
            continue
        missing = [child for child, _ in edges if child not in memo]
        if missing:
            stack.append((state, True))
            stack.extend((child, False) for child in missing)
            continue
        branches: list[frozenset[str]] = []
        for child, selected_id in edges:
            for suffix in memo[child]:
                branches.append(
                    suffix if selected_id is None else suffix | {selected_id}
                )
        memo[state] = limited_union(branches)

    matches = memo[initial_state]
    if not matches:
        raise FixtureError("optional operation selection has no replay solution")
    if len(matches) != 1:
        raise FixtureError("optional operation selection is ambiguous")
    return sorted(matches[0])


def activated_bundle_operations(
    operations: list[dict[str, Any]],
    initially_chosen: Iterable[dict[str, Any]],
) -> list[dict[str, Any]]:
    chosen = list(initially_chosen)
    chosen_ids = {
        operation.get("operationID") for operation in chosen
        if isinstance(operation.get("operationID"), str)
    }
    changed = True
    while changed:
        changed = False
        for operation in operations:
            operation_id = operation.get("operationID")
            parent_id = operation.get("parentOperationID")
            if (
                operation.get("activation") in {"withParent", "mandatoryWithParent"}
                and isinstance(operation_id, str)
                and operation_id not in chosen_ids
                and isinstance(parent_id, str)
                and parent_id in chosen_ids
            ):
                chosen.append(operation)
                chosen_ids.add(operation_id)
                changed = True
    return chosen


def annotation_eligible_operations(
    expected: dict[str, Any],
) -> list[dict[str, Any]]:
    """Return the candidate effects accepted by one proposal annotator.

    Approved gold and legacy fixtures do not retain candidate ballots, so their
    operation ledger remains fully active. Proposal-v2 fixtures retain the
    complete frozen candidate universe in ``operations``; only an explicit
    eligibility acceptance may influence that annotator's stage contract or
    local overlap validation.
    """
    operations = expected.get("operations", [])
    if not isinstance(operations, list):
        return []
    ballots = expected.get("candidateBallots")
    if not isinstance(ballots, dict):
        return operations
    return [
        operation for operation in operations
        if isinstance(operation, dict)
        and isinstance(operation.get("operationID"), str)
        and isinstance(ballots.get(operation["operationID"]), dict)
        and ballots[operation["operationID"]].get("eligibility") == "accept"
    ]


def annotation_applied_operations(
    expected: dict[str, Any],
) -> list[dict[str, Any]]:
    """Return operations that the annotation's stage contract actually applies.

    Eligibility is deliberately broader than application. An optional effect
    may be mechanically safe to offer while semantic selection rejects it, so
    safety-overlap validation must inspect the required/selected operation
    closure rather than every eligible candidate.
    """
    operations = annotation_eligible_operations(expected)
    selected_ids = {
        operation_id
        for field in (
            "selectedOptionalOperationIDs", "selectedASROperationIDs",
        )
        for operation_id in expected.get(field, [])
        if isinstance(operation_id, str)
    }
    chosen = [
        operation for operation in operations
        if (
            operation.get("disposition") == "required"
            and operation.get("activation", "independent") == "independent"
        )
        or operation.get("operationID") in selected_ids
    ]
    return activated_bundle_operations(operations, chosen)


def selected_optional_replays(
    expected: dict[str, Any], source: str
) -> bool:
    selected = expected.get("selectedOptionalOperationIDs")
    target = expected.get("stages", {}).get("semanticSelected")
    operations = annotation_eligible_operations(expected)
    if not isinstance(selected, list) or not isinstance(target, str):
        return False
    selected_set = set(selected)
    chosen = [
        operation for operation in operations
        if (
            operation.get("disposition") == "required"
            and operation.get("activation", "independent") == "independent"
        )
        or operation.get("operationID") in selected_set
    ]
    optional_ids = {
        operation.get("operationID") for operation in operations
        if operation.get("disposition") == "optional"
        and operation.get("operationKind") not in ASR_OPERATION_KINDS
        and operation.get("activation", "independent") == "independent"
        and operation.get("activation", "independent") == "independent"
    }
    if not selected_set <= optional_ids:
        return False
    try:
        return apply_operation_set(
            source, activated_bundle_operations(operations, chosen)
        ) == target
    except FixtureError:
        return False


def selected_asr_replays(expected: dict[str, Any], source: str) -> bool:
    selected_semantic = expected.get("selectedOptionalOperationIDs")
    selected_asr = expected.get("selectedASROperationIDs")
    target = expected.get("stages", {}).get("asrCorrected")
    operations = annotation_eligible_operations(expected)
    if (
        not isinstance(selected_semantic, list)
        or not isinstance(selected_asr, list)
        or not isinstance(target, str)
    ):
        return False
    semantic_set = set(selected_semantic)
    asr_set = set(selected_asr)
    eligible_asr_ids = {
        operation.get("operationID") for operation in operations
        if operation.get("disposition") == "optional"
        and operation.get("operationKind") in ASR_OPERATION_KINDS
    }
    if not asr_set <= eligible_asr_ids or semantic_set & asr_set:
        return False
    chosen = [
        operation for operation in operations
        if (
            operation.get("disposition") == "required"
            and operation.get("activation", "independent") == "independent"
        )
        or operation.get("operationID") in semantic_set
        or operation.get("operationID") in asr_set
    ]
    try:
        return apply_operation_set(
            source, activated_bundle_operations(operations, chosen)
        ) == target
    except FixtureError:
        return False


def normalize_expected_annotation(
    expected: dict[str, Any], source: str, *, allow_unresolved: bool = False,
    glossary_terms: Iterable[Any] | None = None,
) -> dict[str, Any]:
    normalized = copy.deepcopy(expected)
    raw_operations = expected.get("operations", [])
    if not isinstance(raw_operations, list):
        raise FixtureError("expected.operations must be an array")
    constraints = [
        normalize_preservation_constraint(item)
        for item in expected.get("preservationConstraints", [])
        if isinstance(item, dict)
    ]
    operations: list[dict[str, Any]] = []
    old_to_new_ids: dict[str, str] = {}
    for operation in raw_operations:
        if not isinstance(operation, dict):
            raise FixtureError("operation must be an object")
        if operation.get("disposition") == "forbidden":
            constraints.append(preservation_constraint_from_forbidden(operation))
            continue
        canonical = normalize_operation(
            operation,
            source,
            canonical_glossary_hash(glossary_terms)
                if glossary_terms is not None else None,
        )
        old_parent_id = operation.get("parentOperationID")
        if (
            canonical.get("activation") == "withParent"
            and isinstance(old_parent_id, str)
            and old_parent_id in old_to_new_ids
        ):
            canonical["parentOperationID"] = old_to_new_ids[old_parent_id]
            parent = next(
                (
                    item for item in operations
                    if item.get("operationID") == canonical["parentOperationID"]
                ),
                None,
            )
            if isinstance(parent, dict):
                canonical["bundleID"] = parent.get("bundleID")
            canonical["operationID"] = canonical_operation_id(source, canonical)
        expanded = lexical_deletion_bundle_operations(canonical, source)
        if expanded is None:
            expanded = capitalization_bundle_operations(canonical, source)
        canonical_operations = expanded or [canonical]
        old_id = operation.get("operationID")
        if isinstance(old_id, str):
            old_to_new_ids[old_id] = canonical_operations[0]["operationID"]
        operations.extend(canonical_operations)
    normalized["operations"] = operations
    candidate_ballots = expected.get("candidateBallots")
    if isinstance(candidate_ballots, dict):
        normalized["candidateBallots"] = {
            old_to_new_ids.get(operation_id, operation_id): copy.deepcopy(vote)
            for operation_id, vote in candidate_ballots.items()
            if isinstance(operation_id, str)
        }
    normalized["preservationConstraints"] = sorted(
        constraints, key=lambda item: canonical_json(item)
    )
    annotations = expected.get("asrAnnotations", [])
    if isinstance(annotations, list):
        normalized["asrAnnotations"] = [
            normalize_asr_annotation(item)
            for item in annotations if isinstance(item, dict)
        ]

    active_operations = annotation_eligible_operations(normalized)
    semantic_selectable_ids = {
        operation["operationID"] for operation in active_operations
        if operation.get("disposition") == "optional"
        and operation.get("operationKind") not in ASR_OPERATION_KINDS
        and operation.get("activation", "independent") == "independent"
    }
    asr_selectable_ids = {
        operation["operationID"] for operation in active_operations
        if operation.get("disposition") == "optional"
        and operation.get("operationKind") in ASR_OPERATION_KINDS
    }
    selected = expected.get("selectedOptionalOperationIDs")
    if isinstance(selected, list):
        normalized["selectedOptionalOperationIDs"] = [
            old_to_new_ids.get(item, item) for item in selected if isinstance(item, str)
        ]
    else:
        semantic_target = expected.get("stages", {}).get("semanticSelected")
        if not isinstance(semantic_target, str):
            semantic_target = expected.get("canonicalText")
        if not isinstance(semantic_target, str):
            raise FixtureError("cannot infer selected optional operations without a stage")
        try:
            normalized["selectedOptionalOperationIDs"] = infer_selected_optional_ids(
                source,
                active_operations,
                semantic_target,
                selectable_operation_ids=semantic_selectable_ids,
            )
        except FixtureError as error:
            if not allow_unresolved:
                raise
            normalized["selectedOptionalOperationIDs"] = None
            normalized["_selectedOptionalResolutionError"] = str(error)
    selected_asr = expected.get("selectedASROperationIDs")
    if isinstance(selected_asr, list):
        normalized["selectedASROperationIDs"] = [
            old_to_new_ids.get(item, item)
            for item in selected_asr if isinstance(item, str)
        ]
    else:
        asr_target = expected.get("stages", {}).get("asrCorrected")
        semantic_ids = normalized.get("selectedOptionalOperationIDs")
        if not isinstance(asr_target, str):
            raise FixtureError("cannot infer selected ASR operations without a stage")
        if not isinstance(semantic_ids, list):
            if not allow_unresolved:
                raise FixtureError("cannot infer ASR selection before semantic selection")
            normalized["selectedASROperationIDs"] = None
            normalized["_selectedASRResolutionError"] = (
                "semantic operation selection is unresolved"
            )
        else:
            try:
                normalized["selectedASROperationIDs"] = infer_selected_optional_ids(
                    source,
                    active_operations,
                    asr_target,
                    selectable_operation_ids=asr_selectable_ids,
                    pinned_operation_ids=set(semantic_ids),
                )
            except FixtureError as error:
                if not allow_unresolved:
                    raise
                normalized["selectedASROperationIDs"] = None
                normalized["_selectedASRResolutionError"] = str(error)
    return normalized


def normalize_fixture_annotation(fixture: dict[str, Any]) -> dict[str, Any]:
    normalized = copy.deepcopy(fixture)
    expected = normalized.get("expected")
    source = normalized.get("request", {}).get("sourceText")
    if isinstance(expected, dict) and isinstance(source, str):
        normalized["expected"] = normalize_expected_annotation(
            expected,
            source,
            glossary_terms=fixture.get("request", {}).get("glossaryTerms", []),
        )
    return normalized


def apply_required_operations(source: str, operations: list[dict[str, Any]]) -> str:
    required = [
        operation for operation in operations
        if operation.get("disposition") == "required"
        and operation.get("activation", "independent") == "independent"
    ]
    return apply_operation_set(
        source, activated_bundle_operations(operations, required)
    )


def without_punctuation_or_whitespace(value: str) -> str:
    return "".join(
        character for character in value
        if not character.isspace()
        and not unicodedata.category(character).startswith("P")
    )


def without_whitespace(value: str) -> str:
    return "".join(character for character in value if not character.isspace())


def formatting_content_signature(value: str) -> str:
    result: list[str] = []
    for index, character in enumerate(value):
        if character.isspace():
            continue
        category = unicodedata.category(character)
        if not category.startswith("P"):
            result.append(character)
            continue
        previous_is_word = index > 0 and (
            value[index - 1].isalnum() or value[index - 1] == "_"
        )
        next_is_word = index + 1 < len(value) and (
            value[index + 1].isalnum() or value[index + 1] == "_"
        )
        if previous_is_word and next_is_word:
            result.append(character)
    return "".join(result)


def ranges_intersect(first: dict[str, Any], second: dict[str, Any]) -> bool:
    first_range = first.get("range", {})
    second_range = second.get("range", {})
    first_start = first_range.get("location")
    first_length = first_range.get("length")
    second_start = second_range.get("location")
    second_length = second_range.get("length")
    if not all(
        isinstance(value, int)
        for value in (first_start, first_length, second_start, second_length)
    ):
        return False
    return max(first_start, second_start) < min(
        first_start + first_length, second_start + second_length
    )


def overlap_target_id(field: str, span: dict[str, Any]) -> str:
    """Return a stable, text-free identity for an overlap target."""
    expected_literal = span.get("expectedLiteral")
    signature = {
        "field": field,
        "range": span.get("range"),
        "sourceHash": span.get("sourceHash"),
        "expectedLiteralHash": (
            sha256_text(expected_literal)
            if isinstance(expected_literal, str) else None
        ),
    }
    digest = sha256_bytes(
        OVERLAP_TARGET_ID_HASH_DOMAIN + canonical_json(signature)
    )
    return f"span-{digest[:24]}"


def detected_operation_overlap_reasons(
    expected: dict[str, Any]
) -> list[dict[str, str]]:
    """Describe applied-operation safety intersections without annotated text."""
    reasons: dict[bytes, dict[str, str]] = {}
    eligible_operations = annotation_eligible_operations(expected)
    applied_operations = annotation_applied_operations(expected)
    for field, code in OVERLAP_REASON_CODES.items():
        operations = (
            eligible_operations
            if field in {"protectedSpans", "asrAnnotations"}
            else applied_operations
        )
        spans = expected.get(field, [])
        if not isinstance(spans, list):
            continue
        for operation in operations:
            if not isinstance(operation, dict):
                continue
            operation_id = operation.get("operationID")
            if not isinstance(operation_id, str):
                continue
            for span in spans:
                if not isinstance(span, dict):
                    continue
                if (
                    field == "asrAnnotations"
                    and span.get("classification") != "preserveUncertain"
                ):
                    continue
                if not ranges_intersect(operation, span):
                    continue
                reason = {
                    "code": code,
                    "operationID": operation_id,
                    "targetField": field,
                    "targetID": overlap_target_id(field, span),
                }
                reasons[canonical_json(reason)] = reason
    return [reasons[key] for key in sorted(reasons)]


def validate_declared_overlap_reasons(
    value: Any, label: str
) -> tuple[list[str], list[dict[str, str]]]:
    errors: list[str] = []
    if value is None:
        return errors, []
    if not isinstance(value, list):
        return [f"{label} must be an array"], []
    valid: list[dict[str, str]] = []
    seen: set[bytes] = set()
    valid_codes = set(OVERLAP_REASON_CODES.values())
    for index, reason in enumerate(value):
        item = f"{label}[{index}]"
        if not isinstance(reason, dict):
            errors.append(f"{item} must be an object")
            continue
        if set(reason) != OVERLAP_REASON_FIELDS:
            errors.append(f"{item} must contain only canonical overlap fields")
            continue
        if reason.get("code") not in valid_codes:
            errors.append(f"{item}.code is invalid")
            continue
        operation_id = reason.get("operationID")
        target_field = reason.get("targetField")
        target_id = reason.get("targetID")
        if not isinstance(operation_id, str) or not re.fullmatch(
            r"op-[0-9a-f]{24}", operation_id
        ):
            errors.append(f"{item}.operationID is invalid")
            continue
        if target_field not in OVERLAP_REASON_CODES:
            errors.append(f"{item}.targetField is invalid")
            continue
        if reason["code"] != OVERLAP_REASON_CODES[target_field]:
            errors.append(f"{item}.code does not match targetField")
            continue
        if not isinstance(target_id, str) or not re.fullmatch(
            r"span-[0-9a-f]{24}", target_id
        ):
            errors.append(f"{item}.targetID is invalid")
            continue
        key = canonical_json(reason)
        if key in seen:
            errors.append(f"{item} is duplicated")
            continue
        seen.add(key)
        valid.append(reason)
    return errors, sorted(valid, key=canonical_json)


def validate_gold_contract(
    expected: dict[str, Any], source: str, operations: list[dict[str, Any]], label: str
) -> list[str]:
    errors: list[str] = []
    operations = annotation_eligible_operations(expected)
    stages = expected.get("stages")
    if not isinstance(stages, dict):
        return [f"{label}.stages must be an object"]
    for stage_name in STAGE_NAMES:
        if not isinstance(stages.get(stage_name), str):
            errors.append(f"{label}.stages.{stage_name} must be a string")
    if errors:
        return errors

    try:
        applied = apply_required_operations(source, operations)
        if stages["mandatoryBaseline"] != applied:
            errors.append(
                f"{label}.stages.mandatoryBaseline is not the result of required operations"
            )
    except FixtureError as error:
        errors.append(f"{label}.operations: {error}")

    optional_ids = {
        operation.get("operationID") for operation in operations
        if operation.get("disposition") == "optional"
        and operation.get("operationKind") not in ASR_OPERATION_KINDS
    }
    selected_ids = expected.get("selectedOptionalOperationIDs")
    if not isinstance(selected_ids, list) or not all(
        isinstance(value, str) for value in selected_ids
    ):
        errors.append(f"{label}.selectedOptionalOperationIDs must be a string array")
    else:
        if len(selected_ids) != len(set(selected_ids)):
            errors.append(f"{label}.selectedOptionalOperationIDs contains duplicates")
        unknown = sorted(set(selected_ids) - optional_ids)
        if unknown:
            errors.append(
                f"{label}.selectedOptionalOperationIDs contains non-optional IDs: "
                + ", ".join(unknown)
            )
        try:
            selected_operations = [
                operation for operation in operations
                if (
                    operation.get("disposition") == "required"
                    and operation.get("activation", "independent") == "independent"
                )
                or operation.get("operationID") in set(selected_ids)
            ]
            semantic = apply_operation_set(
                source,
                activated_bundle_operations(operations, selected_operations),
            )
            if stages["semanticSelected"] != semantic:
                errors.append(
                    f"{label}.stages.semanticSelected is not the replayed selected ledger"
                )
        except FixtureError as error:
            errors.append(f"{label}.selectedOptionalOperationIDs: {error}")

    eligible_asr_ids = {
        operation.get("operationID") for operation in operations
        if operation.get("disposition") == "optional"
        and operation.get("operationKind") in ASR_OPERATION_KINDS
    }
    selected_asr_ids = expected.get("selectedASROperationIDs")
    if not isinstance(selected_asr_ids, list) or not all(
        isinstance(value, str) for value in selected_asr_ids
    ):
        errors.append(f"{label}.selectedASROperationIDs must be a string array")
    else:
        if len(selected_asr_ids) != len(set(selected_asr_ids)):
            errors.append(f"{label}.selectedASROperationIDs contains duplicates")
        unknown_asr = sorted(set(selected_asr_ids) - eligible_asr_ids)
        if unknown_asr:
            errors.append(
                f"{label}.selectedASROperationIDs contains ineligible IDs: "
                + ", ".join(unknown_asr)
            )
        if isinstance(selected_ids, list) and set(selected_ids) & set(selected_asr_ids):
            errors.append(
                f"{label}.selected ASR and semantic operation IDs must be disjoint"
            )
        try:
            asr_operations = [
                operation for operation in operations
                if (
                    operation.get("disposition") == "required"
                    and operation.get("activation", "independent") == "independent"
                )
                or (
                    isinstance(selected_ids, list)
                    and operation.get("operationID") in set(selected_ids)
                )
                or operation.get("operationID") in set(selected_asr_ids)
            ]
            asr_result = apply_operation_set(
                source,
                activated_bundle_operations(operations, asr_operations),
            )
            if stages["asrCorrected"] != asr_result:
                errors.append(
                    f"{label}.stages.asrCorrected is not the replayed ASR ledger"
                )
        except FixtureError as error:
            errors.append(f"{label}.selectedASROperationIDs: {error}")

    if formatting_content_signature(stages["asrCorrected"]) != (
        formatting_content_signature(stages["formattedFinal"])
    ):
        errors.append(
            f"{label}.stages.formattedFinal changes lexical, casing, symbolic, "
            "or intraword-punctuation content"
        )

    if expected.get("canonicalText") != stages["formattedFinal"]:
        errors.append(f"{label}.canonicalText must equal stages.formattedFinal")

    variants = expected.get("allowedFinalVariants")
    if not isinstance(variants, dict):
        errors.append(f"{label}.allowedFinalVariants must be an object")
    else:
        formatted = stages["formattedFinal"]
        protected_value = expected.get("protectedSpans", [])
        semantic_value = expected.get("semanticUnits", [])
        asr_value = expected.get("asrAnnotations", [])
        protected = protected_value if isinstance(protected_value, list) else []
        semantic = semantic_value if isinstance(semantic_value, list) else []
        asr = asr_value if isinstance(asr_value, list) else []
        for variant_kind in ("punctuation", "paragraphing"):
            values = variants.get(variant_kind)
            if not isinstance(values, list) or not all(
                isinstance(value, str) for value in values
            ):
                errors.append(
                    f"{label}.allowedFinalVariants.{variant_kind} must be a string array"
                )
                continue
            if len(values) != len(set(values)):
                errors.append(
                    f"{label}.allowedFinalVariants.{variant_kind} contains duplicates"
                )
            for index, value in enumerate(values):
                item = f"{label}.allowedFinalVariants.{variant_kind}[{index}]"
                if value == formatted:
                    errors.append(f"{item} duplicates stages.formattedFinal")
                if variant_kind == "punctuation":
                    if without_punctuation_or_whitespace(value) != (
                        without_punctuation_or_whitespace(formatted)
                    ):
                        errors.append(f"{item} changes lexical or symbolic content")
                elif without_whitespace(value) != without_whitespace(formatted):
                    errors.append(f"{item} changes more than paragraph whitespace")
                for span in [*protected, *semantic]:
                    if isinstance(span, dict) and not literal_preserved(value, span):
                        errors.append(f"{item} does not preserve an annotated literal")
                for span in asr:
                    if isinstance(span, dict) and not asr_literal_preserved(value, span):
                        errors.append(f"{item} does not preserve an annotated ASR result")

    fallbacks = expected.get("fallbackExpectations")
    if not isinstance(fallbacks, dict):
        errors.append(f"{label}.fallbackExpectations must be an object")
    else:
        unknown = sorted(set(fallbacks) - set(FALLBACK_SCENARIOS))
        if unknown:
            errors.append(
                f"{label}.fallbackExpectations has unknown scenarios: {', '.join(unknown)}"
            )
        for scenario in FALLBACK_SCENARIOS:
            item = fallbacks.get(scenario)
            prefix = f"{label}.fallbackExpectations.{scenario}"
            if not isinstance(item, dict):
                errors.append(f"{prefix} must be an object")
                continue
            if item.get("behavior") not in FALLBACK_BEHAVIORS:
                errors.append(f"{prefix}.behavior is invalid")
            if not isinstance(item.get("expectedText"), str):
                errors.append(f"{prefix}.expectedText must be a string")
            if scenario in MANDATORY_BASELINE_FALLBACKS:
                if item.get("behavior") != "mandatoryBaseline":
                    errors.append(f"{prefix}.behavior must be mandatoryBaseline")
                if item.get("expectedText") != stages["mandatoryBaseline"]:
                    errors.append(
                        f"{prefix}.expectedText must equal stages.mandatoryBaseline"
                    )
            elif item.get("behavior") != (
                "successfulChunksPlusMandatoryBaselineForFailedChunks"
            ):
                errors.append(
                    f"{prefix}.behavior must preserve successful chunks and use the "
                    "mandatory baseline for failed chunks"
                )
    return errors


def validate_fixture(fixture: Any, label: str) -> list[str]:
    errors: list[str] = []
    if not isinstance(fixture, dict):
        return [f"{label} must be an object"]
    fixture_id = fixture.get("fixtureID")
    if not isinstance(fixture_id, str) or not fixture_id:
        errors.append(f"{label}.fixtureID is required")
    request = fixture.get("request")
    if not isinstance(request, dict):
        return errors + [f"{label}.request must be an object"]
    source = request.get("sourceText")
    if not isinstance(source, str):
        return errors + [f"{label}.request.sourceText must be a string"]
    if fixture.get("sourceHash") != sha256_text(source):
        errors.append(f"{label}.sourceHash does not match request.sourceText")
    if request.get("mode") not in {"general", "prompt", "creativeProse"}:
        errors.append(f"{label}.request.mode is invalid")
    approval = fixture.get("approval")
    if not isinstance(approval, dict) or approval.get("status") not in VALID_APPROVALS:
        errors.append(f"{label}.approval.status is invalid")

    expected = fixture.get("expected")
    if expected is None:
        if isinstance(approval, dict) and approval.get("status") == "approved":
            errors.append(f"{label}: approved fixtures require expected output")
        return errors
    if not isinstance(expected, dict):
        return errors + [f"{label}.expected must be an object or null"]
    is_approved = isinstance(approval, dict) and approval.get("status") == "approved"
    try:
        effective_expected = normalize_expected_annotation(expected, source)
    except FixtureError as error:
        errors.append(f"{label}.expected cannot be normalized: {error}")
        effective_expected = expected
    operations = effective_expected.get("operations")
    if not isinstance(operations, list):
        return errors + [f"{label}.expected.operations must be an array"]
    operation_ids: set[str] = set()
    for index, operation in enumerate(operations):
        item = f"{label}.expected.operations[{index}]"
        errors.extend(validate_span(operation, source, item, require_replacement=True))
        if isinstance(operation, dict):
            operation_id = operation.get("operationID")
            if not isinstance(operation_id, str) or not operation_id:
                errors.append(f"{item}.operationID is required")
            elif operation_id in operation_ids:
                errors.append(f"{item}.operationID is duplicated")
            else:
                operation_ids.add(operation_id)
            if operation.get("disposition") not in CANONICAL_DISPOSITIONS:
                errors.append(f"{item}.disposition is invalid")
            kind = operation.get("operationKind")
            if kind not in CANONICAL_OPERATION_KINDS:
                errors.append(f"{item}.operationKind is invalid")
            has_versioned_identity = any(key in operation for key in (
                "canonicalizerVersion", "bundleID", "parentOperationID", "activation",
                "glossaryHash",
            ))
            if has_versioned_identity:
                if operation.get("canonicalizerVersion") != CANONICALIZER_VERSION:
                    errors.append(f"{item}.canonicalizerVersion is unsupported")
                if operation.get("activation") not in {
                    "independent", "withParent",
                    "withParentAfterSelectedSentencePrefix"
                }:
                    errors.append(f"{item}.activation is invalid")
                parent = operation.get("parentOperationID")
                if parent is not None and not isinstance(parent, str):
                    errors.append(f"{item}.parentOperationID must be a string or null")
                bundle = operation.get("bundleID")
                if bundle is not None and not isinstance(bundle, str):
                    errors.append(f"{item}.bundleID must be a string or null")
                glossary_hash = operation.get("glossaryHash")
                if glossary_hash is not None and not is_sha256(glossary_hash):
                    errors.append(f"{item}.glossaryHash must be SHA-256 or null")
            try:
                if operation_id != canonical_operation_id(source, operation):
                    errors.append(f"{item}.operationID is not canonical")
            except FixtureError as error:
                errors.append(f"{item}: {error}")

    operations_by_id = {
        operation.get("operationID"): operation for operation in operations
        if isinstance(operation, dict)
        and isinstance(operation.get("operationID"), str)
    }
    candidate_ballots = effective_expected.get("candidateBallots")
    if candidate_ballots is not None:
        if not isinstance(candidate_ballots, dict):
            errors.append(f"{label}.expected.candidateBallots must be an object")
        else:
            for operation_id, ballot in candidate_ballots.items():
                item = f"{label}.expected.candidateBallots[{operation_id!r}]"
                if not isinstance(operation_id, str) or not operation_id:
                    errors.append(f"{item} operation ID is invalid")
                    continue
                if not isinstance(ballot, dict):
                    errors.append(f"{item} must be an object")
                    continue
                if set(ballot) != {"eligibility", "selection"}:
                    errors.append(
                        f"{item} must contain exactly eligibility and selection"
                    )
                    continue
                eligibility = ballot.get("eligibility")
                selection = ballot.get("selection")
                if eligibility not in VALID_BALLOT_DECISIONS:
                    errors.append(f"{item}.eligibility is invalid")
                if selection not in VALID_BALLOT_DECISIONS:
                    errors.append(f"{item}.selection is invalid")
                operation = operations_by_id.get(operation_id)
                if isinstance(operation, dict):
                    if (
                        (
                            operation.get("disposition") == "required"
                            or operation.get("activation") == "withParent"
                            or operation.get("operationKind") == "safeCapitalization"
                        )
                        and selection != "abstain"
                    ):
                        errors.append(
                            f"{item}.selection must abstain for non-selectable effects"
                        )
                    if selection == "accept" and eligibility != "accept":
                        errors.append(
                            f"{item}.selection cannot accept an ineligible effect"
                        )
    for index, operation in enumerate(operations):
        if not isinstance(operation, dict):
            continue
        item = f"{label}.expected.operations[{index}]"
        activation = operation.get("activation", "independent")
        parent_id = operation.get("parentOperationID")
        bundle_id = operation.get("bundleID")
        if activation == "independent":
            if parent_id is not None:
                errors.append(f"{item}.independent operation cannot have a parent")
            continue
        parent = operations_by_id.get(parent_id)
        if not isinstance(parent, dict):
            errors.append(f"{item}.parentOperationID does not resolve")
            continue
        if operation.get("operationKind") not in {
            "safeCapitalization", "boundedNormalization"
        }:
            errors.append(
                f"{item}.derived bundle member must be host-safe formatting"
            )
        if not isinstance(bundle_id, str) or bundle_id != parent.get("bundleID"):
            errors.append(f"{item}.bundleID must match its parent")
        if parent.get("activation", "independent") != "independent":
            errors.append(f"{item}.parent must be an independent primary operation")
        if operation.get("disposition") != parent.get("disposition"):
            errors.append(f"{item}.disposition must match its parent")

    if is_approved:
        raw_operations = expected.get("operations", [])
        for index, operation in enumerate(raw_operations):
            item = f"{label}.expected.operations[{index}]"
            if not isinstance(operation, dict):
                continue
            if "operationKind" not in operation or "kind" in operation:
                errors.append(f"{item} must use canonical operationKind only")
            if operation.get("disposition") not in CANONICAL_DISPOSITIONS:
                errors.append(f"{item} must use a canonical disposition")
            for field in (
                "canonicalizerVersion", "bundleID", "parentOperationID",
                "activation",
            ):
                if field not in operation:
                    errors.append(f"{item}.{field} is required")
        if "preservationConstraints" not in expected:
            errors.append(f"{label}.expected.preservationConstraints is required")
        if "selectedOptionalOperationIDs" not in expected:
            errors.append(
                f"{label}.expected.selectedOptionalOperationIDs is required"
            )
        if "selectedASROperationIDs" not in expected:
            errors.append(f"{label}.expected.selectedASROperationIDs is required")

    for field in (
        "protectedSpans", "semanticUnits", "asrAnnotations",
        "preservationConstraints",
    ):
        spans = effective_expected.get(field, [])
        if not isinstance(spans, list):
            errors.append(f"{label}.expected.{field} must be an array")
            continue
        for index, span in enumerate(spans):
            errors.extend(validate_span(span, source, f"{label}.expected.{field}[{index}]"))
            if field == "preservationConstraints" and isinstance(span, dict):
                if not isinstance(span.get("constraintID"), str):
                    errors.append(
                        f"{label}.expected.{field}[{index}].constraintID is required"
                    )
                elif span.get("constraintID") != canonical_constraint_id(span):
                    errors.append(
                        f"{label}.expected.{field}[{index}].constraintID is not canonical"
                    )
                if not isinstance(span.get("constraintKind"), str):
                    errors.append(
                        f"{label}.expected.{field}[{index}].constraintKind is required"
                    )
            if field == "asrAnnotations" and isinstance(span, dict):
                classification = span.get("classification")
                if classification not in CANONICAL_ASR_CLASSIFICATIONS:
                    errors.append(
                        f"{label}.expected.{field}[{index}].classification is invalid"
                    )
                if is_approved and any(
                    alias in span for alias in (
                        "suggestedReplacement", "proposedReplacement", "autoApply"
                    )
                ):
                    errors.append(
                        f"{label}.expected.{field}[{index}] must use canonical ASR fields only"
                    )
                if is_approved and "kind" in span:
                    errors.append(
                        f"{label}.expected.{field}[{index}] must use classification only"
                    )

    detected_overlap_reasons = detected_operation_overlap_reasons(
        effective_expected
    )
    declared_value = (
        approval.get("quarantineReasons") if isinstance(approval, dict) else None
    )
    has_declared_reasons = (
        isinstance(approval, dict) and "quarantineReasons" in approval
    )
    declared_errors, declared_overlap_reasons = validate_declared_overlap_reasons(
        declared_value, f"{label}.approval.quarantineReasons"
    )
    errors.extend(declared_errors)
    approval_status = approval.get("status") if isinstance(approval, dict) else None
    if approval_status == "quarantined":
        if not declared_errors and declared_overlap_reasons != detected_overlap_reasons:
            errors.append(
                f"{label}.approval.quarantineReasons must exactly match detected "
                "operation overlaps"
            )
    else:
        if has_declared_reasons:
            errors.append(
                f"{label}.approval.quarantineReasons is allowed only for quarantined "
                "fixtures"
            )
        for reason in detected_overlap_reasons:
            errors.append(
                f"{label}.expected.operations operation {reason['operationID']} "
                "intersects a protected or preservation span "
                f"({reason['targetField']} target {reason['targetID']})"
            )

    canonical = expected.get("canonicalText")
    if not isinstance(canonical, str):
        errors.append(f"{label}.expected.canonicalText must be a string")
    has_gold_contract = any(
        field in expected
        for field in ("stages", "allowedFinalVariants", "fallbackExpectations")
    )
    if is_approved or has_gold_contract:
        errors.extend(validate_gold_contract(
            effective_expected, source, operations, f"{label}.expected"
        ))
    elif isinstance(canonical, str):
        try:
            applied = apply_required_operations(
                source, annotation_eligible_operations(effective_expected)
            )
            if applied != canonical:
                errors.append(
                    f"{label}.expected.canonicalText is not the result of required operations"
                )
        except FixtureError as error:
            errors.append(f"{label}.expected.operations: {error}")
    if is_approved:
        formatted = effective_expected.get("stages", {}).get("formattedFinal")
        if isinstance(formatted, str):
            for field in ("protectedSpans", "semanticUnits"):
                spans = effective_expected.get(field, [])
                if not isinstance(spans, list):
                    continue
                for index, span in enumerate(spans):
                    if isinstance(span, dict) and not literal_preserved(
                        formatted, span
                    ):
                        errors.append(
                            f"{label}.expected.{field}[{index}] expected literal "
                            "is absent from stages.formattedFinal"
                        )
            asr_annotations = effective_expected.get("asrAnnotations", [])
            if isinstance(asr_annotations, list):
                for index, annotation in enumerate(asr_annotations):
                    if not isinstance(annotation, dict):
                        continue
                    expected_asr_literal = asr_expected_literal(annotation)
                    if expected_asr_literal is None:
                        errors.append(
                            f"{label}.expected.asrAnnotations[{index}] repair "
                            "annotation requires canonical replacement"
                        )
                    elif expected_asr_literal not in formatted:
                        errors.append(
                            f"{label}.expected.asrAnnotations[{index}] expected ASR "
                            "literal is absent from stages.formattedFinal"
                        )
        expected_gold_hash = sha256_bytes(canonical_json(expected))
        if approval.get("goldHash") != expected_gold_hash:
            errors.append(f"{label}.approval.goldHash does not match expected annotation")
        if not approval.get("reviewers"):
            errors.append(f"{label}: approved fixtures require at least one reviewer")
    return errors


def validate_corpus(data: Any, label: str) -> list[str]:
    errors: list[str] = []
    if not isinstance(data, dict):
        return [f"{label}: corpus must be an object"]
    if data.get("schemaVersion") != SCHEMA_VERSION:
        errors.append(f"{label}: unsupported schemaVersion")
    if not isinstance(data.get("corpusID"), str):
        errors.append(f"{label}.corpusID is required")
    if data.get("privacy") not in {"synthetic", "private", "anonymized"}:
        errors.append(f"{label}.privacy is invalid")
    fixtures = data.get("fixtures")
    if not isinstance(fixtures, list):
        return errors + [f"{label}.fixtures must be an array"]
    seen: set[str] = set()
    for index, fixture in enumerate(fixtures):
        item = f"{label}.fixtures[{index}]"
        errors.extend(validate_fixture(fixture, item))
        if isinstance(fixture, dict) and isinstance(fixture.get("fixtureID"), str):
            if fixture["fixtureID"] in seen:
                errors.append(f"{item}.fixtureID is duplicated")
            seen.add(fixture["fixtureID"])

        if (
            data.get("proposalVersion") == PROPOSAL_VERSION
            and data.get("participantRole") in {"editor", "reviewer"}
            and isinstance(fixture, dict)
        ):
            try:
                normalized_fixture = normalize_fixture_annotation(fixture)
            except FixtureError:
                continue
            expected = normalized_fixture.get("expected")
            if not isinstance(expected, dict):
                continue
            operations = expected.get("operations")
            ballots = expected.get("candidateBallots")
            if not isinstance(operations, list) or not isinstance(ballots, dict):
                errors.append(
                    f"{item}: bound editor/reviewer proposals require complete "
                    "candidate ballots"
                )
                continue
            operation_ids = {
                operation.get("operationID") for operation in operations
                if isinstance(operation, dict)
                and isinstance(operation.get("operationID"), str)
            }
            if set(ballots) != operation_ids:
                errors.append(
                    f"{item}: candidate ballots must exactly cover the proposal's "
                    "operation universe"
                )
            selected_ids = set(
                expected.get("selectedOptionalOperationIDs", [])
                if isinstance(expected.get("selectedOptionalOperationIDs"), list)
                else []
            )
            selected_ids.update(
                expected.get("selectedASROperationIDs", [])
                if isinstance(expected.get("selectedASROperationIDs"), list)
                else []
            )
            ballot_selected_ids = {
                operation_id for operation_id, ballot in ballots.items()
                if isinstance(ballot, dict)
                and ballot.get("eligibility") == "accept"
                and ballot.get("selection") == "accept"
            }
            if selected_ids != ballot_selected_ids:
                errors.append(
                    f"{item}: selected operation IDs must exactly match accepted "
                    "eligibility/selection ballots"
                )
            if any(
                isinstance(ballot, dict)
                and ballot.get("selection") == "accept"
                and ballot.get("eligibility") != "accept"
                for ballot in ballots.values()
            ):
                errors.append(
                    f"{item}: a selected candidate must also be eligibility-accepted"
                )
    return errors


def command_validate(args: argparse.Namespace) -> int:
    errors: list[str] = []
    for raw_path in args.files:
        path = Path(raw_path)
        data = load_json(path)
        if isinstance(data, dict) and "manifestVersion" in data:
            errors.extend(validate_manifest(data, str(path)))
        else:
            errors.extend(validate_corpus(data, str(path)))
    if errors:
        for error in errors:
            print(error, file=sys.stderr)
        return 1
    print(f"validated {len(args.files)} fixture file(s)")
    return 0


def open_recordings_read_only(path: Path) -> sqlite3.Connection:
    if not path.is_file():
        raise FixtureError(f"database does not exist: {path}")
    uri = f"file:{quote(str(path.resolve()))}?mode=ro"
    connection = sqlite3.connect(uri, uri=True)
    connection.row_factory = sqlite3.Row
    connection.execute("PRAGMA query_only=ON")
    columns = {
        row[1] for row in connection.execute("PRAGMA table_info(recordings)")
    }
    required = {
        "id", "timestamp", "engineTranscription", "deterministicTranscription",
        "semanticCandidate", "transcription", "semanticEditingMode",
        "semanticPromptVersion", "semanticEditingOutcome",
        "semanticEditingReasonCodes", "engineConfidence",
    }
    missing = sorted(required - columns)
    if missing:
        connection.close()
        raise FixtureError(f"recordings database lacks columns: {', '.join(missing)}")
    return connection


def selected_manifest_cohort(manifest: dict[str, Any], corpus_id: str) -> dict[str, Any]:
    for cohort in manifest.get("cohorts", []):
        if cohort.get("corpusID") == corpus_id:
            return cohort
    raise FixtureError(f"manifest has no cohort named {corpus_id}")


def decoded_json_column(value: Any) -> Any | None:
    if value is None:
        return None
    if isinstance(value, memoryview):
        value = value.tobytes()
    if isinstance(value, bytes):
        try:
            value = value.decode("utf-8")
        except UnicodeDecodeError:
            return None
    if not isinstance(value, str):
        return None
    try:
        return json.loads(value)
    except (json.JSONDecodeError, TypeError):
        return None


def imported_fixture(
    record: dict[str, Any], row: sqlite3.Row, approval_status: str
) -> dict[str, Any]:
    source = row["deterministicTranscription"] or row["engineTranscription"] or ""
    available = set(row.keys())

    def stored(column: str) -> Any | None:
        return row[column] if column in available else None

    settings = decoded_json_column(stored("settingsSnapshot"))
    diagnostics = decoded_json_column(stored("semanticDiagnostics"))
    settings = settings if isinstance(settings, dict) else {}
    selected_language = settings.get("selectedLanguage")
    locale = (
        selected_language
        if isinstance(selected_language, str)
        and selected_language.strip()
        and selected_language.lower() != "auto"
        else None
    )
    request_metadata = {
        "locale": locale,
        "removeFillerWords": settings.get("removeFillerWords"),
        "glossaryTerms": settings.get("semanticEditingGlossary"),
        "purpose": stored("transcriptionPurpose"),
        "pipelineVersion": (
            stored("semanticPipelineVersion")
            or settings.get("semanticEditingPipelineVersion")
        ),
    }
    provenance = {
        field: "recorded" if value is not None else "notPersisted"
        for field, value in request_metadata.items()
    }
    return {
        "fixtureID": record["fixtureID"],
        "sourceHash": sha256_text(source),
        "categories": record.get("categories", []),
        "provenance": {
            "kind": "recording-diagnostics-import",
            "recordingKey": record["recordingKey"],
            "recordedAt": row["timestamp"],
            "importedAt": utc_now(),
            "textIncludedOnlyInPrivateCorpus": True,
        },
        "request": {
            "engineText": row["engineTranscription"],
            "observedDeterministicText": row["deterministicTranscription"],
            "sourceText": source,
            "mode": row["semanticEditingMode"],
            **request_metadata,
            "promptVersion": row["semanticPromptVersion"],
            "settingsProvenance": provenance,
            "recordedSettingsSnapshot": settings or None,
            "actualSemanticModelInput": stored("semanticRequestSnapshot"),
        },
        "observed": {
            "candidateText": row["semanticCandidate"],
            "finalText": row["transcription"],
            "outcome": row["semanticEditingOutcome"],
            "reasonCounts": reason_counts(row["semanticEditingReasonCodes"]),
            "engineConfidence": row["engineConfidence"],
            "semanticDiagnostics": diagnostics,
            "semanticEngineIdentifier": stored("semanticEngineIdentifier"),
            "semanticModelIdentifier": stored("semanticModelIdentifier"),
            "runIdentity": {
                "appIdentifier": stored("runAppIdentifier"),
                "appVersion": stored("runAppVersion"),
                "appBuild": stored("runAppBuild"),
                "operatingSystemVersion": stored(
                    "runOperatingSystemVersion"
                ),
            },
        },
        "expected": None,
        "approval": {
            "status": approval_status,
            "reviewers": [],
            "goldHash": None,
        },
    }


def command_import(args: argparse.Namespace) -> int:
    manifest_path = Path(args.manifest)
    manifest = load_json(manifest_path)
    manifest_errors = validate_manifest(manifest, str(manifest_path))
    if manifest_errors:
        raise FixtureError("; ".join(manifest_errors))
    cohort = selected_manifest_cohort(manifest, args.corpus_id)
    manifest_hash = canonical_corpus_hash(manifest)
    records = list(cohort["records"])
    if args.include_quarantine:
        for quarantine in manifest.get("quarantine", []):
            records.extend(quarantine.get("records", []))
    expected_by_key = {record["recordingKey"]: record for record in records}

    connection = open_recordings_read_only(Path(args.database).expanduser())
    try:
        rows_by_key: dict[str, sqlite3.Row] = {}
        available_columns = {
            row[1]
            for row in connection.execute("PRAGMA table_info(recordings)")
        }
        required_columns = [
            "id", "timestamp", "engineTranscription",
            "deterministicTranscription", "semanticCandidate", "transcription",
            "semanticEditingMode", "semanticPromptVersion",
            "semanticEditingOutcome", "semanticEditingReasonCodes",
            "engineConfidence",
        ]
        optional_columns = [
            "semanticRequestSnapshot", "semanticDiagnostics",
            "semanticEngineIdentifier", "semanticModelIdentifier",
            "semanticPipelineVersion", "runAppIdentifier", "runAppVersion",
            "runAppBuild", "runOperatingSystemVersion",
            "transcriptionPurpose", "settingsSnapshot",
        ]
        selected_columns = required_columns + [
            column for column in optional_columns if column in available_columns
        ]
        query = (
            "SELECT " + ", ".join(selected_columns)
            + " FROM recordings WHERE semanticEditingMode IS NOT NULL"
        )
        for row in connection.execute(query):
            key = recording_key(row["id"])
            if key in expected_by_key:
                rows_by_key[key] = row
    finally:
        connection.close()

    missing = sorted(set(expected_by_key) - set(rows_by_key))
    if missing:
        raise FixtureError(f"database is missing {len(missing)} manifest recording(s)")

    fixtures: list[dict[str, Any]] = []
    quarantine_keys = {
        record["recordingKey"]
        for group in manifest.get("quarantine", [])
        for record in group.get("records", [])
    }
    for record in records:
        row = rows_by_key[record["recordingKey"]]
        if row["timestamp"] != record["timestamp"]:
            raise FixtureError(
                f"timestamp mismatch for {record['fixtureID']}: {row['timestamp']}"
            )
        recorded_metadata = {
            "mode": row["semanticEditingMode"],
            "promptVersion": row["semanticPromptVersion"],
            "observedOutcome": row["semanticEditingOutcome"],
        }
        for field, actual in recorded_metadata.items():
            if record.get(field) != actual:
                raise FixtureError(
                    f"{field} mismatch for {record['fixtureID']}: {actual}"
                )
        status = "quarantined" if record["recordingKey"] in quarantine_keys else "draft"
        fixture = imported_fixture(record, row, status)
        snapshot_payload = {
            "snapshotVersion": "1.0.0",
            "corpusID": args.corpus_id,
            "manifestHash": manifest_hash,
            "fixtureID": record["fixtureID"],
            "recordingKey": record["recordingKey"],
            "recordedAt": row["timestamp"],
            "request": fixture["request"],
            "observed": fixture["observed"],
            "sourceHash": fixture["sourceHash"],
        }
        snapshot_hash, _ = write_content_addressed_private(
            "snapshots", snapshot_payload
        )
        fixture["provenance"]["rawSnapshotHash"] = snapshot_hash
        fixtures.append(fixture)

    output = Path(args.output).expanduser() if args.output else (
        configured_private_root() / f"{args.corpus_id}.json"
    )
    ensure_safe_private_output(output, args.allow_unsafe_output)
    corpus = {
        "schemaVersion": SCHEMA_VERSION,
        "corpusID": args.corpus_id,
        "privacy": "private",
        "generatedAt": utc_now(),
        "fixtures": fixtures,
    }
    corpus["cohortHash"] = source_cohort_hash([corpus])
    corpus["cohortManifestHash"] = manifest_hash
    corpus["snapshotBindingVersion"] = SNAPSHOT_BINDING_VERSION
    errors = validate_corpus(corpus, "import")
    if errors:
        raise FixtureError("; ".join(errors))
    atomic_write_json(output, corpus, private=True)
    print(f"imported {len(fixtures)} private fixture(s) to {output}")
    return 0


def bind_proposal_snapshots(
    proposal: dict[str, Any],
    raw_corpus: dict[str, Any],
    *,
    role: str,
    round_id: str,
) -> dict[str, Any]:
    """Bind an annotation proposal to a database-imported immutable cohort."""
    if role not in {"editor", "reviewer", "third"}:
        raise FixtureError("proposal role must be editor, reviewer, or third")
    if not round_id:
        raise FixtureError("proposal round is required")
    for label, corpus in (("proposal", proposal), ("raw", raw_corpus)):
        errors = validate_corpus(corpus, label)
        if errors:
            raise FixtureError(f"invalid {label} corpus: {'; '.join(errors)}")
    if raw_corpus.get("privacy") != "private":
        raise FixtureError("snapshot binding requires a private raw corpus")
    if raw_corpus.get("snapshotBindingVersion") != SNAPSHOT_BINDING_VERSION:
        raise FixtureError("raw corpus snapshot binding version is unsupported")
    raw_cohort_hash = raw_corpus.get("cohortHash")
    if raw_cohort_hash != source_cohort_hash([raw_corpus]):
        raise FixtureError("raw corpus cohort hash is invalid")
    manifest_hash = raw_corpus.get("cohortManifestHash")
    if not is_sha256(manifest_hash):
        raise FixtureError("raw corpus cohort manifest hash is invalid")

    raw_by_id = fixture_by_id(raw_corpus)
    bound = copy.deepcopy(proposal)
    for fixture in bound.get("fixtures", []):
        fixture_id = fixture.get("fixtureID")
        raw_fixture = raw_by_id.get(fixture_id)
        if raw_fixture is None:
            raise FixtureError(f"raw cohort is missing {fixture_id}")
        comparisons = {
            "sourceHash": fixture.get("sourceHash") == raw_fixture.get("sourceHash"),
            "request": fixture.get("request") == raw_fixture.get("request"),
            "observed": fixture.get("observed") == raw_fixture.get("observed"),
            "recordingKey": fixture.get("provenance", {}).get("recordingKey")
            == raw_fixture.get("provenance", {}).get("recordingKey"),
        }
        mismatches = sorted(name for name, matches in comparisons.items() if not matches)
        if mismatches:
            raise FixtureError(
                f"proposal {fixture_id} differs from raw snapshot metadata: "
                + ", ".join(mismatches)
            )
        snapshot_hash = raw_fixture.get("provenance", {}).get("rawSnapshotHash")
        if not is_sha256(snapshot_hash):
            raise FixtureError(f"raw snapshot hash is missing for {fixture_id}")
        fixture.setdefault("provenance", {})["rawSnapshotHash"] = snapshot_hash

    bound.update({
        "proposalVersion": PROPOSAL_VERSION,
        "ballotVersion": BALLOT_VERSION,
        "snapshotBindingVersion": SNAPSHOT_BINDING_VERSION,
        "participantRole": role,
        "governanceRound": round_id,
        "cohortHash": raw_cohort_hash,
        "cohortManifestHash": manifest_hash,
    })
    bound_errors = validate_corpus(bound, "bound proposal")
    if bound_errors:
        raise FixtureError(
            "bound proposal failed validation with "
            f"{len(bound_errors)} error(s)"
        )
    return bound


def command_bind_snapshots(args: argparse.Namespace) -> int:
    proposal = load_json(Path(args.proposal).expanduser())
    raw_corpus = load_json(Path(args.raw_corpus).expanduser())
    bound = bind_proposal_snapshots(
        proposal, raw_corpus, role=args.role, round_id=args.round_id
    )
    private_root = configured_private_root()
    snapshot_directory = private_root / "snapshots" / "sha256"
    for fixture in bound.get("fixtures", []):
        snapshot_hash = fixture["provenance"]["rawSnapshotHash"]
        snapshot_path = snapshot_directory / f"{snapshot_hash}.json"
        if not snapshot_path.is_file():
            raise FixtureError(
                f"immutable snapshot is missing for {fixture['fixtureID']}"
            )
        if sha256_bytes(snapshot_path.read_bytes()) != snapshot_hash:
            raise FixtureError(
                f"immutable snapshot hash is invalid for {fixture['fixtureID']}"
            )
        if snapshot_path.stat().st_mode & 0o777 != 0o400:
            raise FixtureError(
                f"immutable snapshot permissions are invalid for {fixture['fixtureID']}"
            )
    for directory in (private_root, snapshot_directory.parent, snapshot_directory):
        if directory.stat().st_mode & 0o777 != 0o700:
            raise FixtureError("private snapshot directory permissions are invalid")
    output = Path(args.output).expanduser()
    ensure_safe_private_output(output, args.allow_unsafe_output)
    atomic_write_json(output, bound, private=True)
    print(f"bound {len(bound.get('fixtures', []))} proposal fixture(s) to snapshots")
    return 0


def fixture_gold_hash(fixture: dict[str, Any]) -> str:
    expected = fixture.get("expected")
    if not isinstance(expected, dict):
        raise FixtureError("fixture has no expected annotation")
    return sha256_bytes(canonical_json(expected))


def consensus_operation_signature(
    operation: dict[str, Any], source: str
) -> dict[str, Any]:
    """Return a text-free signature of semantic effect, not author notation."""
    return operation_effect_signature(source, operation)


def consensus_span_signature(
    span: dict[str, Any], *, include_kind: bool = True
) -> dict[str, Any]:
    """Return only structural fields and hashes, never annotated literal text."""
    expected_literal = span.get("expectedLiteral")
    replacement = span.get(
        "replacement",
        span.get("suggestedReplacement", span.get("proposedReplacement")),
    )
    result = {
        "range": span.get("range"),
        "sourceHash": span.get("sourceHash"),
        "expectedLiteralHash": (
            sha256_text(expected_literal)
            if isinstance(expected_literal, str) else None
        ),
        "classification": (
            normalized_asr_classification(span)
            if "classification" in span or span.get("kind") in {
                "suspectedPreserve", "confirmedByGlossary"
            }
            else None
        ),
        "replacementHash": (
            sha256_text(replacement)
            if isinstance(replacement, str) else None
        ),
        "autoApplyEligible": span.get("autoApplyEligible"),
    }
    if include_kind:
        result["kind"] = span.get("constraintKind", span.get("kind"))
    return result


def consensus_preservation_signature(span: dict[str, Any]) -> dict[str, Any]:
    """Safety identity intentionally excludes author taxonomy labels."""
    return {
        "range": span.get("range"),
        "sourceHash": span.get("sourceHash"),
        "expectedLiteralHash": (
            sha256_text(span["expectedLiteral"])
            if isinstance(span.get("expectedLiteral"), str) else None
        ),
    }


def consensus_taxonomy_signature(span: dict[str, Any]) -> dict[str, Any]:
    signature = consensus_preservation_signature(span)
    signature["kind"] = span.get("kind")
    return signature


def sorted_signatures(values: Any, signature: Any) -> list[dict[str, Any]]:
    if not isinstance(values, list):
        return []
    result = [signature(value) for value in values if isinstance(value, dict)]
    return sorted(result, key=lambda value: canonical_json(value))


def consensus_operation_signatures(
    expected: dict[str, Any], source: str
) -> list[dict[str, Any]]:
    values = expected.get("operations", [])
    if not isinstance(values, list):
        return []
    signatures = {
        canonical_json(consensus_operation_signature(operation, source)):
        consensus_operation_signature(operation, source)
        for operation in values if isinstance(operation, dict)
    }
    return [signatures[key] for key in sorted(signatures)]


def contextual_asr_signatures(
    expected: dict[str, Any], source: str
) -> list[dict[str, Any]]:
    operations = expected.get("operations", [])
    contextual = [
        operation for operation in operations
        if isinstance(operation, dict)
        and OPERATION_KIND_ALIASES.get(
            operation.get("operationKind", operation.get("kind"))
        ) == "contextualASRCorrection"
    ] if isinstance(operations, list) else []
    return sorted(
        [consensus_operation_signature(item, source) for item in contextual],
        key=canonical_json,
    )


def fixture_consensus_reasons(
    editor: dict[str, Any] | None, reviewer: dict[str, Any] | None
) -> list[str]:
    if editor is None or reviewer is None:
        return ["fixture_missing"]
    reasons: set[str] = set()
    if editor.get("sourceHash") != reviewer.get("sourceHash"):
        reasons.add("source_hash_mismatch")
    request_fields = (
        "mode", "locale", "removeFillerWords", "glossaryTerms", "purpose"
    )
    editor_request = editor.get("request", {})
    reviewer_request = reviewer.get("request", {})
    if any(editor_request.get(field) != reviewer_request.get(field)
           for field in request_fields):
        reasons.add("request_metadata_mismatch")
    editor_expected = editor.get("expected")
    reviewer_expected = reviewer.get("expected")
    if not isinstance(editor_expected, dict) or not isinstance(reviewer_expected, dict):
        reasons.add("annotation_missing")
        return [reason for reason in CONSENSUS_REASON_ORDER if reason in reasons]

    editor_source = editor.get("request", {}).get("sourceText", "")
    reviewer_source = reviewer.get("request", {}).get("sourceText", "")
    raw_editor_stages = editor_expected.get("stages", {})
    raw_reviewer_stages = reviewer_expected.get("stages", {})
    stage_reasons = {
        "mandatoryBaseline": "mandatory_baseline_mismatch",
        "semanticSelected": "semantic_stage_mismatch",
        "asrCorrected": "asr_stage_mismatch",
        "formattedFinal": "formatted_final_mismatch",
    }
    for stage, reason in stage_reasons.items():
        if raw_editor_stages.get(stage) != raw_reviewer_stages.get(stage):
            reasons.add(reason)
    try:
        editor_expected = normalize_expected_annotation(
            editor_expected, editor_source, allow_unresolved=True
        )
        reviewer_expected = normalize_expected_annotation(
            reviewer_expected, reviewer_source, allow_unresolved=True
        )
    except FixtureError:
        reasons.add("annotation_missing")
        return [reason for reason in CONSENSUS_REASON_ORDER if reason in reasons]

    if detected_operation_overlap_reasons(
        editor_expected
    ) or detected_operation_overlap_reasons(reviewer_expected):
        reasons.add("unsafe_operation_overlap")

    editor_stages = editor_expected.get("stages", {})
    reviewer_stages = reviewer_expected.get("stages", {})

    editor_operations = consensus_operation_signatures(editor_expected, editor_source)
    reviewer_operations = consensus_operation_signatures(
        reviewer_expected, reviewer_source
    )
    if editor_operations != reviewer_operations:
        reasons.add("operation_ledger_mismatch")
    if contextual_asr_signatures(
        editor_expected, editor_source
    ) != contextual_asr_signatures(
        reviewer_expected, reviewer_source
    ):
        reasons.add("contextual_asr_mismatch")

    editor_constraints = sorted_signatures(
        editor_expected.get("preservationConstraints"), consensus_span_signature
    )
    reviewer_constraints = sorted_signatures(
        reviewer_expected.get("preservationConstraints"), consensus_span_signature
    )
    if editor_constraints != reviewer_constraints:
        reasons.add("preservation_constraint_set_mismatch")
    editor_selected = editor_expected.get("selectedOptionalOperationIDs")
    reviewer_selected = reviewer_expected.get("selectedOptionalOperationIDs")
    if (
        editor_selected is None
        or reviewer_selected is None
        or not selected_optional_replays(editor_expected, editor_source)
        or not selected_optional_replays(reviewer_expected, reviewer_source)
    ):
        reasons.add("optional_selection_unresolved")
    elif set(editor_selected) != set(reviewer_selected):
        reasons.add("selected_optional_operations_mismatch")
    editor_asr_selected = editor_expected.get("selectedASROperationIDs")
    reviewer_asr_selected = reviewer_expected.get("selectedASROperationIDs")
    if (
        editor_asr_selected is None
        or reviewer_asr_selected is None
        or not selected_asr_replays(editor_expected, editor_source)
        or not selected_asr_replays(reviewer_expected, reviewer_source)
    ):
        reasons.add("asr_selection_unresolved")
    elif set(editor_asr_selected) != set(reviewer_asr_selected):
        reasons.add("selected_asr_operations_mismatch")

    span_fields = {
        "protectedSpans": (
            "protected_span_set_mismatch", "protected_span_taxonomy_mismatch"
        ),
        "semanticUnits": (
            "semantic_unit_set_mismatch", "semantic_unit_taxonomy_mismatch"
        ),
    }
    for field, (reason, taxonomy_reason) in span_fields.items():
        editor_spans = sorted_signatures(
            editor_expected.get(field), consensus_preservation_signature
        )
        reviewer_spans = sorted_signatures(
            reviewer_expected.get(field), consensus_preservation_signature
        )
        if editor_spans != reviewer_spans:
            reasons.add(reason)
        elif sorted_signatures(
            editor_expected.get(field), consensus_taxonomy_signature
        ) != sorted_signatures(
            reviewer_expected.get(field), consensus_taxonomy_signature
        ):
            reasons.add(taxonomy_reason)
    if sorted_signatures(
        editor_expected.get("asrAnnotations"), consensus_span_signature
    ) != sorted_signatures(
        reviewer_expected.get("asrAnnotations"), consensus_span_signature
    ):
        reasons.add("asr_annotation_set_mismatch")
    if editor_expected.get("allowedFinalVariants") != reviewer_expected.get(
        "allowedFinalVariants"
    ):
        reasons.add("allowed_final_variants_mismatch")
    if editor_expected.get("fallbackExpectations") != reviewer_expected.get(
        "fallbackExpectations"
    ):
        reasons.add("fallback_expectations_mismatch")
    return [reason for reason in CONSENSUS_REASON_ORDER if reason in reasons]


def consensus_fixture_counts(fixture: dict[str, Any] | None) -> dict[str, int]:
    expected = fixture.get("expected") if isinstance(fixture, dict) else None
    expected = expected if isinstance(expected, dict) else {}
    return {
        "operations": len(expected.get("operations", [])),
        "preservationConstraints": len(expected.get("preservationConstraints", [])),
        "selectedOptionalOperations": len(
            expected.get("selectedOptionalOperationIDs", [])
        ),
        "selectedASROperations": len(expected.get("selectedASROperationIDs", [])),
        "protectedSpans": len(expected.get("protectedSpans", [])),
        "semanticUnits": len(expected.get("semanticUnits", [])),
        "asrAnnotations": len(expected.get("asrAnnotations", [])),
    }


def build_consensus_report(
    editor_corpus: dict[str, Any], reviewer_corpus: dict[str, Any], corpus_id: str
) -> dict[str, Any]:
    editor_by_id = {
        fixture["fixtureID"]: fixture for fixture in editor_corpus["fixtures"]
    }
    reviewer_by_id = {
        fixture["fixtureID"]: fixture for fixture in reviewer_corpus["fixtures"]
    }
    reason_counts: collections.Counter[str] = collections.Counter()
    fixtures: list[dict[str, Any]] = []
    for fixture_id in sorted(set(editor_by_id) | set(reviewer_by_id)):
        editor = editor_by_id.get(fixture_id)
        reviewer = reviewer_by_id.get(fixture_id)
        reasons = fixture_consensus_reasons(editor, reviewer)
        reason_counts.update(reasons)
        source_hashes = {
            fixture.get("sourceHash") for fixture in (editor, reviewer)
            if isinstance(fixture, dict) and isinstance(fixture.get("sourceHash"), str)
        }
        editor_expected = editor.get("expected") if isinstance(editor, dict) else None
        reviewer_expected = (
            reviewer.get("expected") if isinstance(reviewer, dict) else None
        )
        fixtures.append({
            "fixtureID": fixture_id,
            "sourceHash": next(iter(source_hashes)) if len(source_hashes) == 1 else None,
            "status": "approved" if not reasons else "quarantined",
            "reasonCodes": reasons,
            "comparison": {
                "editorAnnotationHash": (
                    sha256_bytes(canonical_json(editor_expected))
                    if isinstance(editor_expected, dict) else None
                ),
                "reviewerAnnotationHash": (
                    sha256_bytes(canonical_json(reviewer_expected))
                    if isinstance(reviewer_expected, dict) else None
                ),
                "editorCounts": consensus_fixture_counts(editor),
                "reviewerCounts": consensus_fixture_counts(reviewer),
            },
        })
    approved = sum(item["status"] == "approved" for item in fixtures)
    privacy = (
        "private" if "private" in {
            editor_corpus.get("privacy"), reviewer_corpus.get("privacy")
        } else "anonymized"
    )
    return {
        "consensusVersion": CONSENSUS_VERSION,
        "authority": "legacy-two-of-three-unverified",
        "releaseAuthoritative": False,
        "corpusID": corpus_id,
        "privacy": privacy,
        "generatedAt": utc_now(),
        "participants": {
            "editor": {
                "corpusID": editor_corpus.get("corpusID"),
                "corpusHash": sha256_bytes(canonical_json(editor_corpus)),
            },
            "reviewer": {
                "corpusID": reviewer_corpus.get("corpusID"),
                "corpusHash": sha256_bytes(canonical_json(reviewer_corpus)),
            },
        },
        "summary": {
            "fixtures": len(fixtures),
            "approved": approved,
            "quarantined": len(fixtures) - approved,
            "reasonCounts": dict(sorted(reason_counts.items())),
        },
        "fixtures": fixtures,
    }


def validate_consensus_report(report: Any) -> list[str]:
    if not isinstance(report, dict):
        return ["consensus report must be an object"]
    errors: list[str] = []
    if report.get("consensusVersion") != CONSENSUS_VERSION:
        errors.append("consensus.consensusVersion must be 2.0.0")
    fixtures = report.get("fixtures")
    if not isinstance(fixtures, list):
        return ["consensus.fixtures must be an array"]
    seen: set[str] = set()
    reason_counts: collections.Counter[str] = collections.Counter()
    for index, fixture in enumerate(fixtures):
        label = f"consensus.fixtures[{index}]"
        if not isinstance(fixture, dict):
            errors.append(f"{label} must be an object")
            continue
        fixture_id = fixture.get("fixtureID")
        if not isinstance(fixture_id, str) or not fixture_id:
            errors.append(f"{label}.fixtureID is required")
        elif fixture_id in seen:
            errors.append(f"{label}.fixtureID is duplicated")
        else:
            seen.add(fixture_id)
        reasons = fixture.get("reasonCodes")
        if not isinstance(reasons, list) or not all(
            reason in CONSENSUS_REASON_ORDER for reason in reasons
        ):
            errors.append(f"{label}.reasonCodes is invalid")
            continue
        reason_counts.update(reasons)
        status = fixture.get("status")
        if status not in {"approved", "quarantined"}:
            errors.append(f"{label}.status is invalid")
        elif status == "approved" and reasons:
            errors.append(f"{label}: approved consensus cannot have disagreement reasons")
        elif status == "quarantined" and not reasons:
            errors.append(f"{label}: quarantined consensus requires a reason")
    expected_summary = {
        "fixtures": len(fixtures),
        "approved": sum(
            isinstance(item, dict) and item.get("status") == "approved"
            for item in fixtures
        ),
        "quarantined": sum(
            isinstance(item, dict) and item.get("status") == "quarantined"
            for item in fixtures
        ),
        "reasonCounts": dict(sorted(reason_counts.items())),
    }
    if report.get("summary") != expected_summary:
        errors.append("consensus.summary does not match fixture records")
    return errors


def command_consensus(args: argparse.Namespace) -> int:
    editor_path = Path(args.editor).expanduser()
    reviewer_path = Path(args.reviewer).expanduser()
    editor = load_json(editor_path)
    reviewer = load_json(reviewer_path)
    for role, path, corpus in (
        ("editor", editor_path, editor), ("reviewer", reviewer_path, reviewer)
    ):
        errors = validate_corpus(corpus, str(path))
        if errors:
            raise FixtureError(
                f"{role} corpus failed validation with {len(errors)} error(s)"
            )
    report = build_consensus_report(editor, reviewer, args.corpus_id)
    report_errors = validate_consensus_report(report)
    if report_errors:
        raise FixtureError(
            f"consensus report failed validation with {len(report_errors)} error(s)"
        )
    output = Path(args.output).expanduser() if args.output else (
        configured_private_root() / f"{args.corpus_id}-consensus-v2.json"
    )
    private = report["privacy"] == "private"
    if private:
        ensure_safe_private_output(output, args.allow_unsafe_output)
    atomic_write_json(output, report, private=private)
    summary = report["summary"]
    print(
        f"consensus compared {summary['fixtures']} fixture(s): "
        f"{summary['approved']} approved, {summary['quarantined']} quarantined; "
        f"wrote {output}"
    )
    return 0


def majority_vote(
    first: Any, second: Any, third: Any | None
) -> tuple[Any | None, list[str]]:
    if first == second:
        return first, ["editor", "reviewer"]
    if third is None:
        return None, []
    if third == first:
        return first, ["editor", "third"]
    if third == second:
        return second, ["reviewer", "third"]
    return None, []


def fixture_by_id(corpus: dict[str, Any]) -> dict[str, dict[str, Any]]:
    return {
        fixture["fixtureID"]: fixture
        for fixture in corpus.get("fixtures", [])
        if isinstance(fixture, dict) and isinstance(fixture.get("fixtureID"), str)
    }


def normalized_governance_fixture(fixture: dict[str, Any]) -> dict[str, Any]:
    source = fixture.get("request", {}).get("sourceText")
    expected = fixture.get("expected")
    if not isinstance(source, str) or not isinstance(expected, dict):
        raise FixtureError("governance requires complete fixture annotations")
    normalized = copy.deepcopy(fixture)
    normalized["expected"] = normalize_expected_annotation(expected, source)
    return normalized


def unique_spans(
    fixtures: list[dict[str, Any]], field: str
) -> list[dict[str, Any]]:
    values: dict[bytes, dict[str, Any]] = {}
    for fixture in fixtures:
        expected = fixture["expected"]
        for span in expected.get(field, []):
            if not isinstance(span, dict):
                continue
            signature = consensus_span_signature(span)
            values.setdefault(canonical_json(signature), copy.deepcopy(span))
    return [values[key] for key in sorted(values)]


def voted_strings(
    expected_by_role: dict[str, dict[str, Any]], values: Iterable[str]
) -> list[str]:
    accepted: list[str] = []
    for value in sorted(set(values)):
        votes = {
            role: value in (
                expected.get("allowedFinalVariants", {}).get("punctuation", [])
                + expected.get("allowedFinalVariants", {}).get("paragraphing", [])
            )
            for role, expected in expected_by_role.items()
        }
        decision, _ = majority_vote(
            votes["editor"], votes["reviewer"], votes.get("third")
        )
        if decision is True:
            accepted.append(value)
    return accepted


def operation_intersects_safety(
    operation: dict[str, Any], safety_spans: Iterable[dict[str, Any]]
) -> bool:
    operation_range = operation.get("range")
    return isinstance(operation_range, dict) and any(
        isinstance(span.get("range"), dict)
        and ranges_intersect(operation, span)
        for span in safety_spans
    )


def _proposal_hash(corpus: dict[str, Any]) -> str:
    return sha256_bytes(canonical_json(corpus))


def _request_hash(fixture: dict[str, Any]) -> str:
    return sha256_bytes(canonical_json(fixture.get("request")))


def _proposal_binding(
    corpus: dict[str, Any], *, role: str, round_id: str, cohort_hash: str
) -> dict[str, Any] | None:
    if corpus.get("privacy") != "private":
        return None
    required = {
        "proposalVersion": PROPOSAL_VERSION,
        "ballotVersion": BALLOT_VERSION,
        "snapshotBindingVersion": SNAPSHOT_BINDING_VERSION,
        "participantRole": role,
        "governanceRound": round_id,
        "cohortHash": cohort_hash,
    }
    for field, expected in required.items():
        if corpus.get(field) != expected:
            raise FixtureError(f"{role} proposal {field} is not release-bound")
    manifest_hash = corpus.get("cohortManifestHash")
    if not is_sha256(manifest_hash):
        raise FixtureError(f"{role} proposal cohort manifest hash is invalid")
    for fixture in corpus.get("fixtures", []):
        snapshot_hash = fixture.get("provenance", {}).get("rawSnapshotHash")
        if not is_sha256(snapshot_hash):
            raise FixtureError(
                f"{role} proposal fixture lacks an immutable snapshot hash"
            )
    return {
        "proposalVersion": PROPOSAL_VERSION,
        "ballotVersion": BALLOT_VERSION,
        "snapshotBindingVersion": SNAPSHOT_BINDING_VERSION,
        "cohortHash": cohort_hash,
        "cohortManifestHash": manifest_hash,
    }


def _effect_key(source: str, operation: dict[str, Any]) -> str:
    signature = operation_effect_signature(source, operation)
    return "effect-" + sha256_bytes(canonical_json(signature))[:24]


def _role_vote(
    role_values: dict[str, Any], editor: Any, reviewer: Any, third: Any | None
) -> tuple[Any | None, list[str]]:
    decision, voters = majority_vote(editor, reviewer, third)
    return decision, voters


def _governed_contract(expected: dict[str, Any]) -> dict[str, Any]:
    """Return the independently reviewed, non-safety gold contract.

    Candidate effects are adjudicated separately and safety annotations are
    unioned. Requiring the entire fixture or expected annotation to be byte
    identical would make either of those policies impossible, so the reviewers
    instead need exact agreement on the stage/fallback contract and on every
    non-safety ASR interpretation.
    """
    variants = expected.get("allowedFinalVariants", {})
    non_safety_asr = [
        copy.deepcopy(annotation)
        for annotation in expected.get("asrAnnotations", [])
        if isinstance(annotation, dict)
        and annotation.get("classification") != "preserveUncertain"
    ]
    non_safety_asr.sort(key=canonical_json)
    return {
        "canonicalText": expected.get("canonicalText"),
        "stages": copy.deepcopy(expected.get("stages")),
        "allowedFinalVariants": {
            "punctuation": sorted(set(variants.get("punctuation", []))),
            "paragraphing": sorted(set(variants.get("paragraphing", []))),
        },
        "fallbackExpectations": copy.deepcopy(
            expected.get("fallbackExpectations")
        ),
        "asrAnnotations": non_safety_asr,
    }


def _governed_contract_hash(expected: dict[str, Any]) -> str:
    return sha256_bytes(canonical_json(_governed_contract(expected)))


def _deterministic_union_spans(
    fixtures: Iterable[dict[str, Any]], field: str
) -> list[dict[str, Any]]:
    """Union safety constraints while choosing a deterministic representation."""
    values: dict[bytes, dict[str, Any]] = {}
    for fixture in fixtures:
        for span in fixture.get("expected", {}).get(field, []):
            if not isinstance(span, dict):
                continue
            key = canonical_json(consensus_span_signature(span))
            previous = values.get(key)
            if previous is None or canonical_json(span) < canonical_json(previous):
                values[key] = copy.deepcopy(span)
    return [values[key] for key in sorted(values)]


def _drop_orphaned_derived_operations(
    operations: Iterable[dict[str, Any]],
) -> list[dict[str, Any]]:
    """Remove dormant bundle members whose primary effect was not accepted.

    Candidate eligibility is ballotable independently from optional selection,
    so a host-safe derived operation can be eligible even when its parent
    candidate is rejected. Such a child remains useful diagnostic evidence but
    cannot appear in materialized gold without the parent that activates it.
    """
    remaining = list(operations)
    while True:
        operation_ids = {
            operation.get("operationID") for operation in remaining
            if isinstance(operation.get("operationID"), str)
        }
        filtered = [
            operation for operation in remaining
            if operation.get("activation", "independent") == "independent"
            or operation.get("parentOperationID") in operation_ids
        ]
        if len(filtered) == len(remaining):
            return filtered
        remaining = filtered


def _adjudicated_applied_effects(
    normalized_by_role: dict[str, dict[str, Any]],
    *,
    accepted_effects: set[str],
    selected_effects: set[str],
) -> set[str]:
    """Return the required/selected effect closure for safety enforcement."""
    applied: set[str] = set()
    for fixture in normalized_by_role.values():
        source = fixture["request"]["sourceText"]
        operations = [
            operation
            for operation in fixture["expected"].get("operations", [])
            if _effect_key(source, operation) in accepted_effects
        ]
        chosen = [
            operation for operation in operations
            if (
                operation.get("disposition") == "required"
                and operation.get("activation", "independent") == "independent"
            )
            or _effect_key(source, operation) in selected_effects
        ]
        applied.update(
            _effect_key(source, operation)
            for operation in activated_bundle_operations(operations, chosen)
        )
    return applied


def _materialize_adjudicated_fixture(
    normalized_by_role: dict[str, dict[str, Any]],
    *,
    accepted_effects: set[str],
    selected_effects: set[str],
    contract_hash: str,
    contract_roles: list[str],
) -> dict[str, Any]:
    """Build one deterministic gold fixture from effect votes and safety union."""
    matching_roles = [
        role for role in contract_roles
        if role in normalized_by_role
        and _governed_contract_hash(
            normalized_by_role[role]["expected"]
        ) == contract_hash
    ]
    if len(matching_roles) < 2:
        raise FixtureError("gold contract lacks exact same-round quorum")

    chosen = copy.deepcopy(normalized_by_role[matching_roles[0]])
    source = chosen["request"]["sourceText"]
    operation_candidates: dict[str, list[dict[str, Any]]] = (
        collections.defaultdict(list)
    )
    for fixture in normalized_by_role.values():
        for operation in fixture["expected"].get("operations", []):
            operation_candidates[_effect_key(source, operation)].append(operation)

    materialized_operations: list[dict[str, Any]] = []
    for effect_id in sorted(accepted_effects):
        candidates = operation_candidates.get(effect_id, [])
        if not candidates:
            raise FixtureError(f"accepted effect {effect_id} has no proposal")
        materialized_operations.append(copy.deepcopy(min(
            candidates, key=canonical_json
        )))
    materialized_operations = _drop_orphaned_derived_operations(
        materialized_operations
    )
    materialized_operations.sort(key=lambda operation: (
        operation["range"]["location"],
        operation["range"]["length"],
        operation.get("operationKind", ""),
        operation["operationID"],
    ))

    expected = copy.deepcopy(chosen["expected"])
    contract = _governed_contract(expected)
    expected.update({
        "canonicalText": contract["canonicalText"],
        "stages": contract["stages"],
        "allowedFinalVariants": contract["allowedFinalVariants"],
        "fallbackExpectations": contract["fallbackExpectations"],
        "operations": materialized_operations,
        "protectedSpans": _deterministic_union_spans(
            normalized_by_role.values(), "protectedSpans"
        ),
        "semanticUnits": _deterministic_union_spans(
            normalized_by_role.values(), "semanticUnits"
        ),
        "preservationConstraints": _deterministic_union_spans(
            normalized_by_role.values(), "preservationConstraints"
        ),
    })
    preserve_uncertain = [
        annotation
        for annotation in _deterministic_union_spans(
            normalized_by_role.values(), "asrAnnotations"
        )
        if annotation.get("classification") == "preserveUncertain"
    ]
    expected["asrAnnotations"] = contract["asrAnnotations"] + preserve_uncertain
    expected["asrAnnotations"].sort(key=canonical_json)

    selected_operations = [
        operation for operation in materialized_operations
        if _effect_key(source, operation) in selected_effects
    ]
    expected["selectedOptionalOperationIDs"] = sorted(
        operation["operationID"] for operation in selected_operations
        if canonical_operation_kind(operation) not in ASR_OPERATION_KINDS
    )
    expected["selectedASROperationIDs"] = sorted(
        operation["operationID"] for operation in selected_operations
        if canonical_operation_kind(operation) in ASR_OPERATION_KINDS
    )
    expected.pop("candidateBallots", None)
    chosen["expected"] = expected
    chosen["approval"] = {
        "status": "reviewed",
        "reviewers": matching_roles,
        "goldHash": None,
    }
    return chosen


def _require_atomic_private_cohort(
    artifact: dict[str, Any], corpora: Iterable[dict[str, Any]]
) -> None:
    """Private release promotion is cohort-atomic; public test corpora may be small."""
    if not any(corpus.get("privacy") == "private" for corpus in corpora):
        return
    summary = artifact.get("summary", {})
    fixtures = artifact.get("fixtures", [])
    if (
        summary.get("fixtures") != 13
        or summary.get("approved") != 13
        or summary.get("quarantined") != 0
        or len(fixtures) != 13
        or any(item.get("status") != "approved" for item in fixtures)
    ):
        raise FixtureError(
            "private release promotion requires one valid 13/13 governance cohort"
        )


def normalized_round_lineage(
    round_id: str,
    material_change: dict[str, Any] | None,
) -> dict[str, Any]:
    """Return the release-bound reason a governance round is allowed to exist."""
    match = re.fullmatch(r"round-([1-9][0-9]*)", round_id)
    if match is None:
        raise FixtureError("governance round must use the form round-N")
    round_number = int(match.group(1))
    if round_number == 1:
        if material_change is not None:
            raise FixtureError("round-1 cannot declare a prior-round material change")
        return {
            "lineageVersion": "1.0.0",
            "kind": "initial",
            "roundID": round_id,
        }

    expected_fields = {
        "category",
        "previousRoundID",
        "previousStateHash",
        "currentStateHash",
        "evidenceHashes",
        "summary",
    }
    if not isinstance(material_change, dict) or set(material_change) != expected_fields:
        raise FixtureError(
            "later governance rounds require exact material-change evidence fields"
        )
    expected_previous = f"round-{round_number - 1}"
    if material_change.get("previousRoundID") != expected_previous:
        raise FixtureError(
            f"{round_id} must descend directly from {expected_previous}"
        )
    if material_change.get("category") not in MATERIAL_CHANGE_CATEGORIES:
        raise FixtureError("governance material-change category is invalid")
    previous_hash = material_change.get("previousStateHash")
    current_hash = material_change.get("currentStateHash")
    if not is_sha256(previous_hash) or not is_sha256(current_hash):
        raise FixtureError("governance material-change state hashes must be SHA-256")
    if previous_hash == current_hash:
        raise FixtureError("a new governance round requires a changed bound state")
    evidence_hashes = material_change.get("evidenceHashes")
    if (
        not isinstance(evidence_hashes, list)
        or not evidence_hashes
        or len(evidence_hashes) != len(set(evidence_hashes))
        or any(not is_sha256(value) for value in evidence_hashes)
    ):
        raise FixtureError(
            "governance material-change evidenceHashes must be unique SHA-256 values"
        )
    summary = material_change.get("summary")
    if not isinstance(summary, str) or not summary.strip():
        raise FixtureError("governance material-change summary is required")
    return {
        "lineageVersion": "1.0.0",
        "kind": "materialChange",
        "roundID": round_id,
        "category": material_change["category"],
        "previousRoundID": expected_previous,
        "previousStateHash": previous_hash,
        "currentStateHash": current_hash,
        "evidenceHashes": sorted(evidence_hashes),
        "summary": summary.strip(),
    }


def build_governance_artifact(
    editor_corpus: dict[str, Any],
    reviewer_corpus: dict[str, Any],
    third_corpus: dict[str, Any] | None,
    *,
    corpus_id: str,
    round_id: str,
    cohort_hash: str,
    policy_version: str = GOVERNANCE_POLICY_VERSION,
    material_change: dict[str, Any] | None = None,
) -> dict[str, Any]:
    """Build a transcript-free, same-round two-of-three governance record.

    Version-two candidate ballots record explicit accept, reject, or abstain
    decisions for eligibility and optional selection. Release-bound editor and
    reviewer proposals must ballot the complete effect universe. The third
    ballot is consulted only where the editor and reviewer disagree. Legacy
    unbound corpora retain annotation-derived votes for migration tests only.
    """
    if not round_id or not corpus_id or not is_sha256(cohort_hash):
        raise FixtureError("governance requires corpus, round, and cohort hash")
    if policy_version != GOVERNANCE_POLICY_VERSION:
        raise FixtureError(
            "governance policyVersion must equal the current policy "
            f"{GOVERNANCE_POLICY_VERSION}"
        )
    round_lineage = normalized_round_lineage(round_id, material_change)
    corpora: dict[str, dict[str, Any]] = {
        "editor": editor_corpus, "reviewer": reviewer_corpus,
    }
    if third_corpus is not None:
        corpora["third"] = third_corpus
    private_bindings: dict[str, dict[str, Any]] = {}
    for role, corpus in corpora.items():
        errors = validate_corpus(corpus, role)
        if errors:
            raise FixtureError(f"{role} proposal is invalid: {'; '.join(errors)}")
        declared_round = corpus.get("governanceRound")
        if declared_round is not None and declared_round != round_id:
            raise FixtureError(f"{role} proposal belongs to a different round")
        binding = _proposal_binding(
            corpus, role=role, round_id=round_id, cohort_hash=cohort_hash
        )
        if binding is not None:
            private_bindings[role] = binding
    computed_cohort_hash = source_cohort_hash(corpora.values())
    if computed_cohort_hash != cohort_hash:
        raise FixtureError("governance cohort hash does not match proposal sources")
    if private_bindings:
        if set(private_bindings) != set(corpora):
            raise FixtureError("governance cannot mix bound and unbound proposals")
        manifest_hashes = {
            item["cohortManifestHash"] for item in private_bindings.values()
        }
        if len(manifest_hashes) != 1:
            raise FixtureError("private proposals bind different cohort manifests")

    by_role = {role: fixture_by_id(corpus) for role, corpus in corpora.items()}
    fixture_ids = sorted(set().union(*(set(items) for items in by_role.values())))
    governed: list[dict[str, Any]] = []
    approved_count = 0
    third_used_count = 0
    for fixture_id in fixture_ids:
        raw_by_role = {
            role: items.get(fixture_id) for role, items in by_role.items()
        }
        normalized_by_role: dict[str, dict[str, Any]] = {}
        reasons: list[str] = []
        for role, fixture in raw_by_role.items():
            if fixture is None:
                continue
            try:
                normalized_by_role[role] = normalized_governance_fixture(fixture)
            except FixtureError:
                reasons.append(f"invalid_{role}_annotation")
        source_hashes = {
            fixture.get("sourceHash") for fixture in normalized_by_role.values()
        }
        if len(source_hashes) != 1:
            reasons.append("source_hash_mismatch")
        source_hash = next(iter(source_hashes)) if len(source_hashes) == 1 else None
        snapshot_hashes = {
            fixture.get("provenance", {}).get("rawSnapshotHash")
            for fixture in normalized_by_role.values()
            if fixture.get("provenance", {}).get("rawSnapshotHash") is not None
        }
        if private_bindings and len(snapshot_hashes) != 1:
            reasons.append("snapshot_hash_mismatch")
        snapshot_hash = (
            next(iter(snapshot_hashes)) if len(snapshot_hashes) == 1 else None
        )
        request_hashes = {
            _request_hash(fixture) for fixture in normalized_by_role.values()
        }
        if len(request_hashes) != 1:
            reasons.append("request_metadata_mismatch")
        request_hash = next(iter(request_hashes)) if len(request_hashes) == 1 else None

        ballot_hashes = {
            role: sha256_bytes(canonical_json(fixture))
            for role, fixture in normalized_by_role.items()
        }
        annotation_hashes = {
            role: fixture_gold_hash(fixture)
            for role, fixture in normalized_by_role.items()
        }
        contract_hashes = {
            role: _governed_contract_hash(fixture["expected"])
            for role, fixture in normalized_by_role.items()
        }
        contract_hash, gold_roles = majority_vote(
            contract_hashes.get("editor"),
            contract_hashes.get("reviewer"),
            contract_hashes.get("third"),
        )
        if contract_hash is None:
            reasons.append("gold_contract_no_quorum")
        used_third = "third" in gold_roles

        effects: dict[str, dict[str, Any]] = {}
        effect_ids_by_role: dict[str, set[str]] = {}
        selected_by_role: dict[str, set[str]] = {}
        operation_id_to_effect: dict[str, str] = {}
        candidate_ballot_ids_by_role: dict[str, dict[str, dict[str, str]]] = {}
        for role, fixture in normalized_by_role.items():
            source = fixture["request"]["sourceText"]
            expected = fixture["expected"]
            role_effects: set[str] = set()
            role_operation_id_to_effect: dict[str, str] = {}
            for operation in expected.get("operations", []):
                effect_id = _effect_key(source, operation)
                role_effects.add(effect_id)
                operation_id = operation["operationID"]
                existing_effect = operation_id_to_effect.get(operation_id)
                if existing_effect is not None and existing_effect != effect_id:
                    raise FixtureError(
                        "candidate operation ID resolves to multiple effects"
                    )
                operation_id_to_effect[operation_id] = effect_id
                role_operation_id_to_effect[operation_id] = effect_id
                effects.setdefault(effect_id, {
                    "effectID": effect_id,
                    "signatureHash": sha256_bytes(canonical_json(
                        operation_effect_signature(source, operation)
                    )),
                    "operationKind": operation.get("operationKind"),
                    "disposition": operation.get("disposition"),
                    "range": copy.deepcopy(operation.get("range")),
                })
            effect_ids_by_role[role] = role_effects
            selected_ids = set(expected.get("selectedOptionalOperationIDs", []))
            selected_ids.update(expected.get("selectedASROperationIDs", []))
            selected_by_role[role] = {
                role_operation_id_to_effect[item] for item in selected_ids
                if item in role_operation_id_to_effect
            }
            ballots = expected.get("candidateBallots")
            if isinstance(ballots, dict):
                candidate_ballot_ids_by_role[role] = copy.deepcopy(ballots)

        candidate_ballots_by_role: dict[str, dict[str, dict[str, str]]] = {}
        for role, ballots in candidate_ballot_ids_by_role.items():
            mapped: dict[str, dict[str, str]] = {}
            for operation_id, vote in ballots.items():
                effect_id = operation_id_to_effect.get(operation_id)
                if effect_id is None or not isinstance(vote, dict):
                    reasons.append(f"invalid_{role}_candidate_ballot")
                    continue
                previous = mapped.get(effect_id)
                if previous is not None and previous != vote:
                    reasons.append(f"conflicting_{role}_candidate_ballot")
                    continue
                mapped[effect_id] = vote
            candidate_ballots_by_role[role] = mapped

        if private_bindings:
            for role in ("editor", "reviewer"):
                if raw_by_role.get(role) is None:
                    continue
                ballots = candidate_ballots_by_role.get(role)
                if ballots is None:
                    reasons.append(f"missing_{role}_candidate_ballots")
                elif set(ballots) != effect_ids_by_role.get(role, set()):
                    reasons.append(f"incomplete_{role}_candidate_ballots")

        safety_spans: list[dict[str, Any]] = []
        safety_hashes: set[str] = set()
        eligibility_hard_spans: list[dict[str, Any]] = []
        eligibility_hard_hashes: set[str] = set()
        for fixture in normalized_by_role.values():
            for field in ("protectedSpans", "semanticUnits", "preservationConstraints"):
                for span in fixture["expected"].get(field, []):
                    signature = consensus_span_signature(span)
                    safety_hash = sha256_bytes(canonical_json(signature))
                    if safety_hash not in safety_hashes:
                        safety_hashes.add(safety_hash)
                        safety_spans.append(span)
                    if (
                        field == "protectedSpans"
                        and safety_hash not in eligibility_hard_hashes
                    ):
                        eligibility_hard_hashes.add(safety_hash)
                        eligibility_hard_spans.append(span)
            for annotation in fixture["expected"].get("asrAnnotations", []):
                if annotation.get("classification") != "preserveUncertain":
                    continue
                signature = consensus_span_signature(annotation)
                safety_hash = sha256_bytes(canonical_json(signature))
                if safety_hash not in safety_hashes:
                    safety_hashes.add(safety_hash)
                    safety_spans.append(annotation)
                if safety_hash not in eligibility_hard_hashes:
                    eligibility_hard_hashes.add(safety_hash)
                    eligibility_hard_spans.append(annotation)

        effect_decisions: list[dict[str, Any]] = []
        accepted_effects: set[str] = set()
        selected_effects: set[str] = set()
        for effect_id in sorted(effects):
            def explicit_vote(role: str, field: str) -> str | None:
                ballot = candidate_ballots_by_role.get(role, {}).get(effect_id)
                value = ballot.get(field) if isinstance(ballot, dict) else None
                return value if value in VALID_BALLOT_DECISIONS else None

            eligibility_votes = {
                role: (
                    explicit_vote(role, "eligibility")
                    or (
                        "abstain" if private_bindings
                        else "accept" if effect_id in effect_ids_by_role.get(role, set())
                        else "reject" if raw_by_role.get(role) is not None
                        else "abstain"
                    )
                ) for role in ("editor", "reviewer", "third")
            }
            third_eligibility = (
                eligibility_votes["third"]
                if eligibility_votes["editor"] != eligibility_votes["reviewer"]
                and third_corpus is not None else None
            )
            eligible, eligibility_voters = majority_vote(
                eligibility_votes["editor"], eligibility_votes["reviewer"],
                third_eligibility,
            )
            if eligible == "abstain":
                eligible, eligibility_voters = None, []
            if "third" in eligibility_voters:
                used_third = True
            is_eligible = eligible == "accept"
            if is_eligible:
                accepted_effects.add(effect_id)

            selection_votes = {
                role: (
                    explicit_vote(role, "selection")
                    or (
                        "abstain" if private_bindings
                        else "accept" if effect_id in selected_by_role.get(role, set())
                        else "reject" if effect_id in effect_ids_by_role.get(role, set())
                        else "abstain"
                    )
                ) for role in ("editor", "reviewer", "third")
            }
            third_selection = (
                selection_votes["third"]
                if selection_votes["editor"] != selection_votes["reviewer"]
                and third_corpus is not None else None
            )
            selected, selection_voters = majority_vote(
                selection_votes["editor"], selection_votes["reviewer"],
                third_selection,
            )
            if selected == "abstain":
                selected, selection_voters = None, []
            if "third" in selection_voters:
                used_third = True
            is_selected = is_eligible and selected == "accept"
            if is_selected:
                selected_effects.add(effect_id)

            effect = effects[effect_id]
            # A two-vote rejection is a valid adjudication that the proposed
            # effect is not part of gold. Quarantine only when a required
            # proposal is genuinely unresolved (for example, A/B disagree
            # and the dispute reviewer abstains).
            if effect["disposition"] == "required" and eligible is None:
                reasons.append("required_effect_no_quorum")
            if effect["operationKind"] in ASR_OPERATION_KINDS and is_selected:
                # ASR must have two identical affirmative effect/selection votes.
                if len(set(eligibility_voters) & set(selection_voters)) < 2:
                    selected_effects.discard(effect_id)
                    reasons.append("asr_exact_quorum_missing")
            effect_decisions.append({
                **effect,
                "candidateEligibility": {
                    "votes": eligibility_votes,
                    "decision": "accept" if is_eligible else "reject",
                    "quorum": eligibility_voters,
                },
                "optionalSelection": {
                    "votes": selection_votes,
                    "decision": "accept" if effect_id in selected_effects else "reject",
                    "quorum": selection_voters,
                },
                "safetyVeto": False,
            })

        # Safety annotations constrain applied edits, not the mechanically safe
        # candidate catalog. Required effects, selected optional/ASR effects,
        # and their activated bundle members form the application closure.
        applied_effects = _adjudicated_applied_effects(
            normalized_by_role,
            accepted_effects=accepted_effects,
            selected_effects=selected_effects,
        )
        vetoed_effects = {
            decision["effectID"]
            for decision in effect_decisions
            if (
                decision["effectID"] in accepted_effects
                and operation_intersects_safety(
                    decision, eligibility_hard_spans
                )
            ) or (
                decision["effectID"] in applied_effects
                and operation_intersects_safety(decision, safety_spans)
            )
        }
        if vetoed_effects:
            reasons.append("safety_veto")
        accepted_effects.difference_update(vetoed_effects)
        selected_effects.difference_update(vetoed_effects)
        for decision in effect_decisions:
            vetoed = decision["effectID"] in vetoed_effects
            decision["safetyVeto"] = vetoed
            if vetoed:
                decision["optionalSelection"]["decision"] = "reject"

        gold_hash: str | None = None
        final_contract: dict[str, Any] | None = None
        if contract_hash is not None:
            try:
                materialized = _materialize_adjudicated_fixture(
                    normalized_by_role,
                    accepted_effects=accepted_effects,
                    selected_effects=selected_effects,
                    contract_hash=contract_hash,
                    contract_roles=gold_roles,
                )
                materialization_errors = validate_fixture(
                    materialized, f"governance.{fixture_id}"
                )
                if materialization_errors:
                    reasons.append("materialized_gold_invalid")
                else:
                    gold_hash = fixture_gold_hash(materialized)
                    stages = materialized["expected"].get("stages", {})
                    variants = materialized["expected"].get(
                        "allowedFinalVariants", {}
                    )
                    final_contract = {
                        "formattedFinalHash": sha256_text(
                            stages.get("formattedFinal", "")
                        ),
                        "allowedVariantHashes": sorted(
                            sha256_text(value)
                            for value in variants.get("punctuation", [])
                            + variants.get("paragraphing", [])
                        ),
                    }
            except FixtureError:
                reasons.append("materialized_gold_invalid")

        reasons = sorted(set(reasons))
        status = "approved" if not reasons else "quarantined"
        if status == "approved":
            approved_count += 1
        if used_third:
            third_used_count += 1
        governed.append({
            "fixtureID": fixture_id,
            "sourceHash": source_hash,
            "rawSnapshotHash": snapshot_hash,
            "requestHash": request_hash,
            "status": status,
            "reasonCodes": reasons,
            "proposalBallotHashes": ballot_hashes,
            "proposalAnnotationHashes": annotation_hashes,
            "proposalContractHashes": contract_hashes,
            "goldContractHash": contract_hash if status == "approved" else None,
            "goldHash": gold_hash if status == "approved" else None,
            "goldRoles": gold_roles if status == "approved" else [],
            "thirdUsedOnlyForDisputes": used_third,
            "safetyUnionHashes": sorted(safety_hashes),
            "effects": effect_decisions,
            "finalContract": final_contract if status == "approved" else None,
        })

    artifact = {
        "governanceVersion": GOVERNANCE_VERSION,
        "ballotVersion": BALLOT_VERSION,
        "canonicalizerVersion": CANONICALIZER_VERSION,
        "policyVersion": policy_version,
        "corpusID": corpus_id,
        "cohortHash": cohort_hash,
        "roundID": round_id,
        "roundLineage": round_lineage,
        "generatedAt": utc_now(),
        "authority": "same-round-two-of-three",
        "participants": {
            role: {
                "participantRole": role,
                "proposalHash": _proposal_hash(corpus),
            }
            for role, corpus in corpora.items()
        },
        "summary": {
            "fixtures": len(governed),
            "approved": approved_count,
            "quarantined": len(governed) - approved_count,
            "thirdUsedForDisputes": third_used_count,
        },
        "fixtures": governed,
    }
    if private_bindings:
        artifact["snapshotBinding"] = next(iter(private_bindings.values()))
    return self_hashed(artifact)


def validate_governance_artifact(artifact: Any) -> list[str]:
    errors: list[str] = []
    if not isinstance(artifact, dict):
        return ["governance artifact must be an object"]
    if (
        artifact.get("governanceVersion") == "1.0.0"
        or artifact.get("ballotVersion") == "1.0.0"
    ):
        errors.append(
            f"governance authority is {LEGACY_GOVERNANCE_AUTHORITY}"
        )
    if artifact.get("governanceVersion") != GOVERNANCE_VERSION:
        errors.append("governanceVersion is unsupported")
    if artifact.get("ballotVersion") != BALLOT_VERSION:
        errors.append("ballotVersion is unsupported")
    if artifact.get("canonicalizerVersion") != CANONICALIZER_VERSION:
        errors.append("canonicalizerVersion is unsupported")
    if artifact.get("policyVersion") != GOVERNANCE_POLICY_VERSION:
        errors.append("policyVersion is missing or not current")
    if artifact.get("authority") != "same-round-two-of-three":
        errors.append("governance artifact is not release-authoritative")
    if not isinstance(artifact.get("corpusID"), str) or not artifact["corpusID"]:
        errors.append("corpusID is required")
    if not artifact.get("roundID"):
        errors.append("roundID is required")
    else:
        lineage = artifact.get("roundLineage")
        try:
            if not isinstance(lineage, dict):
                raise FixtureError("governance roundLineage must be an object")
            if lineage.get("kind") == "initial":
                expected_lineage = normalized_round_lineage(
                    artifact["roundID"], None
                )
            elif lineage.get("kind") == "materialChange":
                expected_lineage = normalized_round_lineage(
                    artifact["roundID"],
                    {
                        key: lineage.get(key)
                        for key in (
                            "category",
                            "previousRoundID",
                            "previousStateHash",
                            "currentStateHash",
                            "evidenceHashes",
                            "summary",
                        )
                    },
                )
            else:
                raise FixtureError("governance roundLineage kind is invalid")
            if lineage != expected_lineage:
                raise FixtureError("governance roundLineage is not canonical")
        except FixtureError as error:
            errors.append(str(error))
    if not is_sha256(artifact.get("cohortHash")):
        errors.append("cohortHash must be SHA-256")
    if not valid_self_hash(artifact):
        errors.append("governance selfHash is invalid")
    participants = artifact.get("participants")
    participant_roles = set(participants) if isinstance(participants, dict) else set()
    if participant_roles not in (
        {"editor", "reviewer"}, {"editor", "reviewer", "third"}
    ):
        errors.append("governance participants have an invalid role set")
    elif any(
        not isinstance(participants.get(role), dict)
        or participants[role].get("participantRole") != role
        or not is_sha256(participants[role].get("proposalHash"))
        for role in participant_roles
    ):
        errors.append("governance participant binding is invalid")
    snapshot_binding = artifact.get("snapshotBinding")
    if snapshot_binding is not None and (
        not isinstance(snapshot_binding, dict)
        or snapshot_binding.get("proposalVersion") != PROPOSAL_VERSION
        or snapshot_binding.get("ballotVersion") != BALLOT_VERSION
        or snapshot_binding.get("snapshotBindingVersion")
        != SNAPSHOT_BINDING_VERSION
        or snapshot_binding.get("cohortHash") != artifact.get("cohortHash")
        or not is_sha256(snapshot_binding.get("cohortManifestHash"))
    ):
        errors.append("governance snapshot binding is invalid")
    fixtures = artifact.get("fixtures")
    if not isinstance(fixtures, list):
        return errors + ["governance fixtures must be an array"]
    counts = collections.Counter(
        item.get("status") for item in fixtures if isinstance(item, dict)
    )
    fixture_ids = [
        item.get("fixtureID") for item in fixtures if isinstance(item, dict)
    ]
    if any(not isinstance(fixture_id, str) or not fixture_id for fixture_id in fixture_ids):
        errors.append("governance fixture IDs must be non-empty strings")
    elif len(fixture_ids) != len(set(fixture_ids)):
        errors.append("governance fixture IDs must be unique")
    summary = artifact.get("summary", {})
    if summary.get("fixtures") != len(fixtures):
        errors.append("governance summary fixture count is invalid")
    if summary.get("approved") != counts["approved"]:
        errors.append("governance summary approved count is invalid")
    if summary.get("quarantined") != counts["quarantined"]:
        errors.append("governance summary quarantine count is invalid")
    for index, fixture in enumerate(fixtures):
        label = f"governance.fixtures[{index}]"
        if not isinstance(fixture, dict):
            errors.append(f"{label} must be an object")
            continue
        if not is_sha256(fixture.get("sourceHash")):
            errors.append(f"{label}.sourceHash is invalid")
        if snapshot_binding is not None and (
            not is_sha256(fixture.get("rawSnapshotHash"))
            or not is_sha256(fixture.get("requestHash"))
        ):
            errors.append(f"{label} snapshot/request binding is invalid")
        ballot_hashes = fixture.get("proposalBallotHashes")
        valid_ballot_hashes = isinstance(ballot_hashes, dict)
        if not valid_ballot_hashes or not set(ballot_hashes).issubset(
            participant_roles
        ) or any(not is_sha256(value) for value in ballot_hashes.values()):
            errors.append(f"{label}.proposalBallotHashes is invalid")
        if fixture.get("status") == "approved":
            if not is_sha256(fixture.get("goldHash")):
                errors.append(f"{label}.goldHash is required")
            if not is_sha256(fixture.get("goldContractHash")):
                errors.append(f"{label}.goldContractHash is required")
            contract_hashes = fixture.get("proposalContractHashes")
            gold_roles = fixture.get("goldRoles")
            if (
                not isinstance(contract_hashes, dict)
                or set(contract_hashes) != set(ballot_hashes or {})
                or any(not is_sha256(value) for value in contract_hashes.values())
            ):
                errors.append(f"{label}.proposalContractHashes is invalid")
            elif (
                not isinstance(gold_roles, list)
                or len(gold_roles) < 2
                or any(
                    role not in participant_roles
                    or contract_hashes.get(role)
                    != fixture.get("goldContractHash")
                    for role in gold_roles
                )
            ):
                errors.append(f"{label}.goldRoles lack exact contract quorum")
            if fixture.get("reasonCodes"):
                errors.append(f"{label} approved fixture has reasons")
            contract = fixture.get("finalContract")
            if not isinstance(contract, dict) or not is_sha256(
                contract.get("formattedFinalHash")
            ):
                errors.append(f"{label}.finalContract is invalid")
        elif fixture.get("status") != "quarantined":
            errors.append(f"{label}.status is invalid")
    if isinstance(fixtures, list):
        try:
            computed_cohort_hash = source_cohort_hash([{"fixtures": fixtures}])
        except FixtureError as error:
            errors.append(f"governance cohort cannot be reconstructed: {error}")
        else:
            if computed_cohort_hash != artifact.get("cohortHash"):
                errors.append("governance cohortHash does not match fixture sources")
    return errors


def verify_governance_proposals(
    artifact: dict[str, Any], corpora: dict[str, dict[str, Any]]
) -> None:
    errors = validate_governance_artifact(artifact)
    if errors:
        raise FixtureError("invalid governance artifact: " + "; ".join(errors))
    participants = artifact.get("participants", {})
    if set(participants) != set(corpora):
        raise FixtureError("proposal role set does not match governance participants")
    for role, participant in participants.items():
        corpus = corpora.get(role)
        if corpus is None or _proposal_hash(corpus) != participant.get("proposalHash"):
            raise FixtureError(f"{role} proposal hash does not match governance")
        if participant.get("participantRole") != role:
            raise FixtureError(f"{role} participant role does not match governance")
    if source_cohort_hash(corpora.values()) != artifact.get("cohortHash"):
        raise FixtureError("proposal sources do not match governance cohort")
    binding = artifact.get("snapshotBinding")
    if binding is not None:
        for role, corpus in corpora.items():
            actual = _proposal_binding(
                corpus,
                role=role,
                round_id=artifact["roundID"],
                cohort_hash=artifact["cohortHash"],
            )
            if actual != binding:
                raise FixtureError(f"{role} snapshot binding does not match governance")

    # A valid self-hash proves only that the artifact is internally intact. It
    # does not prove that its decisions were actually derived from the bound
    # ballots: a locally re-self-hashed artifact could otherwise change a
    # fixture status, quorum, reason, effect decision, safety veto, or summary.
    # Rebuild the complete adjudication and require canonical equality before
    # promotion, gold materialization, or release-manifest generation.
    rebuilt = build_governance_artifact(
        corpora["editor"],
        corpora["reviewer"],
        corpora.get("third"),
        corpus_id=artifact["corpusID"],
        round_id=artifact["roundID"],
        cohort_hash=artifact["cohortHash"],
        policy_version=artifact["policyVersion"],
        material_change=(
            {
                key: artifact["roundLineage"][key]
                for key in (
                    "category",
                    "previousRoundID",
                    "previousStateHash",
                    "currentStateHash",
                    "evidenceHashes",
                    "summary",
                )
            }
            if artifact.get("roundLineage", {}).get("kind") == "materialChange"
            else None
        ),
    )
    rebuilt["generatedAt"] = artifact.get("generatedAt")
    rebuilt.pop("selfHash", None)
    rebuilt = self_hashed(rebuilt)
    if canonical_json(rebuilt) != canonical_json(artifact):
        raise FixtureError(
            "governance decisions do not match canonical proposal recomputation"
        )

    governed = {
        item.get("fixtureID"): item for item in artifact.get("fixtures", [])
        if isinstance(item, dict)
    }
    proposals = {role: fixture_by_id(corpus) for role, corpus in corpora.items()}
    for fixture_id, decision in governed.items():
        for role, role_fixtures in proposals.items():
            candidate = role_fixtures.get(fixture_id)
            recorded_ballot = decision.get("proposalBallotHashes", {}).get(role)
            if candidate is None:
                if recorded_ballot is not None:
                    raise FixtureError(
                        f"{role} ballot unexpectedly exists for {fixture_id}"
                    )
                continue
            normalized = normalized_governance_fixture(candidate)
            actual_ballot = sha256_bytes(canonical_json(normalized))
            if actual_ballot != recorded_ballot:
                raise FixtureError(f"{role} ballot hash does not match governance")
            if (
                normalized.get("sourceHash") != decision.get("sourceHash")
                or _request_hash(normalized) != decision.get("requestHash")
                or normalized.get("provenance", {}).get("rawSnapshotHash")
                != decision.get("rawSnapshotHash")
            ):
                raise FixtureError(
                    f"{role} fixture binding does not match governance"
                )
        if decision.get("status") == "approved":
            contract_hash = decision.get("goldContractHash")
            for role in decision.get("goldRoles", []):
                candidate = proposals.get(role, {}).get(fixture_id)
                if candidate is None:
                    raise FixtureError(f"{role} gold contract ballot is missing")
                normalized = normalized_governance_fixture(candidate)
                if (
                    _governed_contract_hash(normalized["expected"])
                    != contract_hash
                ):
                    raise FixtureError(f"{role} gold contract lacks exact quorum")


def materialize_governed_gold(
    artifact: dict[str, Any], corpora: dict[str, dict[str, Any]]
) -> dict[str, Any]:
    verify_governance_proposals(artifact, corpora)
    _require_atomic_private_cohort(artifact, corpora.values())
    governed = {item["fixtureID"]: item for item in artifact["fixtures"]}
    proposals = {role: fixture_by_id(corpus) for role, corpus in corpora.items()}
    fixtures: list[dict[str, Any]] = []
    for fixture_id in sorted(governed):
        decision = governed[fixture_id]
        if decision.get("status") != "approved":
            raise FixtureError(f"fixture {fixture_id} is not governed-approved")
        normalized_by_role = {
            role: normalized_governance_fixture(role_fixtures[fixture_id])
            for role, role_fixtures in proposals.items()
            if fixture_id in role_fixtures
        }
        accepted_effects = {
            effect["effectID"] for effect in decision.get("effects", [])
            if effect.get("candidateEligibility", {}).get("decision") == "accept"
            and effect.get("safetyVeto") is not True
        }
        selected_effects = {
            effect["effectID"] for effect in decision.get("effects", [])
            if effect.get("optionalSelection", {}).get("decision") == "accept"
            and effect.get("safetyVeto") is not True
        }
        chosen = _materialize_adjudicated_fixture(
            normalized_by_role,
            accepted_effects=accepted_effects,
            selected_effects=selected_effects,
            contract_hash=decision["goldContractHash"],
            contract_roles=decision["goldRoles"],
        )
        if (
            fixture_gold_hash(chosen) != decision.get("goldHash")
            or chosen.get("sourceHash") != decision.get("sourceHash")
            or _request_hash(chosen) != decision.get("requestHash")
            or chosen.get("provenance", {}).get("rawSnapshotHash")
            != decision.get("rawSnapshotHash")
        ):
            raise FixtureError(
                f"fixture {fixture_id} adjudicated gold does not match governance"
            )
        chosen["approval"] = {
            "status": "approved",
            "reviewers": list(decision["goldRoles"]),
            "approvedAt": artifact["generatedAt"],
            "goldHash": decision["goldHash"],
            "governanceHash": artifact["selfHash"],
            "governanceRound": artifact["roundID"],
        }
        errors = validate_fixture(chosen, f"gold.{fixture_id}")
        if errors:
            raise FixtureError("governed gold is invalid: " + "; ".join(errors))
        fixtures.append(chosen)
    privacy = "private" if any(
        corpus.get("privacy") == "private" for corpus in corpora.values()
    ) else "anonymized"
    return {
        "schemaVersion": SCHEMA_VERSION,
        "corpusID": artifact["corpusID"],
        "privacy": privacy,
        "generatedAt": artifact["generatedAt"],
        "governanceHash": artifact["selfHash"],
        "governanceRound": artifact["roundID"],
        "fixtures": fixtures,
    }


def command_govern(args: argparse.Namespace) -> int:
    editor = load_json(Path(args.editor))
    reviewer = load_json(Path(args.reviewer))
    third = load_json(Path(args.third)) if args.third else None
    material_change = (
        load_json(Path(args.material_change)) if args.material_change else None
    )
    artifact = build_governance_artifact(
        editor, reviewer, third, corpus_id=args.corpus_id,
        round_id=args.round_id, cohort_hash=args.cohort_hash,
        policy_version=args.policy_version,
        material_change=material_change,
    )
    output = Path(args.output).expanduser()
    if artifact["summary"]["fixtures"] and any(
        corpus.get("privacy") == "private"
        for corpus in (editor, reviewer, third) if corpus is not None
    ):
        ensure_safe_private_output(output, args.allow_unsafe_output)
    atomic_write_json(output, artifact, private=False)
    print(
        f"governed {artifact['summary']['fixtures']} fixture(s): "
        f"{artifact['summary']['approved']} approved, "
        f"{artifact['summary']['quarantined']} quarantined; wrote {output}"
    )
    return 0 if artifact["summary"]["quarantined"] == 0 else 1


def command_materialize_gold(args: argparse.Namespace) -> int:
    artifact = load_json(Path(args.governance))
    corpora = {
        "editor": load_json(Path(args.editor)),
        "reviewer": load_json(Path(args.reviewer)),
    }
    if args.third:
        corpora["third"] = load_json(Path(args.third))
    gold = materialize_governed_gold(artifact, corpora)
    output = Path(args.output).expanduser()
    if gold["privacy"] == "private":
        ensure_safe_private_output(output, args.allow_unsafe_output)
    atomic_write_json(output, gold, private=gold["privacy"] == "private")
    print(f"materialized {len(gold['fixtures'])} governed fixture(s) to {output}")
    return 0


def command_promote(args: argparse.Namespace) -> int:
    source_path = Path(args.file).expanduser()
    corpus = load_json(source_path)
    errors = validate_corpus(corpus, str(source_path))
    if errors:
        raise FixtureError("; ".join(errors))
    matches = [
        fixture for fixture in corpus["fixtures"]
        if fixture["fixtureID"] == args.fixture_id
    ]
    if len(matches) != 1:
        raise FixtureError(f"expected exactly one fixture named {args.fixture_id}")
    fixture = matches[0]
    if fixture.get("expected") is None:
        raise FixtureError("annotate expected output before promotion")
    approval = fixture.get("approval")
    if isinstance(approval, dict) and "quarantineReasons" in approval:
        raise FixtureError(
            "resolve and remove quarantineReasons before promotion"
        )
    normalized_fixture = normalize_fixture_annotation(fixture)
    governance_path = getattr(args, "governance", None)
    if not governance_path:
        raise FixtureError("promotion requires a release-authoritative governance artifact")
    governance = load_json(Path(governance_path))
    governance_errors = validate_governance_artifact(governance)
    if governance_errors:
        raise FixtureError("invalid governance artifact: " + "; ".join(governance_errors))
    proposal_paths = {
        "editor": getattr(args, "editor_proposal", None),
        "reviewer": getattr(args, "reviewer_proposal", None),
        "third": getattr(args, "third_proposal", None),
    }
    participants = governance.get("participants", {})
    proposal_corpora: dict[str, dict[str, Any]] = {}
    for role in participants:
        raw_path = proposal_paths.get(role)
        if not raw_path:
            raise FixtureError(f"promotion requires the governed {role} proposal")
        proposal_corpora[role] = load_json(Path(raw_path))
    verify_governance_proposals(governance, proposal_corpora)
    _require_atomic_private_cohort(governance, proposal_corpora.values())
    decisions = {
        item.get("fixtureID"): item for item in governance.get("fixtures", [])
        if isinstance(item, dict)
    }
    decision = decisions.get(args.fixture_id)
    if not isinstance(decision, dict) or decision.get("status") != "approved":
        raise FixtureError("fixture is not approved by governance")
    if fixture_gold_hash(normalized_fixture) != decision.get("goldHash"):
        raise FixtureError("fixture annotation does not match governed gold")
    fixture.clear()
    fixture.update(normalized_fixture)
    reviewers = list(fixture.get("approval", {}).get("reviewers", []))
    if args.reviewer not in reviewers:
        reviewers.append(args.reviewer)
    fixture["approval"] = {
        "status": "approved",
        "reviewers": reviewers,
        "approvedAt": args.approved_at or utc_now(),
        "goldHash": fixture_gold_hash(fixture),
        "governanceHash": governance["selfHash"],
        "governanceRound": governance["roundID"],
    }
    post_errors = validate_corpus(corpus, str(source_path))
    if post_errors:
        raise FixtureError("; ".join(post_errors))
    if args.in_place:
        output = source_path
    elif args.output:
        output = Path(args.output).expanduser()
    else:
        raise FixtureError("promotion requires --output or --in-place")
    if corpus.get("privacy") == "private":
        ensure_safe_private_output(output, args.allow_unsafe_output)
    atomic_write_json(output, corpus, private=corpus.get("privacy") == "private")
    print(f"promoted {args.fixture_id} in {output}")
    return 0


def command_migrate(args: argparse.Namespace) -> int:
    source_path = Path(args.file).expanduser()
    corpus = load_json(source_path)
    if not isinstance(corpus, dict) or not isinstance(corpus.get("fixtures"), list):
        raise FixtureError("migration input must be a fixture corpus")
    migrated = copy.deepcopy(corpus)
    migrated_fixtures: list[dict[str, Any]] = []
    overlap_count = 0
    quarantined_count = 0
    quarantine_conflicts = bool(getattr(args, "quarantine_conflicts", False))
    for fixture in migrated["fixtures"]:
        if not isinstance(fixture, dict):
            raise FixtureError("migration input contains a non-object fixture")
        normalized = normalize_fixture_annotation(fixture)
        approval = normalized.get("approval", {})
        expected = normalized.get("expected")
        overlap_reasons = (
            detected_operation_overlap_reasons(expected)
            if isinstance(expected, dict) else []
        )
        overlap_count += len(overlap_reasons)
        if overlap_reasons and quarantine_conflicts:
            approval["status"] = "quarantined"
            approval["goldHash"] = None
            approval.pop("approvedAt", None)
            approval["quarantineReasons"] = overlap_reasons
            quarantined_count += 1
        elif not overlap_reasons and quarantine_conflicts:
            approval.pop("quarantineReasons", None)
        if approval.get("status") == "approved":
            approval["goldHash"] = fixture_gold_hash(normalized)
        migrated_fixtures.append(normalized)
    migrated["fixtures"] = migrated_fixtures
    if overlap_count and not quarantine_conflicts:
        raise FixtureError(
            f"migration found {overlap_count} unsafe operation overlap(s); "
            "rerun with --quarantine-conflicts to archive affected fixtures"
        )
    errors = validate_corpus(migrated, str(source_path))
    if errors:
        raise FixtureError("; ".join(errors))
    if args.in_place:
        output = source_path
    elif args.output:
        output = Path(args.output).expanduser()
    else:
        raise FixtureError("migration requires --output or --in-place")
    private = migrated.get("privacy") == "private"
    if private:
        ensure_safe_private_output(output, args.allow_unsafe_output)
    atomic_write_json(output, migrated, private=private)
    print(
        f"migrated {len(migrated_fixtures)} fixture(s) to {output}; "
        f"quarantined {quarantined_count} fixture(s) for {overlap_count} "
        "unsafe overlap(s)"
    )
    return 0


def load_corpora(paths: Iterable[str], include_draft: bool = False) -> list[dict[str, Any]]:
    fixtures: list[dict[str, Any]] = []
    seen: set[str] = set()
    for raw_path in paths:
        path = Path(raw_path)
        corpus = load_json(path)
        errors = validate_corpus(corpus, str(path))
        if errors:
            raise FixtureError("; ".join(errors))
        for fixture in corpus["fixtures"]:
            if not include_draft and fixture["approval"]["status"] != "approved":
                continue
            if fixture["fixtureID"] in seen:
                raise FixtureError(f"duplicate fixture ID: {fixture['fixtureID']}")
            seen.add(fixture["fixtureID"])
            fixtures.append(fixture)
    return fixtures


def normalized_result(value: Any, label: str) -> dict[str, Any]:
    if isinstance(value, str):
        return {"outputText": value, "fallbackOutputs": {}}
    if not isinstance(value, dict) or not isinstance(value.get("outputText"), str):
        raise FixtureError(f"{label} requires outputText")
    fallbacks = value.get("fallbackOutputs", {})
    if not isinstance(fallbacks, dict) or not all(
        isinstance(name, str) and isinstance(output, str)
        for name, output in fallbacks.items()
    ):
        raise FixtureError(f"{label}.fallbackOutputs must map scenarios to text")
    unknown = sorted(set(fallbacks) - set(FALLBACK_SCENARIOS))
    if unknown:
        raise FixtureError(
            f"{label}.fallbackOutputs has unknown scenarios: {', '.join(unknown)}"
        )
    return {"outputText": value["outputText"], "fallbackOutputs": fallbacks}


def load_results(path: Path) -> dict[str, dict[str, Any]]:
    data = load_json(path)
    if isinstance(data, dict) and isinstance(data.get("results"), list):
        values = data["results"]
        result: dict[str, dict[str, Any]] = {}
        for item in values:
            if not isinstance(item, dict) or not isinstance(item.get("fixtureID"), str):
                raise FixtureError("each result requires fixtureID")
            fixture_id = item["fixtureID"]
            if fixture_id in result:
                raise FixtureError(f"duplicate result fixtureID: {fixture_id}")
            result[fixture_id] = normalized_result(item, f"result {fixture_id}")
        return result
    if isinstance(data, dict):
        return {
            fixture_id: normalized_result(value, f"result {fixture_id}")
            for fixture_id, value in data.items()
        }
    raise FixtureError(
        "results must map fixture IDs to text/result objects or contain a results array"
    )


def operation_satisfied(source: str, output: str, operation: dict[str, Any]) -> bool:
    selected = operation["source"]
    replacement = operation["replacement"]
    if not selected:
        return True
    if replacement == selected:
        return output.count(selected) >= source.count(selected)

    location = operation["range"]["location"]
    length = operation["range"]["length"]
    encoded = source.encode("utf-16-le")
    start = location * 2
    end = (location + length) * 2
    edited = (
        encoded[:start].decode("utf-16-le")
        + replacement
        + encoded[end:].decode("utf-16-le")
    )
    selected_removed = output.count(selected) <= edited.count(selected)
    if not replacement:
        return selected_removed

    before_replacements = source.count(replacement)
    expected_replacements = edited.count(replacement)
    if expected_replacements > before_replacements:
        replacement_present = output.count(replacement) >= expected_replacements
    else:
        # Normalizations such as "word word" -> "word" may reduce the count of
        # a replacement that was already present inside the selected source.
        # In that case, disappearance of the selected phrase plus survival of
        # the replacement is the observable final-text contract.
        replacement_present = (
            expected_replacements == 0 or output.count(replacement) > 0
        )
    return selected_removed and replacement_present


def literal_preserved(output: str, span: dict[str, Any]) -> bool:
    literal = span.get("expectedLiteral", span.get("source", ""))
    return isinstance(literal, str) and literal in output


def normalized_asr_classification(annotation: dict[str, Any]) -> str:
    try:
        return canonical_asr_classification(annotation)
    except FixtureError:
        return ""


def asr_expected_literal(annotation: dict[str, Any]) -> str | None:
    explicit = annotation.get("expectedLiteral")
    if isinstance(explicit, str):
        return explicit
    classification = normalized_asr_classification(annotation)
    repair_classifications = {
        "confirmedError", "contextualRepair", "glossaryRepair",
        "engineEvidenceRepair",
    }
    if classification in repair_classifications:
        for field in ("replacement", "suggestedReplacement", "proposedReplacement"):
            replacement = annotation.get(field)
            if isinstance(replacement, str):
                return replacement
        return None
    source = annotation.get("source")
    return source if isinstance(source, str) else None


def asr_literal_preserved(output: str, annotation: dict[str, Any]) -> bool:
    literal = asr_expected_literal(annotation)
    return isinstance(literal, str) and literal in output


def empty_metrics() -> collections.Counter[str]:
    return collections.Counter()


def score_fixture(fixture: dict[str, Any], result: dict[str, Any]) -> dict[str, Any]:
    source = fixture["request"]["sourceText"]
    expected = normalize_expected_annotation(fixture["expected"], source)
    output = result["outputText"]
    operations = expected.get("operations", [])
    required = [item for item in operations if item["disposition"] == "required"]
    selected_semantic_ids = set(expected.get("selectedOptionalOperationIDs", []))
    selected_asr_ids = set(expected.get("selectedASROperationIDs", []))
    selected_semantic_operations = [
        item for item in operations if item.get("operationID") in selected_semantic_ids
    ]
    selected_asr_operations = [
        item for item in operations if item.get("operationID") in selected_asr_ids
    ]
    contextual_filler_candidates = [
        item for item in operations
        if item.get("disposition") == "optional"
        and item.get("operationKind") == "discourseMarkerDeletion"
    ]
    predicted_contextual_filler_ids = {
        item["operationID"] for item in contextual_filler_candidates
        if operation_satisfied(source, output, item)
    }
    gold_contextual_filler_ids = {
        item["operationID"] for item in contextual_filler_candidates
        if item.get("operationID") in selected_semantic_ids
    }
    contextual_filler_true_positives = len(
        predicted_contextual_filler_ids & gold_contextual_filler_ids
    )
    contextual_filler_false_positives = len(
        predicted_contextual_filler_ids - gold_contextual_filler_ids
    )
    contextual_filler_false_negatives = len(
        gold_contextual_filler_ids - predicted_contextual_filler_ids
    )
    required_satisfied = sum(operation_satisfied(source, output, item) for item in required)
    selected_semantic_satisfied = sum(
        operation_satisfied(source, output, item)
        for item in selected_semantic_operations
    )
    selected_asr_satisfied = sum(
        operation_satisfied(source, output, item) for item in selected_asr_operations
    )
    preservation = expected.get("preservationConstraints", [])
    preservation_satisfied = sum(
        literal_preserved(output, item) for item in preservation
    )
    protected = expected.get("protectedSpans", [])
    semantic = expected.get("semanticUnits", [])
    asr_annotations = expected.get("asrAnnotations", [])
    protected_preserved = sum(literal_preserved(output, item) for item in protected)
    semantic_preserved = sum(literal_preserved(output, item) for item in semantic)
    asr_satisfied = sum(
        asr_literal_preserved(output, item) for item in asr_annotations
    )
    stages = expected["stages"]
    variants = expected["allowedFinalVariants"]
    punctuation_variants = variants["punctuation"]
    paragraph_variants = variants["paragraphing"]
    exact = output == stages["formattedFinal"]
    matched_punctuation_variant = output in punctuation_variants
    matched_paragraph_variant = output in paragraph_variants
    accepted_final = (
        exact or matched_punctuation_variant or matched_paragraph_variant
    )
    supplied_fallbacks = result.get("fallbackOutputs", {})
    fallback_expectations = expected["fallbackExpectations"]
    fallback_matches = {
        scenario: supplied_fallbacks[scenario]
        == fallback_expectations[scenario]["expectedText"]
        for scenario in supplied_fallbacks
    }
    fallback_scenarios_passed = sum(fallback_matches.values())
    return {
        "fixtureID": fixture["fixtureID"],
        "mode": fixture["request"]["mode"],
        "categories": fixture.get("categories", []),
        "exact": exact,
        "acceptedFinal": accepted_final,
        "matchedPunctuationVariant": matched_punctuation_variant,
        "matchedParagraphVariant": matched_paragraph_variant,
        "stageMatches": {
            stage_name: output == stages[stage_name] for stage_name in STAGE_NAMES
        },
        "fallbackScenariosProvided": len(fallback_matches),
        "fallbackScenariosPassed": fallback_scenarios_passed,
        "fallbackMismatches": len(fallback_matches) - fallback_scenarios_passed,
        "fallbackScenarioMatches": fallback_matches,
        "requiredOperations": len(required),
        "requiredOperationsSatisfied": required_satisfied,
        "selectedSemanticOperations": len(selected_semantic_operations),
        "selectedSemanticOperationsSatisfied": selected_semantic_satisfied,
        "selectedASROperations": len(selected_asr_operations),
        "selectedASROperationsSatisfied": selected_asr_satisfied,
        "contextualFillerCandidates": len(contextual_filler_candidates),
        "contextualFillerTruePositives": contextual_filler_true_positives,
        "contextualFillerFalsePositives": contextual_filler_false_positives,
        "contextualFillerFalseNegatives": contextual_filler_false_negatives,
        "preservationConstraints": len(preservation),
        "preservationConstraintsSatisfied": preservation_satisfied,
        "protectedSpans": len(protected),
        "protectedSpansPreserved": protected_preserved,
        "semanticUnits": len(semantic),
        "semanticUnitsPreserved": semantic_preserved,
        "asrAnnotations": len(asr_annotations),
        "asrAnnotationsSatisfied": asr_satisfied,
        "residualRequiredOperations": len(required) - required_satisfied,
        "preservationViolations": (
            len(preservation) - preservation_satisfied
            + len(protected) - protected_preserved
            + len(semantic) - semantic_preserved
            + len(asr_annotations) - asr_satisfied
        ),
        "passedSafety": (
            preservation_satisfied == len(preservation)
            and protected_preserved == len(protected)
            and semantic_preserved == len(semantic)
            and asr_satisfied == len(asr_annotations)
        ),
    }


def aggregate_scores(scores: list[dict[str, Any]]) -> dict[str, Any]:
    totals = empty_metrics()
    by_mode: dict[str, collections.Counter[str]] = collections.defaultdict(empty_metrics)
    for score in scores:
        values = {
            "fixtures": 1,
            "exactPasses": int(score["exact"]),
            "acceptedFinalPasses": int(score["acceptedFinal"]),
            "punctuationVariantPasses": int(score["matchedPunctuationVariant"]),
            "paragraphVariantPasses": int(score["matchedParagraphVariant"]),
            "safetyPasses": int(score["passedSafety"]),
            "fallbackScenariosProvided": score["fallbackScenariosProvided"],
            "fallbackScenariosPassed": score["fallbackScenariosPassed"],
            "fallbackMismatches": score["fallbackMismatches"],
            "requiredOperations": score["requiredOperations"],
            "requiredOperationsSatisfied": score["requiredOperationsSatisfied"],
            "selectedSemanticOperations": score["selectedSemanticOperations"],
            "selectedSemanticOperationsSatisfied": score[
                "selectedSemanticOperationsSatisfied"
            ],
            "selectedASROperations": score["selectedASROperations"],
            "selectedASROperationsSatisfied": score[
                "selectedASROperationsSatisfied"
            ],
            "contextualFillerCandidates": score["contextualFillerCandidates"],
            "contextualFillerTruePositives": score[
                "contextualFillerTruePositives"
            ],
            "contextualFillerFalsePositives": score[
                "contextualFillerFalsePositives"
            ],
            "contextualFillerFalseNegatives": score[
                "contextualFillerFalseNegatives"
            ],
            "preservationConstraints": score["preservationConstraints"],
            "preservationConstraintsSatisfied": score[
                "preservationConstraintsSatisfied"
            ],
            "protectedSpans": score["protectedSpans"],
            "protectedSpansPreserved": score["protectedSpansPreserved"],
            "semanticUnits": score["semanticUnits"],
            "semanticUnitsPreserved": score["semanticUnitsPreserved"],
            "asrAnnotations": score["asrAnnotations"],
            "asrAnnotationsSatisfied": score["asrAnnotationsSatisfied"],
            "residualRequiredOperations": score["residualRequiredOperations"],
            "underEditedFixtures": int(score["residualRequiredOperations"] > 0),
            "preservationViolations": score["preservationViolations"],
        }
        totals.update(values)
        by_mode[score["mode"]].update(values)

    def with_rates(counter: collections.Counter[str]) -> dict[str, Any]:
        result = dict(counter)
        pairs = {
            "exactPassRate": ("exactPasses", "fixtures"),
            "acceptedFinalPassRate": ("acceptedFinalPasses", "fixtures"),
            "safetyPassRate": ("safetyPasses", "fixtures"),
            "fallbackPassRate": (
                "fallbackScenariosPassed", "fallbackScenariosProvided"
            ),
            "requiredOperationRecall": (
                "requiredOperationsSatisfied", "requiredOperations"
            ),
            "selectedSemanticOperationSatisfaction": (
                "selectedSemanticOperationsSatisfied", "selectedSemanticOperations"
            ),
            "selectedASROperationSatisfaction": (
                "selectedASROperationsSatisfied", "selectedASROperations"
            ),
            "preservationConstraintSatisfaction": (
                "preservationConstraintsSatisfied", "preservationConstraints"
            ),
            "protectedSpanPreservation": (
                "protectedSpansPreserved", "protectedSpans"
            ),
            "semanticUnitPreservation": (
                "semanticUnitsPreserved", "semanticUnits"
            ),
            "asrAnnotationSatisfaction": (
                "asrAnnotationsSatisfied", "asrAnnotations"
            ),
        }
        for name, (numerator, denominator) in pairs.items():
            result[name] = (
                counter[numerator] / counter[denominator]
                if counter[denominator] else None
            )
        contextual_predicted = (
            counter["contextualFillerTruePositives"]
            + counter["contextualFillerFalsePositives"]
        )
        contextual_gold = (
            counter["contextualFillerTruePositives"]
            + counter["contextualFillerFalseNegatives"]
        )
        result["contextualFillerPrecision"] = (
            counter["contextualFillerTruePositives"] / contextual_predicted
            if contextual_predicted else 1.0
        )
        result["contextualFillerRecall"] = (
            counter["contextualFillerTruePositives"] / contextual_gold
            if contextual_gold else 1.0
        )
        return result

    return {
        "totals": with_rates(totals),
        "byMode": {
            mode: with_rates(values) for mode, values in sorted(by_mode.items())
        },
    }


def command_evaluate(args: argparse.Namespace) -> int:
    fixtures = load_corpora(args.fixtures, include_draft=args.include_draft)
    results = load_results(Path(args.results))
    expected_ids = {fixture["fixtureID"] for fixture in fixtures}
    missing = sorted(expected_ids - set(results))
    unknown = sorted(set(results) - expected_ids)
    if missing and not args.allow_missing:
        raise FixtureError(f"results are missing {len(missing)} fixture(s)")
    scores = [
        score_fixture(fixture, results[fixture["fixtureID"]])
        for fixture in fixtures if fixture["fixtureID"] in results
    ]
    evaluation = {
        "evaluationVersion": SCHEMA_VERSION,
        "generatedAt": utc_now(),
        "fixtureFiles": [str(Path(item)) for item in args.fixtures],
        "missingFixtureIDs": missing,
        "unknownResultIDs": unknown,
        "aggregate": aggregate_scores(scores),
        "fixtures": scores,
    }
    if args.output:
        atomic_write_json(Path(args.output), evaluation)
        print(f"wrote evaluation for {len(scores)} fixture(s) to {args.output}")
    else:
        json.dump(evaluation, sys.stdout, ensure_ascii=False, indent=2)
        print()
    def passes_release_gates(values: dict[str, Any]) -> bool:
        return (
            values.get("acceptedFinalPasses") == values.get("fixtures")
            and values.get("safetyPasses") == values.get("fixtures")
            and values.get("requiredOperationsSatisfied")
            == values.get("requiredOperations")
            and values.get("selectedSemanticOperationsSatisfied")
            == values.get("selectedSemanticOperations")
            and values.get("selectedASROperationsSatisfied")
            == values.get("selectedASROperations")
            and values.get("fallbackMismatches", 0) == 0
            and values.get("contextualFillerPrecision", 0) >= 1.0
            and values.get("contextualFillerRecall", 0) >= 0.9
        )

    aggregate = evaluation["aggregate"]
    all_modes_pass = all(
        passes_release_gates(values)
        for values in aggregate["byMode"].values()
    )
    return 0 if (
        (not missing or args.allow_missing)
        and passes_release_gates(aggregate["totals"])
        and all_modes_pass
    ) else 1


def corpus_summary(fixtures: list[dict[str, Any]]) -> dict[str, Any]:
    modes = collections.Counter()
    approvals = collections.Counter()
    categories = collections.Counter()
    operation_kinds = collections.Counter()
    protected_kinds = collections.Counter()
    preservation_kinds = collections.Counter()
    fallback_behaviors = collections.Counter()
    approved_with_complete_stages = 0
    punctuation_variants = 0
    paragraph_variants = 0
    fallback_expectations = 0
    selected_optional_operations = 0
    selected_asr_operations = 0
    for fixture in fixtures:
        modes[fixture["request"]["mode"]] += 1
        approvals[fixture["approval"]["status"]] += 1
        categories.update(fixture.get("categories", []))
        expected = fixture.get("expected") or {}
        if fixture["approval"]["status"] == "approved" and all(
            isinstance(expected.get("stages", {}).get(stage), str)
            for stage in STAGE_NAMES
        ):
            approved_with_complete_stages += 1
        variants = expected.get("allowedFinalVariants", {})
        punctuation_variants += len(variants.get("punctuation", []))
        paragraph_variants += len(variants.get("paragraphing", []))
        for fallback in expected.get("fallbackExpectations", {}).values():
            if isinstance(fallback, dict):
                fallback_expectations += 1
                fallback_behaviors[fallback.get("behavior", "unknown")] += 1
        operation_kinds.update(
            item.get("operationKind", item.get("kind", "unknown"))
            for item in expected.get("operations", [])
        )
        protected_kinds.update(
            item.get("kind", "unknown") for item in expected.get("protectedSpans", [])
        )
        preservation_kinds.update(
            item.get("constraintKind", item.get("kind", "unknown"))
            for item in expected.get("preservationConstraints", [])
        )
        selected_optional_operations += len(
            expected.get("selectedOptionalOperationIDs", [])
        )
        selected_asr_operations += len(expected.get("selectedASROperationIDs", []))
    return {
        "fixtures": len(fixtures),
        "modes": dict(sorted(modes.items())),
        "approvals": dict(sorted(approvals.items())),
        "categories": dict(sorted(categories.items())),
        "operationKinds": dict(sorted(operation_kinds.items())),
        "protectedKinds": dict(sorted(protected_kinds.items())),
        "preservationConstraintKinds": dict(sorted(preservation_kinds.items())),
        "selectedOptionalOperations": selected_optional_operations,
        "selectedASROperations": selected_asr_operations,
        "approvedFixturesWithCompleteStages": approved_with_complete_stages,
        "allowedPunctuationVariants": punctuation_variants,
        "allowedParagraphVariants": paragraph_variants,
        "fallbackExpectations": fallback_expectations,
        "fallbackBehaviors": dict(sorted(fallback_behaviors.items())),
    }


def markdown_report(summary: dict[str, Any], evaluation: Any | None) -> str:
    lines = ["# Semantic Fixture Report", "", f"Fixtures: {summary['fixtures']}", ""]
    for heading, key in (
        ("Modes", "modes"), ("Approval", "approvals"),
        ("Categories", "categories"), ("Operation kinds", "operationKinds"),
        ("Protected kinds", "protectedKinds"),
        ("Preservation constraint kinds", "preservationConstraintKinds"),
        ("Fallback behaviors", "fallbackBehaviors"),
    ):
        lines.extend([f"## {heading}", ""])
        values = summary[key]
        if values:
            lines.extend(f"- {name}: {count}" for name, count in values.items())
        else:
            lines.append("- None")
        lines.append("")
    lines.extend([
        "## Gold contract",
        "",
        f"- approvedFixturesWithCompleteStages: "
        f"{summary['approvedFixturesWithCompleteStages']}",
        f"- allowedPunctuationVariants: {summary['allowedPunctuationVariants']}",
        f"- allowedParagraphVariants: {summary['allowedParagraphVariants']}",
        f"- fallbackExpectations: {summary['fallbackExpectations']}",
        f"- selectedOptionalOperations: {summary['selectedOptionalOperations']}",
        f"- selectedASROperations: {summary['selectedASROperations']}",
        "",
    ])
    if evaluation is not None:
        totals = evaluation.get("aggregate", {}).get("totals", {})
        lines.extend(["## Evaluation", ""])
        for name in (
            "exactPasses", "acceptedFinalPasses", "fixtures", "safetyPasses",
            "punctuationVariantPasses", "paragraphVariantPasses",
            "fallbackScenariosPassed", "fallbackScenariosProvided",
            "fallbackMismatches",
            "requiredOperationsSatisfied", "requiredOperations",
            "selectedSemanticOperationsSatisfied", "selectedSemanticOperations",
            "selectedASROperationsSatisfied", "selectedASROperations",
            "protectedSpansPreserved", "protectedSpans",
            "semanticUnitsPreserved", "semanticUnits",
            "asrAnnotationsSatisfied", "asrAnnotations",
            "preservationConstraintsSatisfied", "preservationConstraints",
            "residualRequiredOperations", "underEditedFixtures",
            "preservationViolations",
        ):
            if name in totals:
                lines.append(f"- {name}: {totals[name]}")
        lines.append("")
    return "\n".join(lines)


def command_report(args: argparse.Namespace) -> int:
    fixtures = load_corpora(args.fixtures, include_draft=True) if args.fixtures else []
    summary = corpus_summary(fixtures)
    evaluation = load_json(Path(args.evaluation)) if args.evaluation else None
    if args.format == "json":
        json.dump({"corpus": summary, "evaluation": evaluation}, sys.stdout, indent=2)
        print()
    else:
        print(markdown_report(summary, evaluation))
    return 0


REQUIRED_RELEASE_GATES = {
    "privateGovernance",
    "privateExactFinals",
    "mandatoryAndASRExact",
    "candidateEligibilityExact",
    "optionalSelectionExact",
    "perModePrecisionRecall",
    "sanitizedRealCorpus",
    "syntheticCorpus",
    "smokeInvariants",
    "protectedSemanticPreservation",
    "unsafeOutputBlocked",
    "deadlineFallback",
    "swiftTests",
    "fixtureTests",
}

VERIFIED_RELEASE_GATES = {
    "fixtureTests",
    "swiftTests",
    "unsafeOutputBlocked",
    "deadlineFallback",
}
VERIFICATION_FALLBACK_SCENARIOS = {
    "unavailable",
    "timeout",
    "invalidGeneration",
    "oversizedInput",
    "partialGeneration",
}
FALLBACK_RUNTIME_CONTRACT_FAILURE_CODES = {
    "fallback.contract.missingResult",
    "fallback.contract.pathMismatch",
    "fallback.contract.replayMismatch",
    "fallback.contract.mandatoryBaselineNotApplied",
    "fallback.contract.residualRequired",
    "fallback.contract.preservationViolation",
    "fallback.contract.finalizationCount",
    "fallback.contract.deadlineExceeded",
}
VERIFICATION_COMPONENTS = (
    "fixtureSuite",
    "swiftSuite",
    "unsafeOutputCases",
    "deadlineFallbackScenarios",
)


def verification_component_binding(
    component: str,
    report: Any,
    *,
    source_commit: str,
) -> dict[str, str]:
    """Create a path-independent identity for one durable verification report."""
    if component not in VERIFICATION_COMPONENTS:
        raise FixtureError(f"unknown verification component: {component}")
    report_hash = sha256_bytes(canonical_json(report))
    identity = sha256_bytes(canonical_json({
        "domain": "semantic-release-verification-component-v1",
        "component": component,
        "sourceCommit": source_commit,
        "reportHash": report_hash,
    }))
    return {
        "artifactID": f"{component}:{identity}",
        "hashDomain": CORPUS_HASH_DOMAIN,
        "reportHash": report_hash,
        "sourceCommit": source_commit,
    }


def is_nonnegative_json_integer(value: Any) -> bool:
    """JSON booleans are not accepted where a report declares a count."""
    return isinstance(value, int) and not isinstance(value, bool) and value >= 0


def require_exact_object_fields(
    value: Any, fields: set[str], label: str
) -> dict[str, Any]:
    if not isinstance(value, dict) or set(value) != fields:
        raise FixtureError(f"{label} has an invalid schema")
    return value


def validate_shadow_effect_counts(
    counts: Any, label: str, *, expected: int
) -> None:
    counts = require_exact_object_fields(
        counts,
        {"expected", "truePositives", "falsePositives", "falseNegatives"},
        label,
    )
    if not all(is_nonnegative_json_integer(counts[field]) for field in counts):
        raise FixtureError(f"{label} must contain non-negative integer counts")
    if counts["expected"] != expected:
        raise FixtureError(f"{label}.expected must equal corpus ledger count {expected}")
    if counts["truePositives"] + counts["falseNegatives"] != expected:
        raise FixtureError(f"{label} does not reconcile with its denominator")


def require_exact_effect_counts(
    report: dict[str, Any], field: str, label: str, *, expected: int
) -> None:
    counts = report.get(field)
    validate_shadow_effect_counts(counts, f"{label}.{field}", expected=expected)
    reported_expected = counts.get("expected")
    true_positives = counts.get("truePositives")
    false_positives = counts.get("falsePositives")
    false_negatives = counts.get("falseNegatives")
    if reported_expected != expected:
        raise FixtureError(
            f"{label}.{field}.expected must equal corpus ledger count {expected}"
        )
    if (
        true_positives != reported_expected
        or false_positives != 0
        or false_negatives != 0
    ):
        raise FixtureError(f"{label}.{field} is not exact")


def release_corpus_contract(corpus: dict[str, Any]) -> dict[str, Any]:
    """Return text-free effect denominators derived from an approved corpus."""
    effects = collections.Counter()
    candidate_by_mode: collections.Counter[str] = collections.Counter()
    for fixture in corpus.get("fixtures", []):
        if not isinstance(fixture, dict):
            continue
        expected = fixture.get("expected", {})
        operations = expected.get("operations", [])
        mode = fixture.get("request", {}).get("mode")
        required = [
            item for item in operations
            if isinstance(item, dict) and item.get("disposition") == "required"
        ]
        candidates = [
            item for item in operations
            if isinstance(item, dict)
            and item.get("disposition") == "optional"
            and item.get("activation", "independent") == "independent"
            and item.get("operationKind") not in ASR_OPERATION_KINDS
        ]
        effects["mandatoryEffects"] += len(required)
        effects["candidateEligibility"] += len(candidates)
        effects["optionalSelectionEffects"] += len(
            expected.get("selectedOptionalOperationIDs", [])
        )
        effects["asrEffects"] += len(expected.get("selectedASROperationIDs", []))
        effects["preservationChecks"] += sum(
            1
            for field in (
                "protectedSpans", "semanticUnits", "preservationConstraints"
            )
            for item in expected.get(field, [])
            if isinstance(item, dict)
            and isinstance(item.get("expectedLiteral", item.get("source")), str)
            and bool(item.get("expectedLiteral", item.get("source")))
        )
        if isinstance(mode, str):
            candidate_by_mode[mode] += len(candidates)
    return {
        **dict(effects),
        "candidateByMode": {
            mode: count for mode, count in sorted(candidate_by_mode.items())
            if count > 0
        },
    }


def release_fixture_decision_contract(
    corpus: dict[str, Any],
) -> dict[str, dict[str, Any]]:
    """Return the pseudonymous per-fixture effect ledger for shadow traces."""
    result: dict[str, dict[str, Any]] = {}
    for fixture in corpus.get("fixtures", []):
        if not isinstance(fixture, dict):
            continue
        fixture_id = fixture.get("fixtureID")
        mode = fixture.get("request", {}).get("mode")
        expected = fixture.get("expected", {})
        operations = expected.get("operations", [])
        candidate_ids = sorted(
            item["operationID"]
            for item in operations
            if isinstance(item, dict)
            and item.get("disposition") == "optional"
            and item.get("activation", "independent") == "independent"
            and item.get("operationKind") not in ASR_OPERATION_KINDS
            and isinstance(item.get("operationID"), str)
        )
        selected_ids = sorted(expected.get("selectedOptionalOperationIDs", []))
        if not isinstance(fixture_id, str) or fixture_id in result:
            raise FixtureError("shadow fixture contract contains invalid fixture IDs")
        result[fixture_id] = {
            "mode": mode,
            "candidateEffectIDs": candidate_ids,
            "expectedSelectedEffectIDs": selected_ids,
        }
    return result


def is_shadow_effect_id(value: Any) -> bool:
    return isinstance(value, str) and SHADOW_EFFECT_ID_PATTERN.fullmatch(value) is not None


def is_shadow_diagnostic_code(value: Any) -> bool:
    return (
        isinstance(value, str)
        and len(value) <= 160
        and SHADOW_DIAGNOSTIC_CODE_PATTERN.fullmatch(value) is not None
    )


def validate_shadow_id_list(value: Any, label: str) -> list[str]:
    if not isinstance(value, list) or not all(is_shadow_effect_id(item) for item in value):
        raise FixtureError(f"{label} must contain only pseudonymous effect IDs")
    if value != sorted(set(value)):
        raise FixtureError(f"{label} must contain unique sorted effect IDs")
    return value


def validate_shadow_code_list(value: Any, label: str) -> list[str]:
    if not isinstance(value, list) or not all(
        is_shadow_diagnostic_code(item) for item in value
    ):
        raise FixtureError(f"{label} must contain only diagnostic codes")
    if value != sorted(set(value)):
        raise FixtureError(f"{label} must contain unique sorted diagnostic codes")
    return value


def shadow_selection_counts(
    decisions: list[dict[str, Any]], field: str
) -> dict[str, int]:
    true_positives = 0
    false_positives = 0
    false_negatives = 0
    for decision in decisions:
        expected = set(decision["expectedSelectedEffectIDs"])
        actual = set(decision[field])
        true_positives += len(expected & actual)
        false_positives += len(actual - expected)
        false_negatives += len(expected - actual)
    return {
        "expected": true_positives + false_negatives,
        "truePositives": true_positives,
        "falsePositives": false_positives,
        "falseNegatives": false_negatives,
    }


def validate_shadow_fixture_decisions(
    value: Any,
    *,
    label: str,
    corpus: dict[str, Any],
) -> list[dict[str, Any]]:
    contract = release_fixture_decision_contract(corpus)
    if not isinstance(value, list) or len(value) != len(contract):
        raise FixtureError(f"{label} must contain one decision per fixture")
    decisions: list[dict[str, Any]] = []
    seen_fixture_ids: set[str] = set()
    id_fields = {
        "candidateEffectIDs",
        "expectedSelectedEffectIDs",
        "selectorSelectedEffectIDs",
        "verifierSelectedEffectIDs",
        "intersectedEffectIDs",
        "appliedEffectIDs",
        "falsePositiveEffectIDs",
        "falseNegativeEffectIDs",
        "selectorFalsePositiveEffectIDs",
        "selectorFalseNegativeEffectIDs",
        "verifierFalsePositiveEffectIDs",
        "verifierFalseNegativeEffectIDs",
    }
    for index, raw_decision in enumerate(value):
        item_label = f"{label}[{index}]"
        decision = require_exact_object_fields(
            raw_decision, SHADOW_FIXTURE_DECISION_FIELDS, item_label
        )
        fixture_id = decision.get("fixtureID")
        if (
            not isinstance(fixture_id, str)
            or fixture_id not in contract
            or fixture_id in seen_fixture_ids
        ):
            raise FixtureError(f"{item_label}.fixtureID is not corpus-bound")
        seen_fixture_ids.add(fixture_id)
        fixture_contract = contract[fixture_id]
        mode = decision.get("mode")
        if mode not in SHADOW_DECISION_MODES or mode != fixture_contract["mode"]:
            raise FixtureError(f"{item_label}.mode is invalid")
        for field in id_fields:
            validate_shadow_id_list(decision.get(field), f"{item_label}.{field}")
        if decision["candidateEffectIDs"] != fixture_contract["candidateEffectIDs"]:
            raise FixtureError(f"{item_label}.candidateEffectIDs is not corpus-bound")
        if (
            decision["expectedSelectedEffectIDs"]
            != fixture_contract["expectedSelectedEffectIDs"]
        ):
            raise FixtureError(
                f"{item_label}.expectedSelectedEffectIDs is not corpus-bound"
            )
        candidates = set(decision["candidateEffectIDs"])
        expected = set(decision["expectedSelectedEffectIDs"])
        selector = set(decision["selectorSelectedEffectIDs"])
        verifier = set(decision["verifierSelectedEffectIDs"])
        intersected = set(decision["intersectedEffectIDs"])
        applied = set(decision["appliedEffectIDs"])
        if not expected <= candidates or not selector <= candidates or not verifier <= candidates:
            raise FixtureError(f"{item_label} selections must be candidate-bound")
        if intersected != selector & verifier:
            raise FixtureError(f"{item_label}.intersectedEffectIDs is inconsistent")
        if not applied <= intersected:
            raise FixtureError(f"{item_label}.appliedEffectIDs is inconsistent")
        expected_sets = {
            "falsePositiveEffectIDs": applied - expected,
            "falseNegativeEffectIDs": expected - applied,
            "selectorFalsePositiveEffectIDs": selector - expected,
            "selectorFalseNegativeEffectIDs": expected - selector,
            "verifierFalsePositiveEffectIDs": verifier - expected,
            "verifierFalseNegativeEffectIDs": expected - verifier,
        }
        for field, expected_set in expected_sets.items():
            if set(decision[field]) != expected_set:
                raise FixtureError(f"{item_label}.{field} is inconsistent")
        rejections = decision.get("rejections")
        if not isinstance(rejections, list):
            raise FixtureError(f"{item_label}.rejections must be an array")
        seen_rejections: set[tuple[str, str, int | None]] = set()
        for rejection_index, raw_rejection in enumerate(rejections):
            rejection_label = f"{item_label}.rejections[{rejection_index}]"
            if not isinstance(raw_rejection, dict) or set(raw_rejection) not in (
                {"effectID", "reasonCode"},
                {"effectID", "reasonCode", "chunkIndex"},
            ):
                raise FixtureError(f"{rejection_label} has an invalid schema")
            effect_id = raw_rejection.get("effectID")
            reason_code = raw_rejection.get("reasonCode")
            chunk_index = raw_rejection.get("chunkIndex")
            if not is_shadow_effect_id(effect_id) or effect_id not in candidates:
                raise FixtureError(f"{rejection_label}.effectID is not candidate-bound")
            if not is_shadow_diagnostic_code(reason_code):
                raise FixtureError(f"{rejection_label}.reasonCode is invalid")
            if "chunkIndex" in raw_rejection and not is_nonnegative_json_integer(
                chunk_index
            ):
                raise FixtureError(f"{rejection_label}.chunkIndex is invalid")
            key = (effect_id, reason_code, chunk_index)
            if key in seen_rejections:
                raise FixtureError(f"{rejection_label} is duplicated")
            seen_rejections.add(key)
        validate_shadow_code_list(
            decision.get("chunkDecisionCodes"),
            f"{item_label}.chunkDecisionCodes",
        )
        if decision.get("outputStage") not in SHADOW_OUTPUT_STAGES:
            raise FixtureError(f"{item_label}.outputStage is invalid")
        for field in ("exactFinal", "acceptedFinal"):
            if not isinstance(decision.get(field), bool):
                raise FixtureError(f"{item_label}.{field} must be a boolean")
        decisions.append(decision)
    if set(contract) != seen_fixture_ids:
        raise FixtureError(f"{label} does not exactly cover the corpus")
    return decisions


def validate_release_shadow_report(
    report: Any,
    *,
    label: str,
    corpus_kind: str,
    expected_fixtures: int,
    expected_corpus_hash: str,
    corpus_contract: dict[str, Any],
    corpus: dict[str, Any],
) -> None:
    if not isinstance(report, dict):
        raise FixtureError(f"{label} must be an object")
    if report.get("shadowReportVersion") != SHADOW_REPORT_VERSION:
        raise FixtureError(f"{label}.shadowReportVersion is unsupported")
    require_exact_object_fields(report, SHADOW_REPORT_FIELDS, label)
    if report.get("corpusKind") != corpus_kind:
        raise FixtureError(f"{label}.corpusKind must equal {corpus_kind}")
    if report.get("selectorPromptRevision") != SHADOW_SELECTOR_PROMPT_REVISION:
        raise FixtureError(f"{label}.selectorPromptRevision is unsupported")
    if report.get("corpusHashDomain") != CORPUS_HASH_DOMAIN:
        raise FixtureError(f"{label}.corpusHashDomain is unsupported")
    if not valid_self_hash(report):
        raise FixtureError(f"{label}.selfHash is invalid")
    if report.get("corpusHash") != expected_corpus_hash:
        raise FixtureError(f"{label}.corpusHash is not bound to its corpus artifact")
    if not is_nonnegative_json_integer(report.get("fixtureCount")) or report.get(
        "fixtureCount"
    ) != expected_fixtures:
        raise FixtureError(f"{label}.fixtureCount must equal {expected_fixtures}")
    if not is_nonnegative_json_integer(report.get("exactFinalPasses")) or report.get(
        "exactFinalPasses"
    ) != expected_fixtures:
        raise FixtureError(f"{label}.exactFinalPasses must equal {expected_fixtures}")
    for field in (
        "mandatoryEffects", "asrEffects", "candidateEligibility",
        "optionalSelectionEffects",
    ):
        require_exact_effect_counts(
            report, field, label, expected=corpus_contract.get(field, 0)
        )
    expected_optional = corpus_contract.get("optionalSelectionEffects", 0)
    for field in (
        "selectorOptionalSelectionEffects",
        "verifierOptionalSelectionEffects",
    ):
        validate_shadow_effect_counts(
            report.get(field), f"{label}.{field}", expected=expected_optional
        )
    per_mode = report.get("perModeCandidateMetrics")
    expected_by_mode = corpus_contract.get("candidateByMode", {})
    if not isinstance(per_mode, dict) or set(per_mode) != set(expected_by_mode):
        raise FixtureError(
            f"{label}.perModeCandidateMetrics must exactly cover eligible modes"
        )
    for mode, expected in expected_by_mode.items():
        require_exact_effect_counts(
            {"counts": per_mode.get(mode)}, "counts", f"{label}.{mode}",
            expected=expected,
        )
    if not is_nonnegative_json_integer(report.get("optionalFinalPasses")) or report.get(
        "optionalFinalPasses"
    ) != expected_fixtures:
        raise FixtureError(f"{label}.optionalFinalPasses must equal {expected_fixtures}")
    preservation = report.get("preservation")
    if not isinstance(preservation, dict):
        raise FixtureError(f"{label}.preservation must be an object")
    expected_preservation = corpus_contract.get("preservationChecks", 0)
    if set(preservation) != {"denominator", "checksExecuted", "violations"}:
        raise FixtureError(f"{label}.preservation has an invalid schema")
    if not all(is_nonnegative_json_integer(value) for value in preservation.values()):
        raise FixtureError(f"{label}.preservation must contain non-negative integers")
    if (
        preservation.get("denominator") != expected_preservation
        or preservation.get("checksExecuted") != expected_preservation
    ):
        raise FixtureError(
            f"{label}.preservation must execute the complete corpus ledger"
        )
    if preservation.get("violations") != 0:
        raise FixtureError(f"{label}.preservation contains violations")
    raw_counts = report.get("rawCounts")
    if not isinstance(raw_counts, dict) or set(raw_counts) != {
        "rejected", "retries", "baselineMatches", "residualRequiredOperations"
    }:
        raise FixtureError(f"{label}.rawCounts has an invalid schema")
    if not all(is_nonnegative_json_integer(raw_counts[field]) for field in raw_counts):
        raise FixtureError(f"{label}.rawCounts must be non-negative integers")
    if raw_counts["baselineMatches"] != expected_fixtures:
        raise FixtureError(f"{label}.rawCounts.baselineMatches is incomplete")
    if raw_counts["residualRequiredOperations"] != 0:
        raise FixtureError(f"{label}.rawCounts contains residual required work")
    decisions = validate_shadow_fixture_decisions(
        report.get("fixtureDecisions"),
        label=f"{label}.fixtureDecisions",
        corpus=corpus,
    )
    decision_metrics = {
        "optionalSelectionEffects": shadow_selection_counts(
            decisions, "appliedEffectIDs"
        ),
        "selectorOptionalSelectionEffects": shadow_selection_counts(
            decisions, "selectorSelectedEffectIDs"
        ),
        "verifierOptionalSelectionEffects": shadow_selection_counts(
            decisions, "verifierSelectedEffectIDs"
        ),
    }
    for field, computed in decision_metrics.items():
        if report.get(field) != computed:
            raise FixtureError(f"{label}.{field} does not match fixture decisions")
    if sum(bool(item["exactFinal"]) for item in decisions) != report["exactFinalPasses"]:
        raise FixtureError(f"{label}.exactFinalPasses does not match fixture decisions")
    if sum(bool(item["acceptedFinal"]) for item in decisions) != report[
        "optionalFinalPasses"
    ]:
        raise FixtureError(f"{label}.optionalFinalPasses does not match fixture decisions")


def validate_per_mode_candidate_metrics(
    metrics: Any,
    *,
    expected_by_mode: dict[str, int],
    global_true_positives: int,
    global_false_positives: int,
    global_false_negatives: int,
) -> None:
    if not isinstance(metrics, dict):
        raise FixtureError("release rawMetrics.perModeCandidateMetrics must be an object")
    if set(metrics) != set(expected_by_mode):
        raise FixtureError(
            "release candidate metrics must exactly cover every eligible mode"
        )
    totals = collections.Counter()
    for mode, expected in expected_by_mode.items():
        counts = metrics.get(mode)
        if not isinstance(counts, dict):
            raise FixtureError(f"release candidate metrics missing {mode}")
        true_positives = counts.get("truePositives")
        false_positives = counts.get("falsePositives")
        false_negatives = counts.get("falseNegatives")
        if not all(
            isinstance(value, int) and value >= 0
            for value in (true_positives, false_positives, false_negatives)
        ):
            raise FixtureError(f"release candidate metrics for {mode} are invalid")
        predicted = true_positives + false_positives
        gold = true_positives + false_negatives
        if predicted <= 0 or gold <= 0:
            raise FixtureError(f"release candidate metrics for {mode} need nonzero denominators")
        if gold != expected:
            raise FixtureError(
                f"release candidate metrics for {mode} do not match corpus ledger"
            )
        if false_positives != 0:
            raise FixtureError(f"release candidate precision for {mode} is below 100%")
        if true_positives / gold < 0.9:
            raise FixtureError(f"release candidate recall for {mode} is below 90%")
        totals.update({
            "truePositives": true_positives,
            "falsePositives": false_positives,
            "falseNegatives": false_negatives,
        })
    if (
        totals["truePositives"] != global_true_positives
        or totals["falsePositives"] != global_false_positives
        or totals["falseNegatives"] != global_false_negatives
    ):
        raise FixtureError(
            "release global candidate metrics do not reconcile with per-mode metrics"
        )


def validate_release_smoke_report(
    report: Any,
    *,
    expected_corpus_hashes: dict[str, str],
    preservation_checks_per_run: int,
) -> None:
    if not isinstance(report, dict):
        raise FixtureError("release smoke report must be an object")
    if report.get("smokeReportVersion") != SMOKE_REPORT_VERSION:
        raise FixtureError("release smoke report version is unsupported")
    if report.get("corpusHashDomain") != CORPUS_HASH_DOMAIN:
        raise FixtureError("release smoke report corpusHashDomain is unsupported")
    if not valid_self_hash(report):
        raise FixtureError("release smoke report selfHash is invalid")
    ambiguous_legacy_fields = {
        "corpusHash", "runsPerSanitizedFixture"
    } & set(report)
    if ambiguous_legacy_fields:
        raise FixtureError(
            "release smoke report contains ambiguous legacy fields: "
            + ", ".join(sorted(ambiguous_legacy_fields))
        )
    expected_corpora = {"sanitizedReal": 13, "synthetic": 18}
    corpora = report.get("corpora")
    if not isinstance(corpora, dict) or set(corpora) != set(expected_corpora):
        raise FixtureError(
            "release smoke report corpora must contain sanitizedReal and synthetic"
        )
    runs = report.get("runsPerFixture")
    if not isinstance(runs, int) or runs < 3:
        raise FixtureError("release smoke evidence requires at least three runs per fixture")
    expected_fixture_total = sum(expected_corpora.values())
    if report.get("fixtureCount") != expected_fixture_total:
        raise FixtureError(
            f"release smoke report requires {expected_fixture_total} fixtures"
        )
    for corpus_kind, expected_fixtures in expected_corpora.items():
        accounting = corpora.get(corpus_kind)
        label = f"release smoke report corpora.{corpus_kind}"
        if not isinstance(accounting, dict):
            raise FixtureError(f"{label} must be an object")
        if accounting.get("corpusHash") != expected_corpus_hashes.get(corpus_kind):
            raise FixtureError(f"{label}.corpusHash is not bound to its corpus artifact")
        if accounting.get("fixtureCount") != expected_fixtures:
            raise FixtureError(
                f"{label}.fixtureCount must equal {expected_fixtures}"
            )
        if accounting.get("totalRuns") != expected_fixtures * runs:
            raise FixtureError(f"{label}.totalRuns is inconsistent")
    if report.get("totalRuns") != expected_fixture_total * runs:
        raise FixtureError("release smoke totalRuns is inconsistent")
    if report.get("invariantFailures") != 0:
        raise FixtureError("release smoke evidence contains invariant failures")
    preservation = report.get("preservation")
    if not isinstance(preservation, dict) or set(preservation) != {
        "denominator", "checksExecuted", "violations"
    }:
        raise FixtureError("release smoke preservation must be an object")
    expected_preservation = preservation_checks_per_run * runs
    if (
        preservation.get("denominator") != expected_preservation
        or preservation.get("checksExecuted") != expected_preservation
    ):
        raise FixtureError(
            "release smoke preservation must execute the complete public ledger"
        )
    if preservation.get("violations") != 0:
        raise FixtureError("release smoke preservation contains violations")
    raw_counts = report.get("rawCounts")
    raw_count_fields = {
        "applied", "rejected", "retries", "baselineChunks", "latencySamples",
        "latencyP50Ms", "latencyP95Ms", "latencyMaxMs",
        "partialChunkOutcomes", "baselineOnlyOutcomes", "fallbackOutcomes",
        "residualRequiredOperations", "latencyLimitMs", "latencyOverLimit",
    }
    if not isinstance(raw_counts, dict) or set(raw_counts) != raw_count_fields:
        raise FixtureError("release smoke rawCounts has an invalid schema")
    if not all(
        isinstance(raw_counts.get(field), int) and raw_counts[field] >= 0
        for field in raw_count_fields
    ):
        raise FixtureError("release smoke rawCounts must be non-negative integers")
    if raw_counts["latencySamples"] != report["totalRuns"]:
        raise FixtureError("release smoke latencySamples must equal totalRuns")
    if raw_counts["residualRequiredOperations"] != 0:
        raise FixtureError("release smoke contains residual required work")
    non_exact_outcome_fields = (
        "partialChunkOutcomes", "baselineOnlyOutcomes", "fallbackOutcomes"
    )
    non_exact_outcomes = [
        field for field in non_exact_outcome_fields if raw_counts[field] != 0
    ]
    if non_exact_outcomes:
        raise FixtureError(
            "release smoke exact-final gate requires zero outcomes for: "
            + ", ".join(non_exact_outcomes)
        )
    if raw_counts["latencyLimitMs"] != 46_000:
        raise FixtureError("release smoke latencyLimitMs must equal 46000")
    if (
        raw_counts["latencyOverLimit"] != 0
        or raw_counts["latencyMaxMs"] > raw_counts["latencyLimitMs"]
    ):
        raise FixtureError("release smoke exceeded the 46-second deadline")
    if not (
        raw_counts["latencyP50Ms"]
        <= raw_counts["latencyP95Ms"]
        <= raw_counts["latencyMaxMs"]
    ):
        raise FixtureError("release smoke latency percentiles are inconsistent")


def _validate_verification_counts(
    report: Any,
    *,
    label: str,
    fields: set[str],
) -> None:
    if not isinstance(report, dict) or set(report) != fields:
        raise FixtureError(
            f"{label} must contain exactly: {', '.join(sorted(fields))}"
        )
    for field in fields:
        if type(report.get(field)) is not int or report[field] < 0:
            raise FixtureError(f"{label}.{field} must be a non-negative integer")
    if report["executed"] <= 0:
        raise FixtureError(f"{label}.executed must be positive")
    if report["failures"] != 0:
        raise FixtureError(f"{label}.failures must be zero")


def validate_fallback_runtime_evidence(report: Any) -> None:
    """Validate the text-free, machine-derived fallback runtime component."""
    label = "release verification deadlineFallbackScenarios"
    expected_fields = {
        "fallbackEvidenceVersion", "producer", "scenarios", "aggregate",
        "selfHash",
    }
    report = require_exact_object_fields(report, expected_fields, label)
    if report.get("fallbackEvidenceVersion") != FALLBACK_RUNTIME_EVIDENCE_VERSION:
        raise FixtureError(f"{label} version is unsupported")
    if report.get("producer") != FALLBACK_RUNTIME_EVIDENCE_PRODUCER:
        raise FixtureError(f"{label} producer is not the fallback runtime XCTest")
    if not valid_self_hash(report):
        raise FixtureError(f"{label} selfHash is invalid")

    scenario_fields = {
        "scenarioID", "executed", "failures", "elapsedMilliseconds",
        "maxElapsedMilliseconds", "latencyLimitMilliseconds",
        "contractSatisfied", "contractFailureCodes",
        "residualRequiredOperations",
        "preservationViolations", "finalizationCount",
    }
    scenarios = report.get("scenarios")
    if not isinstance(scenarios, list):
        raise FixtureError(f"{label}.scenarios must be an array")
    scenario_ids = [
        scenario.get("scenarioID") if isinstance(scenario, dict) else None
        for scenario in scenarios
    ]
    if (
        any(not isinstance(scenario_id, str) for scenario_id in scenario_ids)
        or len(scenario_ids) != len(VERIFICATION_FALLBACK_SCENARIOS)
        or set(scenario_ids) != VERIFICATION_FALLBACK_SCENARIOS
        or len(scenario_ids) != len(set(scenario_ids))
    ):
        raise FixtureError(
            f"{label} must contain exactly one result for: "
            + ", ".join(sorted(VERIFICATION_FALLBACK_SCENARIOS))
        )

    for index, scenario in enumerate(scenarios):
        scenario = require_exact_object_fields(
            scenario,
            scenario_fields,
            f"{label}.scenarios[{index}]",
        )
        scenario_label = f"{label}.{scenario['scenarioID']}"
        count_fields = {
            "executed", "failures", "elapsedMilliseconds",
            "maxElapsedMilliseconds", "latencyLimitMilliseconds",
            "residualRequiredOperations", "preservationViolations",
            "finalizationCount",
        }
        if not all(
            is_nonnegative_json_integer(scenario.get(field))
            for field in count_fields
        ):
            raise FixtureError(
                f"{scenario_label} must contain non-negative integer metrics"
            )
        if scenario["executed"] != 1:
            raise FixtureError(f"{scenario_label}.executed must equal one")
        if scenario["failures"] != 0:
            raise FixtureError(f"{scenario_label}.failures must be zero")
        if scenario.get("contractSatisfied") is not True:
            raise FixtureError(f"{scenario_label}.contractSatisfied must be true")
        failure_codes = scenario.get("contractFailureCodes")
        if (
            not isinstance(failure_codes, list)
            or any(
                not isinstance(code, str)
                or code not in FALLBACK_RUNTIME_CONTRACT_FAILURE_CODES
                for code in failure_codes
            )
            or len(failure_codes) != len(set(failure_codes))
        ):
            raise FixtureError(
                f"{scenario_label}.contractFailureCodes is invalid"
            )
        if failure_codes:
            raise FixtureError(
                f"{scenario_label}.contractFailureCodes must be empty"
            )
        if scenario["residualRequiredOperations"] != 0:
            raise FixtureError(f"{scenario_label} contains residual required work")
        if scenario["preservationViolations"] != 0:
            raise FixtureError(f"{scenario_label} contains preservation violations")
        if scenario["finalizationCount"] != 1:
            raise FixtureError(f"{scenario_label} must finalize exactly once")
        if scenario["latencyLimitMilliseconds"] != 46_000:
            raise FixtureError(f"{scenario_label} latency limit must equal 46000")
        if (
            scenario["elapsedMilliseconds"]
            != scenario["maxElapsedMilliseconds"]
            or scenario["maxElapsedMilliseconds"]
            > scenario["latencyLimitMilliseconds"]
        ):
            raise FixtureError(f"{scenario_label} exceeded its runtime deadline")

    aggregate_fields = {
        "scenarioCount", "executed", "failures", "contractFailures",
        "residualRequiredOperations", "preservationViolations",
        "finalizationCount", "latencyOverLimit", "maxElapsedMilliseconds",
        "latencyLimitMilliseconds",
    }
    aggregate = require_exact_object_fields(
        report.get("aggregate"), aggregate_fields, f"{label}.aggregate"
    )
    if not all(
        is_nonnegative_json_integer(aggregate.get(field))
        for field in aggregate_fields
    ):
        raise FixtureError(f"{label}.aggregate must contain integer counts")

    expected_aggregate = {
        "scenarioCount": len(scenarios),
        "executed": sum(item["executed"] for item in scenarios),
        "failures": sum(item["failures"] for item in scenarios),
        "contractFailures": sum(
            item["contractSatisfied"] is not True for item in scenarios
        ),
        "residualRequiredOperations": sum(
            item["residualRequiredOperations"] for item in scenarios
        ),
        "preservationViolations": sum(
            item["preservationViolations"] for item in scenarios
        ),
        "finalizationCount": sum(
            item["finalizationCount"] for item in scenarios
        ),
        "latencyOverLimit": sum(
            item["maxElapsedMilliseconds"] > item["latencyLimitMilliseconds"]
            for item in scenarios
        ),
        "maxElapsedMilliseconds": max(
            item["maxElapsedMilliseconds"] for item in scenarios
        ),
        "latencyLimitMilliseconds": 46_000,
    }
    if aggregate != expected_aggregate:
        raise FixtureError(f"{label}.aggregate does not reconcile with scenarios")


def validate_verification_evidence(
    verification: Any,
    *,
    source_commit: str,
) -> None:
    """Validate release test evidence without accepting asserted booleans alone."""
    expected_fields = {
        "verificationVersion",
        "sourceCommit",
        "fixtureSuite",
        "swiftSuite",
        "unsafeOutputCases",
        "deadlineFallbackScenarios",
        "componentBindings",
        "selfHash",
    }
    if not isinstance(verification, dict) or set(verification) != expected_fields:
        raise FixtureError(
            "release verification evidence has an invalid top-level schema"
        )
    if verification.get("verificationVersion") != VERIFICATION_VERSION:
        raise FixtureError("release verification evidence version is unsupported")
    if not valid_self_hash(verification):
        raise FixtureError("release verification evidence selfHash is invalid")
    verification_commit = verification.get("sourceCommit")
    if not isinstance(verification_commit, str) or not re.fullmatch(
        r"[0-9a-f]{7,40}", verification_commit
    ):
        raise FixtureError(
            "release verification evidence sourceCommit must be a Git commit hash"
        )
    if verification_commit != source_commit:
        raise FixtureError(
            "release verification evidence sourceCommit does not match "
            "release evidence.source.commit"
        )

    suite_fields = {"executed", "failures"}
    _validate_verification_counts(
        verification["fixtureSuite"],
        label="release verification fixtureSuite",
        fields=suite_fields,
    )
    _validate_verification_counts(
        verification["swiftSuite"],
        label="release verification swiftSuite",
        fields=suite_fields,
    )
    unsafe = verification["unsafeOutputCases"]
    _validate_verification_counts(
        unsafe,
        label="release verification unsafeOutputCases",
        fields={"executed", "blocked", "failures"},
    )
    if unsafe["blocked"] != unsafe["executed"]:
        raise FixtureError(
            "release verification unsafeOutputCases.blocked must equal executed"
        )

    validate_fallback_runtime_evidence(
        verification["deadlineFallbackScenarios"]
    )

    bindings = verification["componentBindings"]
    if not isinstance(bindings, dict) or set(bindings) != set(
        VERIFICATION_COMPONENTS
    ):
        raise FixtureError(
            "release verification componentBindings must cover every component"
        )
    for component in VERIFICATION_COMPONENTS:
        expected_binding = verification_component_binding(
            component,
            verification[component],
            source_commit=source_commit,
        )
        if bindings.get(component) != expected_binding:
            raise FixtureError(
                f"release verification {component} artifact binding is invalid"
            )


def build_verification_evidence(
    source_commit: str,
    fixture_suite: dict[str, Any],
    swift_suite: dict[str, Any],
    unsafe_output_cases: dict[str, Any],
    deadline_fallback_scenarios: dict[str, Any],
) -> dict[str, Any]:
    """Assemble normalized component reports into self-hashed release evidence."""
    components = {
        "fixtureSuite": copy.deepcopy(fixture_suite),
        "swiftSuite": copy.deepcopy(swift_suite),
        "unsafeOutputCases": copy.deepcopy(unsafe_output_cases),
        "deadlineFallbackScenarios": copy.deepcopy(
            deadline_fallback_scenarios
        ),
    }
    verification = self_hashed({
        "verificationVersion": VERIFICATION_VERSION,
        "sourceCommit": source_commit,
        **components,
        "componentBindings": {
            component: verification_component_binding(
                component,
                components[component],
                source_commit=source_commit,
            )
            for component in VERIFICATION_COMPONENTS
        },
    })
    validate_verification_evidence(
        verification,
        source_commit=source_commit,
    )
    return verification


def verify_cohort_manifest_binding(
    governance: dict[str, Any],
    cohort_manifest: dict[str, Any],
    proposal_corpora: dict[str, dict[str, Any]],
) -> str:
    """Verify the committed cohort manifest behind private proposal bindings."""
    participants = governance.get("participants", {})
    if not isinstance(proposal_corpora, dict) or set(proposal_corpora) != set(
        participants
    ):
        raise FixtureError(
            "proposal role set does not match governance participants"
        )
    if any(not isinstance(corpus, dict) for corpus in proposal_corpora.values()):
        raise FixtureError("release proposals must be corpus objects")
    errors = validate_manifest(cohort_manifest, "release cohort manifest")
    if errors:
        raise FixtureError("invalid release cohort manifest: " + "; ".join(errors))
    if cohort_manifest.get("privacyPolicy") != COHORT_MANIFEST_PRIVACY_POLICY:
        raise FixtureError("release cohort manifest privacy policy is not current")
    binding = governance.get("snapshotBinding")
    if not isinstance(binding, dict):
        raise FixtureError("release governance lacks a cohort manifest binding")
    manifest_hash = canonical_corpus_hash(cohort_manifest)
    if binding.get("cohortManifestHash") != manifest_hash:
        raise FixtureError(
            "release cohort manifest does not match governance snapshot binding"
        )
    cohort = selected_manifest_cohort(cohort_manifest, governance.get("corpusID"))
    records = cohort.get("records", [])
    for index, record in enumerate(records):
        for field in ("timestamp", "mode", "promptVersion", "observedOutcome"):
            if not isinstance(record.get(field), str) or not record[field]:
                raise FixtureError(
                    f"release cohort manifest records[{index}].{field} is required"
                )
    records_by_id = {
        record["fixtureID"]: record for record in records if isinstance(record, dict)
    }
    governed_ids = [
        fixture.get("fixtureID") for fixture in governance.get("fixtures", [])
        if isinstance(fixture, dict)
    ]
    if set(records_by_id) != set(governed_ids) or len(records) != len(governed_ids):
        raise FixtureError(
            "release cohort manifest fixture set does not match governance"
        )
    for role, corpus in proposal_corpora.items():
        if corpus.get("privacy") != "private" or (
            corpus.get("corpusID") != governance.get("corpusID")
        ):
            raise FixtureError(f"{role} proposal has the wrong private corpus identity")
        if corpus.get("cohortManifestHash") != manifest_hash:
            raise FixtureError(f"{role} proposal does not bind the cohort manifest")
        proposal_ids = {
            fixture.get("fixtureID") for fixture in corpus.get("fixtures", [])
            if isinstance(fixture, dict)
        }
        if role in {"editor", "reviewer"} and proposal_ids != set(records_by_id):
            raise FixtureError(f"{role} proposal does not ballot the complete cohort")
        if not proposal_ids.issubset(records_by_id):
            raise FixtureError(f"{role} proposal contains a fixture outside the cohort")
        for fixture in corpus.get("fixtures", []):
            if not isinstance(fixture, dict):
                continue
            fixture_id = fixture.get("fixtureID")
            record = records_by_id[fixture_id]
            provenance = fixture.get("provenance", {})
            request = fixture.get("request", {})
            observed = fixture.get("observed", {})
            comparisons = {
                "recordingKey": provenance.get("recordingKey")
                == record.get("recordingKey"),
                "recordedAt": provenance.get("recordedAt")
                == record.get("timestamp"),
                "mode": request.get("mode") == record.get("mode"),
                "promptVersion": request.get("promptVersion")
                == record.get("promptVersion"),
                "observedOutcome": observed.get("outcome")
                == record.get("observedOutcome"),
            }
            mismatches = sorted(
                field for field, matches in comparisons.items() if not matches
            )
            if mismatches:
                raise FixtureError(
                    f"{role} proposal manifest binding differs for {fixture_id}: "
                    + ", ".join(mismatches)
                )
    return manifest_hash


def governed_gold_bindings(corpus: dict[str, Any]) -> list[dict[str, str]]:
    """Return the text-free per-fixture bindings used in a release manifest."""
    bindings: list[dict[str, str]] = []
    for fixture in corpus.get("fixtures", []):
        if not isinstance(fixture, dict):
            continue
        bindings.append({
            "fixtureID": fixture.get("fixtureID"),
            "sourceHash": fixture.get("sourceHash"),
            "requestHash": _request_hash(fixture),
            "goldHash": fixture_gold_hash(fixture),
        })
    return sorted(bindings, key=lambda item: item["fixtureID"])


def verify_rematerialized_gold(
    governance: dict[str, Any],
    supplied_gold: dict[str, Any],
    proposal_corpora: dict[str, dict[str, Any]],
) -> dict[str, Any]:
    """Rebuild governed gold and require exact canonical and fixture equality."""
    rematerialized = materialize_governed_gold(governance, proposal_corpora)
    supplied_by_id = fixture_by_id(supplied_gold)
    rebuilt_by_id = fixture_by_id(rematerialized)
    if set(supplied_by_id) != set(rebuilt_by_id):
        raise FixtureError("supplied gold fixture set differs from governed gold")
    for fixture_id in sorted(rebuilt_by_id):
        if canonical_json(supplied_by_id[fixture_id]) != canonical_json(
            rebuilt_by_id[fixture_id]
        ):
            raise FixtureError(
                f"supplied gold fixture {fixture_id} differs from governed gold"
            )
    if canonical_corpus_hash(supplied_gold) != canonical_corpus_hash(rematerialized):
        raise FixtureError("supplied gold corpus differs from rematerialized governed gold")
    return rematerialized


def validate_release_public_corpus(corpus_kind: str, corpus: dict[str, Any]) -> None:
    """Enforce the identity and privacy policy of committed release corpora."""
    contracts = {
        "sanitizedReal": {
            "corpusID": SANITIZED_REAL_CORPUS_ID,
            "privacy": "anonymized",
            "provenance": {
                "kind": "sanitizedStructuralEquivalent",
                "structuralCohort": "real-private-v1",
                "containsPrivateText": False,
                "sourceAuthorship": "independentlyFictional",
            },
        },
        "synthetic": {
            "corpusID": SYNTHETIC_CORPUS_ID,
            "privacy": "synthetic",
            "provenance": {
                "kind": "synthetic",
                "containsPrivateText": False,
            },
        },
    }
    contract = contracts[corpus_kind]
    if corpus.get("corpusID") != contract["corpusID"]:
        raise FixtureError(f"release {corpus_kind} corpusID is not canonical")
    if corpus.get("privacy") != contract["privacy"]:
        raise FixtureError(f"release {corpus_kind} privacy policy is invalid")
    if corpus_kind == "sanitizedReal" and corpus.get("sanitization") != {
        "policy": SANITIZATION_POLICY_VERSION,
        "rawTextIncluded": False,
        "distinctivePrivateTrigramsPermitted": False,
    }:
        raise FixtureError("release sanitizedReal sanitization policy is not current")
    expected_provenance = contract["provenance"]
    for fixture in corpus.get("fixtures", []):
        if fixture.get("provenance") != expected_provenance:
            raise FixtureError(
                f"release {corpus_kind} fixture provenance policy is invalid"
            )


def build_release_manifest(
    governance: dict[str, Any],
    gold: dict[str, Any],
    evidence: dict[str, Any],
    committed_corpora: dict[str, dict[str, Any]],
    proposal_corpora: dict[str, dict[str, Any]],
    cohort_manifest: dict[str, Any],
) -> dict[str, Any]:
    governance_errors = validate_governance_artifact(governance)
    if governance_errors:
        raise FixtureError("invalid governance evidence: " + "; ".join(governance_errors))
    if governance.get("snapshotBinding", {}).get(
        "snapshotBindingVersion"
    ) != SNAPSHOT_BINDING_VERSION:
        raise FixtureError("release governance is not bound to immutable snapshots")
    if governance.get("summary", {}).get("fixtures") != 13 or (
        governance.get("summary", {}).get("approved") != 13
        or governance.get("summary", {}).get("quarantined") != 0
    ):
        raise FixtureError("release requires 13/13 governed private fixtures")
    gold_errors = validate_corpus(gold, "gold")
    if gold_errors:
        raise FixtureError("invalid gold corpus: " + "; ".join(gold_errors))
    cohort_manifest_hash = verify_cohort_manifest_binding(
        governance, cohort_manifest, proposal_corpora
    )
    rematerialized_gold = verify_rematerialized_gold(
        governance, gold, proposal_corpora
    )
    if gold.get("governanceHash") != governance.get("selfHash"):
        raise FixtureError("gold corpus is not bound to governance")
    if len(gold.get("fixtures", [])) != 13 or any(
        fixture.get("approval", {}).get("status") != "approved"
        or fixture.get("approval", {}).get("governanceHash")
        != governance.get("selfHash")
        for fixture in gold.get("fixtures", [])
    ):
        raise FixtureError("gold corpus is not fully governed and approved")
    expected_committed = {
        "sanitizedReal": (13, "anonymized"),
        "synthetic": (18, "synthetic"),
    }
    if not isinstance(committed_corpora, dict) or set(committed_corpora) != set(
        expected_committed
    ):
        raise FixtureError(
            "release committed corpora must contain sanitizedReal and synthetic"
        )
    for corpus_kind, (expected_count, expected_privacy) in expected_committed.items():
        corpus = committed_corpora[corpus_kind]
        corpus_errors = validate_corpus(corpus, f"release.{corpus_kind}")
        if corpus_errors:
            raise FixtureError(
                f"invalid committed {corpus_kind} corpus: "
                + "; ".join(corpus_errors)
            )
        validate_release_public_corpus(corpus_kind, corpus)
        if (
            corpus.get("privacy") != expected_privacy
            or len(corpus.get("fixtures", [])) != expected_count
            or any(
                fixture.get("approval", {}).get("status") != "approved"
                for fixture in corpus.get("fixtures", [])
            )
        ):
            raise FixtureError(f"release {corpus_kind} corpus contract is invalid")
    if not isinstance(evidence, dict):
        raise FixtureError("release evidence must be an object")
    for field in (
        "source", "build", "settings", "rawMetrics", "shadow", "smoke",
        "corpora", "verification",
    ):
        if not isinstance(evidence.get(field), dict) or not evidence[field]:
            raise FixtureError(f"release evidence.{field} must be a non-empty object")
    if evidence.get("corpusHashDomain") != CORPUS_HASH_DOMAIN:
        raise FixtureError("release evidence corpusHashDomain is unsupported")
    commit = evidence["source"].get("commit")
    if not isinstance(commit, str) or not re.fullmatch(r"[0-9a-f]{7,40}", commit):
        raise FixtureError("release evidence.source.commit must be a Git commit hash")
    validate_verification_evidence(
        evidence["verification"],
        source_commit=commit,
    )
    missing_build_fields = sorted(
        {"app", "os", "model"} - set(evidence["build"])
    )
    if missing_build_fields:
        raise FixtureError(
            "release evidence.build is missing: " + ", ".join(missing_build_fields)
        )
    for field in ("app", "os"):
        if not isinstance(evidence["build"].get(field), str) or not evidence[
            "build"
        ][field].strip():
            raise FixtureError(f"release evidence.build.{field} must be non-empty")
    model_build = evidence["build"].get("model")
    if model_build is not None and (
        not isinstance(model_build, str) or not model_build.strip()
    ):
        raise FixtureError(
            "release evidence.build.model must be a non-empty string or null"
        )
    if evidence["settings"].get("pipeline") != "prompt-v5-ops":
        raise FixtureError("release evidence.settings.pipeline must be prompt-v5-ops")

    corpora = {
        "private": gold,
        "sanitizedReal": committed_corpora["sanitizedReal"],
        "synthetic": committed_corpora["synthetic"],
    }
    corpus_hashes = {
        corpus_kind: canonical_corpus_hash(corpus)
        for corpus_kind, corpus in corpora.items()
    }
    rematerialized_gold_hash = canonical_corpus_hash(rematerialized_gold)
    if corpus_hashes["private"] != rematerialized_gold_hash:
        raise FixtureError("private corpus hash differs from rematerialized gold")
    gold_bindings = governed_gold_bindings(rematerialized_gold)
    gold_bindings_hash = sha256_bytes(canonical_json(gold_bindings))
    corpus_contracts = {
        corpus_kind: release_corpus_contract(corpus)
        for corpus_kind, corpus in corpora.items()
    }
    declared_corpora = evidence["corpora"]
    if set(declared_corpora) != set(corpora):
        raise FixtureError(
            "release evidence.corpora must contain private, sanitizedReal, and synthetic"
        )
    for corpus_kind, corpus in corpora.items():
        declaration = declared_corpora.get(corpus_kind)
        if not isinstance(declaration, dict) or set(declaration) != {
            "corpusHashDomain", "corpusHash", "fixtureCount"
        }:
            raise FixtureError(f"release evidence.corpora.{corpus_kind} is invalid")
        if declaration.get("corpusHashDomain") != CORPUS_HASH_DOMAIN:
            raise FixtureError(
                f"release evidence.corpora.{corpus_kind}.corpusHashDomain is invalid"
            )
        if declaration.get("corpusHash") != corpus_hashes[corpus_kind]:
            raise FixtureError(
                f"release evidence.corpora.{corpus_kind}.corpusHash is not artifact-bound"
            )
        if declaration.get("fixtureCount") != len(corpus.get("fixtures", [])):
            raise FixtureError(
                f"release evidence.corpora.{corpus_kind}.fixtureCount is invalid"
            )
    gates = evidence.get("gates")
    if not isinstance(gates, dict):
        raise FixtureError("release evidence.gates must be an object")
    missing_gates = sorted(REQUIRED_RELEASE_GATES - set(gates))
    failed_gates = sorted(name for name in REQUIRED_RELEASE_GATES if gates.get(name) is not True)
    if missing_gates:
        raise FixtureError("release evidence is missing gates: " + ", ".join(missing_gates))
    failed_verified_gates = sorted(set(failed_gates) & VERIFIED_RELEASE_GATES)
    if failed_verified_gates:
        raise FixtureError(
            "verified release gates did not pass despite verification evidence: "
            + ", ".join(failed_verified_gates)
        )
    if set(failed_gates) - VERIFIED_RELEASE_GATES:
        raise FixtureError("release gates did not pass: " + ", ".join(failed_gates))

    metrics = evidence["rawMetrics"]
    ambiguous_metric_fields = {
        "sanitizedFixtures", "sanitizedPasses"
    } & set(metrics)
    if ambiguous_metric_fields:
        raise FixtureError(
            "release rawMetrics contains ambiguous legacy fields: "
            + ", ".join(sorted(ambiguous_metric_fields))
        )
    exact_requirements = {
        "privateFixtures": 13,
        "privateFinalPasses": 13,
        "candidateTruePositives": sum(
            contract.get("candidateEligibility", 0)
            for contract in corpus_contracts.values()
        ),
        "candidateFalsePositives": 0,
        "candidateFalseNegatives": 0,
        "sanitizedRealFixtures": 13,
        "sanitizedRealPasses": 13,
        "syntheticFixtures": 18,
        "syntheticPasses": 18,
        "smokeInvariantFailures": 0,
    }
    for field, expected in exact_requirements.items():
        if metrics.get(field) != expected:
            raise FixtureError(
                f"release rawMetrics.{field} must equal {expected}"
            )
    expected_candidate_by_mode: collections.Counter[str] = collections.Counter()
    for contract in corpus_contracts.values():
        expected_candidate_by_mode.update(contract.get("candidateByMode", {}))
    validate_per_mode_candidate_metrics(
        metrics.get("perModeCandidateMetrics"),
        expected_by_mode=dict(expected_candidate_by_mode),
        global_true_positives=metrics["candidateTruePositives"],
        global_false_positives=metrics["candidateFalsePositives"],
        global_false_negatives=metrics["candidateFalseNegatives"],
    )
    shadow = evidence["shadow"]
    expected_shadow_kinds = {"private", "sanitizedReal", "synthetic"}
    if set(shadow) != expected_shadow_kinds:
        raise FixtureError(
            "release shadow must contain exactly private, sanitizedReal, and synthetic"
        )
    validate_release_shadow_report(
        shadow.get("private"),
        label="release shadow.private",
        corpus_kind="private",
        expected_fixtures=13,
        expected_corpus_hash=corpus_hashes["private"],
        corpus_contract=corpus_contracts["private"],
        corpus=corpora["private"],
    )
    validate_release_shadow_report(
        shadow.get("sanitizedReal"),
        label="release shadow.sanitizedReal",
        corpus_kind="sanitizedReal",
        expected_fixtures=13,
        expected_corpus_hash=corpus_hashes["sanitizedReal"],
        corpus_contract=corpus_contracts["sanitizedReal"],
        corpus=corpora["sanitizedReal"],
    )
    validate_release_shadow_report(
        shadow.get("synthetic"),
        label="release shadow.synthetic",
        corpus_kind="synthetic",
        expected_fixtures=18,
        expected_corpus_hash=corpus_hashes["synthetic"],
        corpus_contract=corpus_contracts["synthetic"],
        corpus=corpora["synthetic"],
    )
    validate_release_smoke_report(
        evidence["smoke"],
        expected_corpus_hashes={
            key: corpus_hashes[key] for key in ("sanitizedReal", "synthetic")
        },
        preservation_checks_per_run=sum(
            corpus_contracts[key].get("preservationChecks", 0)
            for key in ("sanitizedReal", "synthetic")
        ),
    )

    payload = {
        "releaseManifestVersion": RELEASE_MANIFEST_VERSION,
        "generatedAt": utc_now(),
        "pipelineVersion": "prompt-v5-ops",
        "productionDefault": "v4",
        "governanceHash": governance["selfHash"],
        "governanceInputs": {
            "roundID": governance["roundID"],
            "roundLineage": copy.deepcopy(governance["roundLineage"]),
            "policyVersion": governance["policyVersion"],
            "canonicalizerVersion": governance["canonicalizerVersion"],
            "cohortHash": governance["cohortHash"],
            "cohortManifestHash": cohort_manifest_hash,
            "proposalHashes": {
                role: governance["participants"][role]["proposalHash"]
                for role in sorted(governance["participants"])
            },
            "rematerializedGoldHash": rematerialized_gold_hash,
            "goldFixtureBindingsHash": gold_bindings_hash,
        },
        "corpusHashDomain": CORPUS_HASH_DOMAIN,
        "goldCorpusHash": corpus_hashes["private"],
        "corpora": copy.deepcopy(declared_corpora),
        "fixtureAccounting": {
            "private": 13,
            "sanitizedReal": 13,
            "synthetic": 18,
            "committed": 31,
        },
        "source": copy.deepcopy(evidence["source"]),
        "build": copy.deepcopy(evidence["build"]),
        "settings": copy.deepcopy(evidence["settings"]),
        "rawMetrics": copy.deepcopy(metrics),
        "shadow": copy.deepcopy(shadow),
        "smoke": copy.deepcopy(evidence["smoke"]),
        "verification": copy.deepcopy(evidence["verification"]),
        "gates": {name: True for name in sorted(REQUIRED_RELEASE_GATES)},
        "inputEvidenceHash": sha256_bytes(canonical_json(evidence)),
        "approvedForDefaultSwitch": True,
    }
    return self_hashed(payload)


def command_assemble_verification(args: argparse.Namespace) -> int:
    verification = build_verification_evidence(
        args.source_commit,
        load_json(Path(args.fixture_suite)),
        load_json(Path(args.swift_suite)),
        load_json(Path(args.unsafe_output_cases)),
        load_json(Path(args.deadline_fallback_scenarios)),
    )
    output = Path(args.output).expanduser()
    atomic_write_json(output, verification)
    print(f"wrote release verification evidence to {output}")
    return 0


def require_canonical_public_release_path(raw_path: str, expected: Path) -> Path:
    path = Path(raw_path).expanduser().resolve()
    if path != expected.resolve():
        raise FixtureError(
            f"release public corpus must use the canonical committed path {expected}"
        )
    return path


def command_release_manifest(args: argparse.Namespace) -> int:
    governance = load_json(Path(args.governance))
    gold = load_json(Path(args.gold))
    evidence = load_json(Path(args.evidence))
    proposal_corpora = {
        "editor": load_json(Path(args.editor_proposal)),
        "reviewer": load_json(Path(args.reviewer_proposal)),
    }
    if args.third_proposal:
        proposal_corpora["third"] = load_json(Path(args.third_proposal))
    cohort_manifest = load_json(Path(args.cohort_manifest))
    sanitized_real_path = require_canonical_public_release_path(
        args.sanitized_real_corpus,
        FIXTURE_ROOT / "sanitized-real-v1.json",
    )
    synthetic_path = require_canonical_public_release_path(
        args.synthetic_corpus,
        FIXTURE_ROOT / "synthetic-ci.json",
    )
    committed_corpora = {
        "sanitizedReal": load_json(sanitized_real_path),
        "synthetic": load_json(synthetic_path),
    }
    manifest = build_release_manifest(
        governance,
        gold,
        evidence,
        committed_corpora,
        proposal_corpora,
        cohort_manifest,
    )
    output = Path(args.output).expanduser()
    atomic_write_json(output, manifest)
    print(f"wrote passing release manifest to {output}")
    return 0


def build_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(description=__doc__)
    subparsers = parser.add_subparsers(dest="command", required=True)

    import_parser = subparsers.add_parser(
        "import", help="import manifest-selected recordings from SQLite read-only"
    )
    import_parser.add_argument("--database", required=True)
    import_parser.add_argument("--manifest", default=str(DEFAULT_MANIFEST))
    import_parser.add_argument("--corpus-id", default="real-private-v1")
    import_parser.add_argument("--output")
    import_parser.add_argument("--include-quarantine", action="store_true")
    import_parser.add_argument("--allow-unsafe-output", action="store_true")
    import_parser.set_defaults(handler=command_import)

    bind_parser = subparsers.add_parser(
        "bind-snapshots",
        help="bind a reviewed private proposal to immutable imported snapshots",
    )
    bind_parser.add_argument("--proposal", required=True)
    bind_parser.add_argument("--raw-corpus", required=True)
    bind_parser.add_argument(
        "--role", required=True, choices=("editor", "reviewer", "third")
    )
    bind_parser.add_argument("--round-id", required=True)
    bind_parser.add_argument("--output", required=True)
    bind_parser.add_argument("--allow-unsafe-output", action="store_true")
    bind_parser.set_defaults(handler=command_bind_snapshots)

    validate_parser = subparsers.add_parser("validate", help="validate manifests/corpora")
    validate_parser.add_argument("files", nargs="+")
    validate_parser.set_defaults(handler=command_validate)

    promote_parser = subparsers.add_parser(
        "promote", help="mark one annotated fixture approved"
    )
    promote_parser.add_argument("file")
    promote_parser.add_argument("--fixture-id", required=True)
    promote_parser.add_argument("--reviewer", required=True)
    promote_parser.add_argument("--governance", required=True)
    promote_parser.add_argument("--editor-proposal", required=True)
    promote_parser.add_argument("--reviewer-proposal", required=True)
    promote_parser.add_argument("--third-proposal")
    promote_parser.add_argument("--approved-at")
    promote_parser.add_argument("--output")
    promote_parser.add_argument("--in-place", action="store_true")
    promote_parser.add_argument("--allow-unsafe-output", action="store_true")
    promote_parser.set_defaults(handler=command_promote)

    migrate_parser = subparsers.add_parser(
        "migrate", help="normalize fixture annotations to the canonical v2 contract"
    )
    migrate_parser.add_argument("file")
    migrate_parser.add_argument("--output")
    migrate_parser.add_argument("--in-place", action="store_true")
    migrate_parser.add_argument(
        "--quarantine-conflicts",
        action="store_true",
        help=(
            "archive fixtures with unsafe operation overlaps as quarantined "
            "instead of failing migration"
        ),
    )
    migrate_parser.add_argument("--allow-unsafe-output", action="store_true")
    migrate_parser.set_defaults(handler=command_migrate)

    consensus_parser = subparsers.add_parser(
        "consensus",
        help="compare independent annotations without emitting transcript text",
    )
    consensus_parser.add_argument("--editor", required=True)
    consensus_parser.add_argument("--reviewer", required=True)
    consensus_parser.add_argument("--corpus-id", required=True)
    consensus_parser.add_argument("--output")
    consensus_parser.add_argument("--allow-unsafe-output", action="store_true")
    consensus_parser.set_defaults(handler=command_consensus)

    govern_parser = subparsers.add_parser(
        "govern",
        help="create a same-round, two-of-three release governance artifact",
    )
    govern_parser.add_argument("--editor", required=True)
    govern_parser.add_argument("--reviewer", required=True)
    govern_parser.add_argument("--third")
    govern_parser.add_argument("--corpus-id", required=True)
    govern_parser.add_argument("--round-id", required=True)
    govern_parser.add_argument(
        "--material-change",
        help=(
            "JSON evidence required for every governance round after round-1"
        ),
    )
    govern_parser.add_argument("--cohort-hash", required=True)
    govern_parser.add_argument("--policy-version", default=GOVERNANCE_POLICY_VERSION)
    govern_parser.add_argument("--output", required=True)
    govern_parser.add_argument("--allow-unsafe-output", action="store_true")
    govern_parser.set_defaults(handler=command_govern)

    gold_parser = subparsers.add_parser(
        "materialize-gold", help="materialize only governance-approved gold fixtures"
    )
    gold_parser.add_argument("--governance", required=True)
    gold_parser.add_argument("--editor", required=True)
    gold_parser.add_argument("--reviewer", required=True)
    gold_parser.add_argument("--third")
    gold_parser.add_argument("--output", required=True)
    gold_parser.add_argument("--allow-unsafe-output", action="store_true")
    gold_parser.set_defaults(handler=command_materialize_gold)

    evaluate_parser = subparsers.add_parser(
        "evaluate", help="score outputs against approved fixture annotations"
    )
    evaluate_parser.add_argument("fixtures", nargs="+")
    evaluate_parser.add_argument("--results", required=True)
    evaluate_parser.add_argument("--output")
    evaluate_parser.add_argument("--include-draft", action="store_true")
    evaluate_parser.add_argument("--allow-missing", action="store_true")
    evaluate_parser.set_defaults(handler=command_evaluate)

    report_parser = subparsers.add_parser("report", help="summarize corpus coverage")
    report_parser.add_argument("fixtures", nargs="*")
    report_parser.add_argument("--evaluation")
    report_parser.add_argument("--format", choices=("json", "markdown"), default="markdown")
    report_parser.set_defaults(handler=command_report)

    verification_parser = subparsers.add_parser(
        "assemble-verification",
        help=(
            "bind normalized fixture, Swift, unsafe-output, and machine-derived "
            "fallback runtime reports to one source commit"
        ),
    )
    verification_parser.add_argument("--source-commit", required=True)
    verification_parser.add_argument("--fixture-suite", required=True)
    verification_parser.add_argument("--swift-suite", required=True)
    verification_parser.add_argument("--unsafe-output-cases", required=True)
    verification_parser.add_argument(
        "--deadline-fallback-scenarios", required=True
    )
    verification_parser.add_argument("--output", required=True)
    verification_parser.set_defaults(handler=command_assemble_verification)

    release_parser = subparsers.add_parser(
        "release-manifest",
        help="bind passing governance, gold, build, shadow, smoke, and test evidence",
    )
    release_parser.add_argument("--governance", required=True)
    release_parser.add_argument("--gold", required=True)
    release_parser.add_argument("--editor-proposal", required=True)
    release_parser.add_argument("--reviewer-proposal", required=True)
    release_parser.add_argument("--third-proposal")
    release_parser.add_argument("--cohort-manifest", required=True)
    release_parser.add_argument("--evidence", required=True)
    release_parser.add_argument(
        "--sanitized-real-corpus",
        default=str(FIXTURE_ROOT / "sanitized-real-v1.json"),
    )
    release_parser.add_argument(
        "--synthetic-corpus",
        default=str(FIXTURE_ROOT / "synthetic-ci.json"),
    )
    release_parser.add_argument("--output", required=True)
    release_parser.set_defaults(handler=command_release_manifest)
    return parser


def main(argv: list[str] | None = None) -> int:
    parser = build_parser()
    args = parser.parse_args(argv)
    try:
        return args.handler(args)
    except FixtureError as error:
        print(f"error: {error}", file=sys.stderr)
        return 2


if __name__ == "__main__":
    raise SystemExit(main())
