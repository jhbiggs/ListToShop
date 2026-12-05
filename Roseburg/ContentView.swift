//
//  ContentView.swift
//  Roseburg
//
//  Created by Justin Biggs on 3/15/26.
//

import SwiftUI
import SwiftData
import PhotosUI
import VisionKit

struct ContentView: View {

    @Environment(\.modelContext) private var modelContext
    @State private var viewModel: GroceryListViewModel?
    @State private var urlText = ""
    @FocusState private var isURLFieldFocused: Bool
    @State private var collapsedCategories: Set<String> = []
    @State private var showingAddItem = false
    @State private var recipesItem: GroceryItem?
    @State private var timeRecipe: Recipe?
    @State private var recipeToClear: Recipe?
    @State private var showingLibrary = false
    @State private var showingAisles = false
    @State private var showingPhotoRecipe = false

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                urlInputBar
                contentArea
            }
            .navigationTitle("ListToShop")
            .toolbar { toolbarContent }
            // Errors appear over the list, so the list is still there after dismissing.
            .alert(
                "Couldn't add recipe",
                isPresented: Binding(
                    get: { viewModel?.errorMessage != nil },
                    set: { if !$0 { viewModel?.errorMessage = nil } }
                ),
                actions: {
                    Button("OK", role: .cancel) { viewModel?.errorMessage = nil }
                },
                message: {
                    Text(viewModel?.errorMessage ?? "")
                }
            )
            .sheet(isPresented: $showingPhotoRecipe) {
                if let vm = viewModel {
                    PhotoRecipeView(vm: vm)
                }
            }
            .sheet(isPresented: $showingAisles) {
                if let vm = viewModel {
                    AislesView(vm: vm)
                }
            }
            .sheet(isPresented: $showingLibrary) {
                if let vm = viewModel {
                    LibraryView(vm: vm)
                }
            }
            .sheet(isPresented: $showingAddItem) {
                AddItemView(aisleNames: viewModel?.aisleNames ?? IngredientCategorizer.defaultAisleNames) { newItems in
                    for item in newItems {
                        viewModel?.addManualItem(name: item.name, quantity: item.quantity, aisle: item.aisle)
                    }
                }
            }
            .sheet(item: $recipesItem) { item in
                ItemRecipesView(item: item)
                    .presentationDetents([.height(recipesSheetHeight(for: item))])
                    .presentationDragIndicator(.visible)
            }
            .sheet(item: $timeRecipe) { recipe in
                RecipeTimeEditor(recipe: recipe) { minutes in
                    viewModel?.setTime(for: recipe, minutes: minutes)
                }
            }
            .onAppear {
                if viewModel == nil {
                    viewModel = GroceryListViewModel(modelContext: modelContext)
                }
            }
            .onReceive(NotificationCenter.default.publisher(for: .addRecipeFromShareExtension)) { notification in
                if let url = notification.userInfo?["url"] as? String {
                    Task { await viewModel?.addRecipe(url: url) }
                }
            }
        }
    }

    /// Height for the Recipes sheet: nav bar and padding plus one row per recipe, capped so long lists still scroll.
    private func recipesSheetHeight(for item: GroceryItem) -> CGFloat {
        let rows = max(item.recipes.count, 1)
        return min(140 + CGFloat(rows) * 52, 600)
    }

    // MARK: - URL Input

    private var urlInputBar: some View {
        HStack {
            TextField("Paste a recipe URL…", text: $urlText)
                .focused($isURLFieldFocused)
                .textFieldStyle(.roundedBorder)
                .textContentType(.URL)
                #if os(iOS)
                .textInputAutocapitalization(.never)
                #endif
                .autocorrectionDisabled()

            PasteButton(payloadType: String.self) { strings in
                // Clipboard links often arrive as plain text, not as URL items.
                guard let raw = strings.first?.trimmingCharacters(in: .whitespacesAndNewlines),
                      raw.lowercased().hasPrefix("http"),
                      URL(string: raw) != nil else { return }
                urlText = ""
                isURLFieldFocused = false
                Task { await viewModel?.addRecipe(url: raw) }
            }
            .buttonBorderShape(.capsule)

            Button {
                guard !urlText.isEmpty else { return }
                let url = urlText
                urlText = ""
                isURLFieldFocused = false
                Task {
                        await viewModel?.addRecipe(url: url)
                }
            } label: {
                Label("Add", systemImage: "plus.circle.fill")
            }
            .buttonStyle(.borderedProminent)
            .disabled(urlText.isEmpty || (viewModel?.isLoading ?? false))
        }
        .padding()
    }

    // MARK: - Content Area

    @ViewBuilder
    private var contentArea: some View {
        if let vm = viewModel {
            if vm.isLoading {
                ProgressView("Fetching & categorizing…")
                    .padding()
                Spacer()
            } else if vm.groceryItems.isEmpty {
                ContentUnavailableView(
                    "No Groceries Yet",
                    systemImage: "cart",
                    description: Text("Paste a recipe URL above to get started.")
                )
            } else {
                groceryList(vm: vm)
            }
        }
    }

    // MARK: - Grocery List

    private func groceryList(vm: GroceryListViewModel) -> some View {
        List {
            ForEach(vm.itemsByCategory, id: \.category) { section in
                Section {
                    DisclosureGroup(
                        isExpanded: Binding(
                            get: { !collapsedCategories.contains(section.category) },
                            set: { isExpanded in
                                if isExpanded {
                                    collapsedCategories.remove(section.category)
                                } else {
                                    collapsedCategories.insert(section.category)
                                }
                            }
                        )
                    ) {
                        ForEach(section.items) { item in
                            groceryRow(item: item, vm: vm)
                                .swipeActions {
                                    Button(role: .destructive) {
                                        vm.deleteItem(item)
                                    } label: {
                                        Label("Delete", systemImage: "trash")
                                    }
                                }
                        }
                    } label: {
                        HStack {
                            Text(section.category)
                                .font(.headline)
                                .strikethrough(section.items.allSatisfy(\.isChecked))
                                .foregroundStyle(section.items.allSatisfy(\.isChecked) ? .secondary : .primary)
                            Spacer()
                            Text("\(section.items.count)")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
            }

            if !vm.recipes.isEmpty {
                timingSection(vm: vm)
                recipesSection(vm: vm)
            }
        }
    }

    // MARK: - Grocery Row

    private func groceryRow(item: GroceryItem, vm: GroceryListViewModel) -> some View {
        HStack {
            Button {
                vm.toggleItem(item)
            } label: {
                Image(systemName: item.isChecked ? "checkmark.circle.fill" : "circle")
                    .foregroundStyle(item.isChecked ? .green : .secondary)
            }
            .buttonStyle(.plain)

            VStack(alignment: .leading) {
                Text(item.name)
                    .strikethrough(item.isChecked)
                    .foregroundStyle(item.isChecked ? .secondary : .primary)
                if !item.quantity.isEmpty {
                    Text(item.quantity)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            Spacer()

            Button("Recipes") {
                recipesItem = item
            }
            .font(.caption)
            .buttonStyle(.borderless)
        }
        .contentShape(Rectangle())
        .onTapGesture {
            vm.toggleItem(item)
        }
        .contextMenu {
            Menu("Change Aisle") {
                ForEach(vm.aisles) { aisle in
                    Button {
                        vm.setCategory(item, to: aisle.name)
                    } label: {
                        Label(aisle.name, systemImage: aisle.name == item.aisle ? "checkmark" : "circle")
                    }
                }
            }
        }
    }

    // MARK: - Timing

    /// Target meal time, stored as a time interval so @AppStorage can keep it between launches.
    /// Zero means the user hasn't set one yet, so 6:00 PM is used.
    @AppStorage("targetMealTime") private var targetMealTimeInterval: Double = 0

    private var mealTimeBinding: Binding<Date> {
        Binding(
            get: {
                targetMealTimeInterval == 0
                    ? (Calendar.current.date(bySettingHour: 18, minute: 0, second: 0, of: .now) ?? .now)
                    : Date(timeIntervalSinceReferenceDate: targetMealTimeInterval)
            },
            set: { targetMealTimeInterval = $0.timeIntervalSinceReferenceDate }
        )
    }

    private func timingSection(vm: GroceryListViewModel) -> some View {
        Section {
            DatePicker("Meal time", selection: mealTimeBinding, displayedComponents: .hourAndMinute)
            if let start = vm.startCookingBy(mealTime: mealTimeBinding.wrappedValue) {
                LabeledContent("Start cooking by") {
                    Text(start.formatted(date: .omitted, time: .shortened))
                        .fontWeight(.semibold)
                }
            }
        } header: {
            Text("Timing")
        } footer: {
            Text("Each recipe is timed to finish at the meal time. Recipes without a listed cook time are left out.")
        }
    }

    @ViewBuilder
    private func timingLabel(for recipe: Recipe, vm: GroceryListViewModel) -> some View {
        if let minutes = recipe.totalMinutes,
           let start = vm.suggestedStart(for: recipe, mealTime: mealTimeBinding.wrappedValue) {
            Text("Start \(start.formatted(date: .omitted, time: .shortened)) · \(recipe.timeIsEstimated ? "about " : "")\(Self.durationText(minutes))")
                .font(.subheadline)
                .foregroundStyle(.tint)
        } else {
            Text("No cook time listed")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    static func durationText(_ minutes: Int) -> String {
        let hours = minutes / 60
        let remainder = minutes % 60
        if hours == 0 { return "\(remainder) min" }
        if remainder == 0 { return "\(hours) hr" }
        return "\(hours) hr \(remainder) min"
    }

    // MARK: - Recipes Section

    private func recipesSection(vm: GroceryListViewModel) -> some View {
        Section("Recipes") {
            ForEach(vm.recipes) { recipe in
                NavigationLink(destination: RecipeDetailView(recipe: recipe)) {
                    VStack(alignment: .leading) {
                        Text(recipe.title)
                            .font(.headline)
                        timingLabel(for: recipe, vm: vm)
                        Text(recipe.url)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }
                .contextMenu {
                    if recipe.totalMinutes == nil {
                        Button {
                            Task { await vm.estimateTime(for: recipe) }
                        } label: {
                            Label("Estimate Time", systemImage: "sparkles")
                        }
                    }
                    Button {
                        timeRecipe = recipe
                    } label: {
                        Label("Set Cook Time…", systemImage: "clock")
                    }
                    Button(role: .destructive) {
                        recipeToClear = recipe
                    } label: {
                        Label("Clear Recipe…", systemImage: "trash")
                    }
                }
                .swipeActions {
                    Button(role: .destructive) {
                        recipeToClear = recipe
                    } label: {
                        Label("Clear", systemImage: "trash")
                    }
                }
            }
        }
        .confirmationDialog(
            "Clear this recipe?",
            isPresented: Binding(
                get: { recipeToClear != nil },
                set: { if !$0 { recipeToClear = nil } }
            ),
            presenting: recipeToClear
        ) { recipe in
            Button("Clear \(recipe.title)", role: .destructive) {
                vm.clearRecipe(recipe)
                recipeToClear = nil
            }
        } message: { recipe in
            Text("Moves \(recipe.title) to your Library, where you can add it back. Items only it needs come off the list. Shared items keep the amounts from the other recipes.")
        }
    }

    // MARK: - Toolbar

    @ToolbarContentBuilder
    private var toolbarContent: some ToolbarContent {
        ToolbarItem(placement: .topBarTrailing) {
            Button {
                showingAddItem = true
            } label: {
                Label("Add Item", systemImage: "plus")
            }
        }
        ToolbarItem(placement: .topBarTrailing) {
            Menu {
                Button {
                    showingLibrary = true
                } label: {
                    Label("Library", systemImage: "books.vertical")
                }
                Button {
                    showingAisles = true
                } label: {
                    Label("Edit Aisles", systemImage: "tag")
                }
                Button {
                    showingPhotoRecipe = true
                } label: {
                    Label("Add from Photos", systemImage: "camera")
                }
                if let vm = viewModel, !vm.groceryItems.isEmpty {
                    let allCategories = Set(vm.itemsByCategory.map(\.category))
                    let allCollapsed = allCategories.isSubset(of: collapsedCategories)
                    Button {
                        withAnimation {
                            if allCollapsed {
                                collapsedCategories.removeAll()
                            } else {
                                collapsedCategories = allCategories
                            }
                        }
                    } label: {
                        Label(allCollapsed ? "Expand All" : "Collapse All",
                              systemImage: allCollapsed ? "chevron.down" : "chevron.up")
                    }
                }
            } label: {
                Label("More", systemImage: "ellipsis.circle")
            }
        }
        if let vm = viewModel, !vm.groceryItems.isEmpty {
            ToolbarItem(placement: .bottomBar) {
                ShareLink(item: vm.checklistText, subject: Text("Grocery List")) {
                    Label("Share Checklist", systemImage: "square.and.arrow.up")
                }
            }
            ToolbarItem(placement: .cancellationAction) {
                Button("Clear All", role: .destructive) {
                    vm.clearAll()
                }
            }
        }
        if let vm = viewModel, vm.groceryItems.contains(where: { $0.isChecked }) {
            ToolbarItem(placement: .confirmationAction) {
                Button("Clear Checked") {
                    vm.clearChecked()
                }
            }
        }
    }
}

// MARK: - Add Item Sheet

struct AddItemView: View {
    /// The user's aisles, in shopping order.
    let aisleNames: [String]
    let onAdd: ([NewGroceryItem]) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var name = ""
    @State private var quantity = ""
    @State private var pickedAisle: String?
    @State private var isSorting = false

    /// Non-empty lines typed into the name field.
    private var lines: [String] {
        name.split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
    }

    /// Aisle guessed from the first typed line, used until the user picks one.
    private var guessedAisle: String {
        guard let first = lines.first else { return "Other" }
        return IngredientCategorizer.categorizeWithKeywords([first]).first?.category ?? "Other"
    }

    /// Builds the items to add. A single line keeps the typed quantity. A pasted list is
    /// cleaned of bullets and checkboxes, then sorted into aisles (on-device model when available).
    private func buildItems() async -> [NewGroceryItem] {
        if lines.count <= 1 {
            guard let line = lines.first else { return [] }
            let guessed = IngredientCategorizer.categorizeWithKeywords([line]).first?.category ?? "Other"
            return [NewGroceryItem(
                name: line,
                quantity: quantity.trimmingCharacters(in: .whitespacesAndNewlines),
                aisle: pickedAisle ?? guessed
            )]
        }

        let cleaned = lines.map(Self.stripListMarkers).filter { !$0.isEmpty }
        let sorted = await IngredientCategorizer.sortList(cleaned, aisles: aisleNames)
        return sorted.map { entry in
            NewGroceryItem(name: entry.name, quantity: entry.quantity, aisle: pickedAisle ?? entry.category)
        }
    }

    private func submit() async {
        isSorting = true
        let items = await buildItems()
        isSorting = false
        onAdd(items)
        dismiss()
    }

    /// Removes bullets, checkboxes, and "1." numbering that people paste from lists.
    private static func stripListMarkers(_ line: String) -> String {
        var s = line.trimmingCharacters(in: .whitespaces)
        s = s.replacingOccurrences(of: #"^(\[[ xX]?\]|☐|☑|✅|[-•*·▪●])\s*"#, with: "", options: .regularExpression)
        s = s.replacingOccurrences(of: #"^\d+[.)]\s+"#, with: "", options: .regularExpression)
        return s.trimmingCharacters(in: .whitespaces)
    }

    private var aisleBinding: Binding<String> {
        Binding(
            get: { pickedAisle ?? guessedAisle },
            set: { pickedAisle = $0 }
        )
    }

    private var canAdd: Bool {
        !lines.isEmpty
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("Item (e.g. Paper towels)", text: $name, axis: .vertical)
                        .lineLimit(1...8)
                    if lines.count <= 1 {
                        TextField("Quantity (optional)", text: $quantity)
                    }
                } footer: {
                    Text("Paste a list with one item per line. Items are sorted into aisles automatically.")
                }

                Section {
                    Picker("Aisle", selection: aisleBinding) {
                        ForEach(aisleNames, id: \.self) { name in
                            Text(name).tag(name)
                        }
                    }
                }
            }
            .navigationTitle("Add Item")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button {
                        Task { await submit() }
                    } label: {
                        if isSorting {
                            ProgressView()
                        } else {
                            Text("Add")
                        }
                    }
                    .disabled(!canAdd || isSorting)
                }
            }
        }
        .presentationDetents([.medium, .large])
    }
}

/// One item produced by the Add Item sheet, before it is merged into the list.
struct NewGroceryItem {
    let name: String
    let quantity: String
    let aisle: String
}

// MARK: - Item Recipes Sheet

/// Shows which recipes call for a grocery item.
struct ItemRecipesView: View {
    let item: GroceryItem

    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
                if item.recipes.isEmpty {
                    Text("Added by hand, not from a recipe.")
                        .foregroundStyle(.secondary)
                } else {
                    Section("Used in") {
                        ForEach(item.recipes.sorted { $0.dateAdded > $1.dateAdded }) { recipe in
                            NavigationLink(destination: RecipeDetailView(recipe: recipe)) {
                                Text(recipe.title)
                            }
                        }
                    }
                }
            }
            .navigationTitle(item.name)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
        }
    }
}

// MARK: - Recipe Time Sheet

/// Lets the user type in or correct how long a recipe takes.
struct RecipeTimeEditor: View {
    let recipe: Recipe
    let onSave: (Int?) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var hours: Int
    @State private var minutes: Int

    init(recipe: Recipe, onSave: @escaping (Int?) -> Void) {
        self.recipe = recipe
        self.onSave = onSave
        let total = recipe.totalMinutes ?? 0
        _hours = State(initialValue: total / 60)
        _minutes = State(initialValue: total % 60)
    }

    private var totalMinutes: Int {
        hours * 60 + minutes
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Stepper("Hours: \(hours)", value: $hours, in: 0...24)
                    Stepper("Minutes: \(minutes)", value: $minutes, in: 0...59)
                } footer: {
                    Text("Total time to make \(recipe.title), from prep to finished dish.")
                }

                if recipe.totalMinutes != nil {
                    Section {
                        Button("Clear Time", role: .destructive) {
                            onSave(nil)
                            dismiss()
                        }
                    }
                }
            }
            .navigationTitle("Cook Time")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") {
                        onSave(totalMinutes)
                        dismiss()
                    }
                    .disabled(totalMinutes == 0)
                }
            }
        }
        .presentationDetents([.medium])
    }
}

// MARK: - Aisles

/// The user's aisles. Drag to match the layout of your store. Add, rename, or delete as needed.
struct AislesView: View {
    let vm: GroceryListViewModel

    @Environment(\.dismiss) private var dismiss
    @State private var newName = ""
    @State private var renaming: Aisle?
    @State private var message: String?

    var body: some View {
        NavigationStack {
            List {
                Section {
                    ForEach(vm.aisles) { aisle in
                        Button {
                            renaming = aisle
                        } label: {
                            Text(aisle.name)
                                .foregroundStyle(.primary)
                        }
                    }
                    .onMove { source, destination in
                        vm.moveAisles(from: source, to: destination)
                    }
                    .onDelete { offsets in
                        let targets = offsets.map { vm.aisles[$0] }
                        targets.forEach { vm.deleteAisle($0) }
                    }
                } header: {
                    Text("Aisles")
                } footer: {
                    Text("Drag to match your store's layout. Tap an aisle to rename it. Items in a deleted aisle move to Other, which can't be renamed or deleted.")
                }

                Section("Add an aisle") {
                    HStack {
                        TextField("Aisle name", text: $newName)
                        Button("Add") {
                            if vm.addAisle(named: newName) {
                                newName = ""
                            } else {
                                message = "That name is empty or already used."
                            }
                        }
                        .disabled(newName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    }
                }
            }
            .navigationTitle("Aisles")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    EditButton()
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
            .sheet(item: $renaming) { aisle in
                RenameAisleSheet(aisle: aisle) { newName in
                    vm.renameAisle(aisle, to: newName)
                }
            }
            .alert(
                "Couldn't change aisle",
                isPresented: Binding(get: { message != nil }, set: { if !$0 { message = nil } })
            ) {
                Button("OK", role: .cancel) { message = nil }
            } message: {
                Text(message ?? "")
            }
        }
    }
}

/// Renames one aisle. Returns false (and stays open) if the name isn't allowed.
struct RenameAisleSheet: View {
    let aisle: Aisle
    let onSave: (String) -> Bool

    @Environment(\.dismiss) private var dismiss
    @State private var name: String
    @State private var rejected = false

    init(aisle: Aisle, onSave: @escaping (String) -> Bool) {
        self.aisle = aisle
        self.onSave = onSave
        _name = State(initialValue: aisle.name)
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("Aisle name", text: $name)
                } footer: {
                    if rejected {
                        Text("That name is empty, already used, or reserved for Other.")
                            .foregroundStyle(.red)
                    }
                }
            }
            .navigationTitle("Rename Aisle")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") {
                        if onSave(name) {
                            dismiss()
                        } else {
                            rejected = true
                        }
                    }
                    .disabled(name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
        }
        .presentationDetents([.medium])
    }
}

// MARK: - Recipe Library

/// Recipes cleared from the list, and archived ones. A recipe can be added back to the list,
/// archived, or deleted for good.
struct LibraryView: View {
    let vm: GroceryListViewModel

    @Environment(\.dismiss) private var dismiss
    @Query(sort: \Recipe.dateAdded, order: .reverse) private var allRecipes: [Recipe]
    @State private var searchText = ""
    @State private var recipeToDelete: Recipe?

    private var library: [Recipe] {
        matching(.library)
    }

    private var archived: [Recipe] {
        matching(.archived)
    }

    /// Recipes with the given status that match the search, by title or ingredient.
    private func matching(_ status: RecipeStatus) -> [Recipe] {
        allRecipes.filter { recipe in
            guard recipe.status == status else { return false }
            guard !searchText.isEmpty else { return true }
            return recipe.title.localizedCaseInsensitiveContains(searchText)
                || recipe.rawIngredients.contains { $0.localizedCaseInsensitiveContains(searchText) }
        }
    }

    var body: some View {
        NavigationStack {
            List {
                Section("Library") {
                    if library.isEmpty {
                        Text(searchText.isEmpty ? "Recipes you clear from the list appear here." : "No matching recipes.")
                            .foregroundStyle(.secondary)
                    }
                    ForEach(library) { recipe in
                        recipeRow(recipe)
                            .swipeActions {
                                Button {
                                    Task { await vm.addFromLibrary(recipe) }
                                } label: {
                                    Label("Add to List", systemImage: "cart.badge.plus")
                                }
                                .tint(.green)

                                Button {
                                    vm.archiveRecipe(recipe)
                                } label: {
                                    Label("Archive", systemImage: "archivebox")
                                }
                                .tint(.orange)
                            }
                    }
                }

                if !archived.isEmpty {
                    Section("Archived") {
                        ForEach(archived) { recipe in
                            recipeRow(recipe)
                                .swipeActions {
                                    Button(role: .destructive) {
                                        recipeToDelete = recipe
                                    } label: {
                                        Label("Delete", systemImage: "trash")
                                    }

                                    Button {
                                        vm.unarchiveRecipe(recipe)
                                    } label: {
                                        Label("Restore", systemImage: "tray.and.arrow.up")
                                    }
                                    .tint(.blue)
                                }
                        }
                    }
                }
            }
            .searchable(text: $searchText, prompt: "Search recipes and ingredients")
            .navigationTitle("Library")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
            .confirmationDialog(
                "Delete this recipe for good?",
                isPresented: Binding(
                    get: { recipeToDelete != nil },
                    set: { if !$0 { recipeToDelete = nil } }
                ),
                presenting: recipeToDelete
            ) { recipe in
                Button("Delete \(recipe.title)", role: .destructive) {
                    vm.deleteRecipePermanently(recipe)
                    recipeToDelete = nil
                }
            } message: { _ in
                Text("This can't be undone.")
            }
        }
    }

    private func recipeRow(_ recipe: Recipe) -> some View {
        NavigationLink(destination: RecipeDetailView(recipe: recipe)) {
            VStack(alignment: .leading) {
                Text(recipe.title)
                    .font(.headline)
                if !recipe.url.isEmpty {
                    Text(recipe.url)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
        }
    }
}

// MARK: - Recipe From Photos

/// Wraps Apple's document scanner, which takes one or more pages with the camera.
struct DocumentScanner: UIViewControllerRepresentable {
    let onScan: ([UIImage]) -> Void
    let onCancel: () -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(onScan: onScan, onCancel: onCancel)
    }

    func makeUIViewController(context: Context) -> VNDocumentCameraViewController {
        let controller = VNDocumentCameraViewController()
        controller.delegate = context.coordinator
        return controller
    }

    func updateUIViewController(_ uiViewController: VNDocumentCameraViewController, context: Context) {}

    final class Coordinator: NSObject, VNDocumentCameraViewControllerDelegate {
        let onScan: ([UIImage]) -> Void
        let onCancel: () -> Void

        init(onScan: @escaping ([UIImage]) -> Void, onCancel: @escaping () -> Void) {
            self.onScan = onScan
            self.onCancel = onCancel
        }

        func documentCameraViewController(_ controller: VNDocumentCameraViewController, didFinishWith scan: VNDocumentCameraScan) {
            let pages = (0..<scan.pageCount).map { scan.imageOfPage(at: $0) }
            onScan(pages)
        }

        func documentCameraViewControllerDidCancel(_ controller: VNDocumentCameraViewController) {
            onCancel()
        }

        func documentCameraViewController(_ controller: VNDocumentCameraViewController, didFailWithError error: Error) {
            onCancel()
        }
    }
}

/// Builds a recipe from photos of a recipe book page or pages. The text is read on the device,
/// then the user checks and edits it before it's saved.
struct PhotoRecipeView: View {
    let vm: GroceryListViewModel

    @Environment(\.dismiss) private var dismiss
    @State private var pages: [UIImage] = []
    @State private var pickerItems: [PhotosPickerItem] = []
    @State private var showingScanner = false
    @State private var isReading = false
    @State private var readMessage: String?
    @State private var title = ""
    @State private var ingredientsText = ""
    @State private var stepsText = ""
    @State private var isSaving = false
    /// The whole recipe as plain text. Read Pages fills it, or you can paste it in.
    @State private var rawText = ""

    private var ingredientLines: [String] {
        lines(in: ingredientsText)
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    if VNDocumentCameraViewController.isSupported {
                        Button {
                            showingScanner = true
                        } label: {
                            Label("Take Photos", systemImage: "camera")
                        }
                    }
                    PhotosPicker(selection: $pickerItems, maxSelectionCount: 10, matching: .images) {
                        Label("Choose Photos", systemImage: "photo.on.rectangle")
                    }
                    if !pages.isEmpty {
                        Text("\(pages.count) page\(pages.count == 1 ? "" : "s") ready")
                            .foregroundStyle(.secondary)
                        Button {
                            Task { await readPages() }
                        } label: {
                            if isReading {
                                ProgressView()
                            } else {
                                Label("Read Pages", systemImage: "text.viewfinder")
                            }
                        }
                        .disabled(isReading)
                    }
                } header: {
                    Text("Pages")
                } footer: {
                    Text("Add pages in reading order. The text is read on your device.")
                }

                if let readMessage {
                    Section {
                        Text(readMessage)
                            .foregroundStyle(.secondary)
                    }
                }

                Section {
                    TextEditor(text: $rawText)
                        .frame(minHeight: 200)
                    Button("Split Now") {
                        Task { await splitText() }
                    }
                } header: {
                    Text("Recipe Text")
                } footer: {
                    Text("Paste the whole recipe here. It splits into sections automatically a moment after you stop typing.")
                }

                Section("Recipe") {
                    TextField("Title", text: $title)
                }

                Section {
                    TextEditor(text: $ingredientsText)
                        .frame(minHeight: 140)
                } header: {
                    Text("Ingredients")
                } footer: {
                    Text("One ingredient per line. Correct anything the reading got wrong.")
                }

                Section {
                    TextEditor(text: $stepsText)
                        .frame(minHeight: 140)
                } header: {
                    Text("Steps")
                } footer: {
                    Text("One step per line.")
                }
            }
            .task(id: rawText) {
                // Wait a moment after the last change, so typing or pasting settles before the split runs.
                try? await Task.sleep(for: .milliseconds(600))
                guard !Task.isCancelled else { return }
                await splitText()
            }
            .navigationTitle("Recipe From Photos")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") {
                        Task { await save() }
                    }
                    .disabled(ingredientLines.isEmpty || isSaving)
                }
            }
            .onChange(of: pickerItems) { _, items in
                Task { await loadPicked(items) }
            }
            .fullScreenCover(isPresented: $showingScanner) {
                DocumentScanner(
                    onScan: { scanned in
                        pages += scanned
                        showingScanner = false
                    },
                    onCancel: { showingScanner = false }
                )
                .ignoresSafeArea()
            }
        }
    }

    /// Loads the photos the user picked, then clears the picker so the same photos can be picked again.
    private func loadPicked(_ items: [PhotosPickerItem]) async {
        guard !items.isEmpty else { return }
        var loaded: [UIImage] = []
        for item in items {
            if let data = try? await item.loadTransferable(type: Data.self),
               let image = UIImage(data: data) {
                loaded.append(image)
            }
        }
        pages += loaded
        pickerItems = []
    }

    /// Reads the text on every page, then fills in the title, ingredients, and steps for review.
    private func readPages() async {
        isReading = true
        readMessage = nil
        let images = pages.compactMap(\.cgImage)
        do {
            rawText = try await PhotoTextReader.readText(from: images)
            await splitText()
        } catch {
            readMessage = "Couldn't read the pages: \(error.localizedDescription)"
        }
        isReading = false
    }

    /// Splits the recipe text into a title, ingredients, and steps, for the user to check.
    private func splitText() async {
        guard !rawText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            readMessage = nil
            return
        }
        let parsed = await CaptionParser.parse(rawText)
        title = parsed.title
        ingredientsText = parsed.ingredients.joined(separator: "\n")
        stepsText = parsed.steps.joined(separator: "\n")
        readMessage = "Found \(parsed.ingredients.count) ingredients and \(parsed.steps.count) steps."
            + (parsed.ingredients.isEmpty ? " Type or paste the ingredients below." : " Check the sections below, then tap Save.")
    }

    private func save() async {
        isSaving = true
        await vm.addRecipeFromPhotos(
            title: title,
            ingredients: ingredientLines,
            steps: lines(in: stepsText)
        )
        isSaving = false
        dismiss()
    }

    private func lines(in text: String) -> [String] {
        text.split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
    }
}

#Preview {
    ContentView()
        .modelContainer(for: [Recipe.self, GroceryItem.self, AisleRule.self, Aisle.self], inMemory: true)
}
