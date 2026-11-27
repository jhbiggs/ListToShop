//
//  GroceryItem.swift
//  Roseburg
//
//  Created by Justin Biggs on 3/26/26.
//

import Foundation
import SwiftData

/// The built-in aisles. They seed the user's aisle list the first time the app runs.
enum AisleCategory: String, Codable, CaseIterable, Identifiable {
    case produce, dairy, meat, bakery, frozen, canned, spices, beverages, snacks, condiments, other

    var id: String { rawValue }

    var displayName: String {
        rawValue.capitalized
    }
}

/// A grocery aisle the user can add, rename, reorder, or delete.
@Model
final class Aisle {
    var name: String
    var sortOrder: Int

    init(name: String, sortOrder: Int) {
        self.name = name
        self.sortOrder = sortOrder
    }
}

/// An aisle the user chose for an ingredient. Later recipes put that ingredient in the same aisle.
@Model
final class AisleRule {
    /// Normalized ingredient name, from IngredientMatcher.key(for:).
    var key: String
    /// Kept so rules saved before aisles had names still load. Use `aisle`.
    var category: AisleCategory
    var aisleName: String?

    /// The aisle name. Rules saved before aisle names fall back to their built-in aisle.
    var aisle: String {
        get { aisleName ?? category.displayName }
        set { aisleName = newValue }
    }

    init(key: String, aisle: String) {
        self.key = key
        self.category = .other
        self.aisleName = aisle
    }
}

@Model
final class GroceryItem {
    var name: String
    var quantity: String
    /// Kept so items saved before aisle names still load. Use `aisle`.
    var category: AisleCategory
    var aisleName: String?
    var isChecked: Bool

    /// Recipes that call for this item. Shared ingredients link to several recipes.
    @Relationship(inverse: \Recipe.items)
    var recipes: [Recipe] = []

    /// Items with no recipe links were added by hand and survive recipe deletion.
    var isManual: Bool { recipes.isEmpty }

    /// The aisle name. Items saved before aisle names fall back to their built-in aisle.
    var aisle: String {
        get { aisleName ?? category.displayName }
        set { aisleName = newValue }
    }

    init(name: String, quantity: String, aisle: String = "Other", isChecked: Bool = false, recipes: [Recipe] = []) {
        self.name = name
        self.quantity = quantity
        self.category = .other
        self.aisleName = aisle
        self.isChecked = isChecked
        self.recipes = recipes
    }
}
