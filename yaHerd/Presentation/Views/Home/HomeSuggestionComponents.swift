import SwiftUI

enum HomeSuggestionLayout {
    static let sectionCornerRadius: CGFloat = 32
    static let cardSpacing: CGFloat = 12
    static let carouselHorizontalPadding: CGFloat = 12
    static let carouselVerticalPadding: CGFloat = 4
    static let cardCornerRadius: CGFloat = 24
    static let minimumCardWidth: CGFloat = 280
    static let maximumCardWidth: CGFloat = 360
    static let nextCardPeekWidth: CGFloat = 44

    static func cardWidth(for containerWidth: CGFloat, showsNextCardPeek: Bool) -> CGFloat {
        let availableWidth = max(containerWidth - (carouselHorizontalPadding * 2), 0)
        let peekWidth = showsNextCardPeek ? nextCardPeekWidth : 0
        let widthWithPeek = availableWidth - (showsNextCardPeek ? cardSpacing : 0) - peekWidth
        let cappedWidth = min(max(widthWithPeek, minimumCardWidth), maximumCardWidth)

        return min(cappedWidth, availableWidth)
    }
}

struct HomeSuggestionButtonRow: View {
    let title: String
    let subtitle: String
    let systemImage: String
    let tint: Color
    let actionTitle: String
    let onAction: () -> Void
    let onDismiss: () -> Void

    var body: some View {
        HomeSuggestionCard(
            title: title,
            subtitle: subtitle,
            systemImage: systemImage,
            tint: tint,
            onDismiss: onDismiss
        ) {
            Button(action: onAction) {
                HomeSuggestionActionLabel(title: actionTitle)
            }
            .modifier(HomeSuggestionActionButtonStyle(tint: tint))
            .accessibilityLabel(actionTitle)
        }
    }
}

struct HomeSuggestionNavigationRow<Destination: View>: View {
    let title: String
    let subtitle: String
    let systemImage: String
    let tint: Color
    let actionTitle: String
    let destination: Destination
    let onDismiss: () -> Void

    init(
        title: String,
        subtitle: String,
        systemImage: String,
        tint: Color,
        actionTitle: String,
        @ViewBuilder destination: () -> Destination,
        onDismiss: @escaping () -> Void
    ) {
        self.title = title
        self.subtitle = subtitle
        self.systemImage = systemImage
        self.tint = tint
        self.actionTitle = actionTitle
        self.destination = destination()
        self.onDismiss = onDismiss
    }

    var body: some View {
        HomeSuggestionCard(
            title: title,
            subtitle: subtitle,
            systemImage: systemImage,
            tint: tint,
            onDismiss: onDismiss
        ) {
            NavigationLink {
                destination
            } label: {
                HomeSuggestionActionLabel(title: actionTitle)
            }
            .modifier(HomeSuggestionActionButtonStyle(tint: tint))
            .accessibilityLabel(actionTitle)
        }
    }
}

struct HomeSuggestionCard<Action: View>: View {
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    let title: String
    let subtitle: String
    let systemImage: String
    let tint: Color
    let onDismiss: () -> Void
    let action: Action

    init(
        title: String,
        subtitle: String,
        systemImage: String,
        tint: Color,
        onDismiss: @escaping () -> Void,
        @ViewBuilder action: () -> Action
    ) {
        self.title = title
        self.subtitle = subtitle
        self.systemImage = systemImage
        self.tint = tint
        self.onDismiss = onDismiss
        self.action = action()
    }

    private var usesCompactTextLayout: Bool { dynamicTypeSize <= .large }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .center, spacing: 8) {
                HomeSuggestionIcon(systemImage: systemImage, tint: tint)

                Text(title)
                    .font(.headline.weight(.semibold))
                    .foregroundStyle(.primary)
                    .lineLimit(usesCompactTextLayout ? 2 : nil)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .layoutPriority(1)

                Button(action: onDismiss) {
                    Image(systemName: "xmark")
                        .font(.caption.weight(.bold))
                        .foregroundStyle(.secondary)
                        .frame(width: 28, height: 28)
                        .modifier(HomeGlassControlBackground(cornerRadius: 14, tint: tint))
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Dismiss \(title) suggestion")
            }

            Group {
                if usesCompactTextLayout {
                    Text(subtitle)
                        .lineLimit(2, reservesSpace: true)
                } else {
                    Text(subtitle)
                }
            }
            .font(.caption)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)

            action
        }
        .padding(12)
        .fixedSize(horizontal: false, vertical: true)
        .containerRelativeFrame(.horizontal) { containerWidth, _ in
            HomeSuggestionLayout.cardWidth(
                for: containerWidth,
                showsNextCardPeek: !dynamicTypeSize.isAccessibilitySize
            )
        }
        .modifier(HomeGlassCardBackground(cornerRadius: HomeSuggestionLayout.cardCornerRadius, tint: tint))
        .contentShape(RoundedRectangle(cornerRadius: HomeSuggestionLayout.cardCornerRadius, style: .continuous))
    }
}

struct HomeSuggestionIcon: View {
    let systemImage: String
    let tint: Color

    var body: some View {
        Image(systemName: systemImage)
            .font(.headline.weight(.semibold))
            .readableIconBadge(tint: tint, size: 34)
            .shadow(color: tint.opacity(0.25), radius: 8, y: 4)
            .accessibilityHidden(true)
    }
}

struct HomeSuggestionActionLabel: View {
    let title: String

    var body: some View {
        HStack(spacing: 5) {
            Text(title)
                .font(.caption.weight(.semibold))

            Image(systemName: "arrow.right")
                .font(.caption2.weight(.bold))
        }
        .padding(.horizontal, 4)
        .padding(.vertical, 1)
        .frame(minWidth: 74)
        // Match the card title: black in Light Mode and white in Dark Mode.
        .foregroundStyle(.primary)
    }
}

/// Preserve the prominent colored capsule but adjust its tint, if necessary,
/// so the primary label and arrow remain readable in either appearance.
struct HomeSuggestionActionButtonStyle: ViewModifier {
    @Environment(\.colorScheme) private var colorScheme
    let tint: Color

    func body(content: Content) -> some View {
        content
            .buttonStyle(.glassProminent)
            .buttonBorderShape(.capsule)
            .controlSize(.small)
            .tint(AccessibleControlContrast.prominentActionTint(tint, in: colorScheme))
    }
}

struct HomeGlassCardBackground: ViewModifier {
    let cornerRadius: CGFloat
    let tint: Color

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)

        content
            .glassEffect(.regular.tint(tint.opacity(0.10)), in: shape)
            .overlay(shape.strokeBorder(.white.opacity(0.18), lineWidth: 0.75))
    }
}

struct HomeGlassControlBackground: ViewModifier {
    let cornerRadius: CGFloat
    let tint: Color

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)

        content
            .glassEffect(.regular.tint(tint.opacity(0.08)).interactive(), in: shape)
    }
}

struct HomeLoadingRow: View {
    let title: String

    var body: some View {
        HStack(spacing: 12) {
            ProgressView()
            Text(title)
                .font(.subheadline)
                .foregroundStyle(.secondary)
            Spacer()
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 18)
    }
}
