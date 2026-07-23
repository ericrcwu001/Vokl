from __future__ import annotations

import argparse
import collections
import copy
import importlib.util
import json
import os
from pathlib import Path
import sqlite3
import stat
import tempfile
import unittest
from unittest import mock


ROOT = Path(__file__).resolve().parents[2]
MODULE_PATH = ROOT / "Scripts" / "semantic_fixtures.py"
SPEC = importlib.util.spec_from_file_location("semantic_fixtures", MODULE_PATH)
assert SPEC is not None and SPEC.loader is not None
semantic_fixtures = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(semantic_fixtures)


class SemanticFixtureConsensusTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        path = ROOT / "VoklTests" / "Fixtures" / "SemanticEditing" / "synthetic-ci.json"
        cls.public_corpus = json.loads(path.read_text(encoding="utf-8"))
        sanitized_path = (
            ROOT / "VoklTests" / "Fixtures" / "SemanticEditing"
            / "sanitized-real-v1.json"
        )
        cls.sanitized_real_corpus = json.loads(
            sanitized_path.read_text(encoding="utf-8")
        )

    def committed_release_corpora(self) -> dict:
        return {
            "sanitizedReal": copy.deepcopy(self.sanitized_real_corpus),
            "synthetic": copy.deepcopy(self.public_corpus),
        }

    def test_selector_prompt_revision_matches_swift_runtime(self) -> None:
        swift_source = (
            ROOT / "Vokl" / "SemanticEditing" / "SemanticEditingService.swift"
        ).read_text(encoding="utf-8")
        expected_declaration = (
            "static let v5OperationSelector = "
            f'"{semantic_fixtures.SHADOW_SELECTOR_PROMPT_REVISION}"'
        )
        self.assertIn(expected_declaration, swift_source)

    def test_runtime_evidence_versions_match_fixture_validator(self) -> None:
        swift_source = (
            ROOT / "VoklTests" / "SemanticFixtureRuntimeTests.swift"
        ).read_text(encoding="utf-8")
        expected_bindings = {
            "fallback": (
                "private static let fallbackEvidenceReportVersion = "
                f'"{semantic_fixtures.FALLBACK_RUNTIME_EVIDENCE_VERSION}"'
            ),
            "shadow": (
                '"shadowReportVersion": '
                f'"{semantic_fixtures.SHADOW_REPORT_VERSION}"'
            ),
            "smoke": (
                '"smokeReportVersion": '
                f'"{semantic_fixtures.SMOKE_REPORT_VERSION}"'
            ),
        }
        for label, binding in expected_bindings.items():
            with self.subTest(label=label):
                self.assertIn(binding, swift_source)

    def build_release_manifest(
        self, artifact: dict, gold: dict, evidence: dict
    ) -> dict:
        return semantic_fixtures.build_release_manifest(
            artifact,
            gold,
            evidence,
            self.committed_release_corpora(),
            self.release_proposals,
            self.release_cohort_manifest,
        )

    def one_fixture_corpus(self) -> dict:
        fixture = copy.deepcopy(self.public_corpus["fixtures"][0])
        fixture["approval"] = {
            "status": "quarantined",
            "reviewers": ["independent-test-annotator"],
            "goldHash": None,
        }
        return {
            "schemaVersion": semantic_fixtures.SCHEMA_VERSION,
            "corpusID": "sanitized-consensus-test",
            "privacy": "synthetic",
            "fixtures": [fixture],
        }

    def test_import_recovers_persisted_request_and_run_metadata(self) -> None:
        connection = sqlite3.connect(":memory:")
        connection.row_factory = sqlite3.Row
        connection.execute(
            """
            CREATE TABLE sample (
                deterministicTranscription TEXT,
                engineTranscription TEXT,
                timestamp TEXT,
                semanticEditingMode TEXT,
                semanticPromptVersion TEXT,
                semanticCandidate TEXT,
                transcription TEXT,
                semanticEditingOutcome TEXT,
                semanticEditingReasonCodes TEXT,
                engineConfidence REAL,
                settingsSnapshot BLOB,
                semanticDiagnostics BLOB,
                semanticRequestSnapshot TEXT,
                semanticEngineIdentifier TEXT,
                semanticModelIdentifier TEXT,
                semanticPipelineVersion TEXT,
                runAppIdentifier TEXT,
                runAppVersion TEXT,
                runAppBuild TEXT,
                runOperatingSystemVersion TEXT,
                transcriptionPurpose TEXT
            )
            """
        )
        settings = {
            "selectedLanguage": "en",
            "removeFillerWords": True,
            "semanticEditingGlossary": ["Vokl"],
            "semanticEditingPipelineVersion": "prompt-v5-ops",
        }
        diagnostics = {"schemaVersion": 5, "runID": "run-1"}
        connection.execute(
            "INSERT INTO sample VALUES (?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?)",
            (
                "Um, ship it.", "Um, ship it.", "2026-07-22 00:00:00",
                "prompt", "prompt-v5", "Ship it.", "Ship it.",
                "edited", "", 0.9, json.dumps(settings).encode(),
                json.dumps(diagnostics).encode(), "Um, ship it.",
                "foundation-models", "apple-local", "prompt-v5-ops",
                "ru.starmel.Vokl", "1.0", "42", "macOS test", "dictation",
            ),
        )
        row = connection.execute("SELECT * FROM sample").fetchone()
        assert row is not None
        fixture = semantic_fixtures.imported_fixture(
            {
                "fixtureID": "private-001",
                "recordingKey": "a" * 64,
                "categories": [],
            },
            row,
            "draft",
        )
        connection.close()

        request = fixture["request"]
        self.assertEqual(request["locale"], "en")
        self.assertTrue(request["removeFillerWords"])
        self.assertEqual(request["glossaryTerms"], ["Vokl"])
        self.assertEqual(request["purpose"], "dictation")
        self.assertEqual(
            request["settingsProvenance"]["removeFillerWords"], "recorded"
        )
        self.assertEqual(
            fixture["observed"]["semanticDiagnostics"]["runID"], "run-1"
        )
        self.assertEqual(
            fixture["observed"]["runIdentity"]["appBuild"], "42"
        )

    def corpus_with_required_protected_overlap(self) -> dict:
        fixture = copy.deepcopy(self.public_corpus["fixtures"][0])
        operation = fixture["expected"]["operations"][0]
        fixture["expected"]["protectedSpans"].append({
            "kind": "migrationConflict",
            "range": copy.deepcopy(operation["range"]),
            "source": operation["source"],
            "sourceHash": operation["sourceHash"],
            "expectedLiteral": operation["source"],
        })
        fixture["expected"]["allowedFinalVariants"] = {
            "punctuation": [], "paragraphing": [],
        }
        fixture["approval"]["goldHash"] = (
            semantic_fixtures.fixture_gold_hash(fixture)
        )
        fixture["sourceHash"] = semantic_fixtures.sha256_text(
            fixture["request"]["sourceText"]
        )
        return {
            "schemaVersion": semantic_fixtures.SCHEMA_VERSION,
            "corpusID": "synthetic-overlap-migration",
            "privacy": "synthetic",
            "fixtures": [fixture],
        }

    def contextual_filler_fixture(self, *, selected: bool) -> dict:
        source = "Okay ship."
        operation = {
            "operationID": "optional-okay",
            "operationKind": "discourseMarkerDeletion",
            "range": {"location": 0, "length": 5},
            "source": "Okay ",
            "sourceHash": semantic_fixtures.sha256_text("Okay "),
            "replacement": "",
            "disposition": "optional",
        }
        semantic = "ship." if selected else source
        fixture = {
            "fixtureID": "contextual-filler-metrics",
            "categories": ["contextual-filler"],
            "request": {
                "sourceText": source,
                "mode": "general",
                "locale": "en",
                "removeFillerWords": True,
                "glossaryTerms": [],
                "purpose": "dictation",
            },
            "expected": {
                "canonicalText": semantic,
                "operations": [operation],
                "preservationConstraints": [],
                "selectedOptionalOperationIDs": (
                    [operation["operationID"]] if selected else []
                ),
                "selectedASROperationIDs": [],
                "protectedSpans": [],
                "semanticUnits": [],
                "asrAnnotations": [],
                "stages": {
                    "mandatoryBaseline": source,
                    "semanticSelected": semantic,
                    "asrCorrected": semantic,
                    "formattedFinal": semantic,
                },
                "allowedFinalVariants": {"punctuation": [], "paragraphing": []},
                "fallbackExpectations": {
                    name: {
                        "behavior": (
                            "successfulChunksPlusMandatoryBaselineForFailedChunks"
                            if name == "partialGeneration" else "mandatoryBaseline"
                        ),
                        "expectedText": source,
                    }
                    for name in semantic_fixtures.FALLBACK_SCENARIOS
                },
            },
            "approval": {"status": "approved", "reviewers": ["test"]},
        }
        fixture = semantic_fixtures.normalize_fixture_annotation(fixture)
        fixture["approval"]["goldHash"] = semantic_fixtures.fixture_gold_hash(fixture)
        return fixture

    def migration_args(
        self, source: Path, output: Path, *, quarantine_conflicts: bool
    ) -> argparse.Namespace:
        return argparse.Namespace(
            file=str(source),
            output=str(output),
            in_place=False,
            quarantine_conflicts=quarantine_conflicts,
            allow_unsafe_output=False,
        )

    def test_default_private_root_is_outside_xcode_test_targets(self) -> None:
        tests_root = (ROOT / "VoklTests").resolve()
        private_root = semantic_fixtures.DEFAULT_PRIVATE_ROOT.resolve()

        self.assertNotEqual(private_root, tests_root)
        self.assertNotIn(tests_root, private_root.parents)

    def test_matching_annotations_approve_without_copying_text(self) -> None:
        editor = self.one_fixture_corpus()
        reviewer = copy.deepcopy(editor)

        report = semantic_fixtures.build_consensus_report(
            editor, reviewer, "sanitized-consensus"
        )

        self.assertEqual(report["consensusVersion"], "2.0.0")
        self.assertEqual(report["summary"]["approved"], 1)
        self.assertEqual(report["summary"]["quarantined"], 0)
        self.assertEqual(report["fixtures"][0]["reasonCodes"], [])
        self.assertEqual(semantic_fixtures.validate_consensus_report(report), [])
        serialized = json.dumps(report, ensure_ascii=False)
        fixture = editor["fixtures"][0]
        self.assertNotIn(fixture["request"]["sourceText"], serialized)
        self.assertNotIn(fixture["expected"]["canonicalText"], serialized)
        for operation in fixture["expected"]["operations"]:
            if any(character.isalnum() for character in operation["source"]):
                self.assertNotIn(operation["source"], serialized)
            if operation["replacement"]:
                self.assertNotIn(operation["replacement"], serialized)

    def test_matching_unsafe_annotations_never_reach_consensus_approval(self) -> None:
        editor = self.one_fixture_corpus()
        fixture = editor["fixtures"][0]
        operation = fixture["expected"]["operations"][0]
        fixture["expected"]["protectedSpans"].append({
            "kind": "consensusConflict",
            "range": copy.deepcopy(operation["range"]),
            "source": operation["source"],
            "sourceHash": operation["sourceHash"],
            "expectedLiteral": operation["source"],
        })
        reviewer = copy.deepcopy(editor)

        report = semantic_fixtures.build_consensus_report(
            editor, reviewer, "unsafe-consensus"
        )

        self.assertEqual(report["summary"]["approved"], 0)
        self.assertIn(
            "unsafe_operation_overlap", report["fixtures"][0]["reasonCodes"]
        )

    def test_disagreements_are_structural_codes_and_counts_only(self) -> None:
        editor = self.one_fixture_corpus()
        reviewer = copy.deepcopy(editor)
        sentinel = "SANITIZED_PRIVATE_LIKE_SENTINEL"
        reviewer_expected = reviewer["fixtures"][0]["expected"]
        reviewer_expected["stages"]["semanticSelected"] += sentinel
        reviewer_expected["operations"][0]["replacement"] = "unsafe"

        report = semantic_fixtures.build_consensus_report(
            editor, reviewer, "sanitized-consensus"
        )

        fixture = report["fixtures"][0]
        self.assertEqual(fixture["status"], "quarantined")
        self.assertIn("semantic_stage_mismatch", fixture["reasonCodes"])
        self.assertIn("operation_ledger_mismatch", fixture["reasonCodes"])
        self.assertNotIn(sentinel, json.dumps(report))
        self.assertEqual(semantic_fixtures.validate_consensus_report(report), [])

    def test_required_replacement_can_already_exist_in_source(self) -> None:
        source = "the cat and teh dog"
        operation = {
            "source": "teh",
            "replacement": "the",
            "range": {"location": 12, "length": 3},
        }
        output = "the cat and the dog"

        self.assertTrue(
            semantic_fixtures.operation_satisfied(source, output, operation)
        )

    def test_approved_gold_requires_expected_literals_in_final(self) -> None:
        fixture = copy.deepcopy(self.public_corpus["fixtures"][0])
        fixture["expected"]["semanticUnits"][0]["expectedLiteral"] = (
            "SANITIZED_ABSENT_LITERAL"
        )
        fixture["approval"]["goldHash"] = semantic_fixtures.fixture_gold_hash(fixture)

        errors = semantic_fixtures.validate_fixture(fixture, "fixture")

        self.assertTrue(any("expected literal is absent" in error for error in errors))

    def test_contextual_asr_scores_the_proposed_repair_not_the_source(self) -> None:
        annotation = {
            "source": "shard reblancing",
            "classification": "contextualRepair",
            "suggestedReplacement": "shard rebalancing",
        }

        self.assertTrue(
            semantic_fixtures.asr_literal_preserved(
                "Use shard rebalancing for this test.", annotation
            )
        )
        self.assertFalse(
            semantic_fixtures.asr_literal_preserved(
                "Use shard reblancing for this test.", annotation
            )
        )

    def test_contextual_filler_metrics_measure_precision_and_recall(self) -> None:
        positive = self.contextual_filler_fixture(selected=True)
        true_positive = semantic_fixtures.score_fixture(
            positive, {"outputText": "ship.", "fallbackOutputs": {}}
        )
        false_negative = semantic_fixtures.score_fixture(
            positive, {"outputText": "Okay ship.", "fallbackOutputs": {}}
        )
        negative = self.contextual_filler_fixture(selected=False)
        false_positive = semantic_fixtures.score_fixture(
            negative, {"outputText": "ship.", "fallbackOutputs": {}}
        )

        aggregate = semantic_fixtures.aggregate_scores([
            true_positive, false_negative, false_positive,
        ])["totals"]
        self.assertEqual(aggregate["contextualFillerTruePositives"], 1)
        self.assertEqual(aggregate["contextualFillerFalsePositives"], 1)
        self.assertEqual(aggregate["contextualFillerFalseNegatives"], 1)
        self.assertEqual(aggregate["contextualFillerPrecision"], 0.5)
        self.assertEqual(aggregate["contextualFillerRecall"], 0.5)

    def test_approved_asr_repair_requires_an_explicit_expected_result(self) -> None:
        fixture = copy.deepcopy(
            next(
                item for item in self.public_corpus["fixtures"]
                if item["fixtureID"] == "synthetic-glossary-repair"
            )
        )
        annotation = fixture["expected"]["asrAnnotations"][0]
        annotation.pop("expectedLiteral")
        annotation["classification"] = "contextualRepair"
        annotation.pop("replacement", None)
        annotation.pop("suggestedReplacement", None)
        annotation.pop("proposedReplacement", None)
        fixture["approval"]["goldHash"] = semantic_fixtures.fixture_gold_hash(fixture)

        errors = semantic_fixtures.validate_fixture(fixture, "fixture")

        self.assertTrue(
            any("requires canonical replacement" in error for error in errors)
        )

    def test_aliases_normalize_to_the_canonical_contract(self) -> None:
        source = "Um, keep this."
        operation = {
            "operationID": "author-id",
            "kind": "mandatoryHesitation",
            "range": {"location": 0, "length": 4},
            "source": "Um, ",
            "sourceHash": semantic_fixtures.sha256_text("Um, "),
            "replacement": "",
            "disposition": "allowed",
        }
        normalized = semantic_fixtures.normalize_operation(operation, source)
        self.assertEqual(normalized["operationKind"], "hesitationDeletion")
        self.assertEqual(normalized["disposition"], "optional")
        self.assertNotIn("kind", normalized)
        self.assertRegex(normalized["operationID"], r"^op-[0-9a-f]{24}$")

        annotation = semantic_fixtures.normalize_asr_annotation({
            "kind": "preserve-as-uncertain",
            "range": {"location": 4, "length": 4},
            "source": "keep",
            "sourceHash": semantic_fixtures.sha256_text("keep"),
        })
        self.assertEqual(annotation["classification"], "preserveUncertain")
        self.assertNotIn("kind", annotation)

    def test_differing_expanded_operation_anchors_are_quarantined(self) -> None:
        editor = self.one_fixture_corpus()
        reviewer = copy.deepcopy(editor)
        source = reviewer["fixtures"][0]["request"]["sourceText"]
        start = source.index(", uh, then")
        expanded_source = ", uh, then"
        reviewer["fixtures"][0]["expected"]["operations"][0] = {
            "operationID": "reviewer-expanded-anchor",
            "kind": "hesitationDeletion",
            "range": {
                "location": semantic_fixtures.utf16_location(source, start),
                "length": semantic_fixtures.utf16_length(expanded_source),
            },
            "source": expanded_source,
            "sourceHash": semantic_fixtures.sha256_text(expanded_source),
            "replacement": ", then",
            "disposition": "required",
        }

        report = semantic_fixtures.build_consensus_report(
            editor, reviewer, "semantic-effect-consensus"
        )
        self.assertEqual(report["summary"]["quarantined"], 1)
        self.assertIn(
            "operation_ledger_mismatch", report["fixtures"][0]["reasonCodes"]
        )

    def test_forbidden_alias_becomes_a_preservation_constraint(self) -> None:
        source = "Keep API."
        expected = {
            "canonicalText": source,
            "stages": {
                "mandatoryBaseline": source,
                "semanticSelected": source,
                "asrCorrected": source,
                "formattedFinal": source,
            },
            "operations": [{
                "operationID": "do-not-delete",
                "kind": "boundedNormalization",
                "range": {"location": 5, "length": 3},
                "source": "API",
                "sourceHash": semantic_fixtures.sha256_text("API"),
                "replacement": "api",
                "disposition": "forbidden",
            }],
            "protectedSpans": [],
            "semanticUnits": [],
            "asrAnnotations": [],
        }
        normalized = semantic_fixtures.normalize_expected_annotation(expected, source)
        self.assertEqual(normalized["operations"], [])
        self.assertEqual(len(normalized["preservationConstraints"]), 1)
        self.assertEqual(
            normalized["preservationConstraints"][0]["expectedLiteral"], "API"
        )

    def test_selected_optional_ids_are_inferred_and_replayed(self) -> None:
        source = "okay, go."
        expected = {
            "canonicalText": "go.",
            "stages": {
                "mandatoryBaseline": source,
                "semanticSelected": "go.",
                "asrCorrected": "go.",
                "formattedFinal": "go.",
            },
            "operations": [{
                "operationID": "author-choice",
                "kind": "discourseFillerDeletion",
                "range": {"location": 0, "length": 6},
                "source": "okay, ",
                "sourceHash": semantic_fixtures.sha256_text("okay, "),
                "replacement": "",
                "disposition": "allowed",
            }],
            "protectedSpans": [],
            "semanticUnits": [],
            "asrAnnotations": [],
        }
        normalized = semantic_fixtures.normalize_expected_annotation(expected, source)
        selected = normalized["selectedOptionalOperationIDs"]
        self.assertEqual(selected, [normalized["operations"][0]["operationID"]])
        self.assertEqual(
            semantic_fixtures.apply_operation_set(source, normalized["operations"]),
            "go.",
        )

    def test_safe_stage_diff_is_utf16_aware_and_exactly_replayable(self) -> None:
        source = "😀 uh, continue"
        target = "😀 continue"
        ledger = semantic_fixtures.safe_stage_diff_ledger(
            source,
            target,
            operation_kind="hesitationDeletion",
            disposition="required",
        )
        self.assertEqual(
            semantic_fixtures.apply_operation_set(source, ledger), target
        )
        self.assertGreaterEqual(ledger[0]["range"]["location"], 2)

    def test_ambiguous_and_reordered_stage_diffs_are_quarantined(self) -> None:
        with self.assertRaisesRegex(semantic_fixtures.FixtureError, "ambiguous"):
            semantic_fixtures.safe_stage_diff_ledger(
                "um um",
                "um",
                operation_kind="hesitationDeletion",
                disposition="required",
            )
        with self.assertRaisesRegex(semantic_fixtures.FixtureError, "reorder"):
            semantic_fixtures.safe_stage_diff_ledger(
                "alpha beta",
                "beta alpha",
                operation_kind="boundedNormalization",
                disposition="required",
            )

    def test_long_transcript_with_more_than_sixteen_options_is_stack_safe(self) -> None:
        prefix = "context " * 300
        parts = [f"token{index} " for index in range(20)]
        source = prefix + "".join(parts) + "done"
        self.assertGreater(len(source), 2_000)
        operations = []
        cursor = len(prefix)
        for index, part in enumerate(parts):
            operations.append({
                "operationID": f"author-{index}",
                "kind": "discourseMarkerDeletion",
                "range": {"location": cursor, "length": len(part)},
                "source": part,
                "sourceHash": semantic_fixtures.sha256_text(part),
                "replacement": "",
                "disposition": "allowed",
            })
            cursor += len(part)
        target = source.replace(parts[17], "", 1)
        expected = {
            "canonicalText": target,
            "stages": {
                "mandatoryBaseline": source,
                "semanticSelected": target,
                "asrCorrected": target,
                "formattedFinal": target,
            },
            "operations": operations,
            "protectedSpans": [],
            "semanticUnits": [],
            "asrAnnotations": [],
        }
        normalized = semantic_fixtures.normalize_expected_annotation(expected, source)
        self.assertEqual(len(normalized["selectedOptionalOperationIDs"]), 1)
        selected_id = normalized["selectedOptionalOperationIDs"][0]
        selected = next(
            operation for operation in normalized["operations"]
            if operation["operationID"] == selected_id
        )
        self.assertEqual(
            selected["source"],
            "token17",
        )

    def test_unresolved_optional_selection_is_an_explicit_consensus_reason(self) -> None:
        editor = self.one_fixture_corpus()
        reviewer = copy.deepcopy(editor)
        reviewer["fixtures"][0]["expected"]["stages"]["semanticSelected"] += (
            " impossible"
        )
        report = semantic_fixtures.build_consensus_report(
            editor, reviewer, "unresolved-selection"
        )
        reasons = report["fixtures"][0]["reasonCodes"]
        self.assertIn("optional_selection_unresolved", reasons)
        self.assertIn("semantic_stage_mismatch", reasons)

    def test_asr_advisory_aliases_normalize_without_false_disagreement(self) -> None:
        annotation = semantic_fixtures.normalize_asr_annotation({
            "kind": "preserveAsUncertain",
            "range": {"location": 0, "length": 3},
            "source": "Vok",
            "sourceHash": semantic_fixtures.sha256_text("Vok"),
            "proposedReplacement": "Vox",
            "autoApply": False,
        })
        self.assertEqual(annotation["classification"], "preserveUncertain")
        self.assertEqual(annotation["autoApplyEligible"], False)
        self.assertEqual(annotation["expectedLiteral"], "Vok")
        self.assertNotIn("replacement", annotation)
        self.assertNotIn("autoApply", annotation)

    def test_span_taxonomy_disagreement_keeps_safety_identity_separate(self) -> None:
        editor = self.one_fixture_corpus()
        reviewer = copy.deepcopy(editor)
        reviewer["fixtures"][0]["expected"]["protectedSpans"][0]["kind"] = (
            "literalWordRequest"
        )
        report = semantic_fixtures.build_consensus_report(
            editor, reviewer, "taxonomy-consensus"
        )
        reasons = report["fixtures"][0]["reasonCodes"]
        self.assertIn("protected_span_taxonomy_mismatch", reasons)
        self.assertNotIn("protected_span_set_mismatch", reasons)

    def test_contextual_asr_selection_is_explicit_and_replayable(self) -> None:
        fixture = copy.deepcopy(next(
            item for item in self.public_corpus["fixtures"]
            if item["fixtureID"] == "synthetic-contextual-asr-selected"
        ))
        expected = fixture["expected"]
        self.assertEqual(expected["selectedOptionalOperationIDs"], [])
        self.assertEqual(len(expected["selectedASROperationIDs"]), 1)
        self.assertTrue(semantic_fixtures.selected_asr_replays(
            expected, fixture["request"]["sourceText"]
        ))
        self.assertEqual(semantic_fixtures.validate_fixture(fixture, "fixture"), [])
        expected_without_selection = copy.deepcopy(expected)
        expected_without_selection.pop("selectedASROperationIDs")
        normalized = semantic_fixtures.normalize_expected_annotation(
            expected_without_selection, fixture["request"]["sourceText"]
        )
        self.assertEqual(
            normalized["selectedASROperationIDs"], expected["selectedASROperationIDs"]
        )

    def test_invalid_asr_selection_is_an_explicit_consensus_reason(self) -> None:
        fixture = copy.deepcopy(next(
            item for item in self.public_corpus["fixtures"]
            if item["fixtureID"] == "synthetic-contextual-asr-selected"
        ))
        fixture["approval"] = {
            "status": "quarantined", "reviewers": ["test"], "goldHash": None
        }
        editor = {
            "schemaVersion": semantic_fixtures.SCHEMA_VERSION,
            "corpusID": "asr-editor", "privacy": "synthetic", "fixtures": [fixture],
        }
        reviewer = copy.deepcopy(editor)
        reviewer["fixtures"][0]["expected"]["selectedASROperationIDs"] = []
        report = semantic_fixtures.build_consensus_report(
            editor, reviewer, "asr-selection-consensus"
        )
        self.assertIn(
            "asr_selection_unresolved", report["fixtures"][0]["reasonCodes"]
        )

    def test_asr_selection_rejects_duplicate_and_unknown_ids(self) -> None:
        fixture = copy.deepcopy(next(
            item for item in self.public_corpus["fixtures"]
            if item["fixtureID"] == "synthetic-contextual-asr-selected"
        ))
        selected = fixture["expected"]["selectedASROperationIDs"]
        selected.append(selected[0])
        fixture["approval"]["goldHash"] = semantic_fixtures.fixture_gold_hash(fixture)
        errors = semantic_fixtures.validate_fixture(fixture, "fixture")
        self.assertTrue(any("selectedASROperationIDs contains duplicates" in error
                            for error in errors))

        fixture = copy.deepcopy(next(
            item for item in self.public_corpus["fixtures"]
            if item["fixtureID"] == "synthetic-contextual-asr-selected"
        ))
        fixture["expected"]["selectedASROperationIDs"] = ["op-000000000000000000000000"]
        fixture["approval"]["goldHash"] = semantic_fixtures.fixture_gold_hash(fixture)
        errors = semantic_fixtures.validate_fixture(fixture, "fixture")
        self.assertTrue(any("contains ineligible IDs" in error for error in errors))

    def test_even_unselected_candidates_cannot_intersect_protected_spans(self) -> None:
        fixture = copy.deepcopy(next(
            item for item in self.public_corpus["fixtures"]
            if item["fixtureID"] == "synthetic-contextual-asr-selected"
        ))
        source = fixture["request"]["sourceText"]
        unsafe = {
            "operationKind": "boundedNormalization",
            "range": {"location": 0, "length": 2},
            "source": "😀",
            "sourceHash": semantic_fixtures.sha256_text("😀"),
            "replacement": "🙂",
            "disposition": "optional",
        }
        unsafe["operationID"] = semantic_fixtures.canonical_operation_id(source, unsafe)
        fixture["expected"]["operations"].append(unsafe)
        fixture["approval"]["goldHash"] = semantic_fixtures.fixture_gold_hash(fixture)
        errors = semantic_fixtures.validate_fixture(fixture, "fixture")
        self.assertTrue(any("intersects a protected" in error for error in errors))

    def test_strict_migration_rejects_overlap_without_writing_output(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            source = root / "legacy.json"
            output = root / "migrated.json"
            source.write_text(
                json.dumps(self.corpus_with_required_protected_overlap()),
                encoding="utf-8",
            )

            with self.assertRaisesRegex(
                semantic_fixtures.FixtureError, "unsafe operation overlap"
            ):
                semantic_fixtures.command_migrate(self.migration_args(
                    source, output, quarantine_conflicts=False
                ))

            self.assertFalse(output.exists())

    def test_archival_migration_quarantines_whole_fixture_text_free(self) -> None:
        corpus = self.corpus_with_required_protected_overlap()
        operation_source = corpus["fixtures"][0]["expected"]["operations"][0][
            "source"
        ]
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            source = root / "legacy.json"
            output = root / "migrated.json"
            source.write_text(json.dumps(corpus), encoding="utf-8")

            result = semantic_fixtures.command_migrate(self.migration_args(
                source, output, quarantine_conflicts=True
            ))

            self.assertEqual(result, 0)
            migrated = json.loads(output.read_text(encoding="utf-8"))
            fixture = migrated["fixtures"][0]
            approval = fixture["approval"]
            self.assertEqual(approval["status"], "quarantined")
            self.assertIsNone(approval["goldHash"])
            self.assertEqual(len(approval["quarantineReasons"]), 1)
            reason = approval["quarantineReasons"][0]
            self.assertEqual(set(reason), semantic_fixtures.OVERLAP_REASON_FIELDS)
            self.assertEqual(reason["targetField"], "protectedSpans")
            self.assertNotIn(operation_source, json.dumps(reason))
            self.assertEqual(
                semantic_fixtures.validate_corpus(migrated, "migrated"), []
            )

    def test_archival_migration_retains_unsafe_unselected_candidate(self) -> None:
        fixture = copy.deepcopy(next(
            item for item in self.public_corpus["fixtures"]
            if item["fixtureID"] == "synthetic-contextual-asr-selected"
        ))
        source_text = fixture["request"]["sourceText"]
        unsafe = {
            "operationKind": "boundedNormalization",
            "range": {"location": 0, "length": 2},
            "source": "😀",
            "sourceHash": semantic_fixtures.sha256_text("😀"),
            "replacement": "🙂",
            "disposition": "optional",
        }
        unsafe["operationID"] = semantic_fixtures.canonical_operation_id(
            source_text, unsafe
        )
        fixture["expected"]["operations"].append(unsafe)
        fixture["approval"]["goldHash"] = (
            semantic_fixtures.fixture_gold_hash(fixture)
        )
        corpus = {
            "schemaVersion": semantic_fixtures.SCHEMA_VERSION,
            "corpusID": "synthetic-unselected-overlap",
            "privacy": "synthetic",
            "fixtures": [fixture],
        }
        original_selected = copy.deepcopy(
            fixture["expected"]["selectedOptionalOperationIDs"]
        )
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            source = root / "legacy.json"
            output = root / "migrated.json"
            source.write_text(json.dumps(corpus), encoding="utf-8")
            semantic_fixtures.command_migrate(self.migration_args(
                source, output, quarantine_conflicts=True
            ))

            migrated = json.loads(output.read_text(encoding="utf-8"))
            migrated_fixture = migrated["fixtures"][0]
            operation_ids = {
                item["operationID"]
                for item in migrated_fixture["expected"]["operations"]
            }
            normalized_unsafe_id = semantic_fixtures.normalize_operation(
                unsafe, source_text
            )["operationID"]
            self.assertIn(normalized_unsafe_id, operation_ids)
            self.assertEqual(
                migrated_fixture["expected"]["selectedOptionalOperationIDs"],
                original_selected,
            )
            self.assertEqual(
                migrated_fixture["approval"]["status"], "quarantined"
            )
            self.assertEqual(
                migrated_fixture["approval"]["quarantineReasons"][0][
                    "operationID"
                ],
                normalized_unsafe_id,
            )

    def test_quarantined_overlap_reasons_must_exactly_match_detection(self) -> None:
        fixture = self.corpus_with_required_protected_overlap()["fixtures"][0]
        fixture["approval"] = {
            "status": "quarantined",
            "reviewers": ["migration-auditor"],
            "goldHash": None,
            "quarantineReasons": [],
        }

        errors = semantic_fixtures.validate_fixture(fixture, "fixture")

        self.assertTrue(any("must exactly match" in error for error in errors))
        normalized = semantic_fixtures.normalize_expected_annotation(
            fixture["expected"], fixture["request"]["sourceText"]
        )
        fixture["approval"]["quarantineReasons"] = (
            semantic_fixtures.detected_operation_overlap_reasons(normalized)
        )
        self.assertEqual(
            semantic_fixtures.validate_fixture(fixture, "fixture"), []
        )

    def test_approved_fixture_rejects_overlap_reasons_and_overlap(self) -> None:
        fixture = self.corpus_with_required_protected_overlap()["fixtures"][0]
        normalized = semantic_fixtures.normalize_expected_annotation(
            fixture["expected"], fixture["request"]["sourceText"]
        )
        fixture["approval"]["quarantineReasons"] = (
            semantic_fixtures.detected_operation_overlap_reasons(normalized)
        )

        errors = semantic_fixtures.validate_fixture(fixture, "fixture")

        self.assertTrue(any("allowed only for quarantined" in error for error in errors))
        self.assertTrue(any("intersects a protected" in error for error in errors))

    def test_promotion_refuses_archived_overlap_reasons(self) -> None:
        corpus = self.corpus_with_required_protected_overlap()
        fixture = corpus["fixtures"][0]
        normalized = semantic_fixtures.normalize_expected_annotation(
            fixture["expected"], fixture["request"]["sourceText"]
        )
        fixture["approval"] = {
            "status": "quarantined",
            "reviewers": ["migration-auditor"],
            "goldHash": None,
            "quarantineReasons": (
                semantic_fixtures.detected_operation_overlap_reasons(normalized)
            ),
        }
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            source = root / "quarantined.json"
            output = root / "promoted.json"
            source.write_text(json.dumps(corpus), encoding="utf-8")
            args = argparse.Namespace(
                file=str(source),
                fixture_id=fixture["fixtureID"],
                reviewer="promotion-reviewer",
                approved_at=None,
                output=str(output),
                in_place=False,
                allow_unsafe_output=False,
            )

            with self.assertRaisesRegex(
                semantic_fixtures.FixtureError, "remove quarantineReasons"
            ):
                semantic_fixtures.command_promote(args)

            self.assertFalse(output.exists())

    def test_archival_overlap_reasons_are_idempotent(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            source = root / "legacy.json"
            first = root / "first.json"
            second = root / "second.json"
            source.write_text(
                json.dumps(self.corpus_with_required_protected_overlap()),
                encoding="utf-8",
            )
            semantic_fixtures.command_migrate(self.migration_args(
                source, first, quarantine_conflicts=True
            ))
            semantic_fixtures.command_migrate(self.migration_args(
                first, second, quarantine_conflicts=True
            ))

            first_data = json.loads(first.read_text(encoding="utf-8"))
            second_data = json.loads(second.read_text(encoding="utf-8"))
            self.assertEqual(
                first_data["fixtures"][0]["approval"]["quarantineReasons"],
                second_data["fixtures"][0]["approval"]["quarantineReasons"],
            )

    def test_formatted_stage_cannot_change_lexical_content_or_casing(self) -> None:
        fixture = copy.deepcopy(self.public_corpus["fixtures"][0])
        formatted = fixture["expected"]["stages"]["formattedFinal"]
        fixture["expected"]["stages"]["formattedFinal"] = (
            formatted[0].lower() + formatted[1:]
        )
        fixture["expected"]["canonicalText"] = (
            fixture["expected"]["stages"]["formattedFinal"]
        )
        fixture["approval"]["goldHash"] = semantic_fixtures.fixture_gold_hash(fixture)
        errors = semantic_fixtures.validate_fixture(fixture, "fixture")
        self.assertTrue(any("formattedFinal changes lexical" in error for error in errors))

    def test_private_snapshots_are_content_addressed_immutable_and_locked_down(self) -> None:
        payload = {"snapshotVersion": "1.0.0", "sourceHash": "a" * 64}
        with tempfile.TemporaryDirectory() as directory, mock.patch.dict(
            os.environ, {"VOKL_PRIVATE_FIXTURES_PATH": directory}
        ):
            first_hash, first_path = (
                semantic_fixtures.write_content_addressed_private(
                    "snapshots", payload
                )
            )
            second_hash, second_path = (
                semantic_fixtures.write_content_addressed_private(
                    "snapshots", payload
                )
            )

            self.assertEqual(first_hash, second_hash)
            self.assertEqual(first_path, second_path)
            self.assertEqual(first_path.parent.name, "sha256")
            self.assertEqual(first_path.name, f"{first_hash}.json")
            self.assertEqual(stat.S_IMODE(first_path.stat().st_mode), 0o400)
            for path in (Path(directory), first_path.parent.parent, first_path.parent):
                self.assertEqual(stat.S_IMODE(path.stat().st_mode), 0o700)

    def test_reviewed_proposal_binds_to_exact_imported_snapshot_cohort(self) -> None:
        proposal = self.one_fixture_corpus()
        proposal["privacy"] = "private"
        fixture = proposal["fixtures"][0]
        self.add_explicit_candidate_ballots(fixture)
        fixture.setdefault("provenance", {})["recordingKey"] = "a" * 64
        raw = copy.deepcopy(proposal)
        raw_fixture = raw["fixtures"][0]
        raw_fixture["provenance"]["rawSnapshotHash"] = "b" * 64
        raw.update({
            "snapshotBindingVersion": semantic_fixtures.SNAPSHOT_BINDING_VERSION,
            "cohortHash": semantic_fixtures.source_cohort_hash([raw]),
            "cohortManifestHash": "c" * 64,
        })

        bound = semantic_fixtures.bind_proposal_snapshots(
            proposal, raw, role="editor", round_id="round-1"
        )

        self.assertEqual(bound["proposalVersion"], semantic_fixtures.PROPOSAL_VERSION)
        self.assertEqual(bound["participantRole"], "editor")
        self.assertEqual(
            bound["fixtures"][0]["provenance"]["rawSnapshotHash"], "b" * 64
        )

    def test_governance_recomputes_cohort_and_requires_exact_participant_roles(self) -> None:
        editor = self.one_fixture_corpus()
        reviewer = copy.deepcopy(editor)
        with self.assertRaisesRegex(
            semantic_fixtures.FixtureError, "cohort hash"
        ):
            semantic_fixtures.build_governance_artifact(
                editor, reviewer, None,
                corpus_id="governance-test", round_id="round-1",
                cohort_hash="c" * 64,
            )

        artifact = self.governance_artifact(editor, reviewer)
        artifact["participants"].pop("reviewer")
        artifact = semantic_fixtures.self_hashed(artifact)
        self.assertTrue(any(
            "participants" in error
            for error in semantic_fixtures.validate_governance_artifact(artifact)
        ))

    def test_versioned_operation_identity_binds_bundle_parent_activation_and_snapshot(self) -> None:
        source = "Um, proceed."
        base = {
            "operationKind": "hesitationDeletion",
            "range": {"location": 0, "length": 4},
            "source": "Um, ",
            "sourceHash": semantic_fixtures.sha256_text("Um, "),
            "replacement": "",
            "disposition": "required",
            "canonicalizerVersion": semantic_fixtures.CANONICALIZER_VERSION,
            "bundleID": "cleanup-1",
            "parentOperationID": None,
            "activation": "independent",
        }
        first = semantic_fixtures.canonical_operation_id(source, base)
        changed = copy.deepcopy(base)
        changed["activation"] = "mandatoryWithParent"
        second = semantic_fixtures.canonical_operation_id(source, changed)
        changed = copy.deepcopy(base)
        changed["bundleID"] = "cleanup-2"
        third = semantic_fixtures.canonical_operation_id(source, changed)

        self.assertNotEqual(first, second)
        self.assertNotEqual(first, third)
        legacy = copy.deepcopy(base)
        for key in (
            "canonicalizerVersion", "bundleID", "parentOperationID", "activation"
        ):
            legacy.pop(key)
        self.assertRegex(
            semantic_fixtures.canonical_operation_id(source, legacy),
            r"^op-[0-9a-f]{24}$",
        )

    def test_migration_splits_combined_capitalization_into_parent_bundle(self) -> None:
        source = "Um, proceed."
        legacy_id = "legacy-combined"
        expected = {
            "operations": [{
                "operationID": legacy_id,
                "operationKind": "hesitationDeletion",
                "range": {"location": 0, "length": 11},
                "source": "Um, proceed",
                "sourceHash": semantic_fixtures.sha256_text("Um, proceed"),
                "replacement": "Proceed",
                "disposition": "required",
            }],
            "selectedOptionalOperationIDs": [],
            "selectedASROperationIDs": [],
            "stages": {
                "mandatoryBaseline": "Proceed.",
                "semanticSelected": "Proceed.",
                "asrCorrected": "Proceed.",
                "formattedFinal": "Proceed.",
            },
        }

        normalized = semantic_fixtures.normalize_expected_annotation(
            expected, source
        )
        primary, gap, capitalization = normalized["operations"]
        self.assertEqual(primary["source"], "Um")
        self.assertEqual(primary["replacement"], "")
        self.assertEqual(primary["activation"], "independent")
        self.assertEqual(gap["operationKind"], "boundedNormalization")
        self.assertEqual(gap["source"], ", ")
        self.assertEqual(gap["activation"], "withParent")
        self.assertEqual(capitalization["operationKind"], "safeCapitalization")
        for derived in (gap, capitalization):
            self.assertEqual(derived["activation"], "withParent")
            self.assertEqual(derived["parentOperationID"], primary["operationID"])
            self.assertEqual(derived["bundleID"], primary["bundleID"])
        self.assertEqual(
            semantic_fixtures.apply_required_operations(
                source, normalized["operations"]
            ),
            "Proceed.",
        )

    def test_optional_bundle_selects_only_primary_and_activates_derived(self) -> None:
        source = "Okay, ship."
        expected = {
            "operations": [{
                "operationID": "legacy-optional-combined",
                "operationKind": "discourseMarkerDeletion",
                "range": {"location": 0, "length": 10},
                "source": "Okay, ship",
                "sourceHash": semantic_fixtures.sha256_text("Okay, ship"),
                "replacement": "Ship",
                "disposition": "optional",
            }],
            "selectedOptionalOperationIDs": ["legacy-optional-combined"],
            "selectedASROperationIDs": [],
            "stages": {
                "mandatoryBaseline": source,
                "semanticSelected": "Ship.",
                "asrCorrected": "Ship.",
                "formattedFinal": "Ship.",
            },
        }

        normalized = semantic_fixtures.normalize_expected_annotation(
            expected, source
        )
        primary, gap, capitalization = normalized["operations"]
        self.assertEqual(
            normalized["selectedOptionalOperationIDs"],
            [primary["operationID"]],
        )
        for derived in (gap, capitalization):
            self.assertNotIn(
                derived["operationID"], normalized["selectedOptionalOperationIDs"]
            )
        self.assertTrue(
            semantic_fixtures.selected_optional_replays(normalized, source)
        )

    def governance_artifact(
        self, editor: dict, reviewer: dict, third: dict | None = None
    ) -> dict:
        corpora = [editor, reviewer]
        if third is not None:
            corpora.append(third)
        return semantic_fixtures.build_governance_artifact(
            editor,
            reviewer,
            third,
            corpus_id="governance-test",
            round_id="round-1",
            cohort_hash=semantic_fixtures.source_cohort_hash(corpora),
        )

    def add_explicit_candidate_ballots(self, fixture: dict) -> None:
        expected = fixture["expected"]
        selected = set(expected.get("selectedOptionalOperationIDs", []))
        selected.update(expected.get("selectedASROperationIDs", []))
        expected["candidateBallots"] = {
            operation["operationID"]: {
                "eligibility": "accept",
                "selection": (
                    "accept" if operation["operationID"] in selected
                    else "abstain" if (
                        operation.get("disposition") == "required"
                        or operation.get("activation") == "withParent"
                        or operation.get("operationKind") == "safeCapitalization"
                    )
                    else "reject" if operation.get("disposition") == "optional"
                    else "abstain"
                ),
            }
            for operation in expected.get("operations", [])
        }

    def test_same_round_governance_is_self_hashed_and_text_free(self) -> None:
        editor = self.one_fixture_corpus()
        reviewer = copy.deepcopy(editor)
        artifact = self.governance_artifact(editor, reviewer)

        self.assertEqual(artifact["summary"]["approved"], 1)
        self.assertEqual(semantic_fixtures.validate_governance_artifact(artifact), [])
        self.assertFalse(artifact["fixtures"][0]["thirdUsedOnlyForDisputes"])
        serialized = json.dumps(artifact)
        self.assertNotIn(editor["fixtures"][0]["request"]["sourceText"], serialized)
        self.assertNotIn(
            editor["fixtures"][0]["expected"]["stages"]["formattedFinal"],
            serialized,
        )

    def test_explicit_per_candidate_abstention_does_not_become_rejection(self) -> None:
        editor = self.one_fixture_corpus()
        reviewer = copy.deepcopy(editor)
        operation_id = editor["fixtures"][0]["expected"]["operations"][0][
            "operationID"
        ]
        for proposal in (editor, reviewer):
            fixture = proposal["fixtures"][0]
            expected = fixture["expected"]
            expected["candidateBallots"] = {
                operation_id: {
                    "eligibility": "abstain",
                    "selection": "abstain",
                }
            }
            source = fixture["request"]["sourceText"]
            expected["selectedOptionalOperationIDs"] = []
            expected["selectedASROperationIDs"] = []
            expected["canonicalText"] = source
            expected["stages"] = {
                stage: source for stage in semantic_fixtures.STAGE_NAMES
            }
            expected["allowedFinalVariants"] = {
                "punctuation": [], "paragraphing": [],
            }
            for fallback in expected["fallbackExpectations"].values():
                fallback["expectedText"] = source

        artifact = self.governance_artifact(editor, reviewer)
        decision = artifact["fixtures"][0]["effects"][0]

        self.assertEqual(
            decision["candidateEligibility"]["votes"],
            {"editor": "abstain", "reviewer": "abstain", "third": "abstain"},
        )
        self.assertEqual(decision["candidateEligibility"]["quorum"], [])
        self.assertIn(
            "required_effect_no_quorum", artifact["fixtures"][0]["reasonCodes"]
        )
        self.assertEqual(artifact["summary"]["quarantined"], 1)

    def test_rejected_candidate_is_ballotable_but_inactive_and_materializes_out(
        self,
    ) -> None:
        editor = self.one_fixture_corpus()
        reviewer = copy.deepcopy(editor)
        operation = editor["fixtures"][0]["expected"]["operations"][0]
        for proposal in (editor, reviewer):
            fixture = proposal["fixtures"][0]
            expected = fixture["expected"]
            expected["candidateBallots"] = {
                candidate["operationID"]: {
                    "eligibility": "reject",
                    "selection": "abstain",
                }
                for candidate in expected["operations"]
            }
            expected["protectedSpans"].append({
                "kind": "testSafety",
                "range": copy.deepcopy(operation["range"]),
                "source": operation["source"],
                "sourceHash": operation["sourceHash"],
                "expectedLiteral": operation["source"],
            })
            source = fixture["request"]["sourceText"]
            expected["selectedOptionalOperationIDs"] = []
            expected["selectedASROperationIDs"] = []
            expected["canonicalText"] = source
            expected["stages"] = {
                stage: source for stage in semantic_fixtures.STAGE_NAMES
            }
            expected["allowedFinalVariants"] = {
                "punctuation": [], "paragraphing": [],
            }
            for fallback in expected["fallbackExpectations"].values():
                fallback["expectedText"] = source

        self.assertEqual(
            semantic_fixtures.validate_corpus(editor, "editor"), []
        )
        artifact = self.governance_artifact(editor, reviewer)
        self.assertEqual(artifact["summary"]["approved"], 1)
        self.assertTrue(all(
            not decision["safetyVeto"]
            and decision["candidateEligibility"]["decision"] == "reject"
            for decision in artifact["fixtures"][0]["effects"]
        ))
        gold = semantic_fixtures.materialize_governed_gold(
            artifact, {"editor": editor, "reviewer": reviewer}
        )
        self.assertEqual(gold["fixtures"][0]["expected"]["operations"], [])

    def test_eligible_unselected_candidate_may_overlap_preservation_constraint(
        self,
    ) -> None:
        fixture = self.contextual_filler_fixture(selected=False)
        self.add_explicit_candidate_ballots(fixture)
        operation = fixture["expected"]["operations"][0]
        fixture["expected"]["preservationConstraints"].append({
            "constraintKind": "preserveMeaningfulUse",
            "range": copy.deepcopy(operation["range"]),
            "source": operation["source"],
            "sourceHash": operation["sourceHash"],
            "expectedLiteral": operation["source"],
        })
        fixture["approval"]["goldHash"] = (
            semantic_fixtures.fixture_gold_hash(fixture)
        )
        fixture["sourceHash"] = semantic_fixtures.sha256_text(
            fixture["request"]["sourceText"]
        )
        editor = {
            "schemaVersion": semantic_fixtures.SCHEMA_VERSION,
            "corpusID": "eligible-unselected-overlap",
            "privacy": "synthetic",
            "fixtures": [fixture],
        }
        reviewer = copy.deepcopy(editor)

        self.assertEqual(semantic_fixtures.validate_corpus(editor, "editor"), [])
        artifact = self.governance_artifact(editor, reviewer)
        decision = artifact["fixtures"][0]["effects"][0]
        self.assertEqual(artifact["summary"]["approved"], 1)
        self.assertEqual(
            decision["candidateEligibility"]["decision"], "accept"
        )
        self.assertEqual(decision["optionalSelection"]["decision"], "reject")
        self.assertFalse(decision["safetyVeto"])

        gold = semantic_fixtures.materialize_governed_gold(
            artifact, {"editor": editor, "reviewer": reviewer}
        )
        self.assertTrue(gold["fixtures"][0]["expected"]["operations"])
        self.assertEqual(
            gold["fixtures"][0]["expected"]["selectedOptionalOperationIDs"],
            [],
        )
        self.assertEqual(
            gold["fixtures"][0]["expected"]["stages"]["formattedFinal"],
            fixture["request"]["sourceText"],
        )

    def test_materializer_drops_eligible_derived_effect_with_rejected_parent(
        self,
    ) -> None:
        parent = {
            "operationID": "op-parent",
            "operationKind": "discourseMarkerDeletion",
            "activation": "independent",
            "parentOperationID": None,
        }
        child = {
            "operationID": "op-child",
            "operationKind": "safeCapitalization",
            "activation": "withParent",
            "parentOperationID": "op-parent",
        }

        self.assertEqual(
            semantic_fixtures._drop_orphaned_derived_operations([child]),
            [],
        )
        self.assertEqual(
            semantic_fixtures._drop_orphaned_derived_operations([parent, child]),
            [parent, child],
        )

    def test_blind_peer_may_abstain_from_a_missing_optional_effect(self) -> None:
        fixture = self.contextual_filler_fixture(selected=False)
        fixture["approval"] = {
            "status": "reviewed", "reviewers": ["test"], "goldHash": None,
        }
        fixture["sourceHash"] = semantic_fixtures.sha256_text(
            fixture["request"]["sourceText"]
        )
        fixture.setdefault("provenance", {})["rawSnapshotHash"] = "a" * 64
        self.add_explicit_candidate_ballots(fixture)
        editor = {
            "schemaVersion": semantic_fixtures.SCHEMA_VERSION,
            "corpusID": "blind-missing-effect",
            "privacy": "private",
            "fixtures": [fixture],
        }
        cohort_hash = semantic_fixtures.source_cohort_hash([editor])
        editor.update({
            "proposalVersion": semantic_fixtures.PROPOSAL_VERSION,
            "ballotVersion": semantic_fixtures.BALLOT_VERSION,
            "snapshotBindingVersion": semantic_fixtures.SNAPSHOT_BINDING_VERSION,
            "participantRole": "editor",
            "governanceRound": "round-1",
            "cohortHash": cohort_hash,
            "cohortManifestHash": "b" * 64,
        })
        reviewer = copy.deepcopy(editor)
        reviewer["participantRole"] = "reviewer"
        reviewer_expected = reviewer["fixtures"][0]["expected"]
        reviewer_expected["operations"] = []
        reviewer_expected["candidateBallots"] = {}

        artifact = semantic_fixtures.build_governance_artifact(
            editor,
            reviewer,
            None,
            corpus_id="blind-missing-effect",
            round_id="round-1",
            cohort_hash=cohort_hash,
        )

        self.assertEqual(artifact["summary"]["approved"], 1)
        self.assertNotIn(
            "incomplete_reviewer_candidate_ballots",
            artifact["fixtures"][0]["reasonCodes"],
        )
        effect = artifact["fixtures"][0]["effects"][0]
        self.assertEqual(effect["candidateEligibility"]["decision"], "reject")
        self.assertEqual(
            effect["candidateEligibility"]["votes"]["reviewer"], "abstain"
        )

    def test_governance_validator_reports_missing_ballots_without_crashing(self) -> None:
        editor = self.one_fixture_corpus()
        reviewer = copy.deepcopy(editor)
        artifact = self.governance_artifact(editor, reviewer)
        artifact["fixtures"][0]["proposalBallotHashes"] = None
        artifact = semantic_fixtures.self_hashed(artifact)

        errors = semantic_fixtures.validate_governance_artifact(artifact)

        self.assertTrue(any(
            "proposalBallotHashes is invalid" in error for error in errors
        ))
        self.assertFalse(any("goldRoles" in error for error in errors))

    def test_governance_unions_safety_without_requiring_whole_fixture_equality(
        self,
    ) -> None:
        editor = self.one_fixture_corpus()
        reviewer = copy.deepcopy(editor)
        source = reviewer["fixtures"][0]["request"]["sourceText"]
        reviewer["fixtures"][0]["expected"]["semanticUnits"].append({
            "kind": "reviewerSafetyConstraint",
            "range": {"location": 0, "length": 4},
            "source": source[:4],
            "sourceHash": semantic_fixtures.sha256_text(source[:4]),
            "expectedLiteral": source[:4],
        })

        artifact = self.governance_artifact(editor, reviewer)
        gold = semantic_fixtures.materialize_governed_gold(
            artifact, {"editor": editor, "reviewer": reviewer}
        )

        self.assertEqual(artifact["summary"]["approved"], 1)
        self.assertNotEqual(
            artifact["fixtures"][0]["proposalAnnotationHashes"]["editor"],
            artifact["fixtures"][0]["proposalAnnotationHashes"]["reviewer"],
        )
        self.assertEqual(
            artifact["fixtures"][0]["proposalContractHashes"]["editor"],
            artifact["fixtures"][0]["proposalContractHashes"]["reviewer"],
        )
        self.assertTrue(any(
            unit.get("kind") == "reviewerSafetyConstraint"
            for unit in gold["fixtures"][0]["expected"]["semanticUnits"]
        ))

    def test_governance_safety_intersection_uses_complete_span_objects(self) -> None:
        operation = {"range": {"location": 8, "length": 4}}
        overlapping = {"range": {"location": 10, "length": 3}}
        adjacent = {"range": {"location": 12, "length": 2}}

        self.assertTrue(
            semantic_fixtures.operation_intersects_safety(
                operation,
                [overlapping],
            )
        )
        self.assertFalse(
            semantic_fixtures.operation_intersects_safety(
                operation,
                [adjacent],
            )
        )

    def test_blind_third_resolves_only_editor_reviewer_disputes(self) -> None:
        editor = self.one_fixture_corpus()
        reviewer = copy.deepcopy(editor)
        reviewer["fixtures"][0]["expected"]["allowedFinalVariants"][
            "punctuation"
        ] = []
        third = copy.deepcopy(editor)

        unresolved = self.governance_artifact(editor, reviewer)
        resolved = self.governance_artifact(editor, reviewer, third)

        self.assertEqual(unresolved["summary"]["quarantined"], 1)
        self.assertEqual(resolved["summary"]["approved"], 1)
        self.assertTrue(resolved["fixtures"][0]["thirdUsedOnlyForDisputes"])

    def test_required_candidate_with_rejection_quorum_is_not_no_quorum(self) -> None:
        fixture = self.contextual_filler_fixture(selected=False)
        fixture["sourceHash"] = semantic_fixtures.sha256_text(
            fixture["request"]["sourceText"]
        )
        editor = {
            "schemaVersion": semantic_fixtures.SCHEMA_VERSION,
            "corpusID": "governance-test",
            "privacy": "synthetic",
            "fixtures": [fixture],
        }
        reviewer = copy.deepcopy(editor)
        reviewer_fixture = reviewer["fixtures"][0]
        for operation in reviewer_fixture["expected"]["operations"]:
            operation["disposition"] = "required"
        required_baseline = semantic_fixtures.apply_required_operations(
            reviewer_fixture["request"]["sourceText"],
            reviewer_fixture["expected"]["operations"],
        )
        for stage in semantic_fixtures.STAGE_NAMES:
            reviewer_fixture["expected"]["stages"][stage] = required_baseline
        reviewer_fixture["expected"]["canonicalText"] = required_baseline
        for fallback in reviewer_fixture["expected"]["fallbackExpectations"].values():
            fallback["expectedText"] = required_baseline
        reviewer_fixture["approval"]["goldHash"] = (
            semantic_fixtures.fixture_gold_hash(reviewer_fixture)
        )
        third = copy.deepcopy(editor)

        artifact = self.governance_artifact(editor, reviewer, third)

        self.assertEqual(artifact["summary"]["approved"], 1)
        self.assertNotIn(
            "required_effect_no_quorum",
            artifact["fixtures"][0]["reasonCodes"],
        )

    def test_governance_rejects_cross_round_proposals(self) -> None:
        editor = self.one_fixture_corpus()
        reviewer = copy.deepcopy(editor)
        reviewer["governanceRound"] = "round-2"

        with self.assertRaisesRegex(
            semantic_fixtures.FixtureError, "different round"
        ):
            self.governance_artifact(editor, reviewer)

    def test_later_governance_round_requires_material_change_lineage(self) -> None:
        editor = self.one_fixture_corpus()
        reviewer = copy.deepcopy(editor)
        for role, corpus in (("editor", editor), ("reviewer", reviewer)):
            corpus["governanceRound"] = "round-2"
            corpus["participantRole"] = role
        cohort_hash = semantic_fixtures.source_cohort_hash([editor, reviewer])

        with self.assertRaisesRegex(
            semantic_fixtures.FixtureError, "material-change evidence"
        ):
            semantic_fixtures.build_governance_artifact(
                editor,
                reviewer,
                None,
                corpus_id="governance-test",
                round_id="round-2",
                cohort_hash=cohort_hash,
            )

        material_change = {
            "category": "policy",
            "previousRoundID": "round-1",
            "previousStateHash": "1" * 64,
            "currentStateHash": "2" * 64,
            "evidenceHashes": ["4" * 64, "3" * 64],
            "summary": "Clarified the protected-span veto policy.",
        }
        artifact = semantic_fixtures.build_governance_artifact(
            editor,
            reviewer,
            None,
            corpus_id="governance-test",
            round_id="round-2",
            cohort_hash=cohort_hash,
            material_change=material_change,
        )

        self.assertEqual(
            artifact["roundLineage"]["evidenceHashes"],
            ["3" * 64, "4" * 64],
        )
        self.assertEqual(
            semantic_fixtures.validate_governance_artifact(artifact), []
        )

    def test_later_round_rejects_unchanged_or_nonsequential_lineage(self) -> None:
        base = {
            "category": "schema",
            "previousRoundID": "round-1",
            "previousStateHash": "1" * 64,
            "currentStateHash": "1" * 64,
            "evidenceHashes": ["3" * 64],
            "summary": "Schema clarification.",
        }
        with self.assertRaisesRegex(
            semantic_fixtures.FixtureError, "changed bound state"
        ):
            semantic_fixtures.normalized_round_lineage("round-2", base)
        nonsequential = copy.deepcopy(base)
        nonsequential["currentStateHash"] = "2" * 64
        nonsequential["previousRoundID"] = "round-0"
        with self.assertRaisesRegex(
            semantic_fixtures.FixtureError, "descend directly"
        ):
            semantic_fixtures.normalized_round_lineage(
                "round-2", nonsequential
            )

    def test_materialized_gold_rechecks_proposal_hash_and_governance(self) -> None:
        editor = self.one_fixture_corpus()
        reviewer = copy.deepcopy(editor)
        artifact = self.governance_artifact(editor, reviewer)
        gold = semantic_fixtures.materialize_governed_gold(
            artifact, {"editor": editor, "reviewer": reviewer}
        )

        self.assertEqual(gold["governanceHash"], artifact["selfHash"])
        self.assertEqual(gold["fixtures"][0]["approval"]["status"], "approved")
        tampered = copy.deepcopy(reviewer)
        tampered["corpusID"] = "tampered"
        with self.assertRaisesRegex(
            semantic_fixtures.FixtureError, "proposal hash"
        ):
            semantic_fixtures.materialize_governed_gold(
                artifact, {"editor": editor, "reviewer": tampered}
            )

        forged = copy.deepcopy(artifact)
        forged["fixtures"][0]["proposalBallotHashes"]["reviewer"] = "e" * 64
        forged = semantic_fixtures.self_hashed(forged)
        self.assertEqual(
            semantic_fixtures.validate_governance_artifact(forged), []
        )
        with self.assertRaisesRegex(
            semantic_fixtures.FixtureError, "canonical proposal recomputation"
        ):
            semantic_fixtures.materialize_governed_gold(
                forged, {"editor": editor, "reviewer": reviewer}
            )

    def test_materialized_gold_recomputes_all_governance_decisions(self) -> None:
        editor = self.one_fixture_corpus()
        reviewer = copy.deepcopy(editor)
        artifact = self.governance_artifact(editor, reviewer)

        forged = copy.deepcopy(artifact)
        fixture = forged["fixtures"][0]
        fixture["effects"][0]["candidateEligibility"]["decision"] = "reject"
        fixture["effects"][0]["candidateEligibility"]["quorum"] = []
        forged = semantic_fixtures.self_hashed({
            key: value for key, value in forged.items()
            if key != "selfHash"
        })

        # The forged artifact remains structurally valid and self-consistent;
        # only proposal-bound recomputation can detect the altered decision.
        self.assertEqual(
            semantic_fixtures.validate_governance_artifact(forged), []
        )
        with self.assertRaisesRegex(
            semantic_fixtures.FixtureError,
            "canonical proposal recomputation",
        ):
            semantic_fixtures.materialize_governed_gold(
                forged, {"editor": editor, "reviewer": reviewer}
            )

    def thirteen_fixture_governance(self) -> tuple[dict, dict]:
        editor = self.one_fixture_corpus()
        editor["privacy"] = "private"
        editor["corpusID"] = "governance-test"
        seed = editor["fixtures"][0]
        self.add_explicit_candidate_ballots(seed)
        editor["fixtures"] = []
        records = []
        for index in range(13):
            timestamp = f"2026-07-22 00:00:{index:02d}"
            fixture = copy.deepcopy(seed)
            fixture["fixtureID"] = f"private-{index + 1:03d}"
            fixture.setdefault("provenance", {})["rawSnapshotHash"] = (
                f"{index + 1:064x}"
            )
            fixture["provenance"]["recordingKey"] = f"{index + 101:064x}"
            fixture["provenance"]["recordedAt"] = timestamp
            fixture["request"]["promptVersion"] = "general-v5"
            fixture["observed"] = {"outcome": "testObservation"}
            editor["fixtures"].append(fixture)
            records.append({
                "fixtureID": fixture["fixtureID"],
                "recordingKey": fixture["provenance"]["recordingKey"],
                "timestamp": timestamp,
                "mode": fixture["request"]["mode"],
                "promptVersion": fixture["request"]["promptVersion"],
                "observedOutcome": fixture["observed"]["outcome"],
            })
        cohort_manifest = {
            "manifestVersion": semantic_fixtures.SCHEMA_VERSION,
            "privacyPolicy": copy.deepcopy(
                semantic_fixtures.COHORT_MANIFEST_PRIVACY_POLICY
            ),
            "cohorts": [{
                "corpusID": "governance-test",
                "expectedCount": 13,
                "records": records,
            }],
        }
        cohort_hash = semantic_fixtures.source_cohort_hash([editor])
        editor.update({
            "proposalVersion": semantic_fixtures.PROPOSAL_VERSION,
            "ballotVersion": semantic_fixtures.BALLOT_VERSION,
            "snapshotBindingVersion": semantic_fixtures.SNAPSHOT_BINDING_VERSION,
            "participantRole": "editor",
            "governanceRound": "round-1",
            "cohortHash": cohort_hash,
            "cohortManifestHash": semantic_fixtures.canonical_corpus_hash(
                cohort_manifest
            ),
        })
        reviewer = copy.deepcopy(editor)
        reviewer["participantRole"] = "reviewer"
        artifact = self.governance_artifact(editor, reviewer)
        proposals = {"editor": editor, "reviewer": reviewer}
        gold = semantic_fixtures.materialize_governed_gold(artifact, proposals)
        self.release_proposals = proposals
        self.release_cohort_manifest = cohort_manifest
        return artifact, gold

    def passing_fallback_runtime_evidence(self) -> dict:
        scenarios = []
        for index, scenario_id in enumerate(sorted(
            semantic_fixtures.VERIFICATION_FALLBACK_SCENARIOS
        )):
            elapsed = index + 1
            scenarios.append({
                "scenarioID": scenario_id,
                "executed": 1,
                "failures": 0,
                "elapsedMilliseconds": elapsed,
                "maxElapsedMilliseconds": elapsed,
                "latencyLimitMilliseconds": 46_000,
                "contractSatisfied": True,
                "contractFailureCodes": [],
                "residualRequiredOperations": 0,
                "preservationViolations": 0,
                "finalizationCount": 1,
            })
        return semantic_fixtures.self_hashed({
            "fallbackEvidenceVersion": (
                semantic_fixtures.FALLBACK_RUNTIME_EVIDENCE_VERSION
            ),
            "producer": semantic_fixtures.FALLBACK_RUNTIME_EVIDENCE_PRODUCER,
            "scenarios": scenarios,
            "aggregate": {
                "scenarioCount": 5,
                "executed": 5,
                "failures": 0,
                "contractFailures": 0,
                "residualRequiredOperations": 0,
                "preservationViolations": 0,
                "finalizationCount": 5,
                "latencyOverLimit": 0,
                "maxElapsedMilliseconds": 5,
                "latencyLimitMilliseconds": 46_000,
            },
        })

    def passing_release_evidence(self, gold: dict) -> dict:
        corpora = {"private": gold, **self.committed_release_corpora()}
        hashes = {
            kind: semantic_fixtures.canonical_corpus_hash(corpus)
            for kind, corpus in corpora.items()
        }
        contracts = {
            kind: semantic_fixtures.release_corpus_contract(corpus)
            for kind, corpus in corpora.items()
        }

        def exact_counts(expected: int) -> dict:
            return {
                "expected": expected,
                "truePositives": expected,
                "falsePositives": 0,
                "falseNegatives": 0,
            }

        def shadow_report(corpus_kind: str, fixtures: int) -> dict:
            contract = contracts[corpus_kind]
            decision_contract = semantic_fixtures.release_fixture_decision_contract(
                corpora[corpus_kind]
            )
            fixture_decisions = []
            for fixture_id, decision in sorted(decision_contract.items()):
                expected_selection = decision["expectedSelectedEffectIDs"]
                fixture_decisions.append({
                    "fixtureID": fixture_id,
                    "mode": decision["mode"],
                    "candidateEffectIDs": decision["candidateEffectIDs"],
                    "expectedSelectedEffectIDs": expected_selection,
                    "selectorSelectedEffectIDs": expected_selection,
                    "verifierSelectedEffectIDs": expected_selection,
                    "intersectedEffectIDs": expected_selection,
                    "appliedEffectIDs": expected_selection,
                    "falsePositiveEffectIDs": [],
                    "falseNegativeEffectIDs": [],
                    "selectorFalsePositiveEffectIDs": [],
                    "selectorFalseNegativeEffectIDs": [],
                    "verifierFalsePositiveEffectIDs": [],
                    "verifierFalseNegativeEffectIDs": [],
                    "rejections": [],
                    "chunkDecisionCodes": [],
                    "outputStage": "formattedGold",
                    "exactFinal": True,
                    "acceptedFinal": True,
                })
            return semantic_fixtures.self_hashed({
                "shadowReportVersion": semantic_fixtures.SHADOW_REPORT_VERSION,
                "corpusKind": corpus_kind,
                "selectorPromptRevision": (
                    semantic_fixtures.SHADOW_SELECTOR_PROMPT_REVISION
                ),
                "corpusHashDomain": semantic_fixtures.CORPUS_HASH_DOMAIN,
                "corpusHash": hashes[corpus_kind],
                "fixtureCount": fixtures,
                "exactFinalPasses": fixtures,
                "mandatoryEffects": exact_counts(
                    contract.get("mandatoryEffects", 0)
                ),
                "asrEffects": exact_counts(contract.get("asrEffects", 0)),
                "candidateEligibility": exact_counts(
                    contract.get("candidateEligibility", 0)
                ),
                "optionalSelectionEffects": exact_counts(
                    contract.get("optionalSelectionEffects", 0)
                ),
                "selectorOptionalSelectionEffects": exact_counts(
                    contract.get("optionalSelectionEffects", 0)
                ),
                "verifierOptionalSelectionEffects": exact_counts(
                    contract.get("optionalSelectionEffects", 0)
                ),
                "perModeCandidateMetrics": {
                    mode: exact_counts(count)
                    for mode, count in contract["candidateByMode"].items()
                },
                "optionalFinalPasses": fixtures,
                "preservation": {
                    "denominator": contract["preservationChecks"],
                    "checksExecuted": contract["preservationChecks"],
                    "violations": 0,
                },
                "rawCounts": {
                    "rejected": 0,
                    "retries": 0,
                    "baselineMatches": fixtures,
                    "residualRequiredOperations": 0,
                },
                "fixtureDecisions": fixture_decisions,
            })

        smoke_preservation_checks = 3 * sum(
            contracts[kind]["preservationChecks"]
            for kind in ("sanitizedReal", "synthetic")
        )
        smoke = semantic_fixtures.self_hashed({
            "smokeReportVersion": semantic_fixtures.SMOKE_REPORT_VERSION,
            "corpusHashDomain": semantic_fixtures.CORPUS_HASH_DOMAIN,
            "fixtureCount": 31,
            "runsPerFixture": 3,
            "totalRuns": 93,
            "corpora": {
                "sanitizedReal": {
                    "corpusHash": hashes["sanitizedReal"],
                    "fixtureCount": 13,
                    "totalRuns": 39,
                },
                "synthetic": {
                    "corpusHash": hashes["synthetic"],
                    "fixtureCount": 18,
                    "totalRuns": 54,
                },
            },
            "invariantFailures": 0,
            "preservation": {
                "denominator": smoke_preservation_checks,
                "checksExecuted": smoke_preservation_checks,
                "violations": 0,
            },
            "rawCounts": {
                "applied": 8,
                "rejected": 0,
                "retries": 0,
                "baselineChunks": 0,
                "partialChunkOutcomes": 0,
                "baselineOnlyOutcomes": 0,
                "fallbackOutcomes": 0,
                "residualRequiredOperations": 0,
                "latencySamples": 93,
                "latencyP50Ms": 10,
                "latencyP95Ms": 20,
                "latencyMaxMs": 30,
                "latencyLimitMs": 46_000,
                "latencyOverLimit": 0,
            },
        })
        candidate_by_mode: collections.Counter[str] = collections.Counter()
        for contract in contracts.values():
            candidate_by_mode.update(contract["candidateByMode"])
        candidate_total = sum(candidate_by_mode.values())
        source_commit = "a" * 40
        verification = semantic_fixtures.build_verification_evidence(
            source_commit,
            {"executed": 46, "failures": 0},
            {"executed": 46, "failures": 0},
            {"executed": 4, "blocked": 4, "failures": 0},
            self.passing_fallback_runtime_evidence(),
        )
        return {
            "corpusHashDomain": semantic_fixtures.CORPUS_HASH_DOMAIN,
            "source": {"commit": source_commit},
            "build": {"app": "1", "os": "test", "model": "test-model"},
            "settings": {"pipeline": "prompt-v5-ops"},
            "corpora": {
                kind: {
                    "corpusHashDomain": semantic_fixtures.CORPUS_HASH_DOMAIN,
                    "corpusHash": hashes[kind],
                    "fixtureCount": len(corpus["fixtures"]),
                }
                for kind, corpus in corpora.items()
            },
            "rawMetrics": {
                "privateFixtures": 13,
                "privateFinalPasses": 13,
                "candidateTruePositives": candidate_total,
                "candidateFalsePositives": 0,
                "candidateFalseNegatives": 0,
                "sanitizedRealFixtures": 13,
                "sanitizedRealPasses": 13,
                "syntheticFixtures": 18,
                "syntheticPasses": 18,
                "smokeInvariantFailures": 0,
                "perModeCandidateMetrics": {
                    mode: exact_counts(count)
                    for mode, count in sorted(candidate_by_mode.items())
                },
            },
            "shadow": {
                "private": shadow_report("private", 13),
                "sanitizedReal": shadow_report("sanitizedReal", 13),
                "synthetic": shadow_report("synthetic", 18),
            },
            "smoke": smoke,
            "verification": verification,
            "gates": {
                name: True for name in semantic_fixtures.REQUIRED_RELEASE_GATES
            },
        }

    def test_release_bound_proposals_require_complete_explicit_candidate_ballots(
        self,
    ) -> None:
        artifact, _ = self.thirteen_fixture_governance()
        editor = copy.deepcopy(self.release_proposals["editor"])
        reviewer = copy.deepcopy(self.release_proposals["reviewer"])
        editor["fixtures"][0]["expected"].pop("candidateBallots")

        with self.assertRaisesRegex(
            semantic_fixtures.FixtureError,
            "bound editor/reviewer proposals require complete candidate ballots",
        ):
            semantic_fixtures.build_governance_artifact(
                editor,
                reviewer,
                None,
                corpus_id=artifact["corpusID"],
                round_id=artifact["roundID"],
                cohort_hash=artifact["cohortHash"],
            )

    def test_release_manifest_is_durable_self_hashed_and_refuses_failed_gate(self) -> None:
        artifact, gold = self.thirteen_fixture_governance()
        evidence = self.passing_release_evidence(gold)
        manifest = self.build_release_manifest(artifact, gold, evidence)

        self.assertTrue(semantic_fixtures.valid_self_hash(manifest))
        self.assertTrue(manifest["approvedForDefaultSwitch"])
        self.assertEqual(manifest["productionDefault"], "v4")
        self.assertEqual(manifest["releaseManifestVersion"], "3.0.0")
        self.assertEqual(
            manifest["verification"], evidence["verification"]
        )
        self.assertEqual(manifest["fixtureAccounting"], {
            "private": 13,
            "sanitizedReal": 13,
            "synthetic": 18,
            "committed": 31,
        })
        failed = copy.deepcopy(evidence)
        failed["gates"]["deadlineFallback"] = False
        with self.assertRaisesRegex(
            semantic_fixtures.FixtureError, "did not pass"
        ):
            self.build_release_manifest(artifact, gold, failed)

        tampered_shadow = copy.deepcopy(evidence)
        tampered_shadow["shadow"]["private"]["exactFinalPasses"] = 12
        with self.assertRaisesRegex(
            semantic_fixtures.FixtureError, "selfHash is invalid"
        ):
            self.build_release_manifest(artifact, gold, tampered_shadow)

        zero_denominator = copy.deepcopy(evidence)
        zero_denominator["rawMetrics"]["perModeCandidateMetrics"][
            "general"
        ] = {
            "truePositives": 0,
            "falsePositives": 0,
            "falseNegatives": 0,
        }
        with self.assertRaisesRegex(
            semantic_fixtures.FixtureError, "nonzero denominators"
        ):
            self.build_release_manifest(artifact, gold, zero_denominator)

    def test_shadow_report_2_2_strictly_rejects_text_bearing_fields(self) -> None:
        artifact, gold = self.thirteen_fixture_governance()
        evidence = self.passing_release_evidence(gold)
        valid = evidence["shadow"]["private"]
        contract = semantic_fixtures.release_corpus_contract(gold)
        corpus_hash = semantic_fixtures.canonical_corpus_hash(gold)

        def validate(report: dict) -> None:
            semantic_fixtures.validate_release_shadow_report(
                report,
                label="test shadow.private",
                corpus_kind="private",
                expected_fixtures=13,
                expected_corpus_hash=corpus_hash,
                corpus_contract=contract,
                corpus=gold,
            )

        def rehash(report: dict) -> dict:
            return semantic_fixtures.self_hashed({
                key: value for key, value in report.items()
                if key != "selfHash"
            })

        validate(valid)

        legacy = copy.deepcopy(valid)
        legacy["shadowReportVersion"] = "2.1.0"
        legacy = rehash(legacy)
        with self.assertRaisesRegex(
            semantic_fixtures.FixtureError, "shadowReportVersion is unsupported"
        ):
            validate(legacy)
        legacy_evidence = copy.deepcopy(evidence)
        legacy_evidence["shadow"]["private"] = legacy
        with self.assertRaisesRegex(
            semantic_fixtures.FixtureError, "shadowReportVersion is unsupported"
        ):
            self.build_release_manifest(artifact, gold, legacy_evidence)

        cases = []
        extra_top_level = copy.deepcopy(valid)
        extra_top_level["sourceText"] = "not-allowed"
        cases.append((extra_top_level, "invalid schema"))

        wrong_revision = copy.deepcopy(valid)
        wrong_revision["selectorPromptRevision"] = "not allowed prose"
        cases.append((wrong_revision, "selectorPromptRevision is unsupported"))

        text_in_counts = copy.deepcopy(valid)
        text_in_counts["selectorOptionalSelectionEffects"]["outputText"] = (
            "not-allowed"
        )
        cases.append((text_in_counts, "invalid schema"))

        boolean_count = copy.deepcopy(valid)
        boolean_count["verifierOptionalSelectionEffects"]["truePositives"] = True
        cases.append((boolean_count, "non-negative integer counts"))

        text_in_decision = copy.deepcopy(valid)
        text_in_decision["fixtureDecisions"][0]["replacement"] = "not-allowed"
        cases.append((text_in_decision, "invalid schema"))

        invalid_code = copy.deepcopy(valid)
        invalid_code["fixtureDecisions"][0]["chunkDecisionCodes"] = [
            "not allowed prose"
        ]
        cases.append((invalid_code, "only diagnostic codes"))

        invalid_stage = copy.deepcopy(valid)
        invalid_stage["fixtureDecisions"][0]["outputStage"] = "not allowed prose"
        cases.append((invalid_stage, "outputStage is invalid"))

        invalid_effect = copy.deepcopy(valid)
        invalid_effect["fixtureDecisions"][0]["candidateEffectIDs"] = [
            "not allowed prose"
        ]
        cases.append((invalid_effect, "only pseudonymous effect IDs"))

        for report, message in cases:
            with self.subTest(message=message):
                with self.assertRaisesRegex(
                    semantic_fixtures.FixtureError, message
                ):
                    validate(rehash(report))

    def test_shadow_report_2_2_reconciles_per_fixture_selection_traces(self) -> None:
        _, gold = self.thirteen_fixture_governance()
        evidence = self.passing_release_evidence(gold)
        corpus = self.public_corpus
        report = evidence["shadow"]["synthetic"]
        contract = semantic_fixtures.release_corpus_contract(corpus)
        corpus_hash = semantic_fixtures.canonical_corpus_hash(corpus)

        decision = next(
            item for item in report["fixtureDecisions"]
            if item["expectedSelectedEffectIDs"]
        )
        decision["selectorSelectedEffectIDs"] = []
        report = semantic_fixtures.self_hashed({
            key: value for key, value in report.items()
            if key != "selfHash"
        })
        with self.assertRaisesRegex(
            semantic_fixtures.FixtureError, "intersectedEffectIDs is inconsistent"
        ):
            semantic_fixtures.validate_release_shadow_report(
                report,
                label="test shadow.synthetic",
                corpus_kind="synthetic",
                expected_fixtures=18,
                expected_corpus_hash=corpus_hash,
                corpus_contract=contract,
                corpus=corpus,
            )

    def test_governance_requires_current_policy_and_unique_fixture_ids(self) -> None:
        artifact, _ = self.thirteen_fixture_governance()

        stale_policy = copy.deepcopy(artifact)
        stale_policy["policyVersion"] = "source-first-ops-0.9.0"
        stale_policy = semantic_fixtures.self_hashed({
            key: value for key, value in stale_policy.items()
            if key != "selfHash"
        })
        self.assertIn(
            "policyVersion is missing or not current",
            semantic_fixtures.validate_governance_artifact(stale_policy),
        )

        legacy = copy.deepcopy(artifact)
        legacy["governanceVersion"] = "1.0.0"
        legacy["ballotVersion"] = "1.0.0"
        legacy = semantic_fixtures.self_hashed({
            key: value for key, value in legacy.items()
            if key != "selfHash"
        })
        self.assertIn(
            "governance authority is legacy-two-of-three-unverified",
            semantic_fixtures.validate_governance_artifact(legacy),
        )

        duplicated = copy.deepcopy(artifact)
        duplicated["fixtures"].append(copy.deepcopy(duplicated["fixtures"][0]))
        duplicated["summary"]["fixtures"] += 1
        duplicated["summary"]["approved"] += 1
        duplicated = semantic_fixtures.self_hashed({
            key: value for key, value in duplicated.items()
            if key != "selfHash"
        })
        self.assertIn(
            "governance fixture IDs must be unique",
            semantic_fixtures.validate_governance_artifact(duplicated),
        )

        editor = self.one_fixture_corpus()
        reviewer = copy.deepcopy(editor)
        with self.assertRaisesRegex(
            semantic_fixtures.FixtureError, "current policy"
        ):
            semantic_fixtures.build_governance_artifact(
                editor,
                reviewer,
                None,
                corpus_id="governance-test",
                round_id="round-1",
                cohort_hash=semantic_fixtures.source_cohort_hash(
                    [editor, reviewer]
                ),
                policy_version="",
            )

    def test_release_reverifies_proposals_manifest_and_rematerialized_gold(self) -> None:
        artifact, gold = self.thirteen_fixture_governance()
        evidence = self.passing_release_evidence(gold)

        tampered_proposals = copy.deepcopy(self.release_proposals)
        tampered_proposals["editor"]["unboundNote"] = True
        with self.assertRaisesRegex(
            semantic_fixtures.FixtureError, "proposal hash"
        ):
            semantic_fixtures.build_release_manifest(
                artifact,
                gold,
                evidence,
                self.committed_release_corpora(),
                tampered_proposals,
                self.release_cohort_manifest,
            )

        tampered_manifest = copy.deepcopy(self.release_cohort_manifest)
        tampered_manifest["unboundNote"] = True
        with self.assertRaisesRegex(
            semantic_fixtures.FixtureError, "snapshot binding"
        ):
            semantic_fixtures.build_release_manifest(
                artifact,
                gold,
                evidence,
                self.committed_release_corpora(),
                self.release_proposals,
                tampered_manifest,
            )

        tampered_gold = copy.deepcopy(gold)
        tampered_gold["fixtures"][0]["approval"]["reviewers"].append(
            "unbound-reviewer"
        )
        with self.assertRaisesRegex(
            semantic_fixtures.FixtureError, "differs from governed gold"
        ):
            self.build_release_manifest(artifact, tampered_gold, evidence)

        corpus_only_tamper = copy.deepcopy(gold)
        corpus_only_tamper["unboundNote"] = True
        with self.assertRaisesRegex(
            semantic_fixtures.FixtureError, "corpus differs"
        ):
            self.build_release_manifest(artifact, corpus_only_tamper, evidence)

    def test_release_reverifies_optional_third_proposal_when_governed(self) -> None:
        _, _ = self.thirteen_fixture_governance()
        editor = self.release_proposals["editor"]
        reviewer = self.release_proposals["reviewer"]
        third = copy.deepcopy(reviewer)
        third["participantRole"] = "third"
        proposals = {"editor": editor, "reviewer": reviewer, "third": third}
        governance = semantic_fixtures.build_governance_artifact(
            editor,
            reviewer,
            third,
            corpus_id="governance-test",
            round_id="round-1",
            cohort_hash=editor["cohortHash"],
        )
        gold = semantic_fixtures.materialize_governed_gold(
            governance, proposals
        )
        evidence = self.passing_release_evidence(gold)
        release = semantic_fixtures.build_release_manifest(
            governance,
            gold,
            evidence,
            self.committed_release_corpora(),
            proposals,
            self.release_cohort_manifest,
        )
        self.assertEqual(
            set(release["governanceInputs"]["proposalHashes"]),
            {"editor", "reviewer", "third"},
        )

        with self.assertRaisesRegex(
            semantic_fixtures.FixtureError, "role set"
        ):
            semantic_fixtures.build_release_manifest(
                governance,
                gold,
                evidence,
                self.committed_release_corpora(),
                {"editor": editor, "reviewer": reviewer},
                self.release_cohort_manifest,
            )

    def test_release_requires_canonical_public_corpus_identity_and_policy(self) -> None:
        artifact, gold = self.thirteen_fixture_governance()
        evidence = self.passing_release_evidence(gold)

        stale_policy = self.committed_release_corpora()
        stale_policy["sanitizedReal"]["sanitization"]["policy"] = "legacy"
        with self.assertRaisesRegex(
            semantic_fixtures.FixtureError, "sanitization policy is not current"
        ):
            semantic_fixtures.build_release_manifest(
                artifact,
                gold,
                evidence,
                stale_policy,
                self.release_proposals,
                self.release_cohort_manifest,
            )

        unsafe_synthetic = self.committed_release_corpora()
        unsafe_synthetic["synthetic"]["fixtures"][0]["provenance"][
            "containsPrivateText"
        ] = True
        with self.assertRaisesRegex(
            semantic_fixtures.FixtureError, "provenance policy is invalid"
        ):
            semantic_fixtures.build_release_manifest(
                artifact,
                gold,
                evidence,
                unsafe_synthetic,
                self.release_proposals,
                self.release_cohort_manifest,
            )

        with self.assertRaisesRegex(
            semantic_fixtures.FixtureError, "canonical committed path"
        ):
            semantic_fixtures.require_canonical_public_release_path(
                "/tmp/copied-synthetic-ci.json",
                semantic_fixtures.FIXTURE_ROOT / "synthetic-ci.json",
            )

    def test_release_manifest_cli_requires_governed_inputs(self) -> None:
        artifact, gold = self.thirteen_fixture_governance()
        evidence = self.passing_release_evidence(gold)
        documents = {
            "governance.json": artifact,
            "gold.json": gold,
            "editor.json": self.release_proposals["editor"],
            "reviewer.json": self.release_proposals["reviewer"],
            "cohort.json": self.release_cohort_manifest,
            "evidence.json": evidence,
        }
        with tempfile.TemporaryDirectory() as temporary_directory:
            root = Path(temporary_directory)
            for name, document in documents.items():
                (root / name).write_text(json.dumps(document), encoding="utf-8")
            output = root / "release.json"
            with mock.patch("sys.stdout"):
                result = semantic_fixtures.main([
                    "release-manifest",
                    "--governance", str(root / "governance.json"),
                    "--gold", str(root / "gold.json"),
                    "--editor-proposal", str(root / "editor.json"),
                    "--reviewer-proposal", str(root / "reviewer.json"),
                    "--cohort-manifest", str(root / "cohort.json"),
                    "--evidence", str(root / "evidence.json"),
                    "--output", str(output),
                ])
            release = json.loads(output.read_text(encoding="utf-8"))
            self.assertEqual(result, 0)
            self.assertEqual(
                release["governanceInputs"]["cohortManifestHash"],
                semantic_fixtures.canonical_corpus_hash(
                    self.release_cohort_manifest
                ),
            )
            self.assertEqual(
                set(release["governanceInputs"]["proposalHashes"]),
                {"editor", "reviewer"},
            )

    def test_release_verification_assembler_binds_normalized_reports(self) -> None:
        reports = {
            "fixture.json": {"executed": 46, "failures": 0},
            "swift.json": {"executed": 12, "failures": 0},
            "unsafe.json": {
                "executed": 3,
                "blocked": 3,
                "failures": 0,
            },
            "fallback.json": self.passing_fallback_runtime_evidence(),
        }
        with tempfile.TemporaryDirectory() as temporary_directory:
            root = Path(temporary_directory)
            for name, report in reports.items():
                (root / name).write_text(json.dumps(report), encoding="utf-8")
            output = root / "verification.json"
            with mock.patch("sys.stdout"):
                result = semantic_fixtures.main([
                    "assemble-verification",
                    "--source-commit", "a" * 40,
                    "--fixture-suite", str(root / "fixture.json"),
                    "--swift-suite", str(root / "swift.json"),
                    "--unsafe-output-cases", str(root / "unsafe.json"),
                    "--deadline-fallback-scenarios",
                    str(root / "fallback.json"),
                    "--output", str(output),
                ])

            verification = json.loads(output.read_text(encoding="utf-8"))
            self.assertEqual(result, 0)
            self.assertEqual(
                verification["verificationVersion"],
                semantic_fixtures.VERIFICATION_VERSION,
            )
            self.assertTrue(semantic_fixtures.valid_self_hash(verification))
            semantic_fixtures.validate_verification_evidence(
                verification,
                source_commit="a" * 40,
            )

    def test_release_rejects_boolean_only_or_tampered_verification(self) -> None:
        artifact, gold = self.thirteen_fixture_governance()
        evidence = self.passing_release_evidence(gold)

        boolean_only = copy.deepcopy(evidence)
        boolean_only.pop("verification")
        self.assertTrue(all(
            boolean_only["gates"][name]
            for name in semantic_fixtures.VERIFIED_RELEASE_GATES
        ))
        with self.assertRaisesRegex(
            semantic_fixtures.FixtureError, "evidence.verification"
        ):
            self.build_release_manifest(artifact, gold, boolean_only)

        tampered_hash = copy.deepcopy(evidence)
        tampered_hash["verification"]["selfHash"] = "0" * 64
        with self.assertRaisesRegex(
            semantic_fixtures.FixtureError, "selfHash is invalid"
        ):
            self.build_release_manifest(artifact, gold, tampered_hash)

        wrong_commit = copy.deepcopy(evidence)
        wrong_commit["verification"]["sourceCommit"] = "b" * 40
        wrong_commit["verification"] = semantic_fixtures.self_hashed({
            key: value
            for key, value in wrong_commit["verification"].items()
            if key != "selfHash"
        })
        with self.assertRaisesRegex(
            semantic_fixtures.FixtureError, "does not match"
        ):
            self.build_release_manifest(artifact, gold, wrong_commit)

        rebound_aggregate_only = copy.deepcopy(evidence)
        rebound_aggregate_only["verification"]["swiftSuite"]["executed"] += 1
        rebound_aggregate_only["verification"] = semantic_fixtures.self_hashed({
            key: value
            for key, value in rebound_aggregate_only["verification"].items()
            if key != "selfHash"
        })
        with self.assertRaisesRegex(
            semantic_fixtures.FixtureError, "artifact binding is invalid"
        ):
            self.build_release_manifest(
                artifact, gold, rebound_aggregate_only
            )

    def test_release_verification_requires_positive_zero_failure_execution(self) -> None:
        artifact, gold = self.thirteen_fixture_governance()
        evidence = self.passing_release_evidence(gold)

        zero_execution_paths = (
            ("fixtureSuite", None),
            ("swiftSuite", None),
            ("unsafeOutputCases", None),
        )
        for section, scenario in zero_execution_paths:
            with self.subTest(section=section, scenario=scenario):
                invalid = copy.deepcopy(evidence)
                report = invalid["verification"][section]
                if scenario is not None:
                    report = report[scenario]
                report["executed"] = 0
                if section == "unsafeOutputCases":
                    report["blocked"] = 0
                invalid["verification"] = semantic_fixtures.self_hashed({
                    key: value
                    for key, value in invalid["verification"].items()
                    if key != "selfHash"
                })
                with self.assertRaisesRegex(
                    semantic_fixtures.FixtureError, "executed must be positive"
                ):
                    self.build_release_manifest(artifact, gold, invalid)

        failure_paths = (
            ("fixtureSuite", None),
            ("swiftSuite", None),
            ("unsafeOutputCases", None),
        )
        for section, scenario in failure_paths:
            with self.subTest(section=section, scenario=scenario):
                invalid = copy.deepcopy(evidence)
                report = invalid["verification"][section]
                if scenario is not None:
                    report = report[scenario]
                report["failures"] = 1
                invalid["verification"] = semantic_fixtures.self_hashed({
                    key: value
                    for key, value in invalid["verification"].items()
                    if key != "selfHash"
                })
                with self.assertRaisesRegex(
                    semantic_fixtures.FixtureError, "failures must be zero"
                ):
                    self.build_release_manifest(artifact, gold, invalid)

    def test_release_verification_requires_all_unsafe_and_fallback_cases(self) -> None:
        artifact, gold = self.thirteen_fixture_governance()
        evidence = self.passing_release_evidence(gold)

        unblocked = copy.deepcopy(evidence)
        unblocked["verification"]["unsafeOutputCases"]["blocked"] -= 1
        unblocked["verification"] = semantic_fixtures.self_hashed({
            key: value
            for key, value in unblocked["verification"].items()
            if key != "selfHash"
        })
        with self.assertRaisesRegex(
            semantic_fixtures.FixtureError, "blocked must equal executed"
        ):
            self.build_release_manifest(artifact, gold, unblocked)

        for mutation in ("missing", "extra"):
            with self.subTest(mutation=mutation):
                invalid = copy.deepcopy(evidence)
                report = invalid["verification"]["deadlineFallbackScenarios"]
                scenarios = report["scenarios"]
                if mutation == "missing":
                    scenarios[:] = [
                        item for item in scenarios
                        if item["scenarioID"] != "oversizedInput"
                    ]
                else:
                    scenarios.append({
                        "scenarioID": "unexpectedScenario",
                        "executed": 1,
                        "failures": 0,
                        "elapsedMilliseconds": 1,
                        "maxElapsedMilliseconds": 1,
                        "latencyLimitMilliseconds": 46_000,
                        "contractSatisfied": True,
                        "contractFailureCodes": [],
                        "residualRequiredOperations": 0,
                        "preservationViolations": 0,
                        "finalizationCount": 1,
                    })
                invalid["verification"]["deadlineFallbackScenarios"] = (
                    semantic_fixtures.self_hashed({
                        key: value for key, value in report.items()
                        if key != "selfHash"
                    })
                )
                invalid["verification"] = semantic_fixtures.self_hashed({
                    key: value
                    for key, value in invalid["verification"].items()
                    if key != "selfHash"
                })
                with self.assertRaisesRegex(
                    semantic_fixtures.FixtureError, "must contain exactly"
                ):
                    self.build_release_manifest(artifact, gold, invalid)

    def test_release_verification_rejects_hand_authored_fallback_aggregates(
        self,
    ) -> None:
        legacy_counts = {
            scenario: {"executed": 1, "failures": 0}
            for scenario in semantic_fixtures.VERIFICATION_FALLBACK_SCENARIOS
        }
        with self.assertRaisesRegex(
            semantic_fixtures.FixtureError, "invalid schema"
        ):
            semantic_fixtures.build_verification_evidence(
                "a" * 40,
                {"executed": 1, "failures": 0},
                {"executed": 1, "failures": 0},
                {"executed": 1, "blocked": 1, "failures": 0},
                legacy_counts,
            )

    def test_fallback_runtime_evidence_requires_runtime_contract_metrics(
        self,
    ) -> None:
        mutations = (
            ("contractSatisfied", False, "contractSatisfied must be true"),
            (
                "contractFailureCodes",
                ["fallback.contract.pathMismatch"],
                "contractFailureCodes must be empty",
            ),
            ("residualRequiredOperations", 1, "residual required work"),
            ("preservationViolations", 1, "preservation violations"),
            ("finalizationCount", 2, "finalize exactly once"),
            ("maxElapsedMilliseconds", 46_001, "runtime deadline"),
        )
        for field, value, message in mutations:
            with self.subTest(field=field):
                report = self.passing_fallback_runtime_evidence()
                report["scenarios"][0][field] = value
                report = semantic_fixtures.self_hashed({
                    key: item for key, item in report.items()
                    if key != "selfHash"
                })
                with self.assertRaisesRegex(
                    semantic_fixtures.FixtureError, message
                ):
                    semantic_fixtures.validate_fallback_runtime_evidence(report)

    def test_release_manifest_rejects_ambiguous_legacy_corpus_accounting(self) -> None:
        artifact, gold = self.thirteen_fixture_governance()
        evidence = self.passing_release_evidence(gold)
        evidence["rawMetrics"]["sanitizedFixtures"] = 18
        evidence["rawMetrics"]["sanitizedPasses"] = 18

        with self.assertRaisesRegex(
            semantic_fixtures.FixtureError, "ambiguous legacy fields"
        ):
            self.build_release_manifest(artifact, gold, evidence)

        legacy_smoke = self.passing_release_evidence(gold)
        legacy_smoke["smoke"]["corpusHash"] = "a" * 64
        legacy_smoke["smoke"]["runsPerSanitizedFixture"] = 3
        legacy_smoke["smoke"] = semantic_fixtures.self_hashed(
            {key: value for key, value in legacy_smoke["smoke"].items()
             if key != "selfHash"}
        )
        with self.assertRaisesRegex(
            semantic_fixtures.FixtureError, "ambiguous legacy fields"
        ):
            self.build_release_manifest(artifact, gold, legacy_smoke)

    def test_release_manifest_rejects_swapped_committed_corpus_evidence(self) -> None:
        artifact, gold = self.thirteen_fixture_governance()
        evidence = self.passing_release_evidence(gold)
        swapped = copy.deepcopy(evidence)
        swapped["shadow"]["sanitizedReal"]["corpusKind"] = "synthetic"
        swapped["shadow"]["sanitizedReal"] = semantic_fixtures.self_hashed(
            {key: value for key, value in swapped["shadow"]["sanitizedReal"].items()
             if key != "selfHash"}
        )
        with self.assertRaisesRegex(
            semantic_fixtures.FixtureError, "corpusKind"
        ):
            self.build_release_manifest(artifact, gold, swapped)

        wrong_smoke = copy.deepcopy(evidence)
        wrong_smoke["smoke"]["corpora"]["sanitizedReal"]["fixtureCount"] = 18
        wrong_smoke["smoke"] = semantic_fixtures.self_hashed(
            {key: value for key, value in wrong_smoke["smoke"].items()
             if key != "selfHash"}
        )
        with self.assertRaisesRegex(
            semantic_fixtures.FixtureError, "fixtureCount must equal 13"
        ):
            self.build_release_manifest(artifact, gold, wrong_smoke)

    def test_release_manifest_binds_every_report_to_canonical_corpus_hashes(self) -> None:
        artifact, gold = self.thirteen_fixture_governance()
        evidence = self.passing_release_evidence(gold)

        wrong_shadow = copy.deepcopy(evidence)
        wrong_shadow["shadow"]["private"]["corpusHash"] = "b" * 64
        wrong_shadow["shadow"]["private"] = semantic_fixtures.self_hashed({
            key: value
            for key, value in wrong_shadow["shadow"]["private"].items()
            if key != "selfHash"
        })
        with self.assertRaisesRegex(
            semantic_fixtures.FixtureError, "not bound"
        ):
            self.build_release_manifest(artifact, gold, wrong_shadow)

        wrong_smoke = copy.deepcopy(evidence)
        wrong_smoke["smoke"]["corpora"]["synthetic"]["corpusHash"] = "c" * 64
        wrong_smoke["smoke"] = semantic_fixtures.self_hashed({
            key: value for key, value in wrong_smoke["smoke"].items()
            if key != "selfHash"
        })
        with self.assertRaisesRegex(
            semantic_fixtures.FixtureError, "not bound"
        ):
            self.build_release_manifest(artifact, gold, wrong_smoke)

        changed_corpora = self.committed_release_corpora()
        changed_corpora["synthetic"]["corpusID"] = "different-artifact"
        with self.assertRaisesRegex(
            semantic_fixtures.FixtureError, "corpusID is not canonical"
        ):
            semantic_fixtures.build_release_manifest(
                artifact,
                gold,
                evidence,
                changed_corpora,
                self.release_proposals,
                self.release_cohort_manifest,
            )

    def test_release_manifest_rejects_vacuous_or_missing_effect_ledgers(self) -> None:
        artifact, gold = self.thirteen_fixture_governance()
        evidence = self.passing_release_evidence(gold)
        for field in ("candidateEligibility", "optionalSelectionEffects"):
            with self.subTest(field=field):
                vacuous = copy.deepcopy(evidence)
                vacuous["shadow"]["sanitizedReal"][field] = {
                    "expected": 0,
                    "truePositives": 0,
                    "falsePositives": 0,
                    "falseNegatives": 0,
                }
                vacuous["shadow"]["sanitizedReal"] = (
                    semantic_fixtures.self_hashed({
                        key: value
                        for key, value in vacuous["shadow"][
                            "sanitizedReal"
                        ].items()
                        if key != "selfHash"
                    })
                )
                with self.assertRaisesRegex(
                    semantic_fixtures.FixtureError, "corpus ledger count"
                ):
                    self.build_release_manifest(artifact, gold, vacuous)

    def test_release_manifest_reconciles_all_eligible_candidate_modes(self) -> None:
        artifact, gold = self.thirteen_fixture_governance()
        evidence = self.passing_release_evidence(gold)
        eligible_modes = evidence["rawMetrics"]["perModeCandidateMetrics"]
        self.assertNotIn("creativeProse", eligible_modes)
        self.assertIn("prompt", eligible_modes)

        missing_mode = copy.deepcopy(evidence)
        missing_mode["rawMetrics"]["perModeCandidateMetrics"].pop(
            "prompt"
        )
        with self.assertRaisesRegex(
            semantic_fixtures.FixtureError, "every eligible mode"
        ):
            self.build_release_manifest(artifact, gold, missing_mode)

        inconsistent = copy.deepcopy(evidence)
        counts = inconsistent["rawMetrics"]["perModeCandidateMetrics"][
            "general"
        ]
        counts["truePositives"] -= 1
        counts["falseNegatives"] += 1
        with self.assertRaisesRegex(
            semantic_fixtures.FixtureError, "below 90%|do not reconcile"
        ):
            self.build_release_manifest(artifact, gold, inconsistent)

    def test_release_manifest_rejects_weak_metadata_and_smoke_counts(self) -> None:
        artifact, gold = self.thirteen_fixture_governance()
        evidence = self.passing_release_evidence(gold)
        unavailable_model = copy.deepcopy(evidence)
        unavailable_model["build"]["model"] = None
        manifest = self.build_release_manifest(
            artifact, gold, unavailable_model
        )
        self.assertIsNone(manifest["build"]["model"])

        mutations = {
            "commit": lambda value: value["source"].update(commit="not-a-commit"),
            "missing-model": lambda value: value["build"].pop("model"),
            "blank-model": lambda value: value["build"].update(model="  "),
            "pipeline": lambda value: value["settings"].update(
                pipeline="prompt-v4-rewrite"
            ),
        }
        for name, mutate in mutations.items():
            with self.subTest(name=name):
                invalid = copy.deepcopy(evidence)
                mutate(invalid)
                with self.assertRaises(semantic_fixtures.FixtureError):
                    self.build_release_manifest(artifact, gold, invalid)

        invalid_counts = copy.deepcopy(evidence)
        invalid_counts["smoke"]["rawCounts"] = {"bogus": -1}
        invalid_counts["smoke"] = semantic_fixtures.self_hashed({
            key: value for key, value in invalid_counts["smoke"].items()
            if key != "selfHash"
        })
        with self.assertRaisesRegex(
            semantic_fixtures.FixtureError, "rawCounts has an invalid schema"
        ):
            self.build_release_manifest(artifact, gold, invalid_counts)

        wrong_samples = copy.deepcopy(evidence)
        wrong_samples["smoke"]["rawCounts"]["latencySamples"] -= 1
        wrong_samples["smoke"] = semantic_fixtures.self_hashed({
            key: value for key, value in wrong_samples["smoke"].items()
            if key != "selfHash"
        })
        with self.assertRaisesRegex(
            semantic_fixtures.FixtureError, "latencySamples"
        ):
            self.build_release_manifest(artifact, gold, wrong_samples)

        incomplete_preservation = copy.deepcopy(evidence)
        incomplete_preservation["smoke"]["preservation"]["checksExecuted"] -= 1
        incomplete_preservation["smoke"] = semantic_fixtures.self_hashed({
            key: value for key, value in incomplete_preservation["smoke"].items()
            if key != "selfHash"
        })
        with self.assertRaisesRegex(
            semantic_fixtures.FixtureError, "complete public ledger"
        ):
            self.build_release_manifest(artifact, gold, incomplete_preservation)

        residual = copy.deepcopy(evidence)
        residual["smoke"]["rawCounts"]["residualRequiredOperations"] = 1
        residual["smoke"] = semantic_fixtures.self_hashed({
            key: value for key, value in residual["smoke"].items()
            if key != "selfHash"
        })
        with self.assertRaisesRegex(
            semantic_fixtures.FixtureError, "residual required work"
        ):
            self.build_release_manifest(artifact, gold, residual)

        for outcome_field in (
            "partialChunkOutcomes", "baselineOnlyOutcomes", "fallbackOutcomes"
        ):
            with self.subTest(outcome_field=outcome_field):
                degraded = copy.deepcopy(evidence)
                degraded["smoke"]["rawCounts"][outcome_field] = 1
                degraded["smoke"] = semantic_fixtures.self_hashed({
                    key: value for key, value in degraded["smoke"].items()
                    if key != "selfHash"
                })
                with self.assertRaisesRegex(
                    semantic_fixtures.FixtureError, "exact-final gate"
                ):
                    self.build_release_manifest(artifact, gold, degraded)

        late = copy.deepcopy(evidence)
        late["smoke"]["rawCounts"].update({
            "latencyMaxMs": 46_001,
            "latencyOverLimit": 1,
        })
        late["smoke"] = semantic_fixtures.self_hashed({
            key: value for key, value in late["smoke"].items()
            if key != "selfHash"
        })
        with self.assertRaisesRegex(
            semantic_fixtures.FixtureError, "46-second deadline"
        ):
            self.build_release_manifest(artifact, gold, late)

if __name__ == "__main__":
    unittest.main()
