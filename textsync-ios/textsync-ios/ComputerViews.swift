import SwiftUI

struct ComputerPicker: View {
    @ObservedObject var client: TextSyncClient
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
                if client.availableComputers.isEmpty {
                    Text("还没有可选的电脑，可在设置中添加设备。")
                        .foregroundStyle(.secondary)
                }
                ForEach(client.availableComputers) { computer in
                    Button {
                        client.select(computer)
                        dismiss()
                    } label: {
                        ComputerRow(computer: computer, status: client.connectionLabel(for: computer))
                    }
                    .buttonStyle(.plain)
                    .accessibilityAddTraits(client.computers.selected?.id == computer.id ? .isSelected : [])
                }
            }
            .navigationTitle("选择同步电脑")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
            }
        }
        .presentationDragIndicator(.visible)
        .presentationDetents([.medium, .large])
    }
}

struct ComputerSettings: View {
    @ObservedObject var client: TextSyncClient
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
                Section("已保存设备") {
                    if client.computers.saved.isEmpty {
                        Text("还没有保存的设备，可手动添加或保存发现的电脑。")
                            .foregroundStyle(.secondary)
                    }
                    ForEach(client.availableComputers.filter(isSaved)) { computer in
                        let original = client.computers.saved.first { $0.id == computer.id }
                        NavigationLink {
                            ComputerEditor(client: client, original: original)
                        } label: {
                            ComputerRow(computer: computer, status: client.connectionLabel(for: computer))
                        }
                    }
                    NavigationLink {
                        ComputerEditor(client: client, original: nil)
                    } label: {
                        Label("添加设备", systemImage: "plus")
                    }
                }

                Section("发现的电脑") {
                    let devices = client.availableComputers.filter { computer in
                        !isSaved(computer) && client.discovered.values.contains { $0.id == computer.id }
                    }
                    if devices.isEmpty {
                        Text("暂无可保存的电脑。")
                            .foregroundStyle(.secondary)
                    }
                    ForEach(devices) { computer in
                        HStack {
                            ComputerRow(computer: computer, status: client.connectionLabel(for: computer))
                            Button {
                                client.save(computer, replacing: nil)
                            } label: {
                                Text("保存")
                                    .frame(minWidth: 44, minHeight: 44)
                                    .contentShape(.rect)
                            }
                            .buttonStyle(.borderless)
                            .accessibilityLabel("保存 \(computer.title)")
                        }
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
        .presentationDragIndicator(.visible)
    }

    private func isSaved(_ computer: SyncComputer) -> Bool {
        client.computers.saved.contains { $0.id == computer.id }
    }
}

private struct ComputerRow: View {
    let computer: SyncComputer
    let status: String

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(computer.title).foregroundStyle(.primary)
            if !computer.name.isEmpty {
                Text(computer.address)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
            Text(status)
                .font(.subheadline)
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
        .contentShape(.rect)
        .accessibilityElement(children: .combine)
    }
}

private struct ComputerEditor: View {
    @ObservedObject var client: TextSyncClient
    let original: SyncComputer?
    @Environment(\.dismiss) private var dismiss
    @State private var name: String
    @State private var host: String
    @State private var port: String
    @State private var hostError = ""
    @State private var portError = ""
    @State private var confirmingDelete = false

    init(client: TextSyncClient, original: SyncComputer?) {
        self.client = client
        self.original = original
        _name = State(initialValue: original?.name ?? "")
        _host = State(initialValue: original?.host ?? "")
        _port = State(initialValue: String(original?.port ?? 8765))
    }

    var body: some View {
        Form {
            Section {
                TextField("设备名称（选填）", text: $name)
                TextField("服务器地址", text: $host)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .keyboardType(.numbersAndPunctuation)
                    .onChange(of: host) { hostError = "" }
                if !hostError.isEmpty { Text(hostError).foregroundStyle(.red) }
                TextField("端口（默认 8765）", text: $port)
                    .keyboardType(.numberPad)
                    .onChange(of: port) { portError = ""; hostError = "" }
                if !portError.isEmpty { Text(portError).foregroundStyle(.red) }
            }

            if original != nil {
                Section {
                    Button("删除设备", role: .destructive) { confirmingDelete = true }
                }
            }
        }
        .navigationTitle(original == nil ? "添加设备" : "编辑设备")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .confirmationAction) {
                Button("保存", action: save)
            }
        }
        .confirmationDialog("删除设备？", isPresented: $confirmingDelete, titleVisibility: .visible) {
            if let original {
                Button("删除设备", role: .destructive) {
                    client.remove(original)
                    dismiss()
                }
            }
            Button("取消", role: .cancel) {}
        }
    }

    private func save() {
        let address = SyncComputer.hostInput(host)
        let number = Int(port.trimmingCharacters(in: .whitespacesAndNewlines))
        hostError = address.isEmpty ? "请填服务器地址" : ""
        portError = number.map { (1...65535).contains($0) } == true ? "" : "端口要填 1–65535 的数字"
        guard hostError.isEmpty, portError.isEmpty, let number else { return }

        let computer = SyncComputer(name: name.trimmingCharacters(in: .whitespacesAndNewlines), host: address, port: number)
        if client.computers.saved.contains(where: { $0.id == computer.id && $0.id != original?.id }) {
            hostError = "这个地址和端口已保存"
            return
        }
        client.save(computer, replacing: original)
        dismiss()
    }
}
