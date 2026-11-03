import SwiftUI

struct SessionsView: View {
    @EnvironmentObject private var app: AppState
    @State private var query = ""
    @State private var showingSettings = false

    private var filtered: [SessionSummary] {
        guard !query.isEmpty else { return app.sessions }
        return app.sessions.filter { $0.title.localizedCaseInsensitiveContains(query) }
    }

    var body: some View {
        List {
            Section {
                PhaseBadge(phase: app.phase)
                    .listRowSeparator(.hidden)
            }

            Section("对话") {
                ForEach(filtered) { session in
                    NavigationLink {
                        ChatView(session: session)
                    } label: {
                        SessionRow(session: session)
                    }
                }
            }
        }
        .listStyle(.insetGrouped)
        .searchable(text: $query, prompt: "搜索对话")
        .refreshable { await app.refreshSessions() }
        .navigationTitle(app.current?.name ?? "对话")
        .navigationBarTitleDisplayMode(.large)
        .toolbar {
            ToolbarItem(placement: .topBarLeading) {
                Button {
                    app.showHosts()
                } label: {
                    Image(systemName: "rectangle.connected.to.line.below")
                }
            }
            ToolbarItem(placement: .topBarTrailing) {
                Button {
                    Task { await app.newSession() }
                } label: {
                    Image(systemName: "square.and.pencil")
                }
            }
            ToolbarItem(placement: .topBarTrailing) {
                Button {
                    showingSettings = true
                } label: {
                    Image(systemName: "gearshape")
                }
            }
        }
        .sheet(isPresented: $showingSettings) {
            SettingsView()
        }
        .alert("出错了", isPresented: Binding(
            get: { app.errorText != nil },
            set: { if !$0 { app.errorText = nil } }
        )) {
            Button("知道了", role: .cancel) { app.errorText = nil }
        } message: {
            Text(app.errorText ?? "")
        }
    }
}

private struct SessionRow: View {
    let session: SessionSummary

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(session.title)
                .font(.body)
                .lineLimit(1)
            HStack(spacing: 8) {
                Text(Self.relative(session.updatedAt))
                Text("·")
                Text("\(session.messageCount) 条")
            }
            .font(.caption)
            .foregroundStyle(.secondary)
        }
        .padding(.vertical, 2)
    }

    private static func relative(_ date: Date) -> String {
        let formatter = RelativeDateTimeFormatter()
        formatter.locale = Locale(identifier: "zh_CN")
        formatter.unitsStyle = .short
        return formatter.localizedString(for: date, relativeTo: Date())
    }
}
