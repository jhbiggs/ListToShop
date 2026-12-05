//
//  RecipeFetcher.swift
//  Roseburg
//
//  Created by Justin Biggs on 3/26/26.
//

import Foundation
import SwiftSoup
import Vision

#if canImport(FoundationModels)
import FoundationModels

@Generable
struct EstimatedCookTime {
    @Guide(description: "Total minutes from starting prep to having the finished dish, including prep, cooking, and resting. A whole number.")
    var minutes: Int
}
#endif

/// Estimates how long a recipe takes when the page doesn't list a time.
enum RecipeTimeEstimator {

    /// Returns total minutes from the on-device model, or nil if it's unavailable or the answer is implausible.
    static func estimateMinutes(title: String, ingredients: [String], steps: [String]) async -> Int? {
        #if canImport(FoundationModels)
        // Keep the prompt short enough for the on-device model's context window.
        let ingredientText = String(ingredients.map { "- \($0)" }.joined(separator: "\n").prefix(1500))
        let stepText = String(steps.enumerated().map { "\($0.offset + 1). \($0.element)" }.joined(separator: "\n").prefix(3000))

        let prompt = """
        Estimate how many minutes it takes to make this recipe, from starting prep to the finished dish. Include prep, cooking, and resting. Do not include shopping.
        Answer with a whole number of minutes.

        Recipe: \(title)

        Ingredients:
        \(ingredientText)

        Steps:
        \(stepText)
        """

        do {
            let session = LanguageModelSession()
            let response = try await session.respond(to: prompt, generating: EstimatedCookTime.self)
            let minutes = response.content.minutes
            return (5...480).contains(minutes) ? minutes : nil
        } catch {
            return nil
        }
        #else
        return nil
        #endif
    }
}


struct RecipeFetchResult {
    /// Which part of the page the recipe was read from.
    enum Source: String {
        case jsonLD = "JSON-LD"
        case html = "HTML"
    }

    let title: String
    let ingredients: [String]
    let steps: [Any]?
    /// Total time to make the recipe, from the page's totalTime (or prepTime + cookTime). Nil if the page doesn't say.
    var totalMinutes: Int? = nil
    /// JSON-LD unless the recipe came from the HTML fallback. Used by the recipe-site tests.
    var source: Source = .jsonLD
}

#if canImport(FoundationModels)
@Generable
struct CaptionRecipe {
    @Guide(description: "Each ingredient line from the ingredient list, with its quantity exactly as written. Leave out section headings such as 'For the beef:'.")
    var ingredients: [String]

    @Guide(description: "Each cooking step as one sentence, without step numbers.")
    var steps: [String]
}
#endif

/// A recipe read from pasted caption text.
struct ParsedCaption {
    let title: String
    let ingredients: [String]
    let steps: [String]
}

enum CaptionParseError: LocalizedError {
    case noIngredients

    var errorDescription: String? {
        "Couldn't find an ingredient list in that text. Copy the full caption, including the ingredients."
    }
}

/// Reads a recipe from caption text, such as a social media post's description.
/// The on-device model splits the sections when it's available. Otherwise plain rules do.
enum CaptionParser {

    private static let ingredientsHeader = #"(?i)\bingredients?\s*:"#
    private static let stepsHeader = #"(?i)\b(here is how to make it|how to make it|instructions|directions|method|preparation)\b\s*:?"#

    static func parse(_ caption: String) async -> ParsedCaption {
        let text = caption.replacingOccurrences(of: "\r", with: "")
        let title = firstLine(of: text)
        let sections = splitSections(text)

        // Pasted posts often have no "Ingredients:" heading. Read them line by line instead.
        if sections.ingredients.isEmpty, let unlabeled = splitUnlabeled(text) {
            return ParsedCaption(
                title: title,
                ingredients: splitIngredients(unlabeled.ingredients.joined(separator: "\n")),
                steps: unlabeled.steps
            )
        }

        #if canImport(FoundationModels)
        if let modelResult = await modelParse(ingredients: sections.ingredients, steps: sections.steps) {
            return ParsedCaption(title: title, ingredients: modelResult.ingredients, steps: modelResult.steps)
        }
        #endif

        return ParsedCaption(
            title: title,
            ingredients: splitIngredients(sections.ingredients),
            steps: splitSteps(sections.steps)
        )
    }

    // MARK: - Sections

    private static func firstLine(of text: String) -> String {
        let line = usefulLines(text).first { !startsWithAmount($0) } ?? "Pasted Recipe"
        return line.count > 80 ? String(line.prefix(80)) : line
    }

    // MARK: - Text without headings

    /// Lines of pasted text with phone and app chrome removed: clock, bullets, reply and comment
    /// prompts, like counts, and the author line.
    private static func usefulLines(_ text: String) -> [String] {
        let chrome = #"(?i)(^\d{1,2}:\d{2}|•|^reply$|view \d+ repl|write a comment|^messages$|^\d+$|^\d+\s+author$|by author)"#
        return text.components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty && $0.range(of: chrome, options: .regularExpression) == nil }
    }

    /// Fixes common typos in pasted amounts: "11b" for "1 lb", and "1lb" or "28oz" with no space.
    private static func fixAmountTypos(_ line: String) -> String {
        line.replacingOccurrences(of: #"^11b\b"#, with: "1 lb", options: .regularExpression)
            .replacingOccurrences(of: #"^(\d+)(lbs?|oz)\b"#, with: "$1 $2", options: .regularExpression)
    }

    /// Ingredient lines start with an amount: a digit or a fraction character.
    private static func startsWithAmount(_ line: String) -> Bool {
        line.range(of: #"^[\d½¼¾⅓⅔⅛]"#, options: .regularExpression) != nil
    }

    /// Finds the ingredient block and the steps in text that has no headings. Ingredients start
    /// with an amount and run until the prose begins. Wrapped lines are joined to the line before.
    /// The rest of the text is split into sentences, one per step.
    static func splitUnlabeled(_ text: String) -> (ingredients: [String], steps: [String])? {
        let lines = usefulLines(text)
        guard let start = lines.firstIndex(where: startsWithAmount) else { return nil }

        var ingredients: [String] = []
        var index = start
        while index < lines.count {
            let line = lines[index]
            if startsWithAmount(line) {
                ingredients.append(fixAmountTypos(line))
            } else if line.first?.isLowercase == true, let previous = ingredients.popLast() {
                ingredients.append(previous + " " + line)
            } else if !ingredients.isEmpty, line.count <= 40, !line.hasSuffix(".") {
                // A short item without an amount, such as "Salt and pepper".
                ingredients.append(line)
            } else {
                break
            }
            index += 1
        }

        let prose = lines[index...].joined(separator: " ")
        let steps = prose
            .replacingOccurrences(of: #"(?<=[.!?])\s+(?=[A-Z])"#, with: "\n", options: .regularExpression)
            .components(separatedBy: "\n")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { $0.count > 15 }
        return (ingredients, steps)
    }

    // MARK: - Sections

    /// The text under the ingredients heading, and the text under the steps heading.
    private static func splitSections(_ text: String) -> (ingredients: String, steps: String) {
        guard let ingredientsRange = text.range(of: ingredientsHeader, options: .regularExpression) else {
            return ("", "")
        }
        let afterIngredients = ingredientsRange.upperBound
        if let stepsRange = text.range(of: stepsHeader, options: .regularExpression, range: afterIngredients..<text.endIndex) {
            return (
                String(text[afterIngredients..<stepsRange.lowerBound]),
                String(text[stepsRange.upperBound...])
            )
        }
        return (String(text[afterIngredients...]), "")
    }

    // MARK: - Rule-based splitting

    private static func splitIngredients(_ block: String) -> [String] {
        var result: [String] = []
        for line in block.components(separatedBy: .newlines) {
            // Some captions run the whole list onto one line. Split before each new amount,
            // but not inside a fraction like "1 1/2".
            let pieces = line
                .replacingOccurrences(of: #"(?<=[A-Za-z)])(?<!\bof)\s+(?=\d|[½¼¾⅓⅔⅛])"#, with: "\n", options: .regularExpression)
                .components(separatedBy: "\n")
            for piece in pieces {
                let cleaned = piece
                    .replacingOccurrences(of: #"^[\s•\-\*▢☐☑✅]+"#, with: "", options: .regularExpression)
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                if cleaned.isEmpty || cleaned.hasSuffix(":") { continue }
                result.append(cleaned)
            }
        }
        return result
    }

    private static func splitSteps(_ block: String) -> [String] {
        var steps: [String] = []
        for line in block.components(separatedBy: .newlines) {
            // Numbered steps may share a line: "1 Season the beef. 2 Add the broth." splits before each number.
            let pieces = line
                .replacingOccurrences(of: #"(?<=[.!?])\s+(?=\d+\s+[A-Z])"#, with: "\n", options: .regularExpression)
                .components(separatedBy: "\n")
            for piece in pieces {
                let cleaned = piece
                    .replacingOccurrences(of: #"^\s*\d+[.)]?\s+"#, with: "", options: .regularExpression)
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                // Skip hashtag footers, which start with "#".
                if cleaned.count > 15, !cleaned.hasPrefix("#") { steps.append(cleaned) }
            }
        }
        return steps
    }

    // MARK: - Model-based splitting

    #if canImport(FoundationModels)
    private static func modelParse(ingredients: String, steps: String) async -> (ingredients: [String], steps: [String])? {
        guard !ingredients.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }

        let prompt = """
        You are reading a recipe from a social media caption. Copy the ingredients and the steps as written.
        Keep each ingredient's quantity. Leave out headings like "For the beef:".

        INGREDIENTS SECTION:
        \(String(ingredients.prefix(2500)))

        STEPS SECTION:
        \(String(steps.prefix(3000)))
        """

        do {
            let session = LanguageModelSession()
            let response = try await withTimeout(seconds: 45) {
                try await session.respond(to: prompt, generating: CaptionRecipe.self)
            }
            let items = response.content.ingredients
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
            let stepLines = response.content.steps
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
            guard !items.isEmpty else { return nil }
            return (items, stepLines)
        } catch {
            return nil
        }
    }
    #endif
}

/// Reads the printed text from recipe photos, on the device, with Apple's Vision framework.
enum PhotoTextReader {

    /// The text of each page, in order, one block per page.
    static func readText(from pages: [CGImage]) async throws -> String {
        var pageTexts: [String] = []
        for page in pages {
            pageTexts.append(try await readPage(page))
        }
        return pageTexts.joined(separator: "\n\n")
    }

    private static func readPage(_ image: CGImage) async throws -> String {
        try await withCheckedThrowingContinuation { continuation in
            let request = VNRecognizeTextRequest { request, error in
                if let error {
                    continuation.resume(throwing: error)
                    return
                }
                let observations = (request.results as? [VNRecognizedTextObservation]) ?? []
                // Vision's origin is the bottom left. Sort top to bottom, then left to right.
                let sorted = observations.sorted { a, b in
                    if abs(a.boundingBox.midY - b.boundingBox.midY) > 0.01 {
                        return a.boundingBox.midY > b.boundingBox.midY
                    }
                    return a.boundingBox.minX < b.boundingBox.minX
                }
                let lines = sorted.compactMap { $0.topCandidates(1).first?.string }
                continuation.resume(returning: lines.joined(separator: "\n"))
            }
            request.recognitionLevel = .accurate
            request.usesLanguageCorrection = true
            request.recognitionLanguages = ["en-US"]

            let handler = VNImageRequestHandler(cgImage: image, options: [:])
            DispatchQueue.global(qos: .userInitiated).async {
                do {
                    try handler.perform([request])
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }
}

enum RecipeFetchError: LocalizedError {
    case invalidURL
    case noRecipeFound(host: String)
    case httpStatus(Int, host: String)
    case unreadablePage(host: String)
    case network(URLError, host: String)

    var errorDescription: String? {
        switch self {
        case .invalidURL:
            return "That link isn't a valid web address."

        case .noRecipeFound(let host):
            return "No recipe found on \(host). The page has no recipe data, ingredient list, or instructions the app can read."

        case .httpStatus(let code, let host):
            switch code {
            case 401, 403:
                return "\(host) blocked the request (HTTP \(code)). Some sites block apps like this one."
            case 404, 410:
                return "That page doesn't exist on \(host) (HTTP \(code))."
            case 429:
                return "\(host) asked the app to slow down (HTTP 429). Try again in a few minutes."
            case 500...599:
                return "\(host) had a server error (HTTP \(code)). Try again later."
            default:
                return "\(host) returned HTTP \(code) instead of the page."
            }

        case .unreadablePage(let host):
            return "The page from \(host) couldn't be read as text."

        case .network(let error, let host):
            switch error.code {
            case .secureConnectionFailed, .serverCertificateUntrusted, .serverCertificateHasBadDate,
                 .serverCertificateNotYetValid, .serverCertificateHasUnknownRoot:
                return "Couldn't make a secure connection to \(host). Its security certificate may be misconfigured."
            case .timedOut:
                return "\(host) didn't respond in time."
            case .notConnectedToInternet:
                return "No internet connection."
            case .cannotFindHost, .dnsLookupFailed:
                return "Couldn't find \(host)."
            case .cannotConnectToHost:
                return "Couldn't connect to \(host)."
            default:
                return "Network error for \(host): \(error.localizedDescription)"
            }
        }
    }
}

struct RecipeFetcher {

    static func isFacebook(_ urlString: String) -> Bool {
        let host = URL(string: urlString)?.host?.lowercased() ?? ""
        return host == "facebook.com" || host.hasSuffix(".facebook.com") || host == "fb.watch"
    }

    /// Facebook reel pages have no recipe markup, but they carry the post's text in embedded data.
    /// This returns the caption that contains an ingredient list, or nil if none is found.
    /// It reads only the public page, as a plain download, and never signs in.
    static func publicCaption(from urlString: String) async throws -> String? {
        guard let url = URL(string: urlString) else { return nil }
        let (data, _) = try await URLSession.shared.data(from: url)
        guard let html = String(data: data, encoding: .utf8) else { return nil }

        // The post text appears as JSON string values and as HTML attributes such as title="…".
        // Both keep line breaks as \n. The caption is the shortest candidate with an ingredient list,
        // because longer strings are page scripts.
        let sources: [(pattern: String, isAttribute: Bool)] = [
            (#""((?:[^"\\]|\\.){80,})""#, false),
            (#"(?:title|content|alt)="((?:[^"\\]|\\.){80,})""#, true),
        ]
        var best: String?
        for source in sources {
            guard let regex = try? NSRegularExpression(pattern: source.pattern) else { continue }
            for match in regex.matches(in: html, range: NSRange(html.startIndex..., in: html)) {
                guard let range = Range(match.range(at: 1), in: html) else { continue }
                let candidate = String(html[range])
                guard candidate.range(of: #"(?i)ingredients?\s*:"#, options: .regularExpression) != nil else { continue }
                let decoded = source.isAttribute ? decodeAttributeText(candidate) : decodeJSONString(candidate)
                // Video titles start with view and reaction counts, such as "691K views · 15K reactions | ".
                guard let text = decoded?.replacingOccurrences(
                    of: #"^[^\n]{0,120}?\breactions\s*\|\s*"#,
                    with: "",
                    options: .regularExpression
                ) else { continue }
                // Prefer the candidate that also has the steps. Among equals, take the shortest,
                // since the full caption is shorter than page scripts that quote it.
                if let current = best {
                    let betterSteps = hasStepsHeading(text) && !hasStepsHeading(current)
                    let sameSteps = hasStepsHeading(text) == hasStepsHeading(current)
                    if betterSteps || (sameSteps && text.count < current.count) {
                        best = text
                    }
                } else {
                    best = text
                }
            }
        }
        return best
    }

    private static func hasStepsHeading(_ text: String) -> Bool {
        text.range(of: #"(?i)how to make|instructions|directions"#, options: .regularExpression) != nil
    }

    /// Decodes a JSON string body (\n, \", \uXXXX) by reading it as a JSON string.
    private static func decodeJSONString(_ escaped: String) -> String? {
        guard let json = "\"\(escaped)\"".data(using: .utf8),
              let decoded = try? JSONSerialization.jsonObject(with: json, options: [.fragmentsAllowed]) as? String else {
            return nil
        }
        return decoded
    }

    /// Decodes an HTML attribute value: \n and \" escapes plus HTML entities such as &#x2019;.
    private static func decodeAttributeText(_ text: String) -> String {
        var s = text
            .replacingOccurrences(of: "\\n", with: "\n")
            .replacingOccurrences(of: "\\\"", with: "\"")
            .replacingOccurrences(of: "&quot;", with: "\"")
            .replacingOccurrences(of: "&#39;", with: "'")
            .replacingOccurrences(of: "&amp;", with: "&")
        guard let regex = try? NSRegularExpression(pattern: #"&#(x?)([0-9a-fA-F]+);"#) else { return s }
        // Replace from the end, so earlier ranges stay valid.
        for match in regex.matches(in: s, range: NSRange(s.startIndex..., in: s)).reversed() {
            guard let whole = Range(match.range, in: s),
                  let flag = Range(match.range(at: 1), in: s),
                  let digits = Range(match.range(at: 2), in: s) else { continue }
            let isHex = !s[flag].isEmpty
            guard let code = UInt32(s[digits], radix: isHex ? 16 : 10),
                  let scalar = Unicode.Scalar(code) else { continue }
            s.replaceSubrange(whole, with: String(Character(scalar)))
        }
        return s
    }

    /// Facebook and Instagram wrap outside links in a redirect such as
    /// `https://l.facebook.com/l.php?u=<encoded destination>`. Returns the destination, or the input unchanged.
    /// Also removes Facebook's `fbclid` tracking parameter from the result.
    static func unwrapRedirect(_ urlString: String) -> String {
        var resolved = urlString
        if let url = URL(string: urlString),
           let host = url.host?.lowercased(),
           host == "l.facebook.com" || host == "lm.facebook.com",
           let target = URLComponents(url: url, resolvingAgainstBaseURL: false)?
               .queryItems?
               .first(where: { $0.name == "u" })?
               .value,
           !target.isEmpty {
            resolved = target
        }

        guard var components = URLComponents(string: resolved) else { return resolved }
        if let items = components.queryItems {
            let kept = items.filter { $0.name != "fbclid" }
            components.queryItems = kept.isEmpty ? nil : kept
        }
        return components.string ?? resolved
    }

    /// Downloads the HTML at `urlString`, extracts the recipe title and ingredients.
    static func fetch(from urlString: String) async throws -> RecipeFetchResult {
        guard let url = URL(string: urlString) else {
            throw RecipeFetchError.invalidURL
        }

        let host = url.host ?? urlString

        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await URLSession.shared.data(from: url)
        } catch let error as URLError {
            throw RecipeFetchError.network(error, host: host)
        }

        if let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
            throw RecipeFetchError.httpStatus(http.statusCode, host: host)
        }

        guard let html = String(data: data, encoding: .utf8) else {
            throw RecipeFetchError.unreadablePage(host: host)
        }

        let doc = try SwiftSoup.parse(html)

        // Strategy 1: JSON-LD
        if let result = try extractFromJSONLD(doc) {
            return result
        }

        // Strategy 2: Microdata / class-based fallback
        if let result = try extractFromHTML(doc) {
            return result
        }

        // Strategy 3: read the page as lines, for pages with no recipe markup
        if let result = extractFromPlainText(html) {
            return result
        }

        throw RecipeFetchError.noRecipeFound(host: host)
    }

    // MARK: - JSON-LD Extraction

    private static func extractFromJSONLD(_ doc: Document) throws -> RecipeFetchResult? {
        let scripts = try doc.select("script[type=application/ld+json]")
        for script in scripts {
            let json = script.data()
            guard let data = json.data(using: .utf8) else { continue }

            if let result = parseJSONLD(data) {
                return result
            }
        }
        return nil
    }

    private static func parseJSONLD(_ data: Data) -> RecipeFetchResult? {
        guard let jsonObject = try? JSONSerialization.jsonObject(with: data) else { return nil }

        // Could be a single object or an array
        if let dict = jsonObject as? [String: Any] {
            return recipeFromDict(dict)
        } else if let array = jsonObject as? [[String: Any]] {
            for dict in array {
                if let result = recipeFromDict(dict) {
                    return result
                }
            }
        }
        return nil
    }

    private static func recipeFromDict(_ dict: [String: Any]) -> RecipeFetchResult? {
        // Handle @graph wrapper
        if let graph = dict["@graph"] as? [[String: Any]] {
            for node in graph {
                if let result = recipeFromDict(node) {
                    return result
                }
            }
            return nil
        }

        let isRecipe: Bool
        if let type = dict["@type"] as? String {
            isRecipe = (type == "Recipe")
        } else if let types = dict["@type"] as? [String] {
            isRecipe = types.contains("Recipe")
        } else {
            isRecipe = false
        }
        guard isRecipe else { return nil }

        let title = cleanText(dict["name"] as? String ?? "Untitled Recipe")
        guard let rawIngredients = dict["recipeIngredient"] as? [String], !rawIngredients.isEmpty else {
            return nil
        }
        
        let ingredients = rawIngredients.map(cleanText)
        let steps = dict["recipeInstructions"] as? [Any]

        let prep = minutes(fromISO8601Duration: dict["prepTime"] as? String) ?? 0
        let cook = minutes(fromISO8601Duration: dict["cookTime"] as? String) ?? 0
        let total = minutes(fromISO8601Duration: dict["totalTime"] as? String)
            ?? (prep + cook > 0 ? prep + cook : nil)

        print("Found recipe: \(title) with \(ingredients.count) ingredients and \(steps?.count ?? 0) steps")
        return RecipeFetchResult(title: title, ingredients: ingredients, steps: steps, totalMinutes: total)
    }

    // MARK: - Text Cleanup

    /// Removes leftover HTML tags, decodes common entities, and collapses extra spaces.
    static func cleanText(_ text: String) -> String {
        var s = text.replacingOccurrences(of: #"<[^>]+>"#, with: " ", options: .regularExpression)
        let entities: [(String, String)] = [
            ("&quot;", "\""), ("&#39;", "'"), ("&#x27;", "'"), ("&apos;", "'"),
            ("&lt;", "<"), ("&gt;", ">"), ("&nbsp;", " "),
            ("&rsquo;", "’"), ("&lsquo;", "‘"), ("&rdquo;", "”"), ("&ldquo;", "“"),
            ("&ndash;", "–"), ("&mdash;", "—"),
            ("&frac12;", "½"), ("&frac14;", "¼"), ("&frac34;", "¾"),
            ("&amp;", "&"),  // last, so "&amp;quot;" isn't decoded twice
        ]
        for (entity, replacement) in entities {
            s = s.replacingOccurrences(of: entity, with: replacement)
        }
        s = tidyDecimalAmounts(s)
        s = s.replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
        return s.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Some pages store amounts as long decimals ("0.33333334326744 cup"). Show a common
    /// fraction instead ("1/3 cup"), or two decimal places when no fraction fits.
    static func tidyDecimalAmounts(_ text: String) -> String {
        guard let regex = try? NSRegularExpression(pattern: #"(\d*)\.(\d{3,})"#) else { return text }
        let commonFractions: [(value: Double, text: String)] = [
            (1.0 / 8, "1/8"), (1.0 / 4, "1/4"), (1.0 / 3, "1/3"), (1.0 / 2, "1/2"), (2.0 / 3, "2/3"), (3.0 / 4, "3/4"),
        ]

        var result = text
        let matches = regex.matches(in: result, range: NSRange(result.startIndex..., in: result))
        // Replace from the end, so earlier ranges stay valid.
        for match in matches.reversed() {
            guard let range = Range(match.range, in: result),
                  let value = Double(String(result[range])) else { continue }

            let whole = Int(value)
            let fraction = value - Double(whole)
            let replacement: String
            if let common = commonFractions.first(where: { abs($0.value - fraction) < 0.01 }) {
                replacement = whole > 0 ? "\(whole) \(common.text)" : common.text
            } else {
                replacement = String(format: "%.2f", value)
            }
            result.replaceSubrange(range, with: replacement)
        }
        return result
    }

    // MARK: - Time Parsing

    /// Converts an ISO 8601 duration such as "PT1H30M" or "P0DT0H45M" into minutes.
    static func minutes(fromISO8601Duration raw: String?) -> Int? {
        guard let raw, !raw.isEmpty else { return nil }
        let upper = raw.uppercased()
        let pattern = #"^P(?:(\d+)D)?(?:T(?:(\d+)H)?(?:(\d+)M)?)?$"#
        guard let regex = try? NSRegularExpression(pattern: pattern),
              let match = regex.firstMatch(in: upper, range: NSRange(upper.startIndex..., in: upper)) else {
            return nil
        }

        func group(_ index: Int) -> Int {
            guard let range = Range(match.range(at: index), in: upper) else { return 0 }
            return Int(upper[range]) ?? 0
        }

        let total = group(1) * 1440 + group(2) * 60 + group(3)
        return total > 0 ? total : nil
    }

    // MARK: - Steps Extraction

    /// Converts the raw `[Any]?` steps from JSON-LD into plain `[String]`.
    /// Handles three common formats:
    ///  - `[String]`
    ///  - `[{"@type": "HowToStep", "text": "..."}]`
    ///  - `[{"@type": "HowToSection", "itemListElement": [...]}]`
    static func extractSteps(from raw: [Any]?) -> [String] {
        guard let raw else { return [] }
        var result: [String] = []
        for item in raw {
            if let s = item as? String {
                let trimmed = s.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty { result.append(trimmed) }
            } else if let dict = item as? [String: Any] {
                if let text = dict["text"] as? String {
                    let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !trimmed.isEmpty { result.append(trimmed) }
                } else if let subItems = dict["itemListElement"] as? [[String: Any]] {
                    for sub in subItems {
                        if let text = sub["text"] as? String {
                            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
                            if !trimmed.isEmpty { result.append(trimmed) }
                        }
                    }
                }
            }
        }
        return result.map(cleanText)
    }

    // MARK: - Plain-Text Fallback

    private static let stepsHeadingPattern = #"^(instructions|directions|method|preparation|steps)( \(.*\))?:?$"#

    /// Last resort for pages with no recipe markup. Reads the page as lines and looks for an
    /// "Ingredients" heading with its list under it, and an "Instructions" or "Directions"
    /// heading with the steps under it.
    private static func extractFromPlainText(_ html: String) -> RecipeFetchResult? {
        let lines = plainTextLines(from: html)

        guard let ingredientsStart = lines.firstIndex(where: { isHeading($0, pattern: #"^ingredients?:?$"#) }) else {
            return nil
        }

        var ingredients: [String] = []
        var index = ingredientsStart + 1
        while index < lines.count, ingredients.count < 60 {
            let line = lines[index]
            if isHeading(line, pattern: stepsHeadingPattern) || isStopLine(line) { break }
            if line.count < 200 { ingredients.append(line) }
            index += 1
        }
        guard ingredients.count >= 2 else { return nil }

        var steps: [String] = []
        if let stepsStart = lines.firstIndex(where: { isHeading($0, pattern: stepsHeadingPattern) }) {
            var stepIndex = stepsStart + 1
            while stepIndex < lines.count, steps.count < 40 {
                let line = lines[stepIndex]
                if isStopLine(line) { break }
                // Real steps are sentences. Short lines without punctuation are usually page footers.
                if line.count > 20, let last = line.last, ".!?".contains(last) {
                    steps.append(line)
                }
                stepIndex += 1
            }
        }

        return RecipeFetchResult(
            title: plainTextTitle(html) ?? "Untitled Recipe",
            ingredients: ingredients,
            steps: steps.isEmpty ? nil : steps,
            totalMinutes: nil
        )
    }

    /// The page's visible text, one entry per line. Block tags become line breaks.
    private static func plainTextLines(from html: String) -> [String] {
        var s = html.replacingOccurrences(of: #"(?si)<(script|style)[^>]*>.*?</\1>"#, with: "", options: .regularExpression)
        s = s.replacingOccurrences(of: #"(?i)<br\s*/?>|</?(p|li|ul|ol|div|h[1-6]|tr|section|article|header|footer)\b[^>]*>"#, with: "\n", options: .regularExpression)
        s = s.replacingOccurrences(of: #"<[^>]+>"#, with: "", options: .regularExpression)
        return s
            .components(separatedBy: .newlines)
            .map { cleanText($0) }
            .filter { !$0.isEmpty }
    }

    private static func plainTextTitle(_ html: String) -> String? {
        // The <title> tag is usually the page's own name. Skip very long text, such as a browser warning.
        for pattern in [#"(?si)<title[^>]*>.*?</title>"#, #"(?si)<h1[^>]*>.*?</h1>"#] {
            guard let range = html.range(of: pattern, options: .regularExpression) else { continue }
            let inner = String(html[range]).replacingOccurrences(of: #"<[^>]+>"#, with: "", options: .regularExpression)
            let cleaned = cleanText(inner)
            if !cleaned.isEmpty, cleaned.count <= 120 { return cleaned }
        }
        return nil
    }

    private static func isHeading(_ line: String, pattern: String) -> Bool {
        line.range(of: pattern, options: [.regularExpression, .caseInsensitive]) != nil
    }

    /// Lines that start a section after the recipe, such as nutrition or comments.
    private static func isStopLine(_ line: String) -> Bool {
        line.range(
            of: #"^(nutrition|notes?|share|comments?|related|advertisement|recommended|you (may|might) (also )?like|more from|latest|watch|don'?t miss|sign up|subscribe|click here)\b"#,
            options: [.regularExpression, .caseInsensitive]
        ) != nil
    }

    // MARK: - HTML Fallback

    private static func extractFromHTML(_ doc: Document) throws -> RecipeFetchResult? {
        // Look for elements whose class or id contains "ingredient"
        let candidates = try doc.select("[class*=ingredient] li, [id*=ingredient] li, .wprm-recipe-ingredient")
        guard !candidates.isEmpty() else { return nil }

        var ingredients: [String] = []
        for el in candidates {
            let text = try el.text().trimmingCharacters(in: .whitespacesAndNewlines)
            if !text.isEmpty {
                ingredients.append(text)
            }
        }

        guard !ingredients.isEmpty else { return nil }

        // Try to get a title
        let titleEl = try doc.select("h2.wprm-recipe-name, .recipe-title, [class*=recipe] h1, [class*=recipe] h2").first()
        let title = try titleEl?.text() ?? doc.title()
        
        let stepsCandidates = try doc.select("[class*=instruction] li, [id*=instruction] li, .wprm-recipe-instruction")
        guard !stepsCandidates.isEmpty() else { return RecipeFetchResult(title: title, ingredients: ingredients, steps: nil, source: .html) }
        var steps: [String] = []
        for el in stepsCandidates {
            let text = try el.text().trimmingCharacters(in: .whitespacesAndNewlines)
            if !text.isEmpty {
                steps.append(text)
            }
        }

        return RecipeFetchResult(title: title, ingredients: ingredients, steps: steps, source: .html)
    }
}
