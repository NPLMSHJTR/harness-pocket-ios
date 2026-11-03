import SwiftUI
import UIKit

enum Theme {
    static let accent = Color(red: 0.35, green: 0.42, blue: 0.85)
    static let bubbleUser = accent
    static let bubbleAssistant = Color(uiColor: .secondarySystemBackground)
    static let cardCorner: CGFloat = 14
}

struct BubbleShape: Shape {
    let isUser: Bool
    func path(in rect: CGRect) -> Path {
        // 用户气泡左下角收窄，助手气泡左上角收窄——和主流聊天界面一致。
        let corners = isUser
            ? RectangleCornerRadii(topLeading: Theme.cardCorner, bottomLeading: 4,
                                   bottomTrailing: Theme.cardCorner, topTrailing: Theme.cardCorner)
            : RectangleCornerRadii(topLeading: 4, bottomLeading: Theme.cardCorner,
                                   bottomTrailing: Theme.cardCorner, topTrailing: Theme.cardCorner)
        return UnevenRoundedRectangle(cornerRadii: corners).path(in: rect)
    }
}

struct PhaseBadge: View {
    let phase: ConnectionPhase

    var body: some View {
        HStack(spacing: 6) {
            Circle()
                .fill(color)
                .frame(width: 7, height: 7)
            Text(phase.label)
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    private var color: Color {
        switch phase {
        case .ready: return .green
        case .connecting: return .orange
        case .failed: return .red
        case .idle: return .gray
        }
    }
}
