import SwiftUI
import SwiftData
import CoreLogic

// Every month of the selected space, a page at a time; the Dashboard shows the latest six.
struct MonthHistoryView: View {
    let scope: SpaceScope
    @Environment(\.modelContext) private var ctx
    @State private var months: [DashboardModel.MonthBar] = []
    @State private var hasMore = false

    private static let pageSize = 12

    private func page(skipping: Int, limit: Int) -> (months: [DashboardModel.MonthBar], hasMore: Bool) {
        let cycle = CoreLogic.Spaces.cycle(for: scope.current, usual: CycleSettings.current)
        guard let currentId = scope.currentId, let defaultId = scope.defaultId,
              let page = try? CoreLogic.Dashboard.flowHistory(
                spaceId: currentId, defaultSpaceId: defaultId, skipping: skipping, limit: limit,
                now: .now, cycle: cycle, in: ctx)
        else { return ([], false) }
        return (DashboardModel.bars(page.months, cycle: cycle), page.hasMore)
    }

    // Keeps as many months as were already loaded, so the scroll position survives.
    private func reload() {
        (months, hasMore) = page(skipping: 0, limit: max(months.count, Self.pageSize))
    }

    private func loadMore() {
        let next = page(skipping: months.count, limit: Self.pageSize)
        months += next.months
        hasMore = next.hasMore
    }

    // Pay cycles are labelled by day and month only, so the year has to come from the section.
    private var years: [(year: Int, months: [DashboardModel.MonthBar])] {
        var utc = Calendar(identifier: .gregorian)
        utc.timeZone = TimeZone(identifier: "UTC")!
        return Dictionary(grouping: months) { utc.component(.year, from: $0.id) }
            .sorted { $0.key > $1.key }
            .map { (year: $0.key, months: $0.value) }
    }

    var body: some View {
        List {
            ForEach(years, id: \.year) { group in
                Section {
                    MonthFlowColumns()
                    ForEach(group.months) { m in
                        MonthFlowRow(month: m, isCurrent: m.id == months.first?.id)
                    }
                } header: {
                    Text(String(group.year)).displaySectionHeader()
                }
            }
            if hasMore {
                ProgressView()
                    .frame(maxWidth: .infinity)
                    .listRowBackground(Color.clear)
                    // A new row per page, so it loads again even when it never left the screen.
                    .id(months.count)
                    .onAppear { loadMore() }
            }
        }
        .scrollEdgeEffectStyle(.soft, for: .all)
        .navigationTitle("By month")
        .navigationBarTitleDisplayMode(.inline)
        .task(id: scope.currentId) { reload() }
        .reloadOnModelChange { reload() }
    }
}
