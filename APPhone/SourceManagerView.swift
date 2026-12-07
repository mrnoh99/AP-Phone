import SwiftUI

/// 이 아이폰에서 읽을 음악 소스(외장하드·Files 앱의 폴더, SMB 공유)를 추가하거나 지운다.
struct SourceManagerView: View {
    @EnvironmentObject private var registry: SourceRegistry
    @Environment(\.dismiss) private var dismiss
    @State private var showingFolderPicker = false
    @State private var showingAddSMB = false
    @State private var errorText: String?

    var body: some View {
        NavigationStack {
            List {
                Section {
                    Button { showingFolderPicker = true } label: {
                        Label("폴더 추가 (외장하드·파일 앱)", systemImage: "externaldrive.badge.plus")
                    }
                    Button { showingAddSMB = true } label: {
                        Label("SMB 서버 추가", systemImage: "network")
                    }
                } footer: {
                    Text("외장하드는 아이폰에 연결한 뒤 '폴더 추가'에서 파일 앱의 해당 드라이브 폴더를 고르세요. 한 번 고르면 기억합니다.")
                }
                if let errorText {
                    Section { Text(errorText).foregroundStyle(.red).font(.footnote) }
                }
                Section("등록된 소스") {
                    if registry.sources.isEmpty {
                        Text("아직 없습니다.").foregroundStyle(.secondary)
                    }
                    ForEach(registry.sources, id: \.id) { s in
                        Label(s.displayName, systemImage: s.symbolName)
                    }
                    .onDelete { offsets in
                        let list = registry.sources
                        for i in offsets { registry.remove(list[i]) }
                    }
                }
            }
            .navigationTitle("음악 소스")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("완료") { dismiss() } } }
            .sheet(isPresented: $showingFolderPicker) {
                FolderPicker { url in
                    do { try registry.addLocalFolder(url: url); errorText = nil }
                    catch { errorText = "폴더를 추가하지 못했습니다: \(error.localizedDescription)" }
                }
                .ignoresSafeArea()
            }
            .sheet(isPresented: $showingAddSMB) {
                AddSMBServerView().environmentObject(registry)
            }
        }
    }
}
