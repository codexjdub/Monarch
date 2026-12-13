import SwiftUI
import AppKit

// MARK: - Row content
//
// Pure visual for one row. No AppKit, no drag/drop — just icon, name,
// subtitle, selection/focus/path highlight, and missing-shortcut styling.
// The NSView wrapper in DraggableFileRow hosts this view for behavior.

/// Where a filter matched a name, so the row can bold that part. Mirrors
/// `CascadeModel.itemMatchesFilter`: trimmed, case-insensitive, anywhere in
/// the name. A row that matched only on its real name (an aliased shortcut)
/// gets no bold, since the real name isn't what it shows.
enum FilterMatch {
    static func range(of filter: String, in name: String) -> Range<String.Index>? {
        let trimmed = filter.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        return name.range(of: trimmed, options: .caseInsensitive, locale: .current)
    }
}

struct FileRowContent: View {
    let item: FileItem
    @ObservedObject var selectionState: SelectionState
    let isFocused: Bool
    let isOnPath: Bool
    /// The level's filter text; the part of the name it matched is bold.
    var matchText: String = ""

    @AppStorage(UDKey.rowDensity) private var densityRaw: String = RowDensity.medium.rawValue
    private var density: RowDensity { RowDensity(rawValue: densityRaw) ?? .medium }

    var isSelected: Bool { selectionState.isSelected(item.url) }

    var highlightColor: Color {
        if isFocused  { return Color.accentColor.opacity(0.30) }
        if isOnPath   { return Color.accentColor.opacity(0.22) }
        if isSelected { return Color.accentColor.opacity(0.25) }
        return Color.clear
    }

    var body: some View {
        HStack(spacing: 8) {
            RowIconView(item: item)
                .frame(width: density.iconSize, height: density.iconSize)
                .opacity(item.exists ? 1.0 : 0.45)

            VStack(alignment: .leading, spacing: 1) {
                nameText
                    .font(.system(size: density.fontSize))
                    .strikethrough(!item.exists, color: .secondary)
                    .foregroundStyle(item.exists ? .primary : .secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                subtitleView
            }

            Spacer()

            volumeBadge

            if !item.exists {
                // Broken-shortcut badge. Use an eject glyph when the item is
                // on an unmounted external volume — that's a "remount the
                // drive" situation, not a "file is gone" situation, and the
                // softer secondary color matches the recoverable state.
                if item.url.unmountedVolumeName != nil {
                    Image(systemName: "eject")
                        .font(.system(size: density.chevronSize + 1))
                        .foregroundStyle(.secondary)
                } else {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.system(size: density.chevronSize + 1))
                        .foregroundStyle(.orange)
                }
            } else if item.isDirectory {
                Image(systemName: "chevron.right")
                    .font(.system(size: density.chevronSize))
                    .foregroundStyle(.tertiary)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 5)
        .background(highlightColor)
        .contentShape(Rectangle())
    }

    private var nameText: Text {
        let name = item.displayName
        guard let match = FilterMatch.range(of: matchText, in: name) else { return Text(name) }
        return Text(name[..<match.lowerBound])
            + Text(name[match]).bold()
            + Text(name[match.upperBound...])
    }

    @ViewBuilder
    private var subtitleView: some View {
        if !item.exists {
            if let volume = item.url.unmountedVolumeName {
                Text("\"\(volume)\" is not mounted")
                    .font(.system(size: density.subtitleFontSize))
                    .foregroundStyle(.secondary)
            } else {
                Text("Missing — click to locate")
                    .font(.system(size: density.subtitleFontSize))
                    .foregroundStyle(.secondary)
            }
        } else if let subtitle = item.subtitleOverride {
            Text(subtitle)
                .font(.system(size: density.subtitleFontSize))
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .truncationMode(.middle)
        } else {
            let parts: [String?] = item.isDirectory
                ? []
                : [item.fileSize,
                   item.contentModifiedAt.map { DayFormatter.string(for: $0, timeToday: true) },
                   item.imageDimensions]
            let subtitle = parts.compactMap { $0 }.joined(separator: "  ·  ")
            if !subtitle.isEmpty {
                Text(subtitle)
                    .font(.system(size: density.subtitleFontSize))
                    .foregroundStyle(.secondary)
            }
        }
    }

    /// Trailing badge showing where the file lives — iCloud, network share,
    /// or external drive. Sized off `chevronSize` so it scales cleanly with
    /// row density and never overwhelms small rows. Hidden for ordinary local
    /// files to keep the row uncluttered.
    @ViewBuilder
    private var volumeBadge: some View {
        if let kind = item.volumeKind {
            Image(systemName: volumeBadgeSymbol(kind))
                .font(.system(size: density.chevronSize + 1))
                .foregroundStyle(volumeBadgeColor(kind))
                .help(volumeBadgeLabel(kind))
        }
    }

    private func volumeBadgeSymbol(_ kind: VolumeKind) -> String {
        switch kind {
        case .iCloud:   return "icloud"
        case .network:  return "network"
        case .external: return "externaldrive"
        }
    }

    private func volumeBadgeColor(_ kind: VolumeKind) -> Color {
        // All three badges use secondary gray for a consistent, quiet look —
        // the symbol shape alone communicates which kind of volume it is.
        .secondary
    }

    private func volumeBadgeLabel(_ kind: VolumeKind) -> String {
        switch kind {
        case .iCloud:   return "iCloud Drive"
        case .network:  return "Network volume"
        case .external: return "External drive"
        }
    }
}
