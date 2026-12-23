import XCTest
import ramnotesDomain

final class NoteRulesTests: XCTestCase {
    func testDecodingRejectsImplausibleRevisions() {
        for value in [RevisionLimit.maximum + 1, UInt64.max] {
            let data = Data("{\"rawValue\":\(value)}".utf8)
            XCTAssertThrowsError(try JSONDecoder().decode(EditRevision.self, from: data)) { assertDataCorrupted($0) }
            XCTAssertThrowsError(try JSONDecoder().decode(LocationRevision.self, from: data)) { assertDataCorrupted($0) }
        }
    }

    func testRevisionsAtTheMaximumKeepTheirEncoding() throws {
        for value in [0, RevisionLimit.maximum] {
            let data = Data("{\"rawValue\":\(value)}".utf8)
            let edit = try JSONDecoder().decode(EditRevision.self, from: data)
            let location = try JSONDecoder().decode(LocationRevision.self, from: data)
            XCTAssertEqual(edit.rawValue, value)
            XCTAssertEqual(location.rawValue, value)
            XCTAssertEqual(try JSONEncoder().encode(edit), data)
            XCTAssertEqual(try JSONEncoder().encode(location), data)
        }
    }

    private func assertDataCorrupted(_ error: Error, file: StaticString = #filePath, line: UInt = #line) {
        guard case DecodingError.dataCorrupted = error else {
            return XCTFail("Unexpected error: \(error)", file: file, line: line)
        }
    }

    func testAccessRenewalRequiresVerifiedFileIdentity() {
        XCTAssertTrue(NoteFileIdentityPolicy.permitsRenewal(tracked: "volume:file", selected: "volume:file"))
        XCTAssertFalse(NoteFileIdentityPolicy.permitsRenewal(tracked: "volume:file", selected: "other:file"))
        XCTAssertFalse(NoteFileIdentityPolicy.permitsRenewal(tracked: nil, selected: nil))
        XCTAssertFalse(NoteFileIdentityPolicy.permitsRenewal(tracked: "volume:file", selected: nil))
        XCTAssertFalse(NoteFileIdentityPolicy.permitsRenewal(tracked: .noFileID, selected: nil))
    }

    func testTrackingRemovalPermitsAnyLostNote() {
        XCTAssertTrue(NoteTrackingRemovalPolicy.permitsRemoval(availability: .missingOriginal, confirmedMissing: true))
        XCTAssertFalse(NoteTrackingRemovalPolicy.permitsRemoval(availability: .missingOriginal, confirmedMissing: false))
        XCTAssertFalse(NoteTrackingRemovalPolicy.permitsRemoval(availability: .available, confirmedMissing: true))
        XCTAssertTrue(NoteTrackingRemovalPolicy.permitsRemoval(availability: .unavailable(reason: "Permission denied"), confirmedMissing: false))
        XCTAssertTrue(NoteTrackingRemovalPolicy.permitsRemoval(availability: .unavailable(reason: "A location operation needs retry or review."), confirmedMissing: false))
    }

    func testGeneratedFilenamesUseThreeShortWordsInBothFormats() {
        var vocabulary = Set<String>()
        for fileExtension in NoteFileExtension.allCases {
            for index in 0..<1_295 {
                let generator = NoteFilenameGenerator(randomIndex: { range in
                    XCTAssertEqual(range, 0..<1_295)
                    return index
                })
                let name = generator.next(fileExtension: fileExtension)
                let words = name.dropFirst(3).dropLast(fileExtension.rawValue.count + 1).split(separator: "-")
                XCTAssertTrue(name.hasPrefix("rn-"))
                XCTAssertTrue(name.hasSuffix(fileExtension.suffix))
                XCTAssertEqual(words.count, 3)
                XCTAssertEqual(Set(words).count, 1)
                for word in words {
                    XCTAssertTrue((1...5).contains(word.count))
                    XCTAssertTrue(word.utf8.allSatisfy { (97...122).contains($0) })
                }
                vocabulary.insert(String(words[0]))
                XCTAssertNotNil(NoteFilename(name))
            }
        }
        XCTAssertEqual(vocabulary.count, 1_295)
        XCTAssertEqual(NoteFilenameGenerator(randomIndex: { $0.lowerBound }).next(fileExtension: .defaultForNewNotes), "rn-acid-acid-acid.md")
        XCTAssertEqual(NoteFileExtension.defaultForNewNotes, .markdown)
        XCTAssertEqual(NoteFilenameGenerator(randomIndex: { $0.upperBound - 1 }).next(fileExtension: .markdown), "rn-zoom-zoom-zoom.md")
        XCTAssertEqual(NoteFilenameGenerator(randomIndex: { $0.lowerBound }).next(fileExtension: .text), "rn-acid-acid-acid.txt")
    }

    func testOlderSaveDoesNotClearNewerEdit() {
        var state = NoteSaveState()
        let first = state.edited()
        _ = state.edited()
        state.completedSave(revision: first)
        XCTAssertTrue(state.hasUnsavedEdits)
        XCTAssertEqual(state.savedRevision, first)
    }

    func testValidatedNoteFilenamePreservesAcceptedNames() {
        for name in ["note.txt", "A.TXT", "readme.md", "README.MD", "draft.v2.TXT", " .txt.txt", "日本語.md", "a\\b.txt"] {
            XCTAssertEqual(NoteFilename(name)?.rawValue, name)
        }
        for name in ["", ".txt", ".TXT", ".md", "  .md", "note.markdown", "note.mdx", "note", "a/b.txt", "a:b.txt", "a\0.txt"] {
            XCTAssertNil(NoteFilename(name), name)
        }
        XCTAssertEqual(NoteFilename("draft.v2.TXT")?.fileExtension, .text)
        XCTAssertEqual(NoteFilename("README.MD")?.fileExtension, .markdown)
    }

    func testTypedNameRejectsSeparatorsInsideCharactersControlsAndLongNames() {
        for name in ["a/\u{301}b.md", "a:\u{301}b.md", "a\nb.md", "a\tb.md", "a\u{7f}b.md", "a\u{85}b.md", "._note.md",
                     String(repeating: "é", count: 126) + ".txt"] {
            XCTAssertNil(NoteFilename(name), name)
        }
        XCTAssertNotNil(NoteFilename(String(repeating: "é", count: 126) + ".md"))
        XCTAssertNotNil(NoteFilename(String(repeating: "e\u{301}", count: 126) + ".md"), "URLs return decomposed names")
        XCTAssertNotNil(NoteFilename("👩‍💻 e\u{301}.md"))
    }

    func testExistingNameAcceptsWhatDiscoveryFinds() {
        for name in ["a:b.md", "  .md", "a\nb.txt", String(repeating: "a", count: 300) + ".md"] {
            XCTAssertEqual(NoteFilename(existing: name)?.rawValue, name)
        }
        for name in [".md", "note", "a/b.md", "a/\u{301}b.md", "a\0.md"] { XCTAssertNil(NoteFilename(existing: name), name) }
        XCTAssertTrue(NoteFilename.permits("a:b.txt", renaming: "a:b.md"))
        XCTAssertFalse(NoteFilename.permits("a:b.md", renaming: "a.md"))
        let japanese = String(repeating: "本", count: 100)
        XCTAssertNotNil(NoteFilename(japanese + ".md"), "The limit counts characters, not bytes")
        XCTAssertTrue(NoteFilename.permits(japanese + ".txt", renaming: japanese + ".md"))
        XCTAssertFalse(NoteFilename.permits(String(repeating: "a", count: 300) + ".md", renaming: "a:b.md"))
        XCTAssertFalse(NoteFilename.permits("._a.md", renaming: "a:b.md"))
    }

    func testNumberedNamesKeepTheExtensionAndFitTheLimit() {
        var short = NumberedNoteFilenames(original: "Note.TXT")
        XCTAssertEqual([short.next(), short.next(), short.next()], ["Note.TXT", "Note (2).TXT", "Note (3).TXT"])
        var long = NumberedNoteFilenames(original: String(repeating: "👩‍💻", count: 50) + ".md")
        // One character has 5 UTF-16 units, so 49 of them fit.
        XCTAssertEqual([long.next(), long.next()],
            [String(repeating: "👩‍💻", count: 50) + ".md", String(repeating: "👩‍💻", count: 49) + " (2).md"])
    }

    func testLocationAdvancementRejectsStaleRequest() {
        let old = LocationRevision()
        var current = old
        current.advance()
        XCTAssertFalse(current.matches(old))
        XCTAssertTrue(current.matches(old.advanced()))
    }

    func testSavePolicyEqualOwnWriteAndExternalConflict() {
        func decide(equal: Bool = false, disk: String = "external", base: String? = "base",
                    own: String? = nil, bases: Set<String> = [], valid: Bool = true) -> NoteSavePolicy.Decision {
            NoteSavePolicy.decide(equalContent: equal, diskFingerprint: disk, baseFingerprint: base,
                lastWrittenFingerprint: own, ownBaseFingerprints: bases, validEncoding: valid)
        }
        XCTAssertEqual(decide(equal: true), .unchanged)
        XCTAssertEqual(decide(disk: "base"), .replace)
        XCTAssertEqual(decide(own: "external", bases: ["base"]), .replace)
        XCTAssertEqual(decide(own: "external"), .conflict)
        XCTAssertEqual(decide(bases: ["base"]), .conflict)
        XCTAssertEqual(decide(base: nil, own: "external", bases: ["base"]), .conflict)
        XCTAssertEqual(decide(equal: true, valid: false), .unsupportedEncoding)
        XCTAssertEqual(decide(valid: false), .conflict)
    }

    func testRetainedEditDisposalRequiresVerifiedCopyOfCurrentRevision() {
        let first = EditRevision(rawValue: 1), newer = EditRevision(rawValue: 2)
        XCTAssertFalse(RetainedEditPolicy(writing: false, pendingRevision: first, recoverableRevision: nil).canDispose)
        XCTAssertFalse(RetainedEditPolicy(writing: false, pendingRevision: newer, recoverableRevision: first).canDispose)
        XCTAssertTrue(RetainedEditPolicy(writing: false, pendingRevision: first, recoverableRevision: first).canDispose)
        XCTAssertFalse(RetainedEditPolicy(writing: true, pendingRevision: nil, recoverableRevision: first).canDispose)
        XCTAssertTrue(RetainedEditPolicy(writing: false, pendingRevision: nil, recoverableRevision: nil).canDispose)
        let requested = LocationRevision()
        var different = requested
        different.advance()
        let rows: [(label: String, current: LocationRevision?, known: Bool, retained: Bool, expected: Bool)] = [
            ("nil, unknown, not retained", nil, false, false, false),
            ("nil, unknown, retained", nil, false, true, false),
            ("nil, known, not retained", nil, true, false, false),
            ("nil, known, retained", nil, true, true, true),
            ("match, unknown, not retained", requested, false, false, true),
            ("match, unknown, retained", requested, false, true, true),
            ("match, known, not retained", requested, true, false, true),
            ("match, known, retained", requested, true, true, true),
            ("mismatch, unknown, not retained", different, false, false, false),
            ("mismatch, unknown, retained", different, false, true, false),
            ("mismatch, known, not retained", different, true, false, false),
            ("mismatch, known, retained", different, true, true, false),
        ]
        for row in rows {
            XCTAssertEqual(RetainedEditPolicy.acceptsLocation(current: row.current, requested: requested,
                hasKnownLocation: row.known, retained: row.retained), row.expected, row.label)
        }
    }

    func testCollectionRegistrationConflictRule() {
        let firstID = NoteID(UUID(uuidString: "11111111-2222-3333-4444-555555555555")!)
        let secondID = NoteID(UUID(uuidString: "aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee")!)
        let registration = CollectionRegistration(id: firstID, parentResource: "parent-a", path: "/notes/A.txt")

        XCTAssertFalse(registration.conflicts(with: registration), "An existing ID may retain its location.")
        XCTAssertFalse(registration.conflicts(with: .init(id: firstID, parentResource: "parent-a", path: "/notes/B.txt")))
        XCTAssertTrue(registration.conflicts(with: .init(id: secondID, parentResource: "parent-a", path: "/notes/A.txt")))
        XCTAssertFalse(registration.conflicts(with: .init(id: secondID, parentResource: "parent-b", path: "/notes/A.txt")))
        XCTAssertFalse(registration.conflicts(with: .init(id: secondID, parentResource: "parent-a", path: "/notes/B.txt")))
        XCTAssertFalse(registration.conflicts(with: .init(id: secondID, parentResource: nil, path: "/notes/A.txt")))
        let unknown = CollectionRegistration(id: firstID, parentResource: nil, path: "/notes/A.txt")
        XCTAssertTrue(unknown.conflicts(with: .init(id: secondID, parentResource: nil, path: "/notes/A.txt")))
    }

    func testResourceIDsAreSavedAsPlainStrings() throws {
        for text in ["vol:A:7", "path:/Users/sample/Notes", "file-resource-1", "unavailable:/gone", "", "no-file-id"] {
            let saved = try JSONEncoder().encode([text])
            let file = try JSONDecoder().decode([FileResourceID].self, from: saved)
            let folder = try JSONDecoder().decode([FolderResourceID].self, from: saved)
            let evidence = try JSONDecoder().decode([FileEvidence].self, from: saved)
            XCTAssertEqual(file, [FileResourceID(rawValue: text)])
            XCTAssertEqual(folder, [FolderResourceID(rawValue: text)])
            XCTAssertEqual(evidence, [text == "no-file-id" ? .noFileID : .known(FileResourceID(rawValue: text))])
            XCTAssertEqual(evidence[0].isEmpty, text.isEmpty)
            XCTAssertEqual(try JSONEncoder().encode(file), saved)
            XCTAssertEqual(try JSONEncoder().encode(folder), saved)
            XCTAssertEqual(try JSONEncoder().encode(evidence), saved)
        }
        XCTAssertEqual(FileResourceID(volumeUUID: "A", fileID: 7).rawValue, "vol:A:7")
        XCTAssertEqual(FolderResourceID(volumeUUID: "A", fileID: 2).rawValue, "vol:A:2")
        XCTAssertEqual(FolderResourceID.path("/a").rawValue, "path:/a")
        XCTAssertEqual(FolderResourceID.unavailable("/a").rawValue, "unavailable:/a")
        for notText in ["[7]", #"[{"rawValue":"vol:A:7"}]"#] {
            XCTAssertThrowsError(try JSONDecoder().decode([FileResourceID].self, from: Data(notText.utf8)))
            XCTAssertThrowsError(try JSONDecoder().decode([FolderResourceID].self, from: Data(notText.utf8)))
            XCTAssertThrowsError(try JSONDecoder().decode([FileEvidence].self, from: Data(notText.utf8)))
        }
    }

    func testOnlyAStableIDNamesItsVolume() {
        let volume = FolderResourceID(volumeUUID: "A", fileID: 2).volume
        XCTAssertEqual(volume, "vol:A:")
        XCTAssertEqual(FileEvidence("vol:A:7").volume, volume)
        XCTAssertTrue(FolderResourceID("vol:A:9").isOnVolume("vol:A:"))
        XCTAssertFalse(FolderResourceID("vol:AB:9").isOnVolume("vol:A:"))
        XCTAssertFalse(FolderResourceID("path:/a").isOnVolume("vol:A:"))
        for text in ["path:/a", "file-resource-1", ""] { XCTAssertNil(FolderResourceID(rawValue: text).volume, text) }
        XCTAssertNil(FileEvidence.noFileID.volume)
    }

    func testMissingResourceIDsMatchOnlyWhereThatIsIntended() {
        XCTAssertEqual(FileEvidence(nil), .noFileID)
        XCTAssertEqual(FileEvidence(FileResourceID(rawValue: "a")), .known("a"))
        for (recorded, current, matches, proves) in [
            (nil, nil, true, false), (nil, "a", false, false), ("a", nil, false, false), ("a", "a", true, true), ("a", "b", false, false),
            (.noFileID, nil, false, false), (.noFileID, "a", false, false)
        ] as [(FileEvidence?, FileResourceID?, Bool, Bool)] {
            let row = "\(String(describing: recorded)) and \(String(describing: current))"
            XCTAssertEqual(ResourceMatch.sameOrBothMissing(recorded, current: current), matches, row)
            XCTAssertEqual(ResourceMatch.provesSameFile(recorded, current: current), proves, row)
        }
        XCTAssertTrue(ResourceMatch.sameOrBothMissing(FileEvidence?.some(.noFileID), .noFileID))
        XCTAssertFalse(ResourceMatch.sameOrBothMissing(FileEvidence?.some(.noFileID), nil))
        XCTAssertTrue(ResourceMatch.sameOrBothMissing(FolderResourceID?.none, nil))
    }

    func testLocationOperationStagesAdvanceOnlyThroughAdjacentCheckpoints() {
        let stages: [LocationOperationStage] = [.prepared, .destinationVerified, .sourceRemoved, .catalogCommitted, .complete]
        for (index, stage) in stages.enumerated() {
            for (nextIndex, next) in stages.enumerated() {
                XCTAssertEqual(stage.canAdvance(to: next), nextIndex == index + 1,
                    "Unexpected transition from \(stage) to \(next)")
            }
        }
    }
    func testLocationOperationEvidenceAndTransitions() throws {
        let id = NoteID()
        func state(stage: LocationOperationStage = .prepared, resource: FileEvidence? = nil,
                   sourceID: NoteID? = nil, sourceResource: FileEvidence? = "source",
                   revision: FileRevision? = FileRevision(fingerprint: "f", modifiedAt: .distantPast),
                   destinationParent: FolderResourceID? = "destination", name: String? = "Moved.txt") -> LocationOperationState {
            LocationOperationState(noteID: id, sourceID: sourceID ?? id, sourceResource: sourceResource,
                expectedFileRevision: revision,
                destinationParentResource: destinationParent, destinationName: name, stage: stage, destinationResource: resource)
        }
        for incomplete in [state(sourceID: NoteID()), state(sourceResource: nil),
                           state(revision: nil), state(destinationParent: nil), state(name: nil),
                           state(name: "bad"), state(stage: .destinationVerified),
                           state(stage: .destinationVerified, resource: "")] {
            XCTAssertThrowsError(try incomplete.validateForExecution()) { XCTAssertEqual($0 as? LocationOperationState.Failure, .missingEvidence) }
        }
        var operation = state()
        XCTAssertThrowsError(try operation.advance(to: .sourceRemoved))
        XCTAssertThrowsError(try operation.verifyDestination(""))
        try operation.verifyDestination("resource")
        XCTAssertThrowsError(try operation.verifyDestination("other"))
        XCTAssertThrowsError(try operation.abandonPrepared())
        try operation.advance(to: .sourceRemoved)
        XCTAssertThrowsError(try operation.advance(to: .complete))
        try operation.advance(to: .catalogCommitted)
        try operation.advance(to: .complete)
        XCTAssertEqual(operation.destinationResource, "resource")
        var abandoned = state(revision: nil)
        try abandoned.abandonPrepared()
        XCTAssertEqual(abandoned.stage, .complete)
        var touched = state(resource: "resource")
        XCTAssertThrowsError(try touched.abandonPrepared())
        XCTAssertThrowsError(try touched.abandonCopy())
        var copied = state(stage: .destinationVerified, resource: "resource")
        try copied.abandonCopy()
        XCTAssertEqual(copied.stage, .complete)
        XCTAssertNil(copied.destinationResource, "An abandoned move is not proof of a finished one")
        var removed = state(stage: .sourceRemoved, resource: "resource")
        XCTAssertThrowsError(try removed.abandonCopy())

        for unfinished in LocationOperationStage.allCases where unfinished != .complete {
            XCTAssertNil(state(stage: unfinished, resource: "resource").completion, "\(unfinished)")
        }
        XCTAssertEqual(operation.completion, .moved(destinationResource: "resource"))
        XCTAssertEqual(state(stage: .complete, resource: "").completion, .moved(destinationResource: ""))
        XCTAssertEqual(state(stage: .complete).completion, .abandoned)
        XCTAssertEqual(abandoned.completion, .abandoned)
        XCTAssertEqual(copied.completion, .abandoned)
    }

    func testCatalogRetentionRulesForOperationsAndBatches() {
        let incomplete: [LocationOperationStage] = [.prepared, .destinationVerified, .sourceRemoved, .catalogCommitted]
        for stage in incomplete {
            XCTAssertFalse(CatalogRetention.canDropOperation(stage: stage, referencedByRetainedBatch: false), "\(stage)")
            XCTAssertFalse(CatalogRetention.canDropOperation(stage: stage, referencedByRetainedBatch: true), "\(stage)")
        }
        XCTAssertFalse(CatalogRetention.canDropOperation(stage: .complete, referencedByRetainedBatch: true))
        XCTAssertTrue(CatalogRetention.canDropOperation(stage: .complete, referencedByRetainedBatch: false))

        XCTAssertFalse(CatalogRetention.canDropBatch(settled: false, allEntriesMoved: false))
        XCTAssertFalse(CatalogRetention.canDropBatch(settled: false, allEntriesMoved: true))
        XCTAssertFalse(CatalogRetention.canDropBatch(settled: true, allEntriesMoved: false))
        XCTAssertTrue(CatalogRetention.canDropBatch(settled: true, allEntriesMoved: true))
    }

    func testRevisionsAreOrderedFromZero() {
        XCTAssertEqual(EditRevision.zero.rawValue, 0)
        XCTAssertLessThan(EditRevision.zero, EditRevision(rawValue: 1))
        XCTAssertEqual(NoteSaveState().currentRevision, .zero)

        let initial = LocationRevision()
        XCTAssertLessThan(initial, initial.advanced())
        XCTAssertGreaterThan(LocationRevision(rawValue: 10), LocationRevision(rawValue: 9))
        XCTAssertFalse(initial < initial)
    }

    func testSaveStateNeverStartsBehindItsSavedRevision() {
        var state = NoteSaveState(savedRevision: EditRevision(rawValue: 3), currentRevision: EditRevision(rawValue: 1))
        XCTAssertEqual(state.currentRevision, EditRevision(rawValue: 3))
        XCTAssertFalse(state.hasUnsavedEdits)
        XCTAssertEqual(state.edited(), EditRevision(rawValue: 4))
    }

    func testSaveStateBoundaryGuardsAndTrashedRemovalPolicy() {
        var state = NoteSaveState(savedRevision: EditRevision(rawValue: 2), currentRevision: EditRevision(rawValue: 4))
        // Future and already-saved revisions must not corrupt savedRevision.
        state.completedSave(revision: EditRevision(rawValue: 5))
        XCTAssertEqual(state.savedRevision, EditRevision(rawValue: 2))
        state.completedSave(revision: EditRevision(rawValue: 1))
        XCTAssertEqual(state.savedRevision, EditRevision(rawValue: 2))
        state.completedSave(revision: EditRevision(rawValue: 4))
        XCTAssertEqual(state.savedRevision, EditRevision(rawValue: 4))
        XCTAssertFalse(state.hasUnsavedEdits)

        XCTAssertTrue(NoteTrackingRemovalPolicy.permitsRemoval(availability: .trashed, confirmedMissing: false))
        XCTAssertTrue(NoteTrackingRemovalPolicy.permitsRemoval(availability: .trashed, confirmedMissing: true))
    }
}

/// Short literals for tests. App code has no such shortcut, so a saved text cannot pass for an ID by accident.
extension FileResourceID: @retroactive ExpressibleByStringLiteral {
    public init(stringLiteral value: String) { self.init(rawValue: value) }
}
extension FolderResourceID: @retroactive ExpressibleByStringLiteral {
    public init(stringLiteral value: String) { self.init(rawValue: value) }
}
extension FileEvidence: @retroactive ExpressibleByStringLiteral {
    public init(stringLiteral value: String) { self = .known(FileResourceID(rawValue: value)) }
}
