import SwiftUI

/// 리모트: 본체에 연결된 채로 다른 본체로 바꾸는 화면.
/// 연결된 동안에는 와이파이를 위해 찾기를 쉬게 하므로, 이 화면이 떠 있는 동안에만 다시 찾는다.
struct HostSwitchSheet: View {
    @ObservedObject var fw: FWPlayerClient
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
                Section {
                    ForEach(fw.players) { p in
                        let current = p.name == fw.connectedServiceName
                        Button {
                            Haptics.light()
                            if !current { fw.connect(to: p) }
                            dismiss()
                        } label: {
                            HStack {
                                Label(p.name, systemImage: "hifispeaker")
                                Spacer(minLength: 8)
                                if current { Image(systemName: "checkmark").foregroundStyle(.green).accessibilityLabel("지금 연결됨") }
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                    HStack(spacing: 10) {
                        ProgressView().controlSize(.small)
                        Text("같은 와이파이의 본체를 찾는 중…").font(.footnote).foregroundStyle(.secondary)
                    }
                } footer: {
                    Text("바꿔도 지금 본체의 재생은 멈추지 않습니다. 처음 연결하는 본체이고 PIN 이 다르면 PIN 을 묻습니다.")
                }
            }
            .navigationTitle("본체 바꾸기")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("닫기") { dismiss() } } }
        }
        .presentationDetents([.medium, .large])
        .onAppear { fw.beginHostSearch() }
        .onDisappear { fw.endHostSearch() }
    }
}
