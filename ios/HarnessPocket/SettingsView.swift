import SwiftUI

struct SettingsView: View {
    @EnvironmentObject private var app: AppState
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
                Section("当前主机") {
                    if let host = app.current {
                        LabeledContent("名称", value: host.name)
                        LabeledContent("地址", value: host.baseURL)
                        HStack {
                            Text("状态")
                            Spacer()
                            PhaseBadge(phase: app.phase)
                        }
                    } else {
                        Text("未连接").foregroundStyle(.secondary)
                    }
                }

                Section {
                    LabeledContent("本机引擎", value: "不可用")
                    LabeledContent("手机操控", value: "不可用")
                    LabeledContent("终端", value: "跟随远程主机")
                } header: {
                    Text("能力边界")
                } footer: {
                    Text("iOS 不提供执行自带二进制、跨应用无障碍与长期后台驻留的能力。因此这一版不包含本机 Linux 运行时、手机操控与桌面桌宠；终端、文件树、插件安装都发生在远程主机上。")
                }

                Section("数据") {
                    Text("token 与 cookie 存在 Keychain（仅本机、首次解锁后可读）。卸载 App 会一并删除。")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }

                Section {
                    Button("断开并返回主机列表", role: .destructive) {
                        app.showHosts()
                        dismiss()
                    }
                }
            }
            .navigationTitle("设置")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { dismiss() }
                }
            }
        }
    }
}
