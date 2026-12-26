import PhysioCore
import SwiftUI

struct WatchContentView: View {
    @EnvironmentObject private var model: WatchModel
    @Environment(\.scenePhase) private var scenePhase

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 8) {
                if model.isPaired {
                    pairedContent
                } else {
                    unpairedContent
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .task { await model.refresh() }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active {
                model.recorder.sendFinished()
                Task { await model.refresh() }
            }
        }
    }

    @ViewBuilder private var unpairedContent: some View {
        Label("尚未配對", systemImage: "link.badge.plus")
            .foregroundStyle(.orange)
        switch model.pairingState {
        case .requesting:
            ProgressView("取得中…")
        case .waiting:
            if let code = model.userCode {
                Text(code)
                    .font(.system(.title3, design: .monospaced).bold())
                    .minimumScaleFactor(0.7)
                    .lineLimit(1)
                    .frame(maxWidth: .infinity, alignment: .center)
                    .padding(.vertical, 2)
                Text(countdownText)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .center)
                Button("重新取得配對碼") {
                    model.requestPairingCode(discardingCurrent: true)
                }
            }
        default:
            Button("取得配對碼") {
                model.requestPairingCode()
            }
            .tint(.accentColor)
        }
        if !model.pairingMessage.isEmpty {
            Text(model.pairingMessage)
                .font(.footnote)
                .foregroundStyle(.secondary)
        }
    }

    @ViewBuilder private var pairedContent: some View {
        Label("已配對", systemImage: "checkmark.circle.fill")
            .foregroundStyle(.green)
        Divider()
        MotionSection(recorder: model.recorder)
        Divider()
        HStack {
            Image(systemName: "heart.fill").foregroundStyle(.red)
            Text(model.heartRate.map { "\($0) 次/分" } ?? "—")
        }
        if let time = model.heartRateTime {
            Text(time.formatted(date: .omitted, time: .shortened))
                .font(.footnote).foregroundStyle(.secondary)
        }
        HStack {
            Image(systemName: "figure.walk")
            Text(model.stepsToday.map { "今天 \($0) 步" } ?? "—")
        }
        if !model.healthMessage.isEmpty {
            Text(model.healthMessage).font(.footnote).foregroundStyle(.orange)
        }
        Divider()
        Text(model.syncMessage).font(.footnote)
        if model.pendingChunks > 0 {
            Text("尚有 \(model.pendingChunks) 筆等待送出").font(.footnote)
        }
        if let stored = model.lastStoredAt {
            Text("上次上傳 \(stored.formatted(date: .omitted, time: .shortened))")
                .font(.footnote).foregroundStyle(.secondary)
        }
        Button("立即同步") {
            Task {
                await model.sync(reason: "manual")
                await model.refresh()
            }
        }
    }

    private var countdownText: String {
        let m = max(model.remainingSeconds, 0) / 60
        let s = max(model.remainingSeconds, 0) % 60
        return String(format: "剩餘 %d:%02d", m, s)
    }
}

/// Start/stop for accelerometer and gyroscope recording.
private struct MotionSection: View {
    @ObservedObject var recorder: MotionRecorder

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("動作紀錄").font(.headline)
            switch recorder.phase {
            case .idle:
                Button("開始紀錄") { Task { await recorder.start() } }
                    .tint(.green)
            case .starting:
                ProgressView("準備中")
            case .recording:
                if let startedAt = recorder.startedAt {
                    Label { Text(startedAt, style: .timer) } icon: { Image(systemName: "record.circle") }
                        .foregroundStyle(.red)
                }
                if let hz = recorder.measuredHz {
                    Text("每秒 \(Int(hz.rounded())) 筆").font(.footnote).foregroundStyle(.secondary)
                }
                Button("結束紀錄") { recorder.stop() }
                    .tint(.red)
            case .stopping:
                ProgressView("存檔中")
            }
            if recorder.filesWaiting > 0 {
                Text("尚有 \(recorder.filesWaiting) 段等待排隊上傳").font(.footnote)
            }
            if !recorder.message.isEmpty {
                Text(recorder.message).font(.footnote).foregroundStyle(.orange)
            }
        }
    }
}
