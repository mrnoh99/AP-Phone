import SwiftUI

// 대기열 여러 곡 선택 삭제용 공용 화면. 파일 대기열·Apple Music 대기열·'이어서 재생 예정'이 같은 모양을 쓴다.

struct QueueSelectItem: Identifiable {
    let id: String
    let title: String
    let subtitle: String?
}

struct QueueSelectSection: Identifiable {
    let id: String
    let title: String
    let items: [QueueSelectItem]
}

struct QueueSelectionPanel: View {
    let sections: [QueueSelectSection]
    @Binding var selected: Set<String>
    let tint: Color
    let onDelete: () -> Void
    let onCancel: () -> Void

    var body: some View {
        List {
            ForEach(sections) { section in
                Section {
                    ForEach(section.items) { item in
                        Button {
                            Haptics.selection()
                            if selected.contains(item.id) { selected.remove(item.id) } else { selected.insert(item.id) }
                        } label: {
                            HStack(spacing: 12) {
                                Image(systemName: selected.contains(item.id) ? "checkmark.circle.fill" : "circle")
                                    .font(.title3)
                                    .foregroundStyle(selected.contains(item.id) ? tint : Color.secondary)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(item.title).font(.body).lineLimit(1)
                                    if let sub = item.subtitle, !sub.isEmpty {
                                        Text(sub).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                                    }
                                }
                                Spacer(minLength: 0)
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                } header: {
                    HStack {
                        Text(section.title)
                        Spacer()
                        let ids = Set(section.items.map(\.id))
                        let all = !ids.isEmpty && ids.isSubset(of: selected)
                        Button(all ? "구역 선택 해제" : "구역 전체 선택") {
                            if all { selected.subtract(ids) } else { selected.formUnion(ids) }
                        }
                        .font(.caption)
                    }
                }
            }
        }
        .listStyle(.plain)
        .safeAreaInset(edge: .bottom) {
            HStack(spacing: 12) {
                Button("취소", action: onCancel)
                    .frame(maxWidth: .infinity).padding(.vertical, 12)
                    .background(Color.white.opacity(0.10), in: RoundedRectangle(cornerRadius: 10))
                Button(role: .destructive, action: onDelete) {
                    Label(selected.isEmpty ? "삭제" : "선택한 \(selected.count)곡 삭제", systemImage: "trash")
                        .frame(maxWidth: .infinity).padding(.vertical, 12)
                }
                .background(selected.isEmpty ? Color.gray.opacity(0.4) : Color.red.opacity(0.85), in: RoundedRectangle(cornerRadius: 10))
                .foregroundStyle(.white)
                .disabled(selected.isEmpty)
            }
            .buttonStyle(.plain)
            .font(.callout.weight(.semibold))
            .padding(.horizontal, 16).padding(.vertical, 8)
            .background(.bar)
        }
    }
}
