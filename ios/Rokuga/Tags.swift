import SwiftUI

/// タグを付け外しする。付いているものは丸い札で並べ、押すと外れる。下の欄に打って追加、候補は押すと付く
struct TagEditor: View {
    @Binding var tags: [String]
    /// 候補（ほかの録画やよく使うボタンに付いているタグ）
    let suggestions: [String]
    @State private var text = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if !tags.isEmpty {
                FlowRow(tags) { t in
                    Button { tags.removeAll { $0 == t } } label: {
                        Label(t, systemImage: "xmark").labelStyle(TagLabel())
                    }
                    .buttonStyle(.borderedProminent).controlSize(.small)
                }
            }
            HStack {
                TextField("タグを足す", text: $text).onSubmit(add)
                    .submitLabel(.done)
                if !text.isEmpty { Button("足す", action: add).buttonStyle(.borderless) }
            }
            let rest = suggestions.filter { !tags.contains($0) && (text.isEmpty || $0.localizedCaseInsensitiveContains(text)) }
            if !rest.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack {
                        ForEach(rest, id: \.self) { t in
                            Button(t) { tags.append(t); text = "" }.buttonStyle(.bordered).controlSize(.small)
                        }
                    }
                }
            }
        }
    }

    private func add() {
        let t = text.trimmingCharacters(in: .whitespaces)
        if !t.isEmpty && !tags.contains(t) { tags.append(t) }
        text = ""
    }
}

/// 一覧の行などに出す、読むだけのタグ
struct TagChips: View {
    let tags: [String]
    var body: some View {
        if !tags.isEmpty {
            Text(tags.map { "#\($0)" }.joined(separator: " ")).font(.caption2).foregroundStyle(.tint).lineLimit(1)
        }
    }
}

private struct TagLabel: LabelStyle {
    func makeBody(configuration: Configuration) -> some View {
        HStack(spacing: 4) { configuration.title; configuration.icon.font(.caption2) }
    }
}

/// 横に並べて、はみ出したら次の行へ
struct FlowRow<Content: View>: View {
    let items: [String]
    let content: (String) -> Content
    init(_ items: [String], @ViewBuilder content: @escaping (String) -> Content) {
        self.items = items
        self.content = content
    }
    var body: some View {
        Flow { ForEach(items, id: \.self) { content($0) } }
    }
}

private struct Flow: Layout {
    var spacing: CGFloat = 6
    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let width = proposal.width ?? .infinity
        var x: CGFloat = 0, y: CGFloat = 0, row: CGFloat = 0
        for v in subviews {
            let s = v.sizeThatFits(.unspecified)
            if x + s.width > width, x > 0 { x = 0; y += row + spacing; row = 0 }
            x += s.width + spacing
            row = max(row, s.height)
        }
        return CGSize(width: width == .infinity ? x : width, height: y + row)
    }
    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var x = bounds.minX, y = bounds.minY, row: CGFloat = 0
        for v in subviews {
            let s = v.sizeThatFits(.unspecified)
            if x + s.width > bounds.maxX, x > bounds.minX { x = bounds.minX; y += row + spacing; row = 0 }
            v.place(at: CGPoint(x: x, y: y), proposal: .unspecified)
            x += s.width + spacing
            row = max(row, s.height)
        }
    }
}
