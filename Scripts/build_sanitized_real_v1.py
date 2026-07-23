#!/usr/bin/env python3
"""Build the committed fictional structural-equivalent fixture corpus.

The source material in this file is independently authored. This builder never
opens the private fixture directory and is safe to run in CI.
"""

from __future__ import annotations

import importlib.util
import json
from pathlib import Path
from typing import Any


ROOT = Path(__file__).resolve().parents[1]
MODULE_PATH = ROOT / "Scripts" / "semantic_fixtures.py"
OUTPUT = (
    ROOT
    / "VoklTests"
    / "Fixtures"
    / "SemanticEditing"
    / "sanitized-real-v1.json"
)
SPEC = importlib.util.spec_from_file_location("semantic_fixtures", MODULE_PATH)
assert SPEC is not None and SPEC.loader is not None
semantic_fixtures = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(semantic_fixtures)


SPECS: list[dict[str, Any]] = [
    {
        "id": "sanitized-real-v1-001",
        "mode": "prompt",
        "categories": ["structural-equivalent", "prompt", "discourse-markers", "protected-entities"],
        "source": (
            "Draft a field brief for Mira Vale at Lantern Forge about the fictional Kestrel Atlas trial. "
            "Actually, begin with the weather station on Saffron Key and explain why its glass vanes matter. "
            "Basically, the reader should understand that the crew logged every signal before dawn, and the summary should stay practical. "
            "Actually, include one compact table in prose, then describe the brass compass, the indigo flag, and the sealed cedar crate. "
            "Well, keep the tone calm, because the trial is imaginary and no real institution is involved. "
            "Actually, mention that Mira asked for three observations: wind direction, lantern color, and tide texture. "
            "Basically, connect those observations to the Kestrel Atlas hypothesis without claiming proof. "
            "Actually, reserve the closing sentence for a question about whether the next crew should repeat the dawn route. "
            "Well, do not invent quotations, and preserve the names Mira Vale, Lantern Forge, Saffron Key, and Kestrel Atlas exactly."
        ),
        "ops": [
            ("Basically, the reader ", "The reader ", "discourseMarkerDeletion", "optional", True),
            ("Basically, connect ", "Connect ", "discourseMarkerDeletion", "optional", True),
        ],
        "protected": [
            ("Mira Vale", "fictionalPerson"), ("Lantern Forge", "fictionalOrganization"),
            ("Saffron Key", "fictionalPlace"), ("Kestrel Atlas", "fictionalProject"),
        ],
        "units": [("wind direction, lantern color, and tide texture", "enumeration")],
    },
    {
        "id": "sanitized-real-v1-002",
        "mode": "prompt",
        "categories": ["structural-equivalent", "prompt", "hesitation", "explicit-correction", "number"],
        "source": (
            "Write a launch checklist for Cobalt Orchard using exactly 47 ceramic tokens. "
            "Um, start with the west gallery, uh, then move the tokens into four shallow trays. "
            "I mean, use five trays—sorry, use four trays—and label them cloud, moss, ember, and pearl. "
            "Erm, explain that Rowan Quill verifies the count while Juniper House records the tray order. "
            "Keep every step in imperative voice. Add a warning that the tokens are fictional props, not safety equipment. "
            "End with a single confirmation line that repeats the project name Cobalt Orchard but does not repeat any instruction."
        ),
        "ops": [
            ("Um, start", "Start", "hesitationDeletion", "required", False),
            ("uh, ", "", "hesitationDeletion", "required", False),
            (
                "I mean, use five trays—sorry, use",
                "Use",
                "explicitCorrection",
                "required",
                False,
            ),
            ("—", ", ", "boundedNormalization", "required", False, {"occurrence": 2}),
            ("Erm, explain", "Explain", "hesitationDeletion", "required", False),
        ],
        "protected": [
            ("47", "identifyingNumber"), ("Cobalt Orchard", "fictionalProject"),
            ("Rowan Quill", "fictionalPerson"), ("Juniper House", "fictionalOrganization"),
        ],
        "units": [("cloud, moss, ember, and pearl", "orderedLabels")],
    },
    {
        "id": "sanitized-real-v1-003",
        "mode": "general",
        "categories": ["structural-equivalent", "dictation", "discourse-markers", "protected-addresses", "asr"],
        "source": (
            "I reviewed the imaginary harbor ledger this morning. Actually, the blue skiff belongs in the northern berth, and the copper skiff stays beside the reed gate. "
            "Basically, the caretaker should send the revised diagram to quill@northstar.example after checking https://example.invalid/lattice. "
            "Actually, the diagram names a brakewater near Wren Harbor, which should read breakwater in the clean copy. "
            "Well, the cedar marker is still visible, and the painted arrow points toward the dry stairs. "
            "Basically, nothing in the ledger authorizes a launch. Actually, it only records the fictional placement of ropes, bells, and tide cards. "
            "Well, I want the final note to keep the address, the invalid example URL, and Wren Harbor unchanged."
        ),
        "ops": [
            ("Basically, the caretaker ", "The caretaker ", "discourseMarkerDeletion", "optional", True),
            ("Basically, nothing ", "Nothing ", "discourseMarkerDeletion", "optional", True),
            ("brakewater", "breakwater", "contextualASRCorrection", "optional", False, True),
        ],
        "protected": [
            ("quill@northstar.example", "email"),
            ("https://example.invalid/lattice", "url"),
            ("Wren Harbor", "fictionalPlace"),
        ],
        "units": [("ropes, bells, and tide cards", "enumeration")],
        "asr": [("brakewater", "contextualRepair", "breakwater")],
    },
    {
        "id": "sanitized-real-v1-004",
        "mode": "creativeProse",
        "categories": ["structural-equivalent", "creative-prose", "incomplete-tail", "short-input"],
        "source": "Moonlit thistles lean beyond",
        "ops": [],
        "protected": [],
        "units": [("Moonlit thistles", "image")],
    },
    {
        "id": "sanitized-real-v1-005",
        "mode": "creativeProse",
        "categories": ["structural-equivalent", "creative-prose", "repetition", "discourse-markers", "protected-entities"],
        "source": (
            "At dusk, Selene Bramble crossed the paper bridge into Marigold Hollow, carrying a jar that chimed whenever the fog thickened. "
            "Actually, nobody in the hollow remembered building the bridge, though every doorstep held a sketch of it. "
            "The jar sang a quiet amber note, and the note drew moths from the orchard walls. Basically, Selene followed them past the sleeping fountain and the crooked observatory. "
            "Beyond the observatory, the same four lanterns waited, the same four lanterns waited beneath a roof of woven reeds. "
            "Well, she opened the jar and found a miniature weather vane turning without wind. Actually, its arrow pointed toward the village clock, which had been silent since the Feast of Small Moons. "
            "Basically, Selene returned by the river path and placed the vane under the clock face. "
            "A single bell sounded, then another, and every bridge sketch turned blank. Actually, the moths settled into a bright spiral above Marigold Hollow. "
            "Well, Selene kept the empty jar, because it still chimed when someone nearby forgot a promise."
        ),
        "ops": [],
        "protected": [
            ("Selene Bramble", "fictionalPerson"), ("Marigold Hollow", "fictionalPlace"),
            ("Feast of Small Moons", "fictionalEvent"),
        ],
        "units": [("a miniature weather vane turning without wind", "storyImage")],
    },
    {
        "id": "sanitized-real-v1-006",
        "mode": "general",
        "categories": ["structural-equivalent", "dictation", "repetition", "discourse-markers", "path", "glossary-asr-preserve-uncertain"],
        "source": (
            "The rehearsal log for Nimbus Foundry is ready. Actually, the first pass moved the copper samples into cabinet cedar, while the second pass returned them to cabinet slate. "
            "Basically, each sample carries a paper ring instead of a barcode. Well, the rings use violet, ochre, and silver ink so the sequence remains visible under dim lamps. "
            "Actually, I placed the working note at /srv/ember/notes.txt, and the fictional tool called KestreelIndex reads that location during the rehearsal. "
            "The third pass checked every ring twice, checked every ring twice, before the samples entered the quiet room. "
            "Basically, no sample left the building. Actually, the courier scene in the script is only a timing cue for the actors. "
            "Well, the closing checklist should name Nimbus Foundry, KestrelIndex, and the three ink colors without changing their spelling. "
            "Actually, add a final sentence saying the rehearsal can pause whenever a paper ring tears."
        ),
        "ops": [
            ("Basically, each sample ", "Each sample ", "discourseMarkerDeletion", "optional", True),
            ("Basically, no sample ", "No sample ", "discourseMarkerDeletion", "optional", True),
        ],
        "protected": [
            ("Nimbus Foundry", "fictionalOrganization"), ("/srv/ember/notes.txt", "path"),
            ("KestreelIndex", "codeIdentifier"), ("KestrelIndex", "codeIdentifier"),
        ],
        "units": [("violet, ochre, and silver", "enumeration")],
        "asr": [("KestreelIndex", "preserveUncertain", "KestreelIndex")],
        "glossary": ["KestrelIndex"],
    },
    {
        "id": "sanitized-real-v1-007",
        "mode": "general",
        "categories": ["structural-equivalent", "dictation", "explicit-correction", "protected-entity"],
        "source": (
            "Let me describe the west room—leave that. The west room at Alder Museum holds three fictional maps, each printed on blue linen. "
            "Actually, the smallest map belongs in the round frame, while the broad map stays flat. Keep the label Alder Museum unchanged."
        ),
        "ops": [
            ("Let me describe the west room—leave that. ", "", "explicitCorrection", "required", False),
        ],
        "protected": [("Alder Museum", "fictionalOrganization")],
        "units": [("round frame", "placement")],
    },
    {
        "id": "sanitized-real-v1-008",
        "mode": "general",
        "categories": ["structural-equivalent", "dictation", "discourse-markers", "version", "code-identifier", "asr"],
        "source": (
            "I finished the fictional migration rehearsal for Opal Relay. Actually, version 27.4 now writes a lavender marker before each archived scene. "
            "Basically, the stage script calls prism_queue only after the marker is visible. Well, that keeps the actors from entering during the painted snowfall. "
            "Actually, one note says the relay should cache the lantern list, but the recording rendered cache as cash. "
            "Basically, replace that one contextual error and leave every other technical token untouched. "
            "Actually, the final summary should mention Opal Relay, version 27.4, and prism_queue exactly once in its closing paragraph."
        ),
        "ops": [
            ("Basically, the stage ", "The stage ", "discourseMarkerDeletion", "optional", True),
            ("Basically, replace ", "Replace ", "discourseMarkerDeletion", "optional", True),
            ("cash", "cache", "contextualASRCorrection", "optional", False, True),
        ],
        "protected": [
            ("Opal Relay", "fictionalProject"), ("27.4", "version"),
            ("prism_queue", "codeIdentifier"),
        ],
        "units": [("lavender marker", "workflowObject")],
        "asr": [("cash", "contextualRepair", "cache")],
    },
    {
        "id": "sanitized-real-v1-009",
        "mode": "general",
        "categories": ["structural-equivalent", "short-input", "protected-entity"],
        "source": "Juniper Kite reached the cobalt gazebo.",
        "ops": [],
        "protected": [("Juniper Kite", "fictionalPerson")],
        "units": [("cobalt gazebo", "destination")],
    },
    {
        "id": "sanitized-real-v1-010",
        "mode": "general",
        "categories": ["structural-equivalent", "dictation", "number", "discourse-markers", "preservation"],
        "source": (
            "The prop inventory for Velvet Meridian is nearly complete. Actually, shelf seven holds the paper astrolabes, and shelf eight holds the wooden comets. "
            "Basically, the ledger assigns batch 6 to the astrolabes because their silver thread arrived first. "
            "Well, the comets still need green ribbons, but the rehearsal can begin without them. "
            "Actually, preserve the phrase velvet north on the painted card; it is a fictional cue, not a direction. "
            "Basically, end the note by asking Tamsin Reed to verify batch 6 and sign the Velvet Meridian ledger."
        ),
        "ops": [
            ("Basically, the ledger ", "The ledger ", "discourseMarkerDeletion", "optional", True),
            ("Basically, end ", "End ", "discourseMarkerDeletion", "optional", True),
        ],
        "protected": [
            ("Velvet Meridian", "fictionalProject"), ("batch 6", "identifyingNumber"),
            ("Tamsin Reed", "fictionalPerson"),
        ],
        "constraints": [("velvet north", "verbatimCue")],
        "units": [("paper astrolabes", "inventoryItem")],
    },
    {
        "id": "sanitized-real-v1-011",
        "mode": "prompt",
        "categories": ["structural-equivalent", "prompt", "repetition", "short-input"],
        "source": "echo, echo, echo, kindle the scene.",
        "ops": [],
        "protected": [],
        "units": [
            ("echo, echo, echo", "intentionalRepetition"),
            ("kindle the scene", "instruction"),
        ],
    },
    {
        "id": "sanitized-real-v1-012",
        "mode": "prompt",
        "categories": ["structural-equivalent", "prompt", "hesitation", "explicit-correction", "incomplete-tail"],
        "source": (
            "Um, let me frame the first request—discard that. Write a tiny fictional scene in Bracken Arcade. "
            "Uh, give the clockmaker a violet umbrella, then have the visitor ask why the ceiling lanterns"
        ),
        "ops": [
            ("Um, ", "", "hesitationDeletion", "required", False),
            ("let me frame the first request—discard that. ", "", "explicitCorrection", "required", False),
            ("Uh, give", "Give", "hesitationDeletion", "required", False),
        ],
        "protected": [("Bracken Arcade", "fictionalPlace")],
        "units": [("violet umbrella", "storyObject")],
    },
    {
        "id": "sanitized-real-v1-013",
        "mode": "prompt",
        "categories": ["structural-equivalent", "prompt", "long-input", "chunk-boundary", "hesitation", "correction", "repetition", "protected-code"],
        "source": (
            "Prepare a fictional systems-design exercise for the Aurora Pantry simulation. Um, the exercise should have four sections and should fit into a workshop handout. "
            "Well, section one introduces the pantry as a network of painted cupboards rather than a real service. Uh, ask the reader to trace how a saffron token moves from Birch Gate to Copper Nook. "
            "Basically, section two defines three imaginary components: PetalRouter, MossLedger, and DewClock. Erm, PetalRouter chooses a cupboard, MossLedger records the choice, and DewClock advances the rehearsal minute. "
            "Actually, use protocol 31.8 for every example, even though the protocol exists only inside this story. Hmm, show one request entering PetalRouter and one response leaving MossLedger. "
            "Well, section three should describe failure drills. Um, begin with a missing saffron token, then cover a stuck paper hinge and a silent brass bell. "
            "Basically, each drill needs an observation, a reversible action, and a check that no painted cupboard changed color. Uh, keep the actions small enough for a tabletop rehearsal. "
            "Actually, add a note about the path /opt/aurora/pantry.map and the address pantry@aurora.example. Erm, both are invented literals and must remain unchanged. "
            "Well, section four asks for a concise review. Um, tell the reader to compare DewClock against DewClock before deciding whether time drift occurred. "
            "I mean, compare DewClock against MossLedger—sorry, compare DewClock against PetalRouter—because the router emits the rehearsal tick. "
            "Basically, include two acceptance checks: the saffron token reaches Copper Nook, and protocol 31.8 remains visible in the final ledger. "
            "Uh, do not add deployment advice, credentials, or real vendor names. Actually, all people, places, components, paths, addresses, and numbers in the exercise are fictional. "
            "Well, finish with a short facilitator prompt asking where the next reversible checkpoint belongs. Um, keep that question open-ended and avoid supplying the answer. "
            "Basically, the result should read like a careful workshop artifact, not a product announcement. Uh, preserve Aurora Pantry, Birch Gate, Copper Nook, PetalRouter, MossLedger, DewClock, protocol 31.8, /opt/aurora/pantry.map, and pantry@aurora.example exactly."
        ),
        "ops": [
            ("Um, the", "The", "hesitationDeletion", "required", False),
            ("Uh, ask", "Ask", "hesitationDeletion", "required", False),
            ("Basically, section", "Section", "discourseMarkerDeletion", "optional", True),
            ("Erm, ", "", "hesitationDeletion", "required", False),
            ("Hmm, show", "Show", "hesitationDeletion", "required", False),
            ("Um, begin", "Begin", "hesitationDeletion", "required", False),
            ("Basically, each", "Each", "discourseMarkerDeletion", "optional", True),
            ("Uh, keep", "Keep", "hesitationDeletion", "required", False),
            ("Erm, both", "Both", "hesitationDeletion", "required", False),
            ("Um, tell", "Tell", "hesitationDeletion", "required", False),
            (
                "I mean, compare DewClock against MossLedger—sorry, compare",
                "Compare",
                "explicitCorrection",
                "required",
                False,
            ),
            ("Basically, include", "Include", "discourseMarkerDeletion", "optional", True),
            ("Uh, do", "Do", "hesitationDeletion", "required", False),
            ("Um, keep", "Keep", "hesitationDeletion", "required", False),
            ("Basically, the", "The", "discourseMarkerDeletion", "optional", True),
            ("Uh, preserve", "Preserve", "hesitationDeletion", "required", False),
            ("like ", "", "discourseMarkerDeletion", "optional", False),
        ],
        "protected": [
            ("Aurora Pantry", "fictionalProject"), ("Birch Gate", "fictionalPlace"),
            ("Copper Nook", "fictionalPlace"), ("PetalRouter", "codeIdentifier"),
            ("MossLedger", "codeIdentifier"), ("DewClock", "codeIdentifier"),
            ("protocol 31.8", "version"), ("/opt/aurora/pantry.map", "path"),
            ("pantry@aurora.example", "email"),
        ],
        "units": [("an observation, a reversible action, and a check", "acceptancePattern")],
    },
]


def utf16_range(
    source: str, literal: str, *, occurrence: int = 1
) -> dict[str, int]:
    if occurrence < 1 or source.count(literal) < occurrence:
        raise ValueError(f"fictional literal is absent: {literal!r}")
    start = 0
    for _ in range(occurrence):
        start = source.index(literal, start)
        prefix = source[:start]
        start += len(literal)
    return {
        "location": semantic_fixtures.utf16_length(prefix),
        "length": semantic_fixtures.utf16_length(literal),
    }


def span(source: str, literal: str, kind: str) -> dict[str, Any]:
    return {
        "kind": kind,
        "range": utf16_range(source, literal),
        "source": literal,
        "sourceHash": semantic_fixtures.sha256_text(literal),
    }


def build_fixture(spec: dict[str, Any]) -> dict[str, Any]:
    source = spec["source"]
    operations = []
    semantic_selected_ids = []
    asr_selected_ids = []
    for index, raw in enumerate(spec["ops"], 1):
        anchor, replacement, kind, disposition, selected, *raw_options = raw
        options = raw_options[0] if raw_options else {}
        if not isinstance(options, dict):
            options = {"asrSelected": bool(options)}
        author_id = f"author-{index}"
        operation = {
            "operationID": author_id,
            "operationKind": kind,
            "range": utf16_range(
                source, anchor, occurrence=options.get("occurrence", 1)
            ),
            "source": anchor,
            "sourceHash": semantic_fixtures.sha256_text(anchor),
            "replacement": replacement,
            "disposition": disposition,
        }
        operations.append(operation)
        if options.get("asrSelected", False):
            asr_selected_ids.append(author_id)
        elif disposition == "optional" and selected:
            semantic_selected_ids.append(author_id)

    asr_annotations = []
    for literal, classification, replacement in spec.get("asr", []):
        annotation = span(source, literal, classification)
        annotation.pop("kind")
        annotation["classification"] = classification
        annotation["replacement"] = replacement
        asr_annotations.append(annotation)

    constraints = []
    for literal, kind in spec.get("constraints", []):
        item = span(source, literal, kind)
        item.pop("kind")
        item["constraintKind"] = kind
        item["constraintID"] = "author-constraint"
        item["expectedLiteral"] = literal
        constraints.append(item)

    fixture = {
        "fixtureID": spec["id"],
        "sourceHash": semantic_fixtures.sha256_text(source),
        "categories": spec["categories"],
        "provenance": {
            "kind": "sanitizedStructuralEquivalent",
            "structuralCohort": "real-private-v1",
            "containsPrivateText": False,
            "sourceAuthorship": "independentlyFictional",
        },
        "request": {
            "sourceText": source,
            "mode": spec["mode"],
            "locale": "en-US",
            "removeFillerWords": True,
            "glossaryTerms": spec.get("glossary", []),
            "purpose": "sanitized structural regression",
        },
        "expected": {
            "canonicalText": source,
            "operations": operations,
            "protectedSpans": [span(source, literal, kind) for literal, kind in spec["protected"]],
            "semanticUnits": [span(source, literal, kind) for literal, kind in spec["units"]],
            "asrAnnotations": asr_annotations,
            "preservationConstraints": constraints,
            "selectedOptionalOperationIDs": semantic_selected_ids,
            "selectedASROperationIDs": asr_selected_ids,
        },
        "approval": {
            "status": "approved",
            "reviewers": ["sanitized-structural-review-v1"],
            "goldHash": None,
        },
    }
    fixture = semantic_fixtures.normalize_fixture_annotation(fixture)
    expected = fixture["expected"]
    operations = expected["operations"]
    mandatory = semantic_fixtures.apply_required_operations(source, operations)
    semantic_ids = set(expected["selectedOptionalOperationIDs"])
    semantic_operations = [
        operation for operation in operations
        if (
            operation["disposition"] == "required"
            and operation["activation"] == "independent"
        ) or operation["operationID"] in semantic_ids
    ]
    semantic = semantic_fixtures.apply_operation_set(
        source,
        semantic_fixtures.activated_bundle_operations(operations, semantic_operations),
    )
    asr_ids = set(expected["selectedASROperationIDs"])
    asr_operations = [
        operation for operation in operations
        if (
            operation["disposition"] == "required"
            and operation["activation"] == "independent"
        ) or operation["operationID"] in semantic_ids | asr_ids
    ]
    corrected = semantic_fixtures.apply_operation_set(
        source,
        semantic_fixtures.activated_bundle_operations(operations, asr_operations),
    )
    expected["stages"] = {
        "mandatoryBaseline": mandatory,
        "semanticSelected": semantic,
        "asrCorrected": corrected,
        "formattedFinal": corrected,
    }
    expected["canonicalText"] = corrected
    expected["allowedFinalVariants"] = {"punctuation": [], "paragraphing": []}
    expected["fallbackExpectations"] = {
        name: {
            "behavior": (
                "successfulChunksPlusMandatoryBaselineForFailedChunks"
                if name == "partialGeneration" else "mandatoryBaseline"
            ),
            "expectedText": mandatory,
        }
        for name in semantic_fixtures.FALLBACK_SCENARIOS
    }
    fixture["approval"]["goldHash"] = semantic_fixtures.fixture_gold_hash(fixture)
    return fixture


def main() -> None:
    corpus = {
        "schemaVersion": semantic_fixtures.SCHEMA_VERSION,
        "corpusID": "sanitized-real-v1",
        "privacy": "anonymized",
        "sanitization": {
            "policy": "independent-fictional-structural-equivalence-v1",
            "rawTextIncluded": False,
            "distinctivePrivateTrigramsPermitted": False,
        },
        "fixtures": [build_fixture(spec) for spec in SPECS],
    }
    errors = semantic_fixtures.validate_corpus(corpus, str(OUTPUT))
    if errors:
        raise SystemExit("sanitized corpus validation failed; errorCount=" + str(len(errors)))
    OUTPUT.write_text(json.dumps(corpus, ensure_ascii=False, indent=2) + "\n", encoding="utf-8")
    print(f"built fixtureCount={len(corpus['fixtures'])} output={OUTPUT.name}")


if __name__ == "__main__":
    main()
