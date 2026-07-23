from __future__ import annotations

import json
import os
from pathlib import Path
import re
import subprocess
import sys
import unittest

from jsonschema import Draft202012Validator


ROOT = Path(__file__).resolve().parents[2]
FIXTURE_ROOT = ROOT / "VoklTests" / "Fixtures" / "SemanticEditing"
SANITIZED_PATH = FIXTURE_ROOT / "sanitized-real-v1.json"
SCHEMA_PATH = FIXTURE_ROOT / "schema-v1.json"

TRIVIAL_TOKENS = {
    "a", "an", "and", "are", "as", "at", "be", "because", "been", "before",
    "but", "by", "do", "for", "from", "had", "has", "have", "he", "her",
    "here", "him", "his", "i", "if", "in", "into", "is", "it", "its", "me",
    "my", "no", "not", "of", "on", "or", "our", "she", "so", "that", "the",
    "their", "them", "then", "there", "they", "this", "to", "up", "us", "was",
    "we", "well", "were", "what", "when", "where", "which", "who", "will",
    "with", "would", "you", "your", "actually", "basically", "erm", "hmm", "uh",
    "um",
}


def private_raw_path() -> Path:
    configured = os.environ.get("VOKL_PRIVATE_FIXTURES_PATH")
    if not configured:
        return ROOT / ".vokl-private-fixtures" / "real-private-v1.json"
    path = Path(configured).expanduser()
    if path.suffix == ".json":
        return path if path.name == "real-private-v1.json" else Path("/__not_permitted__")
    return path / "real-private-v1.json"


def tokens(value: str) -> list[str]:
    return re.findall(r"[a-z0-9]+", value.casefold())


def nontrivial_trigrams(value: str) -> set[tuple[str, str, str]]:
    values = tokens(value)
    return {
        tuple(values[index:index + 3])
        for index in range(max(0, len(values) - 2))
        if sum(token not in TRIVIAL_TOKENS for token in values[index:index + 3]) >= 2
    }


def protected_literals(fixture: dict) -> set[str]:
    expected = fixture.get("expected") or {}
    literals: set[str] = set()
    for field in ("protectedSpans", "preservationConstraints"):
        for span in expected.get(field, []):
            literal = span.get("expectedLiteral", span.get("source"))
            if isinstance(literal, str) and literal:
                literals.add(literal.casefold())
    return literals


class SanitizedRealFixtureTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        cls.corpus = json.loads(SANITIZED_PATH.read_text(encoding="utf-8"))

    def test_corpus_has_frozen_shape_and_canonical_v3_gold(self) -> None:
        fixtures = self.corpus["fixtures"]
        mode_counts: dict[str, int] = {}
        fixture_failures: list[str] = []
        for fixture in fixtures:
            mode = fixture["request"]["mode"]
            mode_counts[mode] = mode_counts.get(mode, 0) + 1
            expected = fixture["expected"]
            if fixture["approval"]["status"] != "approved":
                fixture_failures.append(fixture["fixtureID"])
            if any(
                operation.get("canonicalizerVersion") != "4.1.0"
                for operation in expected["operations"]
            ):
                fixture_failures.append(fixture["fixtureID"])
        self.assertEqual(len(fixtures), 13, "fixtureCount=" + str(len(fixtures)))
        self.assertEqual(
            mode_counts,
            {"prompt": 5, "general": 6, "creativeProse": 2},
            "modeCounts=" + json.dumps(mode_counts, sort_keys=True),
        )
        self.assertEqual(
            fixture_failures,
            [],
            "canonicalGoldFailureIDs=" + ",".join(sorted(set(fixture_failures))),
        )

    def test_corpus_validates_against_schema_and_cli(self) -> None:
        schema = json.loads(SCHEMA_PATH.read_text(encoding="utf-8"))
        schema_errors = list(Draft202012Validator(schema).iter_errors(self.corpus))
        self.assertEqual(len(schema_errors), 0, "schemaErrorCount=" + str(len(schema_errors)))

        result = subprocess.run(
            [sys.executable, str(ROOT / "Scripts" / "semantic_fixtures.py"), "validate", str(SANITIZED_PATH)],
            cwd=ROOT,
            text=True,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            check=False,
        )
        self.assertEqual(result.returncode, 0, "cliValidationExit=" + str(result.returncode))

    def test_reconciled_operation_contracts_are_atomic_and_supported(self) -> None:
        fixtures = {
            fixture["fixtureID"]: fixture for fixture in self.corpus["fixtures"]
        }

        fixture_002 = fixtures["sanitized-real-v1-002"]
        required_derived_002 = [
            operation for operation in fixture_002["expected"]["operations"]
            if operation["operationKind"] == "safeCapitalization"
            and operation["disposition"] == "required"
        ]
        self.assertEqual(len(required_derived_002), 3)
        self.assertTrue(all(
            operation["activation"] == "withParent"
            and operation["parentOperationID"] is not None
            for operation in required_derived_002
        ))

        for fixture_id in ("sanitized-real-v1-003", "sanitized-real-v1-008"):
            sources = {
                operation["source"]
                for operation in fixtures[fixture_id]["expected"]["operations"]
            }
            self.assertNotIn("Well, ", sources)
            self.assertFalse(any(source.startswith("Actually,") for source in sources))

        fixture_007 = fixtures["sanitized-real-v1-007"]
        self.assertTrue(all(
            operation["source"] != "Actually, "
            for operation in fixture_007["expected"]["operations"]
        ))
        self.assertIn(
            "Actually, the smallest map",
            fixture_007["expected"]["stages"]["formattedFinal"],
        )
        self.assertEqual(
            [
                operation["operationKind"]
                for operation in fixture_007["expected"]["operations"]
                if operation["range"] == {"location": 0, "length": 42}
            ],
            ["explicitCorrection"],
        )

        fixture_012 = fixtures["sanitized-real-v1-012"]
        self.assertEqual(
            [
                operation["operationKind"]
                for operation in fixture_012["expected"]["operations"]
                if operation["range"] == {"location": 4, "length": 45}
            ],
            ["explicitCorrection"],
        )

        fixture_013 = fixtures["sanitized-real-v1-013"]
        operations_013 = fixture_013["expected"]["operations"]
        gap_repairs = [
            operation for operation in operations_013
            if operation["operationKind"] == "boundedNormalization"
            and operation["activation"] == "withParent"
        ]
        self.assertGreater(len(gap_repairs), 0)
        self.assertTrue(all(
            operation["parentOperationID"] is not None
            and operation["bundleID"] is not None
            for operation in gap_repairs
        ))
        self.assertTrue(all(
            not operation["source"].endswith(" ")
            for operation in operations_013
            if operation["operationKind"] == "safeCapitalization"
        ))
        correction_013 = next(
            operation for operation in operations_013
            if operation["operationKind"] == "explicitCorrection"
        )
        self.assertEqual(
            correction_013["source"],
            "I mean, compare DewClock against MossLedger—sorry, ",
        )
        self.assertIn(
            "Compare DewClock against PetalRouter—because",
            fixture_013["expected"]["stages"]["mandatoryBaseline"],
        )

    def test_private_raw_corpus_has_no_nontrivial_trigram_or_protected_literal_overlap(self) -> None:
        raw_path = private_raw_path()
        if not raw_path.is_file():
            self.skipTest("private raw corpus is not locally present")

        raw = json.loads(raw_path.read_text(encoding="utf-8"))
        raw_texts = [fixture["request"]["sourceText"] for fixture in raw["fixtures"]]
        raw_trigrams = set().union(*(nontrivial_trigrams(value) for value in raw_texts))
        raw_folded = "\n".join(raw_texts).casefold()
        raw_protected = set().union(*(protected_literals(fixture) for fixture in raw["fixtures"]))

        overlap_ids: set[str] = set()
        overlap_count = 0
        sanitized_texts = []
        for fixture in self.corpus["fixtures"]:
            fixture_id = fixture["fixtureID"]
            source = fixture["request"]["sourceText"]
            sanitized_texts.append(source.casefold())
            trigram_overlap = nontrivial_trigrams(source) & raw_trigrams
            literal_overlap = {
                literal for literal in protected_literals(fixture)
                if literal in raw_folded
            }
            overlap_count += len(trigram_overlap) + len(literal_overlap)
            if trigram_overlap or literal_overlap:
                overlap_ids.add(fixture_id)

        sanitized_folded = "\n".join(sanitized_texts)
        reverse_literal_overlap = {
            literal for literal in raw_protected if literal in sanitized_folded
        }
        overlap_count += len(reverse_literal_overlap)
        if reverse_literal_overlap:
            overlap_ids.add("raw-protected-literal")

        self.assertEqual(
            overlap_count,
            0,
            "privacyOverlapCount=" + str(overlap_count)
            + " fixtureIDs=" + ",".join(sorted(overlap_ids)),
        )


if __name__ == "__main__":
    unittest.main()
