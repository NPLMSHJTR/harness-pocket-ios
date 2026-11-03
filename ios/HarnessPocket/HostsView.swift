import SwiftUI

struct RootView: View {
    @EnvironmentObject private var app: AppState

    var body: some View {
        NavigationStack {
            if app.current == nil {
                HostsView()
            } else {
                SessionsView()
            }
        }
        .tint(Theme.accent)
    }
}

struct HostsView: View {
    @EnvironmentObject private var app: AppState
    @State private var showingAdd = false

    var body: some View {
        List {
            Section {
                VStack(alignment: .leading, spacing: 8) {
                    Text("连接到运行 DSH 的电脑或服务器")
                        .font(.headline)
                    Text("iOS 不允许在手机上执行 Linux 环境，所以这一版把自己定位成远程客户端：引擎留在 Mac、PC 或服务器上，手机负责对话、审批和文件。")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
                .padding(.vertical, 6)
            }

            if !app.hosts.isEmpty {
                Section("我的主机") {
                    ForEach(app.hosts) { host in
                        Button {
                            Task { await app.connect(host) }
                        } label: {
                            HStack {
                                VStack(alignment: .leading, spacing: 3) {
                                    Text(host.name).foregroundStyle(.primary)
                                    Text(host.baseURL)
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                                Spacer()
                                Image(systemName: "chevron.right")
                                    .font(.caption)
                                    .foregroundStyle(.tertiary)
                            }
                        }
                    }
                    .onDelete { indexSet in
                        for host in indexSet.map({ app.hosts[$0] }) {
                            app.removeHost(host)
                        }
                    }
                }
            }

            Section {
                Button {
                    showingAdd = true
                } label: {
                    Label("添加主机", systemImage: "plus.circle.fill")
                }
            } footer: {
                Text("先在电脑上执行 dsh web，再用它打印的 http://…/?token=… 添加。若电脑在 NAT 后，可先用 SSH 把端口转发到手机可访问的地址。")
            }

            if case .failed(let reason) = app.phase {
                Section {
                    Text(reason).font(.footnote).foregroundStyle(.red)
                }
            }
        }
        .navigationTitle("Harness Pocket")
        .sheet(isPresented: $showingAdd) {
            AddHostView()
        }
        .overlay {
            if app.phase == .connecting {
                ProgressView("正在连接…")
                    .padding(20)
                    .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12))
            }
        }
    }
}

struct AddHostView: View {
    @EnvironmentObject private var app: AppState
    @Environment(\.dismiss) private var dismiss

    @State private var name = ""
    @State private var address = "http://"
    @State private var token = ""

    var body: some View {
        NavigationStack {
            Form {
                Section("主机") {
                    TextField("名称（可留空）", text: $name)
                    TextField("http://192.168.1.20:3080", text: $address)
                        .keyboardType(.URL)
                        .autocorrectionDisabled()
                        .textInputAutocapitalization(.never)
                }
                Section {
                    TextField("启动 token", text: $token)
                        .autocorrectionDisabled()
                        .textInputAutocapitalization(.never)
                } header: {
                    Text("凭据")
                } footer: {
                    Text("token 贴在 macOS/PC 上 `dsh web` 打印的 URL 里，只用一次，换完 cookie 就存进 Keychain。地址若填错端口，cookie 会失效并需要重新贴 token。")
                }
            }
            .navigationTitle("添加主机")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("连接") {
                        Task {
                            await app.addHost(name: name, baseURL: address, token: token)
                            if case .ready = app.phase { dismiss() }
                        }
                    }
                    .disabled(address.count < 10)
                }
            }
        }
    }
}
