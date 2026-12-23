import SwiftUI
import UIKit

/// SMB 서버 전체에서 이미지가 없는 음악 폴더의 표지를 온라인에서 찾아 보여 주고,
/// 고른 것만 NAS 폴더에 cover.jpg 로 쓴다. 찾는 동안에는 NAS 에 쓰지 않는다.
struct CoverScanView: View {
    @ObservedObject var fw: FWPlayerClient
    let source: FWRemoteSource
    @Environment(\.dismiss) private var dismiss
    @State private var deselected: Set<String> = []

    private var state: FWCoverScanState? {
        fw.coverScan?.sourceID == source.id ? fw.coverScan : nil
    }
    private var selected: [String] {
        (state?.candidates ?? []).map(\.folder).filter { !deselected.contains($0) }
    }
    private var busy: Bool { state?.phase == "scanning" || state?.phase == "writing" }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    statusRow
                } footer: {
                    Text("폴더 이름으로 온라인에서 찾습니다. 이름이 '아티스트 - 앨범' 모양이 아니면 틀릴 수 있으니 확인하고 쓰세요. 재생 중에는 잠시 멈춥니다. 쓴 파일은 폴더의 cover.jpg 이며, 이미 이미지가 있는 폴더는 건드리지 않습니다.")
                }
                if let state, !state.candidates.isEmpty {
                    Section("찾은 표지 \(state.candidates.count)개") {
                        ForEach(state.candidates) { c in
                            Button {
                                if deselected.contains(c.folder) { deselected.remove(c.folder) } else { deselected.insert(c.folder) }
                            } label: {
                                HStack(spacing: 12) {
                                    Image(systemName: deselected.contains(c.folder) ? "circle" : "checkmark.circle.fill")
                                        .foregroundStyle(deselected.contains(c.folder) ? Color.secondary : Color.accentColor)
                                    if let image = UIImage(data: c.preview) {
                                        Image(uiImage: image).resizable().scaledToFill()
                                            .frame(width: 48, height: 48)
                                            .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                                    }
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(c.name).foregroundStyle(.primary).lineLimit(2)
                                        Text(c.folder).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                                    }
                                }
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
            }
            .navigationTitle("표지 일괄 찾기")
            .navigationBarTitleDisplayModeIfAvailable()
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("닫기") { if busy { fw.cancelCoverScan() }; dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    if busy, state?.phase == "scanning" {
                        Button("중지") { fw.cancelCoverScan() }
                    } else if state?.phase == "ready" || state?.phase == "done" || state == nil {
                        Menu {
                            Button("서버에서 다시 찾기") { deselected = []; fw.startCoverScan(sourceID: source.id) }
                        } label: { Image(systemName: "arrow.clockwise") }
                            .accessibilityLabel("다시 찾기")
                    }
                }
            }
            .safeAreaInset(edge: .bottom) {
                if let state, !state.candidates.isEmpty, !busy {
                    Button {
                        fw.applyCovers(sourceID: source.id, folders: selected)
                    } label: {
                        Text("선택한 \(selected.count)개를 NAS 에 쓰기").frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(selected.isEmpty)
                    .padding()
                    .background(.bar)
                }
            }
        }
        .onAppear { if state == nil { fw.startCoverScan(sourceID: source.id) } }
    }

    @ViewBuilder private var statusRow: some View {
        if let state {
            switch state.phase {
            case "scanning":
                HStack { ProgressView(); Text(state.total == 0 ? "서버의 폴더를 읽는 중…" : "찾는 중 \(state.checked)/\(state.total) 폴더") }
            case "ready":
                Text(state.candidates.isEmpty ? "이미지가 없는 폴더에서 찾은 표지가 없습니다. (\(state.total)개 폴더 확인)" : "\(state.total)개 폴더 확인을 마쳤습니다.")
            case "writing":
                HStack { ProgressView(); Text("쓰는 중 \(state.checked)/\(selected.count)") }
            case "done":
                Text(state.message ?? "\(state.written)개 썼습니다." + (state.failed > 0 ? " 실패 \(state.failed)개(쓰기 권한이 없거나 이미 이미지가 있음)." : ""))
            default:
                Text(state.message ?? "실패했습니다.").foregroundStyle(.red)
            }
        } else {
            HStack { ProgressView(); Text("시작하는 중…") }
        }
    }
}

private extension View {
    @ViewBuilder func navigationBarTitleDisplayModeIfAvailable() -> some View {
        #if os(iOS)
        self.navigationBarTitleDisplayMode(.inline)
        #else
        self
        #endif
    }
}
