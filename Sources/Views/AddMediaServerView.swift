import SwiftUI

/// Form for adding a Jellyfin or DLNA/UPnP music server, with a connection test.
struct AddMediaServerView: View {
    @EnvironmentObject private var registry: SourceRegistry
    @Environment(\.dismiss) private var dismiss

    @State private var kind: MediaServerConfig.Kind = .jellyfin
    @State private var displayName = ""
    @State private var address = ""
    @State private var username = ""
    @State private var password = ""

    @State private var isTesting = false
    @State private var isSearching = false
    @State private var found: [DiscoveredMediaServer] = []
    @State private var searched = false
    @State private var statusMessage: String?
    @State private var statusIsError = false

    private var canSave: Bool {
        !address.trimmingCharacters(in: .whitespaces).isEmpty
            && (kind == .dlna || !username.trimmingCharacters(in: .whitespaces).isEmpty)
    }

    private var config: MediaServerConfig {
        let trimmedAddress = address.trimmingCharacters(in: .whitespaces)
        let user = kind == .jellyfin ? username.trimmingCharacters(in: .whitespaces) : ""
        return MediaServerConfig(
            id: MediaServerConfig.stableID(kind: kind, address: trimmedAddress, username: user),
            kind: kind,
            displayName: displayName.trimmingCharacters(in: .whitespaces).isEmpty
                ? (kind == .jellyfin ? "Jellyfin" : "DLNA 서버")
                : displayName.trimmingCharacters(in: .whitespaces),
            address: trimmedAddress,
            username: user)
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Picker("종류", selection: $kind) {
                        Text("Jellyfin").tag(MediaServerConfig.Kind.jellyfin)
                        Text("DLNA / UPnP").tag(MediaServerConfig.Kind.dlna)
                    }
                    .pickerStyle(.segmented)
                }
                Section("서버") {
                    TextField("이름 (예: 거실 Jellyfin)", text: $displayName)
                    TextField(kind == .jellyfin ? "주소 (예: http://192.168.0.10:8096)"
                                                : "서버 설명 주소 (예: http://192.168.0.10:8200/rootDesc.xml)",
                              text: $address)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .keyboardType(.URL)
                    if kind == .jellyfin {
                        TextField("사용자 이름", text: $username)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                        SecureField("비밀번호", text: $password)
                    }
                }
                if kind == .dlna {
                    Section {
                        Button {
                            Task { await search() }
                        } label: {
                            HStack {
                                Label("같은 네트워크에서 찾기", systemImage: "magnifyingglass")
                                if isSearching { Spacer(); ProgressView() }
                            }
                        }
                        .disabled(isSearching)
                        ForEach(found) { server in
                            Button {
                                address = server.location
                                if displayName.isEmpty { displayName = server.name }
                            } label: {
                                VStack(alignment: .leading) {
                                    Text(server.name)
                                    Text(server.location).font(.caption).foregroundStyle(.secondary)
                                }
                            }
                        }
                    } footer: {
                        Text(searched && found.isEmpty
                             ? "찾지 못했습니다. 이 기기에서는 자동 찾기가 막혀 있을 수 있습니다 — 서버 설정 화면에서 설명 주소(…/rootDesc.xml, …/description.xml)를 확인해 직접 입력하세요."
                             : "자동 찾기는 iPhone·iPad 에서 막혀 있을 수 있습니다. 그때는 주소를 직접 입력하세요.")
                    }
                } else {
                    Section {} footer: {
                        Text("Jellyfin 서버 주소와 계정을 입력하세요. 곡은 서버가 변환하지 않은 원본 그대로 재생합니다. 같은 집 네트워크의 주소(http://…)를 쓰세요.")
                    }
                }
                Section {
                    Button {
                        Task { await test() }
                    } label: {
                        HStack {
                            Text("연결 시험")
                            if isTesting { Spacer(); ProgressView() }
                        }
                    }
                    .disabled(!canSave || isTesting)
                    if let statusMessage {
                        Text(statusMessage)
                            .font(.footnote)
                            .foregroundStyle(statusIsError ? Color.red : Color.green)
                    }
                }
            }
            .navigationTitle("음악 서버 추가")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("취소") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("저장") {
                        registry.addMediaServer(config, password: password)
                        dismiss()
                    }
                    .disabled(!canSave)
                }
            }
        }
    }

    private func search() async {
        isSearching = true
        found = await MediaServerDiscovery.discover()
        searched = true
        isSearching = false
    }

    private func test() async {
        isTesting = true
        statusMessage = nil
        defer { isTesting = false }
        let source = SourceRegistry.makeMediaSource(config, password: password)
        do {
            if let jellyfin = source as? JellyfinSource { try await jellyfin.testConnection() }
            else if let dlna = source as? DLNASource { try await dlna.testConnection() }
            statusMessage = "연결되었습니다."
            statusIsError = false
        } catch {
            statusMessage = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
            statusIsError = true
        }
    }
}
