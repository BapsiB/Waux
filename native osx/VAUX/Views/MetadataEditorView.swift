import SwiftUI

/// Edits the metadata of one or several tracks.
///
/// Every field is loaded as text. A field whose value differs between the selected tracks
/// is "mixed": it starts empty and shows "Multiple values". Only the fields the user edits
/// are saved, so values that were never touched (mixed or not) are left as they are on
/// each track. Emptying an optional field clears it.
struct MetadataEditorView: View {
    @ObservedObject var metadataManager: TrackMetadataManager
    @ObservedObject var collectionService: CollectionService
    private let trackIds: [Int]

    @Environment(\.dismiss) private var dismiss

    /// Current text of each field.
    @State private var values: [String: String] = [:]
    /// Text each field had when the editor opened.
    @State private var originalValues: [String: String] = [:]
    /// Fields whose value differs between the selected tracks.
    @State private var mixedKeys: Set<String> = []
    /// Fields the user has typed into.
    @State private var touchedKeys: Set<String> = []
    @State private var errorMessage: String? = nil
    @State private var isSaving = false

    private var tracks: [Track] {
        metadataManager.getTracks(ids: trackIds)
    }

    private var isMultipleTracks: Bool {
        trackIds.count > 1
    }

    init(metadataManager: TrackMetadataManager, collectionService: CollectionService, trackIds: [Int]) {
        self.metadataManager = metadataManager
        self.collectionService = collectionService
        self.trackIds = trackIds
    }

    // MARK: - Fields

    private enum Kind {
        case requiredText
        case text
        case optionalText
        case number(ClosedRange<Int>)
        case tags
    }

    private struct FieldSpec {
        let key: String
        let label: String
        let kind: Kind
        let read: (Track) -> String
    }

    private static let fields: [FieldSpec] = [
        FieldSpec(key: "title", label: "Title", kind: .requiredText) { $0.title },
        FieldSpec(key: "artist", label: "Artist", kind: .requiredText) { $0.artist },
        FieldSpec(key: "album", label: "Album", kind: .requiredText) { $0.album },
        FieldSpec(key: "albumArtist", label: "Album Artist", kind: .optionalText) { $0.albumArtist ?? "" },
        FieldSpec(key: "composer", label: "Composer", kind: .optionalText) { $0.composer ?? "" },
        FieldSpec(key: "genre", label: "Genre", kind: .optionalText) { $0.genre ?? "" },
        FieldSpec(key: "year", label: "Year", kind: .number(1...9999)) { $0.year.map(String.init) ?? "" },
        FieldSpec(key: "trackNumber", label: "Track Number", kind: .number(1...999)) { $0.trackNumber.map(String.init) ?? "" },
        FieldSpec(key: "discNumber", label: "Disc Number", kind: .number(1...99)) { $0.discNumber.map(String.init) ?? "" },
        FieldSpec(key: "bpm", label: "BPM", kind: .number(1...999)) { $0.bpm.map(String.init) ?? "" },
        FieldSpec(key: "comment", label: "Comment", kind: .text) { $0.comment },
        FieldSpec(key: "generalTags", label: "Tags", kind: .tags) { normalizedTags($0.generalTags).joined(separator: ", ") },
    ]

    private static func spec(_ key: String) -> FieldSpec {
        fields.first { $0.key == key }!
    }

    /// Trimmed, without empty or duplicate tags, sorted as the tag editor stores them.
    private static func normalizedTags(_ tags: [String]) -> [String] {
        let cleaned = tags.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
        return Array(Set(cleaned)).sorted { $0.lowercased() < $1.lowercased() }
    }

    /// The user changed this field: it will be written to every selected track.
    private func isEdited(_ key: String) -> Bool {
        guard touchedKeys.contains(key) else { return false }
        return mixedKeys.contains(key) || values[key] != originalValues[key]
    }

    private var editedKeys: [String] {
        Self.fields.map(\.key).filter(isEdited)
    }

    // MARK: - Body

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text(isMultipleTracks ? "Edit \(trackIds.count) Tracks" : "Edit Track Metadata")
                .font(.title3)
                .fontWeight(.semibold)

            if isMultipleTracks {
                Text("Only the fields you change are saved, to all \(trackIds.count) tracks. Leave a field as it is to keep each track's own value.")
                    .font(.caption)
                    .foregroundColor(.secondary)
            }

            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    GroupBox("Basic Information") {
                        VStack(alignment: .leading, spacing: 12) {
                            field("title", disabled: isMultipleTracks)
                            if isMultipleTracks {
                                note("The title can only be changed one track at a time (it renames the file).")
                            } else if !(tracks.first?.isUrl ?? false) {
                                note("Changing the title will rename the file on disk.")
                            }
                            field("artist")
                            field("album")
                            field("albumArtist")
                            field("composer")
                            field("genre")
                        }
                    }

                    GroupBox("Track Details") {
                        VStack(alignment: .leading, spacing: 12) {
                            field("year")
                            field("trackNumber")
                            field("discNumber")
                            field("bpm")
                        }
                    }

                    GroupBox("User Data") {
                        VStack(alignment: .leading, spacing: 12) {
                            field("comment")
                            field("generalTags")
                            if isMultipleTracks {
                                note("Changing tags here replaces the tags of every selected track. Use Edit Tags… to add or remove a single tag.")
                            }
                        }
                    }

                    if !isMultipleTracks {
                        GroupBox("File Information") {
                            VStack(alignment: .leading, spacing: 8) {
                                readOnlyField("Duration", value: formatDuration(tracks.first?.duration ?? 0))
                                readOnlyField("Path", value: tracks.first?.path ?? "")
                                readOnlyField("Date Added", value: formatDate(tracks.first?.dateAdded ?? Date()))
                                readOnlyField("Type", value: tracks.first?.sourceType.rawValue.capitalized ?? "")
                            }
                        }
                    }
                }
                .padding(.horizontal)
            }

            if let errorMessage = errorMessage {
                Text(errorMessage)
                    .foregroundColor(.red)
                    .font(.caption)
            }

            HStack {
                if isSaving {
                    HStack {
                        ProgressView()
                            .scaleEffect(0.8)
                        Text("Saving...")
                            .font(.caption)
                            .foregroundColor(.secondary)
                    }
                }
                Spacer()
                Button("Cancel") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                    .disabled(isSaving)
                Button("Save") { saveMetadata() }
                    .keyboardShortcut(.defaultAction)
                    .disabled(isSaving)
            }
        }
        .padding(16)
        .frame(width: 600, height: 700)
        .onAppear { loadCurrentMetadata() }
    }

    @ViewBuilder
    private func field(_ key: String, disabled: Bool = false) -> some View {
        let spec = Self.spec(key)
        let edited = isEdited(key)
        let mixed = mixedKeys.contains(key)
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                Text(spec.label)
                    .font(.headline)
                if case .requiredText = spec.kind {
                    Text("*")
                        .foregroundColor(.red)
                }
                if edited {
                    Text(isMultipleTracks ? "changed · applies to all" : "changed")
                        .font(.caption)
                        .foregroundColor(.accentColor)
                    Button {
                        values[key] = originalValues[key] ?? ""
                        touchedKeys.remove(key)
                    } label: {
                        Image(systemName: "arrow.uturn.backward")
                    }
                    .buttonStyle(.borderless)
                    .help("Revert to the original value")
                }
                Spacer()
            }

            TextField(mixed && !edited ? "Multiple values" : "", text: Binding(
                get: { values[key] ?? "" },
                set: { newValue in
                    guard newValue != values[key] else { return }
                    values[key] = newValue
                    touchedKeys.insert(key)
                }
            ))
            .textFieldStyle(RoundedBorderTextFieldStyle())
            .disabled(disabled || isSaving)
        }
    }

    private func note(_ text: String) -> some View {
        Text(text)
            .font(.caption)
            .foregroundColor(.secondary)
            .italic()
    }

    @ViewBuilder
    private func readOnlyField(_ label: String, value: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(label)
                .font(.headline)
                .foregroundColor(.secondary)
            Text(value)
                .font(.body)
                .foregroundColor(.secondary)
        }
    }

    // MARK: - Load and save

    private func loadCurrentMetadata() {
        let current = tracks
        guard !current.isEmpty else { return }
        var loaded: [String: String] = [:]
        var mixed: Set<String> = []
        for spec in Self.fields {
            let distinct = Set(current.map(spec.read))
            if distinct.count == 1, let value = distinct.first {
                loaded[spec.key] = value
            } else {
                loaded[spec.key] = ""
                mixed.insert(spec.key)
            }
        }
        values = loaded
        originalValues = loaded
        mixedKeys = mixed
        touchedKeys = []
    }

    /// The updates for the edited fields, or an error message for an invalid value.
    private func buildUpdates() -> Result<[String: Any], ValidationError> {
        var updates: [String: Any] = [:]
        for key in editedKeys {
            let spec = Self.spec(key)
            let raw = values[key] ?? ""
            let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            switch spec.kind {
            case .requiredText:
                guard !text.isEmpty else { return .failure(ValidationError("\(spec.label) can't be empty.")) }
                updates[key] = text
            case .text:
                updates[key] = raw
            case .optionalText:
                updates[key] = text.isEmpty ? NSNull() : text
            case .number(let range):
                if text.isEmpty {
                    updates[key] = NSNull()
                } else if let number = Int(text), range.contains(number) {
                    updates[key] = number
                } else {
                    return .failure(ValidationError("\(spec.label) must be a whole number from \(range.lowerBound) to \(range.upperBound)."))
                }
            case .tags:
                updates[key] = Self.normalizedTags(raw.components(separatedBy: ","))
            }
        }
        return .success(updates)
    }

    private struct ValidationError: Error {
        let message: String
        init(_ message: String) { self.message = message }
    }

    private func saveMetadata() {
        guard !isSaving else { return }
        let updates: [String: Any]
        switch buildUpdates() {
        case .success(let built): updates = built
        case .failure(let error):
            errorMessage = error.message
            return
        }
        guard !updates.isEmpty else {
            dismiss()
            return
        }
        errorMessage = nil
        isSaving = true
        Task { @MainActor in
            do {
                try await metadataManager.updateTracksMetadata(trackIds: trackIds, updates: updates)
                isSaving = false
                dismiss()
            } catch {
                isSaving = false
                errorMessage = "Failed to save metadata: \(error.localizedDescription)"
            }
        }
    }

    private func formatDuration(_ duration: Int) -> String {
        let totalSeconds = duration / 1000
        let minutes = totalSeconds / 60
        let seconds = totalSeconds % 60
        return String(format: "%d:%02d", minutes, seconds)
    }

    private func formatDate(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.dateStyle = .medium
        formatter.timeStyle = .short
        return formatter.string(from: date)
    }
}
