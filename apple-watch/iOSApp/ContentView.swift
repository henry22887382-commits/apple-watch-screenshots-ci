import PhysioCore
import SwiftUI

/// Phone screen for staff and participant. Plain Traditional Chinese; technical detail is in the staff section.
struct ContentView: View {
    @EnvironmentObject private var model: AppModel
    @Environment(\.scenePhase) private var scenePhase
    @State private var labelInput = ""
    @State private var labelError = false

    var body: some View {
        NavigationStack {
            Form {
                Section("受測者") {
                    if let label = model.participantLabel {
                        LabeledContent("編號", value: label)
                    } else {
                        Text("尚未輸入受測者編號").foregroundStyle(.secondary)
                    }
                }

                Section("配對") {
                    pairingSection
                }

                Section("資料同步") {
                    Text(model.syncMessage)
                    LabeledContent("等待上傳", value: "\(model.pendingChunks) 筆")
                    if let date = model.lastStoredAt {
                        LabeledContent("最後送達", value: date.formatted(date: .abbreviated, time: .shortened))
                    }
                    Button("立即同步") { Task { await model.sync(reason: "manual") } }
                    if model.pairingState == .paired && !model.healthAuthorized {
                        Button("允許讀取健康資料") { Task { await model.requestHealthAccess() } }
                    }
                }

                Section {
                    TextField("受測者編號（例：P0012）", text: $labelInput)
                        .textInputAutocapitalization(.characters)
                        .autocorrectionDisabled()
                    if labelError {
                        Text("格式要是 P 加 4 位數字，例如 P0012").foregroundStyle(.red)
                    }
                    Button("儲存編號") {
                        labelError = !model.setParticipantLabel(labelInput)
                        if !labelError { labelInput = "" }
                    }
                    if model.participantLabel != nil {
                        Button("清除編號", role: .destructive) { model.clearParticipantLabel() }
                    }
                    Text("編號只存在這支手機和手錶，給工作人員核對用，不會上傳。伺服器端的配對由工作人員用配對碼完成。")
                        .font(.footnote).foregroundStyle(.secondary)
                } header: {
                    Text("工作人員專用")
                }
            }
            .navigationTitle("生理資料收集")
        }
        .task {
            await model.requestHealthAccess()
            await model.sync(reason: "launch")
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active { Task { await model.sync(reason: "foreground") } }
        }
    }

    @ViewBuilder private var pairingSection: some View {
        switch model.pairingState {
        case .paired:
            Label("已配對", systemImage: "checkmark.circle.fill").foregroundStyle(.green)
        case .requesting:
            ProgressView(PairingMessages.requesting)
        case .waiting:
            VStack(alignment: .leading, spacing: 8) {
                Text("請工作人員在伺服器輸入這組配對碼：")
                Text(model.userCode ?? "")
                    .font(.system(size: 40, weight: .bold, design: .monospaced))
                Text("剩下 \(model.remainingSeconds / 60) 分 \(model.remainingSeconds % 60) 秒")
                    .foregroundStyle(.secondary)
                if !model.pairingMessage.isEmpty { Text(model.pairingMessage) }
                Button("作廢，重新取得新碼") { model.requestPairingCode(discardingCurrent: true) }
            }
        case .unpaired:
            if !model.pairingMessage.isEmpty { Text(model.pairingMessage) }
            Button("取得配對碼") { model.requestPairingCode() }
        }
    }
}
