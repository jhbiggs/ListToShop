//
//  GroceryListViewModel.swift
//  Roseburg
//
//  Created by Justin Biggs on 3/26/26.
//

import Foundation
import SwiftData
import Observation

#if canImport(FoundationModels)
import FoundationModels
#endif

@MainActor
@Observable
final class GroceryListViewModel {

    /// Recipes on the grocery list. Library and archived recipes are read by the library screen.
    var recipes: [Recipe] = []
    var groceryItems: [GroceryItem] = []
    /// The user's aisles, in shopping order.
    var aisles: [Aisle] = []
    var isLoading = false
    var errorMessage: String?

    private var modelContext: ModelContext

    /// One ingredient from a recipe, after categorizing and before it is matched to the list.
    private struct Incoming {
        var name: String
        var category: String
        var quantities: [String]
    }

    init(modelContext: ModelContext) {
        self.modelContext = modelContext
        seedAislesIfNeeded()
        fetchAll()
    }

    /// The aisle names in shopping order, for pickers and the AI prompt.
    var aisleNames: [String] {
        aisles.map(\.name)
    }

    // MARK: - Computed

    /// Groups grocery items by aisle, in the user's aisle order. Items whose aisle was deleted go to "Other".
    var itemsByCategory: [(category: String, items: [GroceryItem])] {
        let known = Set(aisleNames)
        let grouped = Dictionary(grouping: groceryItems) { known.contains($0.aisle) ? $0.aisle : "Other" }
        return aisleNames.compactMap { name in
            guard let items = grouped[name], !items.isEmpty else { return nil }
            // Still-needed items first; checked items drop to the bottom of their aisle.
            let sorted = items.sorted { a, b in
                a.isChecked != b.isChecked ? !a.isChecked : a.name < b.name
            }
            return (category: name, items: sorted)
        }
    }

    /// Plain-text checklist for sharing to Notes. ☐ still needed, ☑ already in the cart.
    var checklistText: String {
        var lines = ["Grocery List", ""]
        for section in itemsByCategory {
            lines.append(section.category)
            for item in section.items {
                let box = item.isChecked ? "☑" : "☐"
                let qty = item.quantity.isEmpty ? "" : " (\(item.quantity))"
                lines.append("\(box) \(item.name)\(qty)")
            }
            lines.append("")
        }
        return lines.joined(separator: "\n")
    }

    // MARK: - Adding recipes

    /// Fetches a recipe URL, extracts ingredients, categorizes them with Apple Intelligence, and saves everything.
    func addRecipe(url rawURL: String) async {
        // Unwrap Facebook link redirects so we fetch and store the real recipe page.
        let url = RecipeFetcher.unwrapRedirect(rawURL)
        isLoading = true
        errorMessage = nil

        do {
            do {
                let result = try await RecipeFetcher.fetch(from: url)
                try await saveRecipe(
                    url: url,
                    title: result.title,
                    ingredients: result.ingredients,
                    steps: RecipeFetcher.extractSteps(from: result.steps),
                    knownMinutes: result.totalMinutes
                )
            } catch RecipeFetchError.noRecipeFound(_) where RecipeFetcher.isFacebook(url) {
                // Reel pages have no recipe markup. Fall back to the caption on the public page.
                try await addFacebookCaption(url)
            }
        } catch {
            errorMessage = error.localizedDescription
        }

        isLoading = false
    }

    /// Reads the caption of a Facebook reel from its public page and saves it as a recipe.
    private func addFacebookCaption(_ url: String) async throws {
        guard let caption = try await RecipeFetcher.publicCaption(from: url) else {
            throw RecipeFetchError.noRecipeFound(host: "facebook.com")
        }
        let parsed = await CaptionParser.parse(caption)
        guard !parsed.ingredients.isEmpty else {
            throw CaptionParseError.noIngredients
        }
        try await saveRecipe(
            url: url,
            title: parsed.title,
            ingredients: parsed.ingredients,
            steps: parsed.steps,
            knownMinutes: nil
        )
    }

    /// Saves a recipe the user reviewed after reading it from photos.
    func addRecipeFromPhotos(title: String, ingredients: [String], steps: [String]) async {
        isLoading = true
        errorMessage = nil
        do {
            let cleanTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
            try await saveRecipe(
                url: "",
                title: cleanTitle.isEmpty ? "Photo Recipe" : cleanTitle,
                ingredients: ingredients,
                steps: steps,
                knownMinutes: nil
            )
        } catch {
            errorMessage = error.localizedDescription
        }
        isLoading = false
    }

    /// Creates a recipe from parsed ingredients and steps, estimates a time if the source had none,
    /// and merges it into the grocery list.
    private func saveRecipe(url: String, title: String, ingredients: [String], steps: [String], knownMinutes: Int?) async throws {
        let categorized = await categorizeLines(ingredients)

        // Use the source's time when it has one; otherwise ask the on-device model.
        var totalMinutes = knownMinutes
        var timeIsEstimated = false
        if totalMinutes == nil {
            totalMinutes = await RecipeTimeEstimator.estimateMinutes(
                title: title,
                ingredients: ingredients,
                steps: steps
            )
            timeIsEstimated = totalMinutes != nil
        }

        let recipe = Recipe(
            url: url,
            title: title,
            rawIngredients: ingredients,
            steps: steps,
            totalMinutes: totalMinutes
        )
        recipe.timeIsEstimated = timeIsEstimated
        modelContext.insert(recipe)

        await mergeIntoList(recipe, categorized: categorized, lineCount: ingredients.count)
        try modelContext.save()
        fetchAll()
    }

    /// Parses each ingredient line into a name, amount, and aisle. The on-device model is used when available.
    private func categorizeLines(_ lines: [String]) async -> [(name: String, quantity: String, category: String)] {
        #if canImport(FoundationModels)
        do {
            return try await IngredientCategorizer.categorize(lines, aisles: aisleNames) as [(name: String, quantity: String, category: String)]
        } catch {
            // AI unavailable: fall back to the keyword categorizer.
            return IngredientCategorizer.categorizeWithKeywords(lines)
        }
        #else
        return IngredientCategorizer.categorize(lines)
        #endif
    }

    /// Merges a recipe's categorized ingredients into the grocery list: duplicates combine, and
    /// near-duplicates are matched by the on-device model. Does not save.
    private func mergeIntoList(_ recipe: Recipe, categorized: [(name: String, quantity: String, category: String)], lineCount: Int) async {
        // Collect this recipe's ingredients in a dictionary keyed by canonical name,
        // so "Tomatoes" and "tomato" from the same recipe land in one entry.
        var incoming: [String: Incoming] = [:]
        for item in categorized {
            let key = IngredientMatcher.key(for: item.name)
            guard !key.isEmpty else { continue }
            var entry = incoming[key] ?? Incoming(name: item.name, category: IngredientCategorizer.matchAisle(item.category, in: aisleNames), quantities: [])
            if !item.quantity.isEmpty {
                entry.quantities.append(item.quantity)
            }
            incoming[key] = entry
        }

        // Index the existing list the same way.
        let existingItems = (try? modelContext.fetch(FetchDescriptor<GroceryItem>())) ?? []
        var existing: [String: GroceryItem] = [:]
        for item in existingItems {
            let key = IngredientMatcher.key(for: item.name)
            if existing[key] == nil {
                existing[key] = item
            }
        }

        // Names with no exact match may still be the same product ("Scallions" vs "Green onions").
        // Ask the on-device model about just those.
        var aliases: [String: String] = [:]  // incoming key → existing key
        let unmatchedKeys = incoming.keys.filter { existing[$0] == nil }
        if !unmatchedKeys.isEmpty, !existing.isEmpty {
            let newNames = unmatchedKeys.compactMap { incoming[$0]?.name }
            let existingNames = existing.values.map(\.name)
            let matches = await IngredientMatcher.matchSynonyms(newNames: newNames, existingNames: existingNames)
            for (newName, existingName) in matches {
                aliases[IngredientMatcher.key(for: newName)] = IngredientMatcher.key(for: existingName)
            }
        }

        // Remember which grocery item each recipe line went into, so the recipe can show its own lines.
        if categorized.count == lineCount {
            recipe.lineItemKeys = categorized.map { entry in
                let key = IngredientMatcher.key(for: entry.name)
                return aliases[key] ?? key
            }
        }

        // Fold aliased entries into their targets.
        var merged: [String: Incoming] = [:]
        for (key, entry) in incoming {
            let target = aliases[key] ?? key
            if var current = merged[target] {
                current.quantities += entry.quantities
                merged[target] = current
            } else {
                merged[target] = entry
            }
        }

        // The aisles the user has chosen for ingredients, keyed by name.
        let storedRules = (try? modelContext.fetch(FetchDescriptor<AisleRule>())) ?? []
        let aisleRules = Dictionary(storedRules.map { ($0.key, $0.aisle) }, uniquingKeysWith: { _, latest in latest })

        // Update existing items or create new ones.
        for (key, entry) in merged {
            let quantity = Self.mergeQuantities(entry.quantities)
            if let item = existing[key] {
                item.quantity = Self.mergeQuantities([item.quantity, quantity])
                if !item.recipes.contains(where: { $0 === recipe }) {
                    item.recipes.append(recipe)
                }
            } else {
                // An aisle the user picked for this ingredient before wins over the default.
                let item = GroceryItem(
                    name: entry.name,
                    quantity: quantity,
                    aisle: aisleRules[key] ?? entry.category,
                    recipes: [recipe]
                )
                modelContext.insert(item)
            }
        }
    }

    /// Adds an item by hand. If the list already has the same item, its quantity is combined and it is unchecked.
    func addManualItem(name: String, quantity: String, aisle: String) {
        let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedQuantity = quantity.trimmingCharacters(in: .whitespacesAndNewlines)
        let key = IngredientMatcher.key(for: trimmedName)
        guard !key.isEmpty else { return }

        if let item = groceryItems.first(where: { IngredientMatcher.key(for: $0.name) == key }) {
            item.quantity = Self.mergeQuantities([item.quantity, trimmedQuantity])
            item.isChecked = false
        } else {
            let displayName = trimmedName.prefix(1).uppercased() + trimmedName.dropFirst()
            modelContext.insert(GroceryItem(name: displayName, quantity: trimmedQuantity, aisle: aisle))
        }
        try? modelContext.save()
        fetchAll()
    }

    // MARK: - Recipe library

    /// Clears a recipe from the list into the library. Its items come off the list unless another
    /// list recipe still needs them, and shared items keep the amounts from the recipes that remain.
    func clearRecipe(_ recipe: Recipe) {
        recipe.status = .library
        detachItems(of: recipe)
        try? modelContext.save()
        fetchAll()
    }

    /// Puts a library recipe back on the list and merges its ingredients into the grocery items.
    func addFromLibrary(_ recipe: Recipe) async {
        isLoading = true
        errorMessage = nil

        recipe.status = .onList
        let categorized = await categorizeLines(recipe.rawIngredients)
        await mergeIntoList(recipe, categorized: categorized, lineCount: recipe.rawIngredients.count)
        try? modelContext.save()
        fetchAll()

        isLoading = false
    }

    /// Moves a library recipe into the archive. Nothing is deleted.
    func archiveRecipe(_ recipe: Recipe) {
        recipe.status = .archived
        try? modelContext.save()
        fetchAll()
    }

    /// Moves an archived recipe back into the library.
    func unarchiveRecipe(_ recipe: Recipe) {
        recipe.status = .library
        try? modelContext.save()
        fetchAll()
    }

    /// Deletes a recipe for good. Items only it needed are removed.
    func deleteRecipePermanently(_ recipe: Recipe) {
        detachItems(of: recipe)
        modelContext.delete(recipe)
        try? modelContext.save()
        fetchAll()
    }

    /// Removes a recipe's link to its items. Items that no list recipe still needs are deleted,
    /// and the rest keep the amounts from the recipes that remain.
    private func detachItems(of recipe: Recipe) {
        for item in recipe.items {
            let stillOnList = item.recipes.filter { $0 !== recipe && $0.status == .onList }
            if stillOnList.isEmpty {
                modelContext.delete(item)
            } else {
                item.quantity = recalculatedQuantity(for: item, from: stillOnList)
            }
        }
    }

    /// Sums the amounts the given recipes give for this item. Recipes saved before
    /// per-line tracking keep the item's current amount.
    private func recalculatedQuantity(for item: GroceryItem, from recipes: [Recipe]) -> String {
        let key = IngredientMatcher.key(for: item.name)
        var amounts: [String] = []
        for recipe in recipes {
            guard recipe.lineItemKeys.count == recipe.rawIngredients.count else { return item.quantity }
            for (index, line) in recipe.rawIngredients.enumerated() where recipe.lineItemKeys[index] == key {
                if let amount = IngredientCategorizer.categorizeWithKeywords([line]).first?.quantity, !amount.isEmpty {
                    amounts.append(amount)
                }
            }
        }
        return Self.mergeQuantities(amounts)
    }

    // MARK: - Items

    func deleteItem(_ item: GroceryItem) {
        modelContext.delete(item)
        try? modelContext.save()
        fetchAll()
    }

    func toggleItem(_ item: GroceryItem) {
        item.isChecked.toggle()
        try? modelContext.save()
    }

    /// Moves an item to another aisle and remembers the choice for later recipes with the same ingredient.
    func setCategory(_ item: GroceryItem, to aisle: String) {
        item.aisle = aisle
        saveAisleRule(for: item.name, aisle: aisle)
        try? modelContext.save()
        fetchAll()
    }

    /// Stores the aisle for an ingredient name, replacing any earlier rule for it.
    private func saveAisleRule(for name: String, aisle: String) {
        let key = IngredientMatcher.key(for: name)
        guard !key.isEmpty else { return }
        let rules = (try? modelContext.fetch(FetchDescriptor<AisleRule>())) ?? []
        if let rule = rules.first(where: { $0.key == key }) {
            rule.aisle = aisle
        } else {
            modelContext.insert(AisleRule(key: key, aisle: aisle))
        }
    }

    func clearChecked() {
        for item in groceryItems where item.isChecked {
            modelContext.delete(item)
        }
        try? modelContext.save()
        fetchAll()
    }

    /// Clears the grocery list. Its recipes move to the library, so nothing is lost.
    func clearAll() {
        for recipe in recipes {
            recipe.status = .library
        }
        for item in groceryItems {
            modelContext.delete(item)
        }
        try? modelContext.save()
        fetchAll()
    }

    // MARK: - Aisles

    /// Adds an aisle at the end of the list. Returns false if the name is empty or already used.
    @discardableResult
    func addAisle(named rawName: String) -> Bool {
        let name = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, !isAisleNameTaken(name) else { return false }
        let nextOrder = (aisles.map(\.sortOrder).max() ?? -1) + 1
        modelContext.insert(Aisle(name: name, sortOrder: nextOrder))
        try? modelContext.save()
        fetchAll()
        return true
    }

    /// Renames an aisle and moves its items and saved rules to the new name. Returns false if the
    /// name is empty or already used. "Other" is the fallback aisle, so it can't be renamed.
    @discardableResult
    func renameAisle(_ aisle: Aisle, to rawName: String) -> Bool {
        let name = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard aisle.name != "Other", !name.isEmpty, name != "Other", !isAisleNameTaken(name, except: aisle) else {
            return false
        }
        let oldName = aisle.name
        for item in groceryItems where item.aisle == oldName {
            item.aisle = name
        }
        for rule in storedRules() where rule.aisle == oldName {
            rule.aisle = name
        }
        aisle.name = name
        try? modelContext.save()
        fetchAll()
        return true
    }

    /// Deletes an aisle. Its items and saved rules move to "Other". "Other" can't be deleted.
    func deleteAisle(_ aisle: Aisle) {
        guard aisle.name != "Other" else { return }
        let oldName = aisle.name
        for item in groceryItems where item.aisle == oldName {
            item.aisle = "Other"
        }
        for rule in storedRules() where rule.aisle == oldName {
            rule.aisle = "Other"
        }
        modelContext.delete(aisle)
        try? modelContext.save()
        fetchAll()
    }

    /// Changes the shopping order of the aisles.
    func moveAisles(from source: IndexSet, to destination: Int) {
        var reordered = aisles
        reordered.move(fromOffsets: source, toOffset: destination)
        for (index, aisle) in reordered.enumerated() {
            aisle.sortOrder = index
        }
        try? modelContext.save()
        fetchAll()
    }

    private func isAisleNameTaken(_ name: String, except aisle: Aisle? = nil) -> Bool {
        aisles.contains { other in
            other !== aisle && other.name.caseInsensitiveCompare(name) == .orderedSame
        }
    }

    private func storedRules() -> [AisleRule] {
        (try? modelContext.fetch(FetchDescriptor<AisleRule>())) ?? []
    }

    // MARK: - Timing

    /// The meal time's hour and minute applied to today, so only the time of day matters.
    func mealDate(for mealTime: Date) -> Date {
        let parts = Calendar.current.dateComponents([.hour, .minute], from: mealTime)
        return Calendar.current.date(
            bySettingHour: parts.hour ?? 18,
            minute: parts.minute ?? 0,
            second: 0,
            of: .now
        ) ?? .now
    }

    /// Asks the on-device model for a time for a saved recipe that has none.
    func estimateTime(for recipe: Recipe) async {
        guard let minutes = await RecipeTimeEstimator.estimateMinutes(
            title: recipe.title,
            ingredients: recipe.rawIngredients,
            steps: recipe.steps
        ) else { return }
        recipe.totalMinutes = minutes
        recipe.timeIsEstimated = true
        try? modelContext.save()
        fetchAll()
    }

    /// Saves a time the user typed in. Passing nil clears it.
    func setTime(for recipe: Recipe, minutes: Int?) {
        recipe.totalMinutes = minutes
        recipe.timeIsEstimated = false
        try? modelContext.save()
        fetchAll()
    }

    /// When to start this recipe so it finishes at the meal time. Nil if the page gave no time.
    func suggestedStart(for recipe: Recipe, mealTime: Date) -> Date? {
        guard let minutes = recipe.totalMinutes else { return nil }
        return mealDate(for: mealTime).addingTimeInterval(-Double(minutes) * 60)
    }

    /// When to begin cooking: the start time of the longest recipe in the set.
    func startCookingBy(mealTime: Date) -> Date? {
        guard let longest = recipes.compactMap(\.totalMinutes).max() else { return nil }
        return mealDate(for: mealTime).addingTimeInterval(-Double(longest) * 60)
    }

    // MARK: - Private

    /// Merges quantity strings, ignoring empty ones.
    private static func mergeQuantities(_ quantities: [String]) -> String {
        let nonEmpty = quantities.filter { !$0.isEmpty }
        if nonEmpty.count > 1 {
            return QuantityMerger.merge(nonEmpty)
        }
        return nonEmpty.first ?? ""
    }

    /// Gives a new install the built-in aisles, in their usual shopping order.
    private func seedAislesIfNeeded() {
        let existing = (try? modelContext.fetchCount(FetchDescriptor<Aisle>())) ?? 0
        guard existing == 0 else { return }
        for (index, category) in AisleCategory.allCases.enumerated() {
            modelContext.insert(Aisle(name: category.displayName, sortOrder: index))
        }
        try? modelContext.save()
    }

    /// Reloads the lists. Recipes on the list are the ones with status .onList.
    private func fetchAll() {
        let aisleDescriptor = FetchDescriptor<Aisle>(sortBy: [SortDescriptor(\.sortOrder)])
        aisles = (try? modelContext.fetch(aisleDescriptor)) ?? []

        let recipeDescriptor = FetchDescriptor<Recipe>(sortBy: [SortDescriptor(\.dateAdded, order: .reverse)])
        let allRecipes = (try? modelContext.fetch(recipeDescriptor)) ?? []
        recipes = allRecipes.filter { $0.status == .onList }

        let itemDescriptor = FetchDescriptor<GroceryItem>(sortBy: [SortDescriptor(\.name)])
        groceryItems = (try? modelContext.fetch(itemDescriptor)) ?? []
    }
}
