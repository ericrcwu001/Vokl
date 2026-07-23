import XCTest
@testable import Vokl

final class SourceFirstEditingCoreTests: XCTestCase {
    private let analyzer = SourceFirstEditAnalyzer()
    private let english = Locale(identifier: "en-US")

    func testSnapshotReconstructsAtomsAndGapsExactly() {
        let text = "  naïve\r\n`foo()` — GPT2/µm  "
        let snapshot = TranscriptSnapshot(text)

        XCTAssertEqual(snapshot.reconstructedText, text)
        XCTAssertEqual(snapshot.gaps.count, snapshot.atoms.count + 1)
        XCTAssertEqual(snapshot.atoms.map(\.surface), ["naïve", "foo", "GPT2", "µm"])
        XCTAssertEqual(snapshot.id, TranscriptSnapshot(text).id)
        XCTAssertTrue(snapshot.id.hasPrefix("transcript-snapshot-sha256-v1:"))
        XCTAssertEqual(snapshot.id.split(separator: ":").last?.count, 64)
    }

    func testSnapshotIdentityBindsGlossaryProtectionPolicy() {
        let text = "Keep Alpha and continue."
        let plain = TranscriptSnapshot(text)
        let glossary = TranscriptSnapshot(text, glossaryTerms: ["Alpha"])
        let trimmedGlossary = TranscriptSnapshot(
            text,
            glossaryTerms: [" Alpha "]
        )
        let duplicateGlossary = TranscriptSnapshot(
            text,
            glossaryTerms: ["Alpha", "Alpha"]
        )
        let range = (text as NSString).range(of: "continue")
        let additional = TranscriptSnapshot(
            text,
            additionalProtectedSpans: [ProtectedTranscriptSpan(
                range: range,
                literal: "continue",
                kind: .identifier
            )]
        )
        let sameRangeDifferentKinds = [
            ProtectedTranscriptSpan(
                range: range,
                literal: "continue",
                kind: .identifier
            ),
            ProtectedTranscriptSpan(
                range: range,
                literal: "continue",
                kind: .code
            )
        ]

        XCTAssertNotEqual(plain.id, glossary.id)
        XCTAssertEqual(glossary.id, trimmedGlossary.id)
        XCTAssertNotEqual(glossary.id, duplicateGlossary.id)
        XCTAssertNotEqual(plain.id, additional.id)
        XCTAssertEqual(
            TranscriptSnapshot(
                text,
                additionalProtectedSpans: sameRangeDifferentKinds
            ).id,
            TranscriptSnapshot(
                text,
                additionalProtectedSpans: Array(sameRangeDifferentKinds.reversed())
            ).id
        )
        XCTAssertNotEqual(
            plain.id,
            TranscriptSnapshot(
                text,
                identityPipelineVersion: SemanticEditingPipelineVersion.v4
            ).id
        )
    }

    func testVersionedIdentityGoldenVectorsAndPresenceFraming() {
        let snapshot = TranscriptSnapshot("alpha beta")
        XCTAssertEqual(
            snapshot.id,
            "transcript-snapshot-sha256-v1:c86e36f270b4a0a9392380e9b9e8695d91026598c3ee233e78e04095b3f693fe"
        )
        let operation = SourceEditOperation(
            snapshotID: snapshot.id,
            snapshotSourceSHA256: snapshot.sourceSHA256,
            snapshotGlossarySHA256: snapshot.effectGlossarySHA256,
            kind: .optionalDiscourse,
            disposition: .optional,
            sourceRange: NSRange(location: 0, length: 5),
            expectedSource: "alpha",
            replacement: "",
            evidence: .sentenceInitialDiscourse(term: "alpha"),
            atomIndices: [0]
        )
        XCTAssertEqual(
            operation.canonicalEffectID,
            "source-edit-effect-sha256-v5:f5baa4bdd5a9a92f999343e279eb9322115e718902d744b1689f71c102a5ee08"
        )
        XCTAssertEqual(operation.id, "op-f5baa4bdd5a9a92f999343e2")
        XCTAssertFalse(operation.usesTransportAlias)
        let glossarySnapshot = TranscriptSnapshot(
            "alpha beta",
            glossaryTerms: ["alpha"]
        )
        let glossaryBoundOperation = SourceEditOperation(
            snapshotID: glossarySnapshot.id,
            snapshotSourceSHA256: glossarySnapshot.sourceSHA256,
            snapshotGlossarySHA256: glossarySnapshot.effectGlossarySHA256,
            kind: .optionalDiscourse,
            disposition: .optional,
            sourceRange: NSRange(location: 0, length: 5),
            expectedSource: "alpha",
            replacement: "",
            evidence: .sentenceInitialDiscourse(term: "alpha"),
            atomIndices: [0]
        )
        XCTAssertNotEqual(
            operation.canonicalEffectID,
            glossaryBoundOperation.canonicalEffectID
        )
        let explicitEmptyBundle = SourceEditOperation(
            snapshotID: snapshot.id,
            snapshotSourceSHA256: snapshot.sourceSHA256,
            snapshotGlossarySHA256: snapshot.effectGlossarySHA256,
            kind: .optionalDiscourse,
            disposition: .optional,
            sourceRange: NSRange(location: 0, length: 5),
            expectedSource: "alpha",
            replacement: "",
            evidence: .sentenceInitialDiscourse(term: "alpha"),
            atomIndices: [0],
            bundleID: ""
        )
        XCTAssertNotEqual(
            operation.canonicalEffectID,
            explicitEmptyBundle.canonicalEffectID
        )

        let aliased = SourceEditOperation(
            transportAliasID: "chunk-visible-id",
            snapshotID: snapshot.id,
            snapshotSourceSHA256: snapshot.sourceSHA256,
            snapshotGlossarySHA256: snapshot.effectGlossarySHA256,
            kind: .optionalDiscourse,
            disposition: .optional,
            sourceRange: NSRange(location: 0, length: 5),
            expectedSource: "alpha",
            replacement: "",
            evidence: .sentenceInitialDiscourse(term: "alpha"),
            atomIndices: [0]
        )
        let record = SemanticEditingOperationRecord(operation: aliased)
        XCTAssertEqual(aliased.id, "chunk-visible-id")
        XCTAssertTrue(aliased.usesTransportAlias)
        XCTAssertEqual(record.canonicalEffectID, operation.canonicalEffectID)
        XCTAssertEqual(record.usesTransportAlias, true)

        let bundledSnapshot = TranscriptSnapshot("Um, proceed.")
        let bundled = analyzer.analyze(
            bundledSnapshot,
            mode: .prompt,
            locale: english,
            removeFillerWords: true
        )
        XCTAssertEqual(
            bundled.mandatoryHesitations.first?.bundleID,
            "bundle-2ba7375e104188e0dfa68910"
        )
        XCTAssertEqual(
            bundled.derivedOperations.first?.bundleID,
            bundled.mandatoryHesitations.first?.bundleID
        )
    }

    func testSnapshotPreservesOverlappingAndAdditionalProtection() {
        let text = #"Return "GPT2" and FinePhrase exactly."#
        let finePhraseRange = (text as NSString).range(of: "FinePhrase")
        let snapshot = TranscriptSnapshot(
            text,
            glossaryTerms: ["FinePhrase"],
            additionalProtectedSpans: [ProtectedTranscriptSpan(
                range: finePhraseRange,
                literal: "FinePhrase",
                kind: .identifier
            )]
        )

        XCTAssertTrue(snapshot.protectedSpans.contains { $0.kind == .quotation })
        XCTAssertTrue(snapshot.protectedSpans.contains {
            $0.kind == .identifier && $0.literal == "GPT2"
        })
        XCTAssertEqual(
            snapshot.protectedSpans.filter {
                $0.kind == .identifier && $0.literal == "FinePhrase"
            }.count,
            1
        )
    }

    func testSnapshotProtectsSingleAndCompoundSpokenNumbers() {
        let snapshot = TranscriptSnapshot(
            "Ship thirty now and reserve two hundred later."
        )
        let protectedNumbers = snapshot.protectedSpans
            .filter { $0.kind == .number }
            .map(\.literal)

        XCTAssertTrue(protectedNumbers.contains("thirty"))
        XCTAssertTrue(protectedNumbers.contains("two hundred"))
    }

    func testMandatoryHesitationsAreProtectedAwareAndRecognizeElongation() throws {
        let text = #"Ummm, proceed. Return the exact word um. Use a 5 um gap. Keep `uh`. Say "erm". ER is an acronym."#
        let snapshot = TranscriptSnapshot(text)
        let operations = analyzer.mandatoryHesitations(
            in: snapshot,
            mode: .prompt,
            locale: english,
            enabled: true
        )

        XCTAssertEqual(operations.count, 1)
        XCTAssertEqual(operations[0].evidence, .elongatedHesitation(canonical: "um"))
        XCTAssertEqual(
            try SourceEditLedger(snapshot: snapshot).applying(operations),
            #"Proceed. Return the exact word um. Use a 5 um gap. Keep `uh`. Say "erm". ER is an acronym."#
        )
    }

    func testCreativeRemovesOnlyUnprotectedStandaloneHesitation() throws {
        let text = #"Um, she wrote, "Um, leave it there.""#
        let snapshot = TranscriptSnapshot(text)
        let operations = analyzer.mandatoryHesitations(
            in: snapshot,
            mode: .creativeProse,
            locale: english,
            enabled: true
        )

        XCTAssertEqual(operations.count, 1)
        XCTAssertEqual(
            try SourceEditLedger(snapshot: snapshot).applying(operations),
            #"She wrote, "Um, leave it there.""#
        )
    }

    func testUhHuhAffirmationIsNotTreatedAsAcousticHesitation() throws {
        let source = "Uh-huh, keep going. Uh, change course."
        let snapshot = TranscriptSnapshot(source)
        let candidates = analyzer.analyze(
            snapshot,
            mode: .general,
            locale: english,
            removeFillerWords: true
        )

        XCTAssertEqual(candidates.mandatoryHesitations.map(\.expectedSource), ["Uh"])
        XCTAssertEqual(
            try SourceEditLedger(snapshot: snapshot).applying(
                candidates.all.filter(\.isMandatory)
            ),
            "Uh-huh, keep going. Change course."
        )
    }

    func testHesitationCleanupIsLocalAndPreservesCRLFIndentationAndCodePunctuation() throws {
        let text = "Um,\r\n    call foo()\r\nUm, continue."
        let snapshot = TranscriptSnapshot(text)
        let operations = analyzer.mandatoryHesitations(
            in: snapshot,
            mode: .general,
            locale: english,
            enabled: true
        )

        XCTAssertEqual(operations.count, 2)
        XCTAssertEqual(operations.map(\.replacement), ["\r\n    Call", "Continue"])
        XCTAssertEqual(
            try SourceEditLedger(snapshot: snapshot).applying(operations),
            "\r\n    Call foo()\r\nContinue."
        )
    }

    func testOptionalDiscourseEligibilityDefersMeaningToSelection() throws {
        let source = "Okay, proceed. So, run it. Yeah, ship it. Basically, retry. We need to like use it. I like Swift. It looks like a dashboard. Use a language like Swift. Click the like button. Use like 50 tokens. So that it works, wait."
        let candidates = analyzer.optionalDiscourseCandidates(
            in: TranscriptSnapshot(source),
            mode: .prompt,
            locale: english,
            enabled: true
        )

        XCTAssertEqual(
            candidates.map(\.expectedSource),
            ["Okay, proceed", "So, run", "Yeah, ship", "Basically, retry", "like "]
        )

        let validator = SourceFirstSemanticPlanValidator()
        let preparation = validator.prepare(
            text: source,
            mode: .prompt,
            locale: english,
            removeFillerWords: true,
            glossaryTerms: []
        )
        XCTAssertEqual(
            validator.apply(
                GeneratedSemanticPlan(),
                to: preparation,
                mode: .prompt,
                locale: english,
                removeFillerWords: true,
                glossaryTerms: [],
                tokenEvidence: []
            ).text,
            source
        )
    }

    func testOptionalDiscourseCatalogsAmbiguousMeaningsWithoutSelectingThem() {
        let cases: [(String, [String])] = [
            ("Like Swift, Rust is useful.", []),
            ("Like 50 users, we need capacity.", []),
            ("Like I said, preserve it.", []),
            ("Like, I need tracing.", ["Like"]),
            ("I, basically, need tracing.", ["basically"]),
            ("We, yeah, should ship.", ["yeah"]),
            ("We should basically preserve it.", ["basically"]),
            ("We need it with like careful handling.", ["like"]),
            ("We need this basically, before launch.", ["basically"]),
            ("We need like a careful plan.", ["like"]),
            ("Oh, we can proceed.", ["Oh"]),
            ("Oh, sorry, use the revised value.", []),
            ("We can proceed so. Next, verify it.", ["so"]),
            ("We can proceed yeah.", []),
            ("We yeah can proceed.", ["yeah"]),
            ("For example, like a compiler can emit it.", []),
            ("We can so safely proceed.", []),
            ("We do so that it works.", []),
            ("The ink stays visible so the sequence remains.", []),
            ("Use README.md, so preserve both constraints.", []),
            ("Okay, so we proceed.", ["Okay", "so"]),
        ]

        for (source, expected) in cases {
            let snapshot = TranscriptSnapshot(source)
            let candidates = analyzer.optionalDiscourseCandidates(
                in: snapshot,
                mode: .prompt,
                locale: english,
                enabled: true
            )
            let candidateTerms = candidates.compactMap { candidate in
                candidate.atomIndices.first.map { snapshot.atoms[$0].surface }
            }
            XCTAssertEqual(candidateTerms, expected, source)
        }
    }

    func testOptionalLikeEligibilityUsesOnlyBoundedStructuralVetoes() {
        struct EligibilityCase {
            let label: String
            let source: String
            let expectedLikeCount: Int
        }

        let cases: [EligibilityCase] = [
            EligibilityCase(
                label: "negator_candidate_nominal_comparison_preserved",
                source: "This is not like a prototype.",
                expectedLikeCount: 0
            ),
            EligibilityCase(
                label: "negator_candidate_comparison_with_internal_punctuation_preserved",
                source: "This is not like a red, fragile prototype.",
                expectedLikeCount: 0
            ),
            EligibilityCase(
                label: "separator_bounded_parenthetical_candidate_remains_eligible",
                source: "This is not, like, a prototype.",
                expectedLikeCount: 1
            ),
            EligibilityCase(
                label: "mid_clause_predicate_candidate_pronoun_complement_preserved",
                source: "We would like you to proceed.",
                expectedLikeCount: 0
            ),
            EligibilityCase(
                label: "mid_clause_predicate_candidate_pronoun_modal_clause_preserved",
                source: "It feels like it should proceed.",
                expectedLikeCount: 0
            ),
            EligibilityCase(
                label: "explicit_separator_discourse_candidate_remains_eligible",
                source: "It feels, like, we can proceed.",
                expectedLikeCount: 1
            ),
            EligibilityCase(
                label: "comma_candidate_bounded_placeholder_example_preserved",
                source: "Choose, like <slot>, a target.",
                expectedLikeCount: 0
            ),
            EligibilityCase(
                label: "comma_candidate_no_protected_complement_remains_eligible",
                source: "Choose, like perhaps, a target.",
                expectedLikeCount: 1
            ),
            EligibilityCase(
                label: "comma_candidate_pronoun_numeric_sequence_preserved",
                source: "Estimate, like it 20 GB, for capacity.",
                expectedLikeCount: 0
            ),
            EligibilityCase(
                label: "candidate_single_nonbridge_without_number_remains_eligible",
                source: "Estimate, like carefully, for capacity.",
                expectedLikeCount: 1
            ),
            EligibilityCase(
                label: "numeric_scan_stops_at_clause_boundary",
                source: "Estimate, like it; 20 GB follows.",
                expectedLikeCount: 1
            ),
            EligibilityCase(
                label: "parallel_example_series_with_protected_complements_preserved",
                source: "Choose like `alpha`, or like a fallback.",
                expectedLikeCount: 0
            ),
            EligibilityCase(
                label: "series_terminal_uncertainty_member_preserved",
                source: "Choose like `alpha`, or like maybe another.",
                expectedLikeCount: 0
            ),
            EligibilityCase(
                label: "independent_candidates_across_clause_boundaries_remain_eligible",
                source: "Choose like `alpha`; then like, we can reconsider.",
                expectedLikeCount: 1
            ),
            EligibilityCase(
                label: "preference_predecessor_candidate_unlisted_clause_head_eligible",
                source: "I like calibrate the sensor.",
                expectedLikeCount: 1
            ),
            EligibilityCase(
                label: "comparison_predecessor_candidate_unlisted_clause_head_eligible",
                source: "It feels like calibrate the sensor.",
                expectedLikeCount: 1
            ),
            EligibilityCase(
                label: "preference_predecessor_nominal_complement_preserved",
                source: "I like the sensor.",
                expectedLikeCount: 0
            ),
            EligibilityCase(
                label: "comparison_predecessor_nominal_complement_preserved",
                source: "It feels like a sensor.",
                expectedLikeCount: 0
            ),
            EligibilityCase(
                label: "parenthetical_candidate_near_but_comma_separated_from_example_anchor_eligible",
                source: "For example, we can, like, calibrate.",
                expectedLikeCount: 1
            ),
            EligibilityCase(
                label: "candidate_near_but_comma_separated_from_prior_example_anchor_eligible",
                source: "Use this example, and like we can proceed.",
                expectedLikeCount: 1
            ),
            EligibilityCase(
                label: "same_segment_example_anchor_preserved",
                source: "This example can like proceed.",
                expectedLikeCount: 0
            ),
            EligibilityCase(
                label: "comma_indefinite_example_complement_preserved",
                source: "Choose, like a prototype, carefully.",
                expectedLikeCount: 0
            ),
            EligibilityCase(
                label: "comma_demonstrative_discourse_candidate_eligible",
                source: "Choose, like this prototype, carefully.",
                expectedLikeCount: 1
            ),
            EligibilityCase(
                label: "comma_bare_appositive_complement_preserved",
                source: "Choose, like granite, carefully.",
                expectedLikeCount: 0
            ),
            EligibilityCase(
                label: "comma_literal_bridge_complement_preserved",
                source: "Choose, like use <slot>, carefully.",
                expectedLikeCount: 0
            ),
            EligibilityCase(
                label: "unpunctuated_nearby_literal_is_not_a_proven_complement",
                source: "We need to like use <slot> carefully.",
                expectedLikeCount: 1
            ),
            EligibilityCase(
                label: "finite_clause_breaks_parallel_series_propagation",
                source: "Choose like <slot>, and we can, like, reconsider.",
                expectedLikeCount: 1
            ),
            EligibilityCase(
                label: "identifier_led_continuing_clause_is_deferred",
                source: "It feels like API works here.",
                expectedLikeCount: 1
            ),
            EligibilityCase(
                label: "terminal_identifier_comparison_is_preserved",
                source: "It feels like API.",
                expectedLikeCount: 0
            ),
            EligibilityCase(
                label: "two_bridge_numeric_complement_preserved",
                source: "Estimate, like it is 20 GB, for capacity.",
                expectedLikeCount: 0
            ),
            EligibilityCase(
                label: "numeric_scan_stops_before_punctuation",
                source: "Estimate, like it is; 20 GB follows.",
                expectedLikeCount: 1
            ),
            EligibilityCase(
                label: "negated_reported_past_clause_is_deferred",
                source: "It does not feel like stopped work is enough.",
                expectedLikeCount: 1
            ),
            EligibilityCase(
                label: "negated_bare_comparison_is_preserved",
                source: "It does not feel like granite exactly.",
                expectedLikeCount: 0
            ),
            EligibilityCase(
                label: "demonstrative_auxiliary_complement_is_preserved",
                source: "It reads like that is correct.",
                expectedLikeCount: 0
            ),
            EligibilityCase(
                label: "comma_pronoun_finite_clause_is_deferred",
                source: "Choose, like it would work, carefully.",
                expectedLikeCount: 1
            ),
            EligibilityCase(
                label: "standalone_identifier_after_like_is_deferred",
                source: "Choose like API and continue.",
                expectedLikeCount: 1
            ),
        ]

        XCTAssertEqual(Set(cases.map(\.label)).count, cases.count)
        for testCase in cases {
            let snapshot = TranscriptSnapshot(testCase.source)
            let candidates = analyzer.optionalDiscourseCandidates(
                in: snapshot,
                mode: .prompt,
                locale: english,
                enabled: true
            )
            let likeCandidates = candidates.filter { operation in
                operation.atomIndices.contains { atomIndex in
                    snapshot.atoms[atomIndex].normalized == "like"
                }
            }
            XCTAssertEqual(
                likeCandidates.count,
                testCase.expectedLikeCount,
                testCase.label
            )
        }
    }

    func testRecoveredCandidateRemainsSourceAnchoredAndFailsClosed() throws {
        let labels = [
            "ambiguous_mechanically_safe_candidate_is_enumerated_but_unselected",
            "failed_optional_verification_preserves_source",
            "candidate_present_before_chunk_routing",
            "bundle_parent_recovery_enables_only_its_derived_repairs",
            "utf16_anchor_with_non_bmp_prefix_remains_exact",
        ]
        XCTAssertEqual(Set(labels).count, 5)

        let source = "🧭 We need to like calibrate the sensor."
        let validator = SourceFirstSemanticPlanValidator()
        let preparation = validator.prepare(
            text: source,
            mode: .prompt,
            locale: english,
            removeFillerWords: true,
            glossaryTerms: []
        )
        let candidate = try XCTUnwrap(preparation.optionalOperations.first {
            $0.atomIndices.contains { preparation.snapshot.atoms[$0].normalized == "like" }
        })

        XCTAssertEqual(
            candidate.sourceRange,
            (source as NSString).range(of: "like"),
            labels[4]
        )
        XCTAssertFalse(candidate.bundleID?.isEmpty ?? true, labels[3])
        let children = preparation.derivedOperations.filter {
            $0.parentOperationID == candidate.operationID
        }
        XCTAssertFalse(children.isEmpty, labels[3])
        XCTAssertTrue(children.allSatisfy {
            $0.activation == .withParent && $0.bundleID == candidate.bundleID
        }, labels[3])

        let unselected = validator.apply(
            GeneratedSemanticPlan(),
            to: preparation,
            mode: .prompt,
            locale: english,
            removeFillerWords: true,
            glossaryTerms: [],
            tokenEvidence: []
        )
        XCTAssertEqual(unselected.text, source, labels[0])

        let verifierRejected = validator.apply(
            GeneratedSemanticPlan(
                selectedOptionalOperationIDs: [],
                selectorOptionalOperationIDs: [candidate.id],
                verifierOptionalOperationIDs: []
            ),
            to: preparation,
            mode: .prompt,
            locale: english,
            removeFillerWords: true,
            glossaryTerms: [],
            tokenEvidence: []
        )
        XCTAssertEqual(verifierRejected.text, source, labels[1])
        XCTAssertTrue(
            preparation.candidates.optionalDiscourse.contains {
                $0.operationID == candidate.operationID
            },
            labels[2]
        )
    }

    func testAdjacentSelectedDiscourseCandidatesSuppressConflictingDerivedEdit() {
        let source = "Okay, so we proceed."
        let validator = SourceFirstSemanticPlanValidator()
        let preparation = validator.prepare(
            text: source,
            mode: .prompt,
            locale: english,
            removeFillerWords: true,
            glossaryTerms: []
        )
        XCTAssertEqual(preparation.optionalOperations.count, 2)
        let conditionalCapitalization = preparation.derivedOperations.first {
            $0.kind == .capitalization
                && $0.activation == .withParentAfterSelectedSentencePrefix
        }
        XCTAssertNotNil(conditionalCapitalization)

        let both = validator.apply(
            GeneratedSemanticPlan(
                selectedOptionalOperationIDs: preparation.optionalOperations.map(\.id),
                selectorOptionalOperationIDs: preparation.optionalOperations.map(\.id),
                verifierOptionalOperationIDs: preparation.optionalOperations.map(\.id)
            ),
            to: preparation,
            mode: .prompt,
            locale: english,
            removeFillerWords: true,
            glossaryTerms: [],
            tokenEvidence: []
        )
        XCTAssertEqual(both.text, "We proceed.")
        XCTAssertFalse(both.diagnostics.rejected.contains {
            $0.code == "ops.overlap"
        })

        let firstOnly = validator.apply(
            GeneratedSemanticPlan(
                selectedOptionalOperationIDs: [preparation.optionalOperations[0].id],
                selectorOptionalOperationIDs: [preparation.optionalOperations[0].id],
                verifierOptionalOperationIDs: [preparation.optionalOperations[0].id]
            ),
            to: preparation,
            mode: .prompt,
            locale: english,
            removeFillerWords: true,
            glossaryTerms: [],
            tokenEvidence: []
        )
        XCTAssertEqual(firstOnly.text, "So we proceed.")

        let secondOnly = validator.apply(
            GeneratedSemanticPlan(
                selectedOptionalOperationIDs: [preparation.optionalOperations[1].id],
                selectorOptionalOperationIDs: [preparation.optionalOperations[1].id],
                verifierOptionalOperationIDs: [preparation.optionalOperations[1].id]
            ),
            to: preparation,
            mode: .prompt,
            locale: english,
            removeFillerWords: true,
            glossaryTerms: [],
            tokenEvidence: []
        )
        XCTAssertEqual(secondOnly.text, "Okay, we proceed.")
    }

    func testAcknowledgementAndNegationParticlesAreNotHesitations() throws {
        let source = "Uh-huh, proceed. Uh huh, continue. Uh-uh, stop. Uh, retry."
        let snapshot = TranscriptSnapshot(source)
        let operations = analyzer.mandatoryHesitations(
            in: snapshot,
            mode: .general,
            locale: english,
            enabled: true
        )

        XCTAssertEqual(operations.count, 1)
        XCTAssertEqual(operations[0].expectedSource, "Uh, retry")
        XCTAssertEqual(
            try SourceEditLedger(snapshot: snapshot).applying(operations),
            "Uh-huh, proceed. Uh huh, continue. Uh-uh, stop. Retry."
        )
    }

    func testSentenceInitialActuallyIsPreserved() throws {
        let source = "Actually, the smallest map belongs here."
        let snapshot = TranscriptSnapshot(source)
        let candidates = analyzer.optionalDiscourseCandidates(
            in: snapshot,
            mode: .general,
            locale: english,
            enabled: true
        )

        XCTAssertTrue(candidates.isEmpty)
        XCTAssertTrue(analyzer.optionalDiscourseCandidates(
            in: snapshot,
            mode: .creativeProse,
            locale: english,
            enabled: true
        ).isEmpty)
    }

    func testExactRepetitionIsMandatoryOutsideCreative() throws {
        let source = "Use the the dataset. Keep \"go go\" exactly."
        let promptSnapshot = TranscriptSnapshot(source)
        let promptCandidates = analyzer.exactRepetitionCandidates(
            in: promptSnapshot,
            mode: .prompt
        )

        XCTAssertEqual(promptCandidates.count, 1)
        XCTAssertTrue(promptCandidates[0].isMandatory)
        XCTAssertEqual(promptCandidates[0].expectedSource, " the")
        XCTAssertEqual(
            try SourceEditLedger(snapshot: promptSnapshot).applying(promptCandidates),
            "Use the dataset. Keep \"go go\" exactly."
        )
        XCTAssertTrue(analyzer.exactRepetitionCandidates(
            in: promptSnapshot,
            mode: .creativeProse
        ).isEmpty)
    }

    func testExactRepetitionCollapsesEntireAdjacentRunInOneOperation() throws {
        for runLength in 2...8 {
            let source = Array(repeating: "echo", count: runLength)
                .joined(separator: " ") + ", continue."
            let snapshot = TranscriptSnapshot(source)
            let candidates = analyzer.exactRepetitionCandidates(
                in: snapshot,
                mode: .general
            )

            XCTAssertEqual(candidates.count, 1, "runLength=\(runLength)")
            let output = try SourceEditLedger(snapshot: snapshot)
                .applying(candidates)
            XCTAssertEqual(output, "echo, continue.")
            XCTAssertTrue(analyzer.exactRepetitionCandidates(
                in: TranscriptSnapshot(output),
                mode: .general
            ).isEmpty)

            let creative = analyzer.exactRepetitionCandidates(
                in: snapshot,
                mode: .creativeProse
            )
            XCTAssertTrue(creative.isEmpty)
            XCTAssertEqual(
                try SourceEditLedger(snapshot: snapshot).applying(creative),
                source
            )
        }
    }

    func testPunctuationDelimitedRepetitionIsPreservedAsPotentialIntentionalEcho() {
        for separator in [", ", "; ", ": ", " — ", " - "] {
            let source = "echo\(separator)echo, continue."
            XCTAssertTrue(analyzer.exactRepetitionCandidates(
                in: TranscriptSnapshot(source),
                mode: .general
            ).isEmpty, separator.debugDescription)
        }
    }

    func testProtectedHeadVetoesMandatoryRepetitionDeletion() {
        let source = "Return the exact word echo echo."
        XCTAssertTrue(analyzer.exactRepetitionCandidates(
            in: TranscriptSnapshot(source),
            mode: .prompt
        ).isEmpty)
    }

    func testScopeWordAfterPreserveDoesNotMasqueradeAsLiteralRequest() {
        let source = "We need to preserve every every constraint."
        let snapshot = TranscriptSnapshot(source)
        XCTAssertFalse(snapshot.isProtected(snapshot.atoms[4].range))
        XCTAssertEqual(analyzer.exactRepetitionCandidates(
            in: snapshot,
            mode: .prompt
        ).count, 1)
    }

    func testWhitespaceEmbeddedHesitationAfterIdentifierIsPreservedAsAmbiguous() {
        let ambiguous = TranscriptSnapshot("Deploy to API um gateway.")
        XCTAssertTrue(analyzer.mandatoryHesitations(
            in: ambiguous,
            mode: .prompt,
            locale: english,
            enabled: true
        ).isEmpty)

        let explicit = TranscriptSnapshot("Deploy to API, um, gateway.")
        XCTAssertEqual(analyzer.mandatoryHesitations(
            in: explicit,
            mode: .prompt,
            locale: english,
            enabled: true
        ).count, 1)

        for source in [
            "Deploy to API um and continue.",
            "Compare API um the gateway.",
        ] {
            XCTAssertEqual(analyzer.mandatoryHesitations(
                in: TranscriptSnapshot(source),
                mode: .prompt,
                locale: english,
                enabled: true
            ).count, 1, source)
        }
    }

    func testBoundedCorrectionRequiresStructureAndCreativeRequiresStrongCue() throws {
        let prompt = TranscriptSnapshot("Use 20 billion tokens, sorry, 200 billion tokens.")
        let promptCandidates = analyzer.explicitCorrectionCandidates(
            in: prompt,
            mode: .prompt,
            locale: english
        )
        XCTAssertEqual(promptCandidates.count, 1)
        XCTAssertTrue(promptCandidates[0].isMandatory)
        XCTAssertEqual(promptCandidates[0].expectedSource, "20 billion tokens, sorry, ")

        XCTAssertTrue(analyzer.explicitCorrectionCandidates(
            in: TranscriptSnapshot("The tests failed. Actually, the release is ready."),
            mode: .prompt,
            locale: english
        ).isEmpty)
        XCTAssertTrue(analyzer.explicitCorrectionCandidates(
            in: TranscriptSnapshot("Use painted cupboards rather than a real service."),
            mode: .prompt,
            locale: english
        ).isEmpty)
        XCTAssertTrue(analyzer.explicitCorrectionCandidates(
            in: TranscriptSnapshot(
                "Keep the tone calm because the trial is imaginary and no real institution is involved."
            ),
            mode: .prompt,
            locale: english
        ).isEmpty)
        XCTAssertTrue(analyzer.explicitCorrectionCandidates(
            in: TranscriptSnapshot("Basically, no sample left the building."),
            mode: .general,
            locale: english
        ).isEmpty)
        XCTAssertTrue(analyzer.explicitCorrectionCandidates(
            in: TranscriptSnapshot("Wait for the file before continuing."),
            mode: .prompt,
            locale: english
        ).isEmpty)
        XCTAssertTrue(analyzer.explicitCorrectionCandidates(
            in: TranscriptSnapshot("Red, sorry, blue."),
            mode: .creativeProse,
            locale: english
        ).isEmpty)
        XCTAssertEqual(analyzer.explicitCorrectionCandidates(
            in: TranscriptSnapshot("Use red, correction: blue."),
            mode: .creativeProse,
            locale: english
        ).count, 1)

        XCTAssertTrue(analyzer.explicitCorrectionCandidates(
            in: TranscriptSnapshot(
                "We should not delete every safeguard, actually we need to preserve every safeguard."
            ),
            mode: .prompt,
            locale: english
        ).isEmpty)

        XCTAssertEqual(analyzer.explicitCorrectionCandidates(
            in: TranscriptSnapshot(
                "Use 20 billion tokens—oh, sorry—200 billion tokens."
            ),
            mode: .prompt,
            locale: english
        ).count, 1)

        XCTAssertTrue(analyzer.explicitCorrectionCandidates(
            in: TranscriptSnapshot(
                "Use 20 billion tokens, oh, sorry, 200 billion tokens."
            ),
            mode: .prompt,
            locale: english
        ).isEmpty)

        XCTAssertEqual(analyzer.explicitCorrectionCandidates(
            in: TranscriptSnapshot("Use red, oh, correction: blue."),
            mode: .prompt,
            locale: english
        ).count, 1)
    }

    func testNestedSentenceInitialIMeanCorrectionFormsOneMandatoryBundle() throws {
        let source = "I mean, use five trays—sorry, use four trays—and label them."
        let snapshot = TranscriptSnapshot(source)
        let candidates = analyzer.analyze(
            snapshot,
            mode: .prompt,
            locale: english,
            removeFillerWords: true
        )

        XCTAssertEqual(candidates.explicitCorrections.count, 2)
        XCTAssertEqual(candidates.explicitCorrections[0].expectedSource, "I mean, use five trays—sorry, ")
        XCTAssertEqual(candidates.explicitCorrections[0].replacement, "")
        XCTAssertEqual(candidates.derivedOperations.count, 1)
        XCTAssertEqual(candidates.derivedOperations[0].expectedSource, "use")
        XCTAssertEqual(candidates.derivedOperations[0].replacement, "Use")
        XCTAssertEqual(
            try SourceEditLedger(snapshot: snapshot).applying(
                candidates.all.filter(\.isMandatory)
            ),
            "Use four trays, and label them."
        )
    }

    func testLiteralMarkerDoesNotSuppressHesitationInNextSentence() {
        let snapshot = TranscriptSnapshot(
            "Use exactly 47 ceramic tokens. Um, start with the west gallery."
        )
        let candidates = analyzer.analyze(
            snapshot,
            mode: .prompt,
            locale: english,
            removeFillerWords: true
        )
        XCTAssertEqual(candidates.mandatoryHesitations.count, 1)
        XCTAssertEqual(candidates.mandatoryHesitations[0].expectedSource, "Um")
        XCTAssertEqual(candidates.mandatoryHesitations[0].replacement, "")
        XCTAssertEqual(candidates.derivedOperations.count, 2)
        XCTAssertTrue(candidates.derivedOperations.contains {
            $0.kind == .boundedNormalization && $0.expectedSource == ", "
        })
        XCTAssertTrue(candidates.derivedOperations.contains {
            $0.kind == .capitalization && $0.expectedSource == "start"
        })
    }

    func testUnrelatedLiteralMarkerDoesNotSuppressLaterHesitation() throws {
        let source = "Use the term carefully and, um, continue."
        let snapshot = TranscriptSnapshot(source)
        let candidates = analyzer.analyze(
            snapshot,
            mode: .prompt,
            locale: english,
            removeFillerWords: true
        )

        XCTAssertEqual(candidates.mandatoryHesitations.map(\.expectedSource), ["um"])
        XCTAssertEqual(
            try SourceEditLedger(snapshot: snapshot).applying(
                candidates.all.filter(\.isMandatory)
            ),
            "Use the term carefully and, continue."
        )
    }

    func testProtectedAdjacentOperatorDoesNotSuppressSafeHesitationParent() throws {
        let source = "Um -> continue."
        let snapshot = TranscriptSnapshot(source)
        let candidates = analyzer.analyze(
            snapshot,
            mode: .prompt,
            locale: english,
            removeFillerWords: true
        )

        XCTAssertEqual(candidates.mandatoryHesitations.map(\.expectedSource), ["Um"])
        XCTAssertFalse(candidates.derivedOperations.contains {
            snapshot.isProtected($0.sourceRange)
        })
        XCTAssertEqual(
            try SourceEditLedger(snapshot: snapshot).applying(
                candidates.all.filter(\.isMandatory)
            ),
            " -> Continue."
        )
    }

    func testExplicitDiscardedRestartProducesOneNonoverlappingMandatoryEffect() throws {
        let source = "I wanted to use blue—scratch that. Use red."
        let snapshot = TranscriptSnapshot(source)
        let candidates = analyzer.analyze(
            snapshot,
            mode: .prompt,
            locale: english,
            removeFillerWords: true
        )
        let mandatory = candidates.all.filter(\.isMandatory)
        let validation = SourceEditLedger(snapshot: snapshot).validate(mandatory)

        XCTAssertEqual(candidates.mandatoryAbandonedStarts.count, 1)
        XCTAssertTrue(candidates.explicitCorrections.isEmpty)
        XCTAssertTrue(validation.rejected.isEmpty)
        XCTAssertEqual(
            try SourceEditLedger(snapshot: snapshot).applying(mandatory),
            "Use red."
        )
    }

    func testPlainFunctionCallIsProtectedSourceCode() {
        let source = "Call worker.rebalance(shardID) and foo()."
        let snapshot = TranscriptSnapshot(source)
        let protectedCode = snapshot.protectedSpans
            .filter { $0.kind == .code }
            .map(\.literal)

        XCTAssertTrue(protectedCode.contains("worker.rebalance(shardID)"))
        XCTAssertTrue(protectedCode.contains("foo()"))
    }

    func testLedgerRejectsBadOperationsIndividuallyAndKeepsSafeOnes() {
        let snapshot = TranscriptSnapshot(#"Um, keep "uh" and proceed."#)
        let safe = analyzer.mandatoryHesitations(
            in: snapshot,
            mode: .prompt,
            locale: english,
            enabled: true
        )[0]
        let protectedRange = (snapshot.text as NSString).range(of: "uh")
        let protected = SourceEditOperation(
            snapshotID: snapshot.id,
            kind: .mandatoryHesitation,
            sourceRange: protectedRange,
            expectedSource: "uh",
            replacement: "",
            evidence: .exactHesitation(canonical: "uh"),
            atomIndices: snapshot.atomIndices(intersecting: protectedRange)
        )
        let stale = SourceEditOperation(
            snapshotID: "stale",
            kind: .boundedNormalization,
            sourceRange: NSRange(location: 0, length: 2),
            expectedSource: "Um",
            replacement: "",
            evidence: .boundedNormalization(source: "Um", replacement: ""),
            atomIndices: [0]
        )

        let application = SourceEditLedger(snapshot: snapshot).applyValidated([
            safe, protected, stale, safe
        ])
        XCTAssertTrue(safe.id.hasPrefix("op-"))
        XCTAssertEqual(safe.id.count, 27)
        XCTAssertTrue(safe.canonicalEffectID.hasPrefix(
            "source-edit-effect-sha256-v5:"
        ))
        XCTAssertEqual(application.text, #"Keep "uh" and proceed."#)
        XCTAssertEqual(application.applied, [safe])
        XCTAssertEqual(application.rejected.count, 3)
        XCTAssertTrue(application.rejected.contains {
            if case .protectedIntersection = $0.reason { return true }
            return false
        })
        XCTAssertTrue(application.rejected.contains {
            if case .staleSnapshot = $0.reason { return true }
            return false
        })
        XCTAssertTrue(application.rejected.contains {
            if case .duplicateID = $0.reason { return true }
            return false
        })
    }

    func testLedgerDoesNotLetGlossaryEvidenceBypassProtectedIdentifier() {
        let source = "Keep KestreelIndex unchanged."
        let snapshot = TranscriptSnapshot(
            source,
            glossaryTerms: ["KestrelIndex"]
        )
        let range = (source as NSString).range(of: "KestreelIndex")
        XCTAssertTrue(snapshot.isProtected(range))
        let operation = SourceEditOperation(
            snapshotID: snapshot.id,
            snapshotSourceSHA256: snapshot.sourceSHA256,
            snapshotGlossarySHA256: snapshot.effectGlossarySHA256,
            kind: .glossaryCorrection,
            disposition: .optional,
            sourceRange: range,
            expectedSource: "KestreelIndex",
            replacement: "KestrelIndex",
            evidence: .glossary(term: "KestrelIndex"),
            atomIndices: snapshot.atomIndices(intersecting: range)
        )

        let application = SourceEditLedger(snapshot: snapshot)
            .applyValidated([operation])

        XCTAssertEqual(application.text, source)
        XCTAssertTrue(application.applied.isEmpty)
        XCTAssertEqual(application.rejected.count, 1)
        XCTAssertTrue(application.rejected.contains {
            if case .protectedIntersection = $0.reason { return true }
            return false
        })
    }

    func testCompletionIncludesEveryMandatoryCategory() {
        let checker = SourceEditCompletionChecker()
        XCTAssertFalse(checker.check(
            "Um, use the the value.",
            mode: .prompt,
            locale: english,
            removeFillerWords: true
        ).isComplete)
        XCTAssertTrue(checker.check(
            "Use the value.",
            mode: .prompt,
            locale: english,
            removeFillerWords: true
        ).isComplete)
        XCTAssertFalse(checker.check(
            "Use red, correction: blue.",
            mode: .prompt,
            locale: english,
            removeFillerWords: false
        ).isComplete)
    }

    func testFormattingValidatorAllowsSentenceFormattingButProtectsGapSyntax() throws {
        let source = TranscriptSnapshot("Um, call foo() at /tmp/input now.")
        let operations = analyzer.mandatoryHesitations(
            in: source,
            mode: .prompt,
            locale: english,
            enabled: true
        )
        let validator = SourceFormattingValidator()

        try validator.validate(
            candidate: "Call foo() at /tmp/input now!",
            source: source,
            applying: operations
        )
        XCTAssertThrowsError(try validator.validate(
            candidate: "Call foo at /tmp/input now!",
            source: source,
            applying: operations
        ))
        XCTAssertThrowsError(try validator.validate(
            candidate: "Call foo() at tmp/input now!",
            source: source,
            applying: operations
        ))
    }

    func testSharedFormatterKeepsIndependentGapsAcrossLexicalMismatch() {
        let result = SourceGapFormattingSanitizer().sanitize(
            proposed: "Ship beta now, and stop!",
            expected: "Ship alpha now and stop.",
            glossaryTerms: []
        )

        XCTAssertEqual(result.text, "Ship alpha now, and stop!")
        XCTAssertTrue(result.rejections.map(\.code).contains(
            "format.lexicalAtomMismatch"
        ))
    }

    func testSharedFormatterProtectsGlossaryGapAndKeepsIndependentFormatting() {
        let result = SourceGapFormattingSanitizer().sanitize(
            proposed: "Deploy Fine\nPhrase now, and stop!",
            expected: "Deploy Fine Phrase now and stop.",
            glossaryTerms: ["Fine Phrase"]
        )

        XCTAssertEqual(result.text, "Deploy Fine Phrase now, and stop!")
        XCTAssertTrue(result.rejections.map(\.code).contains(
            "format.protectedLiteralChanged"
        ))
        XCTAssertTrue(result.rejections.map(\.code).contains("format.unsafeGap"))
    }

    func testStrictFormatterUsesSharedMutablePunctuationPolicy() throws {
        let source = TranscriptSnapshot("Wait, then proceed.")

        try SourceFormattingValidator().validate(
            candidate: "Wait… then proceed!",
            source: source,
            applying: []
        )
    }

    func testPreparationSplitsCapitalizationIntoDependentBundle() throws {
        let validator = SourceFirstSemanticPlanValidator()
        let preparation = validator.prepare(
            text: "Um, proceed now.",
            mode: .prompt,
            locale: english,
            removeFillerWords: true,
            glossaryTerms: []
        )

        let deletion = try XCTUnwrap(preparation.candidates.mandatoryHesitations.first)
        let gapRepair = try XCTUnwrap(preparation.derivedOperations.first(where: {
            $0.kind == .boundedNormalization
        }))
        let capitalization = try XCTUnwrap(preparation.derivedOperations.first(where: {
            $0.kind == .capitalization
        }))
        XCTAssertEqual(deletion.expectedSource, "Um")
        XCTAssertEqual(deletion.replacement, "")
        XCTAssertEqual(gapRepair.expectedSource, ", ")
        XCTAssertEqual(gapRepair.replacement, "")
        XCTAssertEqual(gapRepair.parentOperationID, deletion.operationID)
        XCTAssertEqual(gapRepair.activation, .withParent)
        XCTAssertEqual(capitalization.kind, .capitalization)
        XCTAssertEqual(capitalization.parentOperationID, deletion.operationID)
        XCTAssertEqual(capitalization.activation, .withParent)
        XCTAssertEqual(preparation.baseline.text, "Proceed now.")

        let dependentOnly = SourceEditLedger(snapshot: preparation.snapshot)
            .applyValidated([gapRepair, capitalization])
        XCTAssertEqual(dependentOnly.text, preparation.snapshot.text)
        XCTAssertEqual(dependentOnly.rejected.count, 2)
        if case .inactiveDependent = dependentOnly.rejected[0].reason {
            // Expected.
        } else {
            XCTFail("dependent repair applied without its parent")
        }
    }

    func testAnalyzedCleanupPrimariesAreLexicalAndRepairsAreParentActivated() throws {
        let source = "Um, proceed. Use the the value. Okay, ship it."
        let validator = SourceFirstSemanticPlanValidator()
        let preparation = validator.prepare(
            text: source,
            mode: .prompt,
            locale: english,
            removeFillerWords: true,
            glossaryTerms: []
        )

        let hesitation = try XCTUnwrap(
            preparation.candidates.mandatoryHesitations.first
        )
        let repetition = try XCTUnwrap(
            preparation.candidates.exactRepetitions.first
        )
        let discourse = try XCTUnwrap(preparation.optionalOperations.first)
        for operation in [hesitation, repetition, discourse] {
            XCTAssertEqual(operation.atomIndices.count, 1)
            let atomIndex = try XCTUnwrap(operation.atomIndices.first)
            XCTAssertEqual(
                operation.sourceRange,
                preparation.snapshot.atoms[atomIndex].range
            )
            XCTAssertEqual(
                operation.expectedSource,
                preparation.snapshot.atoms[atomIndex].surface
            )
            XCTAssertEqual(operation.replacement, "")
            XCTAssertNotNil(operation.bundleID)
        }

        let parentIDs = Set([hesitation, repetition, discourse].map(\.operationID))
        let repairs = preparation.derivedOperations.filter {
            $0.parentOperationID.map(parentIDs.contains) == true
        }
        XCTAssertTrue(repairs.contains { $0.kind == .boundedNormalization })
        XCTAssertTrue(repairs.allSatisfy { $0.activation == .withParent })
        XCTAssertTrue(repairs.allSatisfy { child in
            [hesitation, repetition, discourse].contains { parent in
                child.parentOperationID == parent.operationID
                    && child.bundleID == parent.bundleID
            }
        })
        XCTAssertEqual(preparation.baseline.text, "Proceed. Use the value. Okay, ship it.")

        let selected = validator.apply(
            GeneratedSemanticPlan(
                selectedOptionalOperationIDs: [discourse.id],
                selectorOptionalOperationIDs: [discourse.id],
                verifierOptionalOperationIDs: [discourse.id]
            ),
            to: preparation,
            mode: .prompt,
            locale: english,
            removeFillerWords: true,
            glossaryTerms: [],
            tokenEvidence: []
        )
        XCTAssertEqual(selected.text, "Proceed. Use the value. Ship it.")
    }

    func testLexicalParentIdentityDoesNotDependOnDerivedGapPolicy() throws {
        let snapshot = TranscriptSnapshot("Okay, ship now.")
        let parentRange = try XCTUnwrap(snapshot.atoms.first?.range)
        let gap = try XCTUnwrap(snapshot.gaps.dropFirst().first)
        let bundleID = SourceEditBundleIdentity.lexicalParent(
            snapshotSourceSHA256: snapshot.sourceSHA256,
            snapshotGlossarySHA256: snapshot.effectGlossarySHA256,
            kind: .optionalDiscourse,
            disposition: .optional,
            sourceRange: parentRange,
            expectedSource: "Okay",
            replacement: ""
        )
        func parent() -> SourceEditOperation {
            SourceEditOperation(
                snapshotID: snapshot.id,
                snapshotSourceSHA256: snapshot.sourceSHA256,
                snapshotGlossarySHA256: snapshot.effectGlossarySHA256,
                kind: .optionalDiscourse,
                disposition: .optional,
                sourceRange: parentRange,
                expectedSource: "Okay",
                replacement: "",
                evidence: .sentenceInitialDiscourse(term: "Okay"),
                atomIndices: [0],
                bundleID: bundleID
            )
        }
        func child(
            replacement: String,
            parent: SourceEditOperation
        ) -> SourceEditOperation {
            SourceEditOperation(
                snapshotID: snapshot.id,
                snapshotSourceSHA256: snapshot.sourceSHA256,
                snapshotGlossarySHA256: snapshot.effectGlossarySHA256,
                kind: .boundedNormalization,
                disposition: .optional,
                sourceRange: gap.range,
                expectedSource: gap.text,
                replacement: replacement,
                evidence: .boundedNormalization(
                    source: gap.text,
                    replacement: replacement
                ),
                atomIndices: [],
                bundleID: bundleID,
                parentOperationID: parent.operationID,
                activation: .withParent
            )
        }

        let removePunctuationParent = parent()
        let preserveSpaceParent = parent()
        let removePunctuation = child(
            replacement: "",
            parent: removePunctuationParent
        )
        let preserveSpace = child(
            replacement: " ",
            parent: preserveSpaceParent
        )

        XCTAssertEqual(
            removePunctuationParent.canonicalEffectID,
            preserveSpaceParent.canonicalEffectID
        )
        XCTAssertNotEqual(
            removePunctuation.canonicalEffectID,
            preserveSpace.canonicalEffectID
        )
    }

    func testOptionalDeletionActivatesDerivedCapitalizationOnlyWhenSelected() throws {
        let validator = SourceFirstSemanticPlanValidator()
        let preparation = validator.prepare(
            text: "Okay, proceed now.",
            mode: .prompt,
            locale: english,
            removeFillerWords: true,
            glossaryTerms: []
        )
        let optional = try XCTUnwrap(preparation.optionalOperations.first)

        let preserved = validator.apply(
            GeneratedSemanticPlan(),
            to: preparation,
            mode: .prompt,
            locale: english,
            removeFillerWords: true,
            glossaryTerms: [],
            tokenEvidence: []
        )
        XCTAssertEqual(preserved.text, "Okay, proceed now.")

        let selected = validator.apply(
            GeneratedSemanticPlan(
                selectedOptionalOperationIDs: [optional.id],
                selectorOptionalOperationIDs: [optional.id],
                verifierOptionalOperationIDs: [optional.id]
            ),
            to: preparation,
            mode: .prompt,
            locale: english,
            removeFillerWords: true,
            glossaryTerms: [],
            tokenEvidence: []
        )
        XCTAssertEqual(selected.text, "Proceed now.")
        XCTAssertTrue(selected.appliedOperations.contains { $0.kind == .capitalization })
    }

    func testAbandonedStartIsOptionalAndDisabledForCreativeProse() {
        let source = "I was going to add metrics — I need to add tracing."
        let prompt = analyzer.abandonedStartCandidates(
            in: TranscriptSnapshot(source),
            mode: .prompt,
            locale: english,
            enabled: true
        )
        XCTAssertEqual(prompt.count, 1)
        XCTAssertEqual(prompt[0].kind, .abandonedStart)
        XCTAssertFalse(prompt[0].isMandatory)
        XCTAssertTrue(analyzer.abandonedStartCandidates(
            in: TranscriptSnapshot(source),
            mode: .creativeProse,
            locale: english,
            enabled: true
        ).isEmpty)
    }

    func testAbandonedStartOwnsLexicalClauseAndDerivesDashGap() throws {
        let source = "Keep this. I was going to add metrics — I need to add tracing."
        let validator = SourceFirstSemanticPlanValidator()
        let preparation = validator.prepare(
            text: source,
            mode: .prompt,
            locale: english,
            removeFillerWords: true,
            glossaryTerms: []
        )
        let abandoned = try XCTUnwrap(preparation.optionalOperations.first {
            $0.kind == .abandonedStart
        })
        let gapRepair = try XCTUnwrap(preparation.derivedOperations.first {
            $0.parentOperationID == abandoned.operationID
                && $0.kind == .boundedNormalization
        })

        XCTAssertEqual(abandoned.expectedSource, "I was going to add metrics")
        XCTAssertEqual(abandoned.sourceRange, (source as NSString).range(
            of: "I was going to add metrics"
        ))
        XCTAssertEqual(gapRepair.expectedSource, " — ")
        XCTAssertEqual(gapRepair.replacement, "")
        XCTAssertEqual(gapRepair.activation, .withParent)

        let preserved = validator.apply(
            GeneratedSemanticPlan(),
            to: preparation,
            mode: .prompt,
            locale: english,
            removeFillerWords: true,
            glossaryTerms: [],
            tokenEvidence: []
        )
        XCTAssertEqual(preserved.text, source)

        let selected = validator.apply(
            GeneratedSemanticPlan(
                selectedOptionalOperationIDs: [abandoned.id],
                selectorOptionalOperationIDs: [abandoned.id],
                verifierOptionalOperationIDs: [abandoned.id]
            ),
            to: preparation,
            mode: .prompt,
            locale: english,
            removeFillerWords: true,
            glossaryTerms: [],
            tokenEvidence: []
        )
        XCTAssertEqual(selected.text, "Keep this. I need to add tracing.")
    }

    func testExplicitDiscardedStartIsBoundedAndMandatoryInGeneralAndPrompt() throws {
        let cases: [(SemanticEditingMode, String, String, String)] = [
            (
                .general,
                "Let me describe the west room—leave that. The west room is blue. Keep this sentence.",
                "Let me describe the west room—leave that. ",
                "The west room is blue. Keep this sentence."
            ),
            (
                .prompt,
                "Um, let me frame the request—discard that. Write the scene. Keep this instruction.",
                "let me frame the request—discard that. ",
                "Um, Write the scene. Keep this instruction."
            ),
        ]

        for (mode, source, abandoned, expected) in cases {
            let snapshot = TranscriptSnapshot(source)
            let candidates = analyzer.abandonedStartCandidates(
                in: snapshot,
                mode: mode,
                locale: english,
                enabled: true
            )
            let candidate = try XCTUnwrap(candidates.first {
                $0.expectedSource == abandoned
            })
            XCTAssertEqual(candidate.kind, .explicitCorrection)
            XCTAssertTrue(candidate.isMandatory)
            XCTAssertEqual(candidate.sourceRange, (source as NSString).range(of: abandoned))
            XCTAssertEqual(
                try SourceEditLedger(snapshot: snapshot).applying([candidate]),
                expected
            )
        }
    }

    func testExplicitDiscardedStartRemainsMandatoryWhenFillerCleanupIsDisabled() {
        for mode in [SemanticEditingMode.general, .prompt] {
            let source = "Let me draft the note—scratch that. send the final note."
            let candidates = analyzer.abandonedStartCandidates(
                in: TranscriptSnapshot(source),
                mode: mode,
                locale: english,
                enabled: false
            )

            XCTAssertEqual(candidates.count, 1, "\(mode)")
            XCTAssertEqual(candidates[0].kind, .explicitCorrection)
            XCTAssertTrue(candidates[0].isMandatory)

            let preparation = SourceFirstSemanticPlanValidator().prepare(
                text: source,
                mode: mode,
                locale: english,
                removeFillerWords: false,
                glossaryTerms: []
            )
            XCTAssertEqual(preparation.baseline.text, "Send the final note.")
            let correction = preparation.mandatoryOperations.first {
                $0.kind == .explicitCorrection
            }
            let capitalization = preparation.mandatoryOperations.first {
                $0.kind == .capitalization
            }
            XCTAssertEqual(
                capitalization?.parentOperationID,
                correction?.operationID
            )
            XCTAssertEqual(capitalization?.activation, .withParent)
        }

        XCTAssertTrue(analyzer.abandonedStartCandidates(
            in: TranscriptSnapshot(
                "I was going to add metrics — I need to add tracing."
            ),
            mode: .prompt,
            locale: english,
            enabled: false
        ).isEmpty)
    }

    func testExplicitDiscardedStartRejectsUnsafeOrIncompleteForms() {
        let rejectedSources = [
            "She wrote—leave that. The editor kept reading.",
            #"She said, "Let me draft it—scratch that. Write the scene.""#,
            "Let me draft the note—discard that. Continue",
            "Let me " + String(repeating: "lengthen ", count: 12)
                + "the setup—discard that. Continue now.",
        ]
        for source in rejectedSources {
            XCTAssertTrue(analyzer.abandonedStartCandidates(
                in: TranscriptSnapshot(source),
                mode: .prompt,
                locale: english,
                enabled: true
            ).isEmpty, source)
        }

        let protectedSource = "Let me draft the note—discard that. Continue now."
        XCTAssertTrue(analyzer.abandonedStartCandidates(
            in: TranscriptSnapshot(
                protectedSource,
                glossaryTerms: ["discard that"]
            ),
            mode: .general,
            locale: english,
            enabled: true
        ).isEmpty)
        XCTAssertTrue(analyzer.abandonedStartCandidates(
            in: TranscriptSnapshot(protectedSource),
            mode: .creativeProse,
            locale: english,
            enabled: true
        ).isEmpty)
    }
}
