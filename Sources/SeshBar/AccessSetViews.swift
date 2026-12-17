import AwseshCore
import SwiftUI

// MARK: - Scroll that sizes to its content

private struct ContentHeightKey: PreferenceKey {
    static let defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) { value = max(value, nextValue()) }
}

/// A vertical scroll view as tall as its content, up to `maxHeight`.
struct ContentSizedScroll<Content: View>: View {
    let maxHeight: CGFloat
    @ViewBuilder let content: Content

    @State private var height: CGFloat = 0

    var body: some View {
        ScrollView {
            content.background(GeometryReader { proxy in
                Color.clear.preference(key: ContentHeightKey.self, value: proxy.size.height)
            })
        }
        .frame(height: height == 0 ? maxHeight : min(height, maxHeight))
        .onPreferenceChange(ContentHeightKey.self) { height = $0 }
    }
}

// MARK: - Access set row

extension AccessSet {
    private var isFullyLive: Bool { liveMembers.count == members.count }

    /// For a current set, whose members may not all be live.
    var activeLabel: String {
        isFullyLive ? "Active" : "Active · \(liveMembers.count)/\(members.count) live"
    }

    var activeTint: Color { isFullyLive ? .green : .orange }
}

struct AccessSetRow: View {
    @ObservedObject var state: AppState
    let accessSet: AccessSet
    let openSettings: () -> Void

    @State private var hovering = false

    private var itemID: String { AppState.itemID(set: accessSet.name) }
    private var isSelected: Bool { state.selectedEntryID == itemID }
    private var isPending: Bool { state.assumingSet == accessSet.name }
    private var isEmpty: Bool { accessSet.members.isEmpty }

    private var subtitle: String {
        guard !isEmpty else { return "Empty — add profiles with Edit…" }
        let count = "\(accessSet.members.count) profile\(accessSet.members.count == 1 ? "" : "s")"
        return "\(count) · " + accessSet.members.map(\.alias).joined(separator: ", ")
    }

    var body: some View {
        Button {
            state.assume(accessSet)
        } label: {
            HStack(spacing: 9) {
                AccountAvatar(name: accessSet.name, active: accessSet.isCurrent, symbol: "square.stack.3d.up.fill")
                VStack(alignment: .leading, spacing: 0) {
                    Text(accessSet.name)
                        .font(.system(size: 12.5, weight: accessSet.isCurrent ? .semibold : .regular))
                        .foregroundStyle(isEmpty ? .secondary : .primary)
                        .lineLimit(1)
                    Text(subtitle)
                        .font(.system(size: 10.5))
                        .foregroundStyle(.tertiary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
                Spacer(minLength: 4)
                if accessSet.isCurrent {
                    ExpandablePill(systemImage: "checkmark.circle.fill", expandedText: accessSet.activeLabel,
                                   tint: accessSet.activeTint)
                }
                if isPending {
                    ProgressView().controlSize(.small)
                }
            }
            .padding(.horizontal, 8).padding(.vertical, 5)
            .contentShape(Rectangle())
            .background(
                RoundedRectangle(cornerRadius: 6)
                    .fill(isSelected ? Color.accentColor.opacity(0.16)
                          : accessSet.isCurrent ? Color.accentColor.opacity(0.08)
                          : hovering ? Color.primary.opacity(0.05) : .clear)
            )
            .overlay(alignment: .leading) {
                if accessSet.isCurrent {
                    RoundedRectangle(cornerRadius: 1)
                        .fill(Color.accentColor)
                        .frame(width: 3)
                        .padding(.vertical, 5)
                }
            }
            .padding(.horizontal, 6)
        }
        .buttonStyle(.plain)
        .id(itemID)
        .disabled(state.isBusy)
        .onHover { inside in
            hovering = inside
            if inside { state.selectedEntryID = itemID }
        }
        .contextMenu {
            Button("Assume") { state.assume(accessSet) }
                .disabled(isEmpty)
            if !isEmpty {
                Divider()
                ForEach(accessSet.members) { member in
                    Button("Copy AWS_PROFILE=\(member.alias)") { state.copyProfileExport(member.alias) }
                }
            }
            Divider()
            Button("Edit…") {
                state.editSetRequest = accessSet.name
                openSettings()
            }
            Button("Delete…") { state.setPendingDelete = accessSet }
        }
    }
}

// MARK: - Delete confirmation (in-popover card, no sheets)

struct DeleteSetCard: View {
    @ObservedObject var state: AppState
    let accessSet: AccessSet

    var body: some View {
        ZStack(alignment: .top) {
            Color.black.opacity(0.25)
                .onTapGesture { state.setPendingDelete = nil }
            VStack(alignment: .leading, spacing: 10) {
                Text("Delete access set \"\(accessSet.name)\"?").font(.headline)
                Text("Removes the set only. Profiles it already wrote to ~/.aws/credentials stay until they expire or you clear them.")
                    .font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                HStack {
                    Spacer()
                    // Return cancels; deleting takes a click.
                    Button("Cancel") { state.setPendingDelete = nil }
                        .keyboardShortcut(.defaultAction)
                    Button("Delete", role: .destructive) { state.deletePendingSet() }
                }
            }
            .padding(14)
            .frame(width: 300)
            .background(Color(nsColor: .windowBackgroundColor), in: RoundedRectangle(cornerRadius: 10))
            .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(.quaternary))
            .shadow(color: .black.opacity(0.25), radius: 18, y: 6)
            .padding(.top, 90)
        }
    }
}
