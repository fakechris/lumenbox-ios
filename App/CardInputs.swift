import LumenBoxAuth
import SwiftUI

extension CardComponent {
    var summary: some View {
        LabeledContent(string("label")) {
            switch node.kind {
            case "CheckBox":
                Text(value("value") as? Bool == true ? String(localized: "Yes") : String(localized: "No"))
            case "ChoicePicker":
                let selected = binding([String]()).wrappedValue
                let choices = objects("options").filter { selected.contains(CardSurface.string($0["value"])) }
                Text(choices.compactMap { $0["label"] as? String }.joined(separator: ", "))
            default:
                Text(string("variant") == "obscured" ? "••••" : string("value"))
            }
        }
    }

    @ViewBuilder var input: some View {
        let label = string("label")
        VStack(alignment: .leading, spacing: 6) {
            switch node.kind {
            case "CheckBox":
                Toggle(label, isOn: binding(false))
            case "TextField":
                Text(label).font(.subheadline)
                Group {
                    if string("variant") == "obscured" {
                        SecureField(label, text: binding(""))
                    } else {
                        TextField(label, text: binding(""), axis: string("variant") == "longText" ? .vertical : .horizontal)
                            .keyboardType(string("variant") == "number" ? .decimalPad : .default)
                            .autocorrectionDisabled()
                    }
                }.textFieldStyle(.roundedBorder)
            case "ChoicePicker":
                Text(label).font(.subheadline)
                let options = objects("options")
                ForEach(options.indices, id: \.self) { i in
                    let option = CardSurface.string(options[i]["value"])
                    let multiple = string("variant") == "multipleSelection"
                    let selected = binding([String]())
                    let checked = selected.wrappedValue.contains(option)
                    Button {
                        if multiple {
                            selected.wrappedValue = checked ? selected.wrappedValue.filter { $0 != option } : selected.wrappedValue + [option]
                        } else { selected.wrappedValue = [option] }
                    } label: {
                        Label(CardSurface.string(options[i]["label"]),
                              systemImage: multiple ? (checked ? "checkmark.square.fill" : "square") : (checked ? "largecircle.fill.circle" : "circle"))
                    }
                    .buttonStyle(.borderless)
                    .accessibilityAddTraits(checked ? .isSelected : [])
                }
            case "Slider":
                let minimum = value("min") as? Double ?? 0
                let maximum = value("max") as? Double ?? 100
                if minimum < maximum {
                    let number = binding(minimum)
                    LabeledContent(label) { Text(number.wrappedValue.formatted()) }
                    Slider(value: number, in: minimum...maximum).accessibilityLabel(label)
                }
            case "DateTimeInput":
                CardDateField(label: label, date: value("enableDate") as? Bool, time: value("enableTime") as? Bool ?? false,
                              minimum: string("min"), maximum: string("max"), value: binding(""))
            default: EmptyView()
            }
            validation
        }
    }
}

private struct CardDateField: View {
    let label: String
    let date: Bool?
    let time: Bool
    let minimum: String
    let maximum: String
    @Binding var value: String

    var body: some View {
        let day = date ?? !time
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = day ? (time ? "yyyy-MM-dd'T'HH:mm:ss" : "yyyy-MM-dd") : "HH:mm"
        let start = formatter.date(from: minimum) ?? .distantPast
        let end = max(start, formatter.date(from: maximum) ?? .distantFuture)
        let selected = min(end, max(start, formatter.date(from: value) ?? Date()))
        let selection = Binding<Date>(get: { selected },
                                      set: { value = formatter.string(from: $0) })
        let components: DatePickerComponents = day ? (time ? [.date, .hourAndMinute] : .date) : .hourAndMinute
        return DatePicker(label, selection: selection, in: start...end, displayedComponents: components)
            .onChange(of: [value, minimum, maximum, formatter.dateFormat], initial: true) {
                let normalized = formatter.string(from: selected)
                if value != normalized { value = normalized }
            }
    }
}
