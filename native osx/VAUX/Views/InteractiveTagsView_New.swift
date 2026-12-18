import SwiftUI
import AppKit

/// Tags cell used in table rows.
///
/// By default it draws static chips and a static "+" (or "+ tag" placeholder): no scroll view,
/// no per-chip hover state and no native text field. Hovering the cell swaps in the interactive
/// chips (scrollable, with the delete button on hover). Clicking "+" creates the tag editor and
/// its native text field, which go away again once the field loses focus with nothing typed.
/// `metadataManager` is deliberately not observed: the table passes the current (optimistic) tags in.
struct InteractiveTagsView_New: View {
    let trackId: Int
    let tags: [String]
    let metadataManager: TrackMetadataManager
    @Binding var isTextFieldFocused: Bool

    @State private var isHovered = false
    @State private var isEditing = false

    var body: some View {
        HStack(spacing: 6) {
            if isHovered || isEditing {
                InteractiveTagChips(tags: tags) { tag in
                    metadataManager.removeTag(from: [trackId], tag: tag)
                }
            } else {
                StaticTagChips(tags: tags)
            }

            if isEditing {
                TagInputEditor(
                    trackId: trackId,
                    tags: tags,
                    metadataManager: metadataManager,
                    isTextFieldFocused: $isTextFieldFocused,
                    onFinish: { isEditing = false }
                )
            } else if tags.isEmpty {
                // Looks like the empty, unfocused text field (borderless, small font, placeholder).
                TagFieldPlaceholder()
                    .frame(width: TagInputEditor.fieldWidth, alignment: .leading)
                    .contentShape(Rectangle())
                    .onTapGesture { isEditing = true }
            } else {
                Text("+")
                    .font(.caption)
                    .foregroundColor(.secondary)
                    .frame(width: 20, height: 20, alignment: .center)
                    .contentShape(Rectangle())
                    .onTapGesture { isEditing = true }
            }
        }
        .onHover { hovering in
            if isHovered != hovering { isHovered = hovering }
        }
        .onChange(of: trackId) { _, _ in
            // The track list's rows are positional: this view now shows another track.
            isEditing = false
        }
    }
}

/// Static stand-in for the empty tag field: draws its "+ tag" placeholder like the borderless
/// `NSTextField` does (secondary ink, solid white in a selected row).
private struct TagFieldPlaceholder: View {
    @Environment(\.backgroundProminence) private var prominence

    var body: some View {
        Text("+ tag")
            .font(.system(size: NSFont.smallSystemFontSize))
            .foregroundStyle(prominence == .increased ? AnyShapeStyle(Color.white) : AnyShapeStyle(Color.secondary.opacity(0.9)))
            .lineLimit(1)
            .padding(.leading, 2)
    }
}

/// Plain chips with the same metrics as `TagView`, for rows that are not being interacted with.
private struct StaticTagChips: View {
    let tags: [String]

    var body: some View {
        if tags.count <= 3 {
            // Same footprint as the horizontal scroll view: takes the offered width, clips overflow.
            HStack(spacing: 4) {
                ForEach(tags, id: \.self) { tag in
                    StaticTagChip(tag: tag)
                }
            }
            .fixedSize(horizontal: true, vertical: false)
            .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
            .clipped()
            .layoutPriority(1)
        } else {
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 4) {
                    ForEach(Array(tags.prefix((tags.count + 1) / 2).enumerated()), id: \.offset) { _, tag in
                        StaticTagChip(tag: tag)
                    }
                    Spacer()
                }
                HStack(spacing: 4) {
                    ForEach(Array(tags.suffix(tags.count / 2).enumerated()), id: \.offset) { _, tag in
                        StaticTagChip(tag: tag)
                    }
                    Spacer()
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .layoutPriority(1)
        }
    }
}

private struct StaticTagChip: View {
    let tag: String

    var body: some View {
        Text(tag)
            .font(.caption)
            .padding(.vertical, 2)
            .padding(.horizontal, 6)
    }
}

/// The interactive chips: scrollable when there are up to three tags, delete button on hover.
private struct InteractiveTagChips: View {
    let tags: [String]
    let onDelete: (String) -> Void

    var body: some View {
        if tags.count <= 3 {
            // Single line layout for 3 or fewer tags
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 4) {
                    ForEach(tags, id: \.self) { tag in
                        TagView(tag: tag, onDelete: { onDelete(tag) })
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .layoutPriority(1) // Prefer giving width to tags
        } else {
            // Two-line layout for more than 3 tags
            VStack(alignment: .leading, spacing: 2) {
                // First line - first half of tags
                HStack(spacing: 4) {
                    ForEach(Array(tags.prefix((tags.count + 1) / 2).enumerated()), id: \.offset) { _, tag in
                        TagView(tag: tag, onDelete: { onDelete(tag) })
                    }
                    Spacer()
                }

                // Second line - remaining tags
                HStack(spacing: 4) {
                    ForEach(Array(tags.suffix(tags.count / 2).enumerated()), id: \.offset) { _, tag in
                        TagView(tag: tag, onDelete: { onDelete(tag) })
                    }
                    Spacer()
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .layoutPriority(1) // Prefer giving width to tags
        }
    }
}

/// The tag input (native text field with inline completion). Exists only while adding tags.
private struct TagInputEditor: View {
    static let fieldWidth: CGFloat = 80

    let trackId: Int
    let tags: [String]
    let metadataManager: TrackMetadataManager
    @Binding var isTextFieldFocused: Bool
    let onFinish: () -> Void

    @State private var input: String = ""
    @FocusState private var focused: Bool

    // Get global tags from the metadata manager's collection service
    private var globalTags: [String] {
        metadataManager.collectionServiceAccess.globalTags.map { $0.name }
    }

    // Get the best suggestion for inline completion
    private var suggestion: String? {
        let inputLower = input.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
        guard !inputLower.isEmpty else { return nil }

        // First priority: exact matches
        let exactMatches = globalTags.filter { $0.lowercased() == inputLower }
        if !exactMatches.isEmpty {
            return exactMatches.first
        }

        // Second priority: starts with input
        let startsWith = globalTags.filter { $0.lowercased().hasPrefix(inputLower) && $0.lowercased() != inputLower }
        if !startsWith.isEmpty {
            return startsWith.first
        }

        // Third priority: contains input
        let contains = globalTags.filter {
            $0.lowercased().contains(inputLower) &&
            !$0.lowercased().hasPrefix(inputLower) &&
            $0.lowercased() != inputLower
        }
        if !contains.isEmpty {
            return contains.first
        }

        return nil
    }

    // Get the completion part (what would be added)
    private var completionPart: String? {
        guard let suggestion = suggestion else { return nil }
        let inputLower = input.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
        if suggestion.lowercased().hasPrefix(inputLower) && suggestion.lowercased() != inputLower {
            return String(suggestion.dropFirst(inputLower.count))
        }
        return nil
    }

    var body: some View {
        ZStack(alignment: .leading) {
            CustomTagTextField(
                text: $input,
                placeholder: tags.isEmpty ? "+ tag" : "",
                alignment: .left,
                onTab: {
                    if let suggestion = suggestion {
                        input = suggestion
                    }
                },
                onSubmit: addCurrentInput
            )
            .frame(width: Self.fieldWidth)
            .focused($focused)
            .onChange(of: focused) { _, newValue in
                isTextFieldFocused = newValue
                if !newValue { finishIfIdle() }
            }

            // Overlay showing the completion suggestion
            if let completion = completionPart, !completion.isEmpty {
                HStack(spacing: 0) {
                    // Invisible spacer to align with the input text
                    Text(input)
                        .font(.caption)
                        .foregroundColor(.clear)
                        .allowsHitTesting(false)

                    // The completion part in grey
                    Text(completion)
                        .font(.caption)
                        .foregroundColor(.gray)
                        .allowsHitTesting(false)
                }
                .allowsHitTesting(false)
            }
        }
        .onAppear {
            // The field was just created: focus it once it is in the window.
            DispatchQueue.main.async { focused = true }
        }
        .onDisappear {
            if focused { isTextFieldFocused = false }
        }
    }

    /// Leaves editing once the field has lost focus with nothing typed (as the old view collapsed the field).
    private func finishIfIdle() {
        guard !focused, input.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        onFinish()
    }

    private func addCurrentInput() {
        let name = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return }

        if !tags.contains(where: { $0.caseInsensitiveCompare(name) == .orderedSame }) {
            // Add to global tags if it doesn't exist
            if !globalTags.contains(where: { $0.caseInsensitiveCompare(name) == .orderedSame }) {
                do {
                    try metadataManager.collectionServiceAccess.addGlobalTag(name)
                } catch {
                    print("[InteractiveTagsView_New] Error adding global tag: \(error)")
                }
            }

            // Add tag to the track
            metadataManager.addTag(to: [trackId], tag: name)
        }
        input = ""
        focused = true
    }
}

// Tag view with hover delete functionality
struct TagView: View {
    let tag: String
    let onDelete: () -> Void
    @State private var isHovered = false

    var body: some View {
        ZStack(alignment: .trailing) {
            // Tag background
            Text(tag)
                .font(.caption)
                .padding(.vertical, 2)
                .padding(.horizontal, 6)
                // .background(RoundedRectangle(cornerRadius: 8).fill(Color.gray.opacity(0.15)))

            // Delete button - appears on hover
            if isHovered {
                Image(systemName: "xmark.circle.fill")
                    .font(.system(size: 10))
                    .foregroundColor(.secondary)
                    .background(Circle().fill(Color.white))
                    .offset(x: 6, y: 0)
                    .onTapGesture {
                        onDelete()
                    }
                    .transition(.scale.combined(with: .opacity))
            }
        }
        .onHover { hovering in
            withAnimation(.easeInOut(duration: 0.2)) {
                isHovered = hovering
            }
        }
    }
}

// Custom NSTextField that can intercept Tab key
struct CustomTagTextField: NSViewRepresentable {
    @Binding var text: String
    let placeholder: String
    var alignment: NSTextAlignment = .left
    /// Make the field first responder as soon as it is in a window (it is created on demand).
    var focusOnAppear: Bool = false
    let onTab: () -> Void
    let onSubmit: () -> Void
    /// Called when the field editor ends editing (focus left the field).
    var onEndEditing: (() -> Void)? = nil

    func makeNSView(context: Context) -> NSTextField {
        let textField = NSTextField()
        textField.placeholderString = placeholder
        textField.font = NSFont.systemFont(ofSize: NSFont.smallSystemFontSize)
        textField.isBordered = false
        textField.backgroundColor = NSColor.clear
        textField.focusRingType = .none
        textField.alignment = alignment
        textField.delegate = context.coordinator
        if focusOnAppear {
            DispatchQueue.main.async { [weak textField] in
                guard let textField, let window = textField.window,
                      textField.currentEditor() == nil else { return }
                window.makeFirstResponder(textField)
            }
        }
        return textField
    }

    func updateNSView(_ nsView: NSTextField, context: Context) {
        context.coordinator.parent = self
        if nsView.stringValue != text {
            nsView.stringValue = text
        }
        nsView.placeholderString = placeholder
        nsView.alignment = alignment
    }

    func makeCoordinator() -> Coordinator {
        Coordinator(self)
    }

    class Coordinator: NSObject, NSTextFieldDelegate {
        var parent: CustomTagTextField

        init(_ parent: CustomTagTextField) {
            self.parent = parent
        }

        func controlTextDidChange(_ obj: Notification) {
            if let textField = obj.object as? NSTextField {
                parent.text = textField.stringValue
            }
        }

        func controlTextDidEndEditing(_ obj: Notification) {
            parent.onEndEditing?()
        }

        func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
            if commandSelector == #selector(NSResponder.insertTab(_:)) {
                parent.onTab()
                return true // Prevent default Tab behavior
            }
            if commandSelector == #selector(NSResponder.insertNewline(_:)) {
                parent.onSubmit()
                return true
            }
            return false
        }
    }
}
