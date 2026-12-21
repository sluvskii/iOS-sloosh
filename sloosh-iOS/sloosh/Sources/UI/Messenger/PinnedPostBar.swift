import SwiftUI

public struct PinnedPostBar: View {
    public let post: ChannelPost
    public let onTap: (String) -> Void
    public var onUnpin: (() -> Void)? = nil

    public init(
        post: ChannelPost,
        onTap: @escaping (String) -> Void,
        onUnpin: (() -> Void)? = nil
    ) {
        self.post = post
        self.onTap = onTap
        self.onUnpin = onUnpin
    }

    private var previewText: String {
        let preview = ChannelPolicy.formatPostPreview(text: post.text, mediaTitle: post.media?.title)
        return preview.isEmpty ? "Закреплённый пост" : preview
    }

    public var body: some View {
        HStack(spacing: 4) {
            Button {
                SlooshHaptics.selection()
                onTap(post.id)
            } label: {
                HStack(spacing: 10) {
                    Capsule()
                        .fill(Color.primary)
                        .frame(width: 2.5, height: 28)

                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: 4) {
                            Image(systemName: "pin.fill")
                                .font(.system(size: 10, weight: .semibold))
                            Text("Закреплённый пост")
                                .font(.caption2.weight(.semibold))
                        }
                        .foregroundStyle(.secondary)

                        Text(previewText)
                            .font(.subheadline.weight(.medium))
                            .foregroundStyle(.primary)
                            .lineLimit(1)
                    }

                    Spacer(minLength: 0)

                    if onUnpin == nil {
                        Image(systemName: "chevron.right")
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(.secondary)
                            .padding(.trailing, 4)
                    }
                }
                .padding(.vertical, 8)
                .padding(.leading, 12)
                .padding(.trailing, onUnpin == nil ? 10 : 4)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Перейти к закреплённому посту: \(previewText)")

            if let onUnpin {
                Button {
                    SlooshHaptics.selection()
                    onUnpin()
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(.secondary)
                        .glassForeground()
                        .frame(width: 36, height: 36)
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .padding(.trailing, 4)
                .accessibilityLabel("Открепить пост")
            }
        }
        .glassEffect(.regular.interactive(), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
    }
}
