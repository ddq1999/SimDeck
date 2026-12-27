import SwiftUI

/// Safe, Pinyin-friendly country/region input row:
/// - NEVER auto-capitalizes or rewrites the text field during typing (prevents "meiguo" -> "ME" hijacks!)
/// - Shows live 1-tap suggestion pills right below the input (e.g. "🇺🇸 美国 · US · +1")
/// - Includes a "选择" button opening the full searchable global country picker sheet
struct CountryInputRow: View {
    @Binding var countryCode: String
    @Binding var phoneNumber: String
    var suggestedISO: String? = nil
    var onCommitISO: ((String) -> Void)? = nil

    @State private var showPicker = false

    private var trimmed: String {
        countryCode.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var exactMatch: CountryLookup.CountryOption? {
        guard let iso = CountryLookup.iso(forCountryInput: trimmed) else { return nil }
        return CountryLookup.allCountries.first { $0.iso == iso }
    }

    private var isAlreadyCanonicalISO: Bool {
        trimmed.count == 2 && trimmed == trimmed.uppercased() && exactMatch != nil
    }

    private var suggestions: [CountryLookup.CountryOption] {
        guard !trimmed.isEmpty, !isAlreadyCanonicalISO else { return [] }
        // Only show live suggestion pills when the user has typed Chinese characters, digits,
        // or 2+ Latin letters so typing the first Pinyin letter feels calm and uncluttered.
        let hasNonASCII = trimmed.unicodeScalars.contains { !$0.isASCII }
        let hasDigits = trimmed.contains(where: \.isNumber)
        if !hasNonASCII && !hasDigits && trimmed.count < 2 { return [] }
        return CountryLookup.searchCountries(trimmed, limit: 5)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Text("国家/地区")
                    .foregroundStyle(.primary)
                Spacer(minLength: 8)
                TextField("如 美国 / 菲律宾 / US", text: $countryCode)
                    .multilineTextAlignment(.trailing)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .submitLabel(.done)
                    .onSubmit {
                        if let match = exactMatch {
                            applyCountry(match.iso)
                        }
                    }
                Button {
                    showPicker = true
                } label: {
                    Text("选择")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(Color.accentColor)
                        .padding(.horizontal, 9)
                        .padding(.vertical, 4)
                        .background(Color.accentColor.opacity(0.12))
                        .clipShape(Capsule())
                }
                .buttonStyle(.plain)
            }

            if !suggestions.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) {
                        ForEach(suggestions) { opt in
                            Button {
                                applyCountry(opt.iso)
                            } label: {
                                HStack(spacing: 4) {
                                    Text(opt.flag)
                                    Text(opt.zhName)
                                        .fontWeight(.medium)
                                    Text("· \(opt.iso) +\(opt.callingCode)")
                                        .foregroundStyle(.secondary)
                                }
                                .font(.caption2)
                                .padding(.horizontal, 9)
                                .padding(.vertical, 5)
                                .background(Color.accentColor.opacity(0.10))
                                .foregroundStyle(.primary)
                                .clipShape(Capsule())
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
            } else if isAlreadyCanonicalISO, let match = exactMatch {
                Text("\(match.flag) \(match.zhName) · \(match.iso) · +\(match.callingCode)")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .trailing)
            } else if trimmed.isEmpty, let suggested = suggestedISO {
                Button {
                    applyCountry(suggested)
                } label: {
                    Text("检测到 \(CountryLookup.flag(forISO: suggested)) \(CountryLookup.name(forISO: suggested)) · 点此填入 \(suggested)")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(Color.accentColor)
                }
                .frame(maxWidth: .infinity, alignment: .trailing)
                .buttonStyle(.plain)
            }
        }
        .sheet(isPresented: $showPicker) {
            CountryPickerSheet(selectedISO: exactMatch?.iso) { chosen in
                applyCountry(chosen.iso)
            }
        }
    }

    private func applyCountry(_ iso: String) {
        countryCode = iso
        if let dial = CountryLookup.callingCode(forISO: iso) {
            let updated = CountryLookup.applyCallingCode(dial, toPhoneNumber: phoneNumber)
            if updated != phoneNumber {
                phoneNumber = updated
            }
        }
        onCommitISO?(iso)
    }
}

struct CountryPickerSheet: View {
    @Environment(\.dismiss) private var dismiss
    let selectedISO: String?
    let onSelect: (CountryLookup.CountryOption) -> Void

    @State private var query = ""

    private var filtered: [CountryLookup.CountryOption] {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { return CountryLookup.allCountries }
        return CountryLookup.searchCountries(q, limit: 80)
    }

    var body: some View {
        NavigationStack {
            List {
                ForEach(filtered) { opt in
                    Button {
                        onSelect(opt)
                        dismiss()
                    } label: {
                        HStack(spacing: 12) {
                            Text(opt.flag)
                                .font(.title3)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(opt.zhName)
                                    .font(.subheadline.weight(.medium))
                                    .foregroundStyle(.primary)
                                Text("\(opt.enName) · \(opt.iso)")
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                            }
                            Spacer()
                            Text("+\(opt.callingCode)")
                                .font(.subheadline.weight(.semibold).monospacedDigit())
                                .foregroundStyle(.secondary)
                            if selectedISO == opt.iso {
                                Image(systemName: "checkmark.circle.fill")
                                    .foregroundStyle(Color.accentColor)
                            }
                        }
                        .padding(.vertical, 2)
                    }
                }
            }
            .searchable(text: $query, prompt: "搜索国家名、英文、简写或区号（如 美国 / +63）")
            .navigationTitle("选择国家 / 地区")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") { dismiss() }
                }
            }
        }
    }
}
