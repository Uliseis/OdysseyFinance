import SwiftUI
import SwiftData
import CoreModel

// Reusable category chooser. Caller persists via the onSelect callback (so it works for a
// single tx, a quick swipe, or bulk). Includes an "Uncategorized" option.
struct CategoryPickerView: View {
    let selectedId: UUID?
    let business: Bool
    let onSelect: (CoreModel.Category?) -> Void

    @Query(sort: [SortDescriptor(\CoreModel.Category.name)])
    private var categories: [CoreModel.Category]
    @Environment(\.dismiss) private var dismiss
    @State private var search = ""
    @State private var creating: CategoryEdit?

    private var filtered: [CoreModel.Category] {
        let choices = categories.serving(business: business, keeping: selectedId)
        guard !search.isEmpty else { return choices }
        return choices.filter { $0.name.localizedStandardContains(search) }
    }

    var body: some View {
        NavigationStack {
            List {
                // Section headers, not wording, keep the "no category" option apart from a
                // real category that happens to also be named Uncategorized.
                if search.isEmpty {
                    Section {
                        Button { choose(nil) } label: {
                            row(name: "Uncategorized", color: nil, selected: selectedId == nil)
                        }
                        .tint(.primary)
                    } header: {
                        Text("No category")
                    }
                }
                Section("Categories") {
                    ForEach(filtered) { cat in
                        Button { choose(cat) } label: {
                            row(name: cat.name, color: cat.color, selected: cat.id == selectedId)
                        }
                        .tint(.primary)
                    }
                    Button { creating = CategoryEdit(presetName: search, isBusiness: business, sideFixed: true) } label: {
                        Label(search.isEmpty ? "New Category" : "New Category “\(search)”",
                              systemImage: "plus")
                    }
                }
            }
            .sheet(item: $creating) { CategoryEditView(edit: $0) }
            .searchable(text: $search, prompt: "Category")
            .navigationTitle("Category")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
            }
        }
    }

    private func row(name: String, color: String?, selected: Bool) -> some View {
        HStack(spacing: 12) {
            ColorDot(hex: color)
            Text(name)
            Spacer()
            if selected {
                Image(systemName: "checkmark").foregroundStyle(.tint)
            }
        }
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(selected ? [.isSelected] : [])
    }

    private func choose(_ category: CoreModel.Category?) {
        onSelect(category)
        dismiss()
    }
}

#if DEBUG
#Preview {
    CategoryPickerView(selectedId: nil, business: false) { _ in }
        .modelContainer(PreviewData.container)
}
#endif
