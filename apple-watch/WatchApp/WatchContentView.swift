import PhysioCore
import SwiftUI

struct WatchContentView: View {
    @EnvironmentObject private var model: WatchModel
    @Environment(\.scenePhase) private var scenePhase

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 8) {
                if let label = model.status?.participantLabel {
                    Text(label).font(.title3.bold())
                }
                pairingLine
                if model.status?.paired == true {
                    Divider()
                    MotionSection(recorder: model.recorder)
                }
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
                if let status = model.status {
                    Divider()
                    Text(status.lastMessage).font(.footnote)
                    if status.pendingChunks > 0 {
                        Text("手機有 \(status.pendingChunks) 筆等待送出").font(.footnote)
                    }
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

    @ViewBuilder private var pairingLine: some View {
        if let status = model.status {
            if status.paired {
                Label("已配對", systemImage: "checkmark.circle.fill").foregroundStyle(.green)
            } else {
                Label("尚未配對，請看手機", systemImage: "iphone").foregroundStyle(.orange)
            }
        } else {
            Text("請打開手機上的 App").foregroundStyle(.secondary)
        }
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
                Text("手錶有 \(recorder.filesWaiting) 段等待傳到手機").font(.footnote)
            }
            if !recorder.message.isEmpty {
                Text(recorder.message).font(.footnote).foregroundStyle(.orange)
            }
        }
    }
}
