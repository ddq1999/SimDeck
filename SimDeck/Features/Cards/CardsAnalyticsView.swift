import SwiftUI
import Charts
import UniformTypeIdentifiers

private struct BillsCSVTransferable: Transferable {
    let csvText: String

    static var transferRepresentation: some TransferRepresentation {
        DataRepresentation(exportedContentType: .commaSeparatedText) { item in
            Data(item.csvText.utf8)
        }
    }
}

struct CardsAnalyticsView: View {
    let cards: [SimCardRecord]
    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject private var container: AppContainer

    enum AnalyticsTab: String, CaseIterable, Identifiable {
        case calendar = "保号日历"
        case bills = "账单统计"

        var id: String { rawValue }
    }

    enum BillPeriod: String, CaseIterable, Identifiable {
        case thisMonth = "本月"
        case thisYear = "本年"
        case allTime = "全部"

        var id: String { rawValue }
    }

    @State private var activeTab: AnalyticsTab = .calendar
    @State private var displayedMonth: Date = Calendar.current.startOfDay(for: Date())
    @State private var selectedDay: Date? = Calendar.current.startOfDay(for: Date())
    @State private var billPeriod: BillPeriod = .thisYear
    @State private var selectedCurrency: String = ""

    @ObservedObject private var privacyManager = PrivacyManager.shared
    @ObservedObject private var visualStore = CardVisualStore.shared

    private let calendar: Calendar = {
        var cal = Calendar.current
        cal.firstWeekday = 2 // Monday
        return cal
    }()

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                Picker("视图", selection: $activeTab) {
                    ForEach(AnalyticsTab.allCases) { tab in
                        Text(tab.rawValue).tag(tab)
                    }
                }
                .pickerStyle(.segmented)
                .padding(.horizontal)
                .padding(.vertical, 10)
                .background(Color(.systemGroupedBackground))

                if activeTab == .calendar {
                    calendarContent
                } else {
                    billsContent
                }
            }
            .background(Color(.systemGroupedBackground))
            .navigationTitle(activeTab.rawValue)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { dismiss() }
                }
            }
            .onAppear {
                if selectedCurrency.isEmpty {
                    selectedCurrency = availableCurrencies.first ?? "CNY"
                }
            }
            .onChange(of: container.selectedTab) { _, _ in
                dismiss()
            }
        }
    }

    // MARK: - Keep-Alive Calendar

    private var expiryByDay: [Date: [SimCardRecord]] {
        var map: [Date: [SimCardRecord]] = [:]
        for card in cards {
            guard let expiry = card.expiryDate else { continue }
            let day = calendar.startOfDay(for: expiry)
            map[day, default: []].append(card)
        }
        return map
    }

    private var monthInterval: DateInterval {
        calendar.dateInterval(of: .month, for: displayedMonth) ?? DateInterval(start: displayedMonth, duration: 30 * 86400)
    }

    private var monthTitle: String {
        let fmt = DateFormatter()
        fmt.locale = Locale(identifier: "zh_CN")
        fmt.dateFormat = "yyyy年M月"
        return fmt.string(from: displayedMonth)
    }

    private var monthDays: [Date?] {
        let start = monthInterval.start
        guard let range = calendar.range(of: .day, in: .month, for: start) else { return [] }
        let weekday = calendar.component(.weekday, from: start)
        // Monday-based leading empty cells: Mon=2 -> 0, Tue=3 -> 1, ..., Sun=1 -> 6
        let leading = (weekday + 5) % 7
        var result: [Date?] = Array(repeating: nil, count: leading)
        for day in range {
            if let date = calendar.date(byAdding: .day, value: day - 1, to: start) {
                result.append(calendar.startOfDay(for: date))
            }
        }
        while result.count % 7 != 0 {
            result.append(nil)
        }
        return result
    }

    private var cardsForDisplayedMonth: [SimCardRecord] {
        let start = monthInterval.start
        let end = monthInterval.end
        return cards
            .filter { card in
                guard let d = card.expiryDate else { return false }
                return d >= start && d < end
            }
            .sorted { ($0.expiryDate ?? .distantFuture) < ($1.expiryDate ?? .distantFuture) }
    }

    private var upcomingCards: [SimCardRecord] {
        cards
            .filter { card in
                guard let days = card.daysUntilExpiry else { return false }
                return days <= 60
            }
            .sorted { ($0.daysUntilExpiry ?? Int.max) < ($1.daysUntilExpiry ?? Int.max) }
    }

    private var calendarContent: some View {
        let byDay = expiryByDay
        let monthCards = cardsForDisplayedMonth
        let upcoming = upcomingCards
        return ScrollView {
            SimDeckAdaptiveContainer(maxWidth: 820) {
                VStack(alignment: .leading, spacing: 16) {
                    // Month card
                    VStack(spacing: 12) {
                        HStack {
                            Button {
                                shiftMonth(-1)
                            } label: {
                                Image(systemName: "chevron.left")
                                    .font(.subheadline.weight(.semibold))
                                    .frame(width: 32, height: 32)
                                    .background(Color(.tertiarySystemFill))
                                    .clipShape(Circle())
                            }

                            Spacer()

                            VStack(spacing: 2) {
                                Text(monthTitle)
                                    .font(.headline)
                                if !monthCards.isEmpty {
                                    Text("本月到期 \(monthCards.count) 张")
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                }
                            }

                            Spacer()

                            HStack(spacing: 8) {
                                Button("今天") {
                                    let today = calendar.startOfDay(for: Date())
                                    displayedMonth = today
                                    selectedDay = today
                                }
                                .font(.caption.weight(.semibold))
                                .padding(.horizontal, 10)
                                .padding(.vertical, 6)
                                .background(Color.accentColor.opacity(0.12))
                                .clipShape(Capsule())

                                Button {
                                    shiftMonth(1)
                                } label: {
                                    Image(systemName: "chevron.right")
                                        .font(.subheadline.weight(.semibold))
                                        .frame(width: 32, height: 32)
                                        .background(Color(.tertiarySystemFill))
                                        .clipShape(Circle())
                                }
                            }
                        }

                        // Weekday headers
                        let weekdays = ["一", "二", "三", "四", "五", "六", "日"]
                        LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 4), count: 7), spacing: 6) {
                            ForEach(weekdays, id: \.self) { wd in
                                Text(wd)
                                    .font(.caption2.weight(.semibold))
                                    .foregroundStyle(.secondary)
                                    .frame(maxWidth: .infinity)
                            }

                            ForEach(Array(monthDays.enumerated()), id: \.offset) { _, date in
                                if let date {
                                    dayCell(date, dayCards: byDay[date] ?? [])
                                } else {
                                    Color.clear.frame(height: 44)
                                }
                            }
                        }

                        HStack(spacing: 14) {
                            legendDot(color: .red, text: "已过期")
                            legendDot(color: .orange, text: "30天内")
                            legendDot(color: .green, text: "安全")
                            Spacer()
                        }
                        .padding(.top, 2)
                    }
                    .padding(14)
                    .background(Color(.secondarySystemGroupedBackground))
                    .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))

                    // Selected day cards
                    if let day = selectedDay, let dayCards = byDay[day], !dayCards.isEmpty {
                        sectionHeader("\(day.formatted(date: .abbreviated, time: .omitted)) 到期 (\(dayCards.count))")
                        VStack(spacing: 10) {
                            ForEach(dayCards) { card in
                                cardExpiryRow(card)
                            }
                        }
                    }

                    // Upcoming 60-day list
                    sectionHeader("近期与已过期清单（60天内）")
                    if upcoming.isEmpty {
                        VStack(spacing: 8) {
                            Image(systemName: "checkmark.seal.fill")
                                .font(.title2)
                                .foregroundStyle(.green)
                            Text("60 天内没有需要保号的卡片")
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 24)
                        .background(Color(.secondarySystemGroupedBackground))
                        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                    } else {
                        VStack(spacing: 10) {
                            ForEach(upcoming) { card in
                                cardExpiryRow(card)
                            }
                        }
                    }
                }
                .padding()
            }
        }
    }

    private func dayCell(_ date: Date, dayCards: [SimCardRecord]) -> some View {
        let dayNum = calendar.component(.day, from: date)
        let isToday = calendar.isDateInToday(date)
        let isSelected = selectedDay.map { calendar.isDate($0, inSameDayAs: date) } ?? false

        return Button {
            selectedDay = date
        } label: {
            VStack(spacing: 4) {
                Text("\(dayNum)")
                    .font(.subheadline.weight(isToday || isSelected ? .bold : .regular).monospacedDigit())
                    .foregroundStyle(isSelected ? Color.white : (isToday ? Color.accentColor : Color.primary))
                HStack(spacing: 3) {
                    ForEach(Array(dayCards.prefix(3).enumerated()), id: \.offset) { _, card in
                        Circle()
                            .fill(isSelected ? Color.white : dotColor(for: card))
                            .frame(width: 5, height: 5)
                    }
                }
                .frame(height: 6)
            }
            .frame(maxWidth: .infinity)
            .frame(height: 44)
            .background(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(isSelected ? Color.accentColor : (isToday ? Color.accentColor.opacity(0.10) : Color.clear))
            )
        }
        .buttonStyle(.plain)
    }

    private func cardExpiryRow(_ card: SimCardRecord) -> some View {
        let iso = CountryCardTheme.resolveISO(countryCode: card.countryCode, phone: card.phoneNumber, iccid: card.iccid)
        let flag = iso.map { CountryLookup.flag(forISO: $0) } ?? "🌐"
        let days = card.daysUntilExpiry
        let badgeColor = dotColor(for: card)
        let _ = visualStore.revision
        let isMasked = privacyManager.isPrivacyMaskEnabled || visualStore.isPhoneMasked(for: card.id)
        let phone = isMasked
            ? CountryCardTheme.maskPhoneNumber(card.phoneNumber)
            : card.phoneNumber

        return NavigationLink(destination: CardDetailView(card: card)) {
            HStack(spacing: 12) {
                Text(flag)
                    .font(.title2)
                    .frame(width: 38, height: 38)
                    .background(Color(.tertiarySystemFill))
                    .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))

                VStack(alignment: .leading, spacing: 3) {
                    Text(card.nickname)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                    HStack(spacing: 6) {
                        if !card.carrier.isEmpty {
                            Text(card.carrier)
                                .lineLimit(1)
                        }
                        if !phone.isEmpty {
                            Text(phone)
                                .monospacedDigit()
                                .lineLimit(1)
                        }
                    }
                    .font(.caption)
                    .foregroundStyle(.secondary)
                }

                Spacer()

                VStack(alignment: .trailing, spacing: 2) {
                    if let days {
                        Text(days < 0 ? "已过期 \(-days)天" : (days == 0 ? "今天到期" : "剩 \(days)天"))
                            .font(.caption.weight(.bold).monospacedDigit())
                            .foregroundStyle(badgeColor)
                    }
                    if let expiry = card.expiryDate {
                        Text(expiry.formatted(date: .abbreviated, time: .omitted))
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                }
            }
            .padding(12)
            .background(Color(.secondarySystemGroupedBackground))
            .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        }
        .buttonStyle(.plain)
    }

    private func dotColor(for card: SimCardRecord) -> Color {
        guard let days = card.daysUntilExpiry else { return .secondary }
        if days < 0 { return .red }
        if days <= 30 { return .orange }
        return .green
    }

    private func legendDot(color: Color, text: String) -> some View {
        HStack(spacing: 4) {
            Circle().fill(color).frame(width: 7, height: 7)
            Text(text).font(.caption2).foregroundStyle(.secondary)
        }
    }

    private func shiftMonth(_ delta: Int) {
        if let next = calendar.date(byAdding: .month, value: delta, to: displayedMonth) {
            displayedMonth = next
            selectedDay = nil
        }
    }

    // MARK: - Bills Analytics

    private var allBills: [(card: SimCardRecord, bill: CardBillRecord)] {
        cards.flatMap { card in
            card.bills.map { (card: card, bill: $0) }
        }
    }

    private var filteredBills: [(card: SimCardRecord, bill: CardBillRecord)] {
        let now = Date()
        let result: [(card: SimCardRecord, bill: CardBillRecord)]
        switch billPeriod {
        case .thisMonth:
            result = allBills.filter { calendar.isDate($0.bill.date, equalTo: now, toGranularity: .month) }
        case .thisYear:
            result = allBills.filter { calendar.isDate($0.bill.date, equalTo: now, toGranularity: .year) }
        case .allTime:
            result = allBills
        }
        return result.sorted { $0.bill.date > $1.bill.date }
    }

    private func totalsByCurrency(from bills: [(card: SimCardRecord, bill: CardBillRecord)]) -> [(currency: String, total: Double, count: Int)] {
        let grouped = Dictionary(grouping: bills) { $0.bill.currency.uppercased() }
        return grouped.map { cur, items in
            (currency: cur, total: items.reduce(0) { $0 + $1.bill.amount }, count: items.count)
        }
        .sorted { $0.total > $1.total }
    }

    private var availableCurrencies: [String] {
        let list = totalsByCurrency(from: filteredBills).map(\.currency)
        return list.isEmpty ? Array(Set(allBills.map { $0.bill.currency.uppercased() })).sorted() : list
    }

    private struct ChartEntry: Identifiable {
        let id: String
        let label: String
        let monthDate: Date?
        let amount: Double
    }

    private func monthlySeries(from bills: [(card: SimCardRecord, bill: CardBillRecord)], currency: String) -> [ChartEntry] {
        let items = bills.filter { $0.bill.currency.uppercased() == currency }
        let grouped = Dictionary(grouping: items) { item -> Date in
            let comps = calendar.dateComponents([.year, .month], from: item.bill.date)
            return calendar.date(from: comps) ?? item.bill.date
        }
        let distinctYears = Set(grouped.keys.map { calendar.component(.year, from: $0) }).count
        let fmt = DateFormatter()
        fmt.dateFormat = distinctYears > 1 ? "yy/MM" : "M月"
        return grouped.keys.sorted().map { monthDate in
            let sum = (grouped[monthDate] ?? []).reduce(0) { $0 + $1.bill.amount }
            let label = fmt.string(from: monthDate)
            return ChartEntry(id: String(monthDate.timeIntervalSince1970), label: label, monthDate: monthDate, amount: sum)
        }
    }

    private func byCardSeries(from bills: [(card: SimCardRecord, bill: CardBillRecord)], currency: String) -> [ChartEntry] {
        let items = bills.filter { $0.bill.currency.uppercased() == currency }
        let grouped = Dictionary(grouping: items) { $0.card.id }
        var nameCounts: [String: Int] = [:]
        for list in grouped.values {
            if let name = list.first?.card.nickname {
                nameCounts[name, default: 0] += 1
            }
        }
        return grouped.compactMap { id, list in
            guard let card = list.first?.card else { return nil }
            let base = card.nickname
            let label: String
            if (nameCounts[base] ?? 0) > 1 {
                let tail = card.iccid.count >= 4 ? "…\(card.iccid.suffix(4))" : "#\(id.uuidString.prefix(4))"
                label = "\(base) (\(tail))"
            } else {
                label = base
            }
            return ChartEntry(id: id.uuidString, label: label, monthDate: nil, amount: list.reduce(0) { $0 + $1.bill.amount })
        }
        .sorted { $0.amount > $1.amount }
    }

    private var billsContent: some View {
        let bills = filteredBills
        let totals = totalsByCurrency(from: bills)
        let activeCurrency = (selectedCurrency.isEmpty || !totals.contains(where: { $0.currency == selectedCurrency }))
            ? (totals.first?.currency ?? "CNY")
            : selectedCurrency
        let currencyBills = bills.filter { $0.bill.currency.uppercased() == activeCurrency }
        let mSeries = monthlySeries(from: bills, currency: activeCurrency)
        let cSeries = byCardSeries(from: bills, currency: activeCurrency)

        return ScrollView {
            SimDeckAdaptiveContainer(maxWidth: 820) {
                VStack(alignment: .leading, spacing: 16) {
                    Picker("统计周期", selection: $billPeriod) {
                        ForEach(BillPeriod.allCases) { p in
                            Text(p.rawValue).tag(p)
                        }
                    }
                    .pickerStyle(.segmented)

                    if totals.isEmpty {
                        ContentUnavailableView(
                            "暂无账单记录",
                            systemImage: "chart.bar.xaxis",
                            description: Text("在任意卡片详情页中添加充值或保号消费账单，即可在此查看统计。")
                        )
                        .padding(.vertical, 30)
                    } else {
                        // Currency totals strip
                        ScrollView(.horizontal, showsIndicators: false) {
                            HStack(spacing: 12) {
                                ForEach(totals, id: \.currency) { item in
                                    let isSelected = activeCurrency == item.currency
                                    Button {
                                        selectedCurrency = item.currency
                                    } label: {
                                        VStack(alignment: .leading, spacing: 4) {
                                            Text("\(item.currency) · \(item.count)笔")
                                                .font(.caption.weight(.semibold))
                                                .foregroundStyle(isSelected ? Color.white.opacity(0.85) : .secondary)
                                            Text(String(format: "%.2f", item.total))
                                                .font(.title2.weight(.bold).monospacedDigit())
                                                .foregroundStyle(isSelected ? .white : .primary)
                                        }
                                        .padding(.horizontal, 16)
                                        .padding(.vertical, 12)
                                        .background(isSelected ? Color.accentColor : Color(.secondarySystemGroupedBackground))
                                        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                                    }
                                    .buttonStyle(.plain)
                                }
                            }
                        }

                        // Monthly chart
                        if !mSeries.isEmpty {
                            VStack(alignment: .leading, spacing: 10) {
                                Text("按月趋势（\(activeCurrency)）")
                                    .font(.subheadline.weight(.semibold))
                                Chart(mSeries) { entry in
                                    BarMark(
                                        x: .value("月份", entry.label),
                                        y: .value("金额", entry.amount)
                                    )
                                    .foregroundStyle(Color.accentColor.gradient)
                                    .cornerRadius(6)
                                }
                                .frame(height: 180)
                            }
                            .padding(14)
                            .background(Color(.secondarySystemGroupedBackground))
                            .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
                        }

                        // By-card chart
                        if !cSeries.isEmpty {
                            VStack(alignment: .leading, spacing: 10) {
                                Text("按卡片分布（\(activeCurrency)）")
                                    .font(.subheadline.weight(.semibold))
                                Chart(cSeries) { entry in
                                    BarMark(
                                        x: .value("金额", entry.amount),
                                        y: .value("卡片", entry.label)
                                    )
                                    .foregroundStyle(Color.teal.gradient)
                                    .cornerRadius(5)
                                }
                                .frame(height: max(120, CGFloat(cSeries.count) * 34))
                            }
                            .padding(14)
                            .background(Color(.secondarySystemGroupedBackground))
                            .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
                        }

                        // Recent bill list (consistent with selected currency)
                        HStack {
                            sectionHeader("明细记录（\(activeCurrency) · \(currencyBills.count)）")
                            Spacer()
                            if let csv = makeBillsCSVTransferable(from: currencyBills) {
                                ShareLink(
                                    item: csv,
                                    preview: SharePreview("SimDeck_Bills_\(activeCurrency).csv", image: Image(systemName: "tablecells"))
                                ) {
                                    Label("导出 CSV", systemImage: "square.and.arrow.up")
                                        .font(.caption.weight(.semibold))
                                }
                            }
                        }
                        VStack(spacing: 8) {
                            ForEach(currencyBills, id: \.bill.id) { item in
                                HStack(spacing: 12) {
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(item.bill.title)
                                            .font(.subheadline.weight(.medium))
                                        Text("\(item.card.nickname) · \(item.bill.date.formatted(date: .abbreviated, time: .omitted))")
                                            .font(.caption)
                                            .foregroundStyle(.secondary)
                                    }
                                    Spacer()
                                    Text(String(format: "%.2f %@", item.bill.amount, item.bill.currency))
                                        .font(.subheadline.weight(.semibold).monospacedDigit())
                                }
                                .padding(12)
                                .background(Color(.secondarySystemGroupedBackground))
                                .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                            }
                        }
                    }
                }
                .padding()
            }
        }
    }

    private func sectionHeader(_ text: String) -> some View {
        Text(text)
            .font(.subheadline.weight(.semibold))
            .foregroundStyle(.secondary)
            .padding(.horizontal, 2)
    }

    private func makeBillsCSVTransferable(from bills: [(card: SimCardRecord, bill: CardBillRecord)]) -> BillsCSVTransferable? {
        guard !bills.isEmpty else { return nil }
        func esc(_ s: String) -> String {
            let escaped = s.replacingOccurrences(of: "\"", with: "\"\"")
            return "\"\(escaped)\""
        }
        let fmt = ISO8601DateFormatter()
        var lines = ["日期,卡片昵称,运营商,国家,项目,金额,币种,备注"]
        for item in bills {
            lines.append([
                esc(fmt.string(from: item.bill.date)),
                esc(item.card.nickname),
                esc(item.card.carrier),
                esc(item.card.countryCode),
                esc(item.bill.title),
                String(format: "%.2f", item.bill.amount),
                esc(item.bill.currency),
                esc(item.bill.notes)
            ].joined(separator: ","))
        }
        return BillsCSVTransferable(csvText: "\u{FEFF}" + lines.joined(separator: "\n"))
    }
}
