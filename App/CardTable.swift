import LumenBoxAuth
import SwiftUI

struct CardTable: View {
    let rows: [CardSurface.Object]
    let columns: [CardSurface.Object]
    let caption: String
    let rowKey: String?
    let selectable: Bool
    let sortable: Bool
    let readOnly: Bool
    @ScaledMetric private var minimumWidth = 86
    @State private var available: CGFloat = 0
    @Binding var selection: [String]
    @State private var sort: String?
    @State private var descending = false

    private var ordered: [CardSurface.Object] {
        guard let sort else { return rows }
        return rows.sorted { left, right in
            let a = CardSurface.string(left[sort])
            let b = CardSurface.string(right[sort])
            if let x = Double(a), let y = Double(b) { return descending ? x > y : x < y }
            return a.localizedStandardCompare(b) == (descending ? .orderedDescending : .orderedAscending)
        }
    }

    private var fields: [CardSurface.Object] {
        if !columns.isEmpty { return columns }
        return Set(rows.flatMap(\.keys)).sorted().map { ["key": $0, "label": $0] }
    }

    var body: some View {
        let fields = fields
        let key = rowKey ?? fields.first?["key"] as? String ?? "id"
        let sorted = ordered.filter { !readOnly || !selectable || selection.contains(CardSurface.string($0[key])) }
        let keys = sorted.map { CardSurface.string($0[key]) }
        let choosing = selectable && !readOnly
        let width = max(minimumWidth, (available - (choosing ? 44 : 0)) / CGFloat(max(1, fields.count)))
        VStack(alignment: .leading) {
            if !caption.isEmpty { Text(caption).font(.headline) }
            ScrollView(.horizontal) {
                VStack(spacing: 0) {
                    HStack(spacing: 0) {
                        if choosing {
                            let all = !keys.isEmpty && keys.allSatisfy(selection.contains)
                            check(all, label: String(localized: "Select all")) {
                                selection = all ? [] : keys
                            }
                        }
                        ForEach(fields.indices, id: \.self) { i in
                            header(fields[i])
                                .padding(.horizontal, 8)
                                .frame(width: width, alignment: alignment(fields[i]))
                        }
                    }.frame(minHeight: choosing ? 44 : 28)
                    Divider()
                    ForEach(sorted.indices, id: \.self) { index in
                        let id = keys[index]
                        let selected = selection.contains(id)
                        HStack(spacing: 0) {
                            if choosing {
                                let label = CardSurface.string(sorted[index][CardSurface.string(fields.first?["key"])])
                                check(selected, label: label) { toggle(id) }
                            }
                            ForEach(fields.indices, id: \.self) { i in
                                let field = fields[i]
                                let text = CardSurface.string(sorted[index][CardSurface.string(field["key"])])
                                cell(text, kind: field["kind"] as? String)
                                    .padding(.horizontal, 8)
                                    .frame(width: width, alignment: alignment(field))
                                    .contentShape(Rectangle())
                                    .onTapGesture { if choosing && field["kind"] as? String != "link" { toggle(id) } }
                            }
                        }
                        .frame(minHeight: choosing ? 44 : 32)
                        .background(choosing && selected ? Color.accentColor.opacity(0.12) : .clear,
                                    in: RoundedRectangle(cornerRadius: 8))
                    }
                }.buttonStyle(.borderless)
            }
            .frame(maxWidth: .infinity)
            .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { available = $0 }
            if sorted.isEmpty { Text("No data").foregroundStyle(.secondary) }
        }
    }

    private func toggle(_ id: String) {
        selection = selection.contains(id) ? selection.filter { $0 != id } : selection + [id]
    }

    private func alignment(_ field: CardSurface.Object) -> Alignment {
        let right = (field["align"] as? String).map { $0 == "end" } ?? (field["kind"] as? String == "number")
        return right ? .trailing : .leading
    }

    @ViewBuilder private func header(_ field: CardSurface.Object) -> some View {
        let name = CardSurface.string(field["key"])
        let title = Text(field["label"] as? String ?? name).font(.subheadline.bold())
        if sortable && !readOnly {
            Button {
                descending = sort == name && !descending
                sort = name
            } label: {
                HStack(spacing: 4) {
                    title
                    if sort == name { Image(systemName: descending ? "arrow.down" : "arrow.up") }
                }
            }
        } else {
            title.foregroundStyle(.secondary)
        }
    }

    @ViewBuilder private func cell(_ text: String, kind: String?) -> some View {
        if kind == "link", let url = URL(string: text), ["https", "http"].contains(url.scheme?.lowercased()) {
            Link(text, destination: url)
        } else if kind == "badge" {
            Text(text).font(.caption.bold()).padding(5).background(.quaternary, in: Capsule())
        } else { Text(text).monospacedDigit() }
    }

    private func check(_ selected: Bool, label: String, toggle: @escaping () -> Void) -> some View {
        Button(action: toggle) {
            Image(systemName: selected ? "checkmark.square.fill" : "square")
                .font(.title3).frame(width: 44, height: 44).contentShape(Rectangle())
        }
        .accessibilityLabel(label)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}
