import Foundation

enum OCRThinkingLevel: String, CaseIterable, Identifiable, Codable, Sendable {
    case minimal
    case low
    case medium
    case high
    case xhigh

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .minimal: return "Minimal"
        case .low: return "Low"
        case .medium: return "Medium"
        case .high: return "High"
        case .xhigh: return "Extra High"
        }
    }
}

enum OCRModelOption: String, CaseIterable, Identifiable, Codable, Sendable {
    case neon = "gemini-4-neon"
    // Use the canonical model ID returned by the Interactions API ("gemini-helium",
    // rather than the "gemini-4-helium" alias) so strict model verification passes.
    case helium = "gemini-helium"

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .neon: return "Gemini 4 Neon"
        case .helium: return "Gemini 4 Helium"
        }
    }

    var supportedThinkingLevels: [OCRThinkingLevel] {
        switch self {
        case .neon: return [.low, .medium, .high, .xhigh]
        case .helium: return [.minimal, .low, .medium, .high, .xhigh]
        }
    }

    func clampedThinkingLevel(_ level: OCRThinkingLevel) -> OCRThinkingLevel {
        supportedThinkingLevels.contains(level) ? level : .low
    }
}

enum OCRPassCount: Int, CaseIterable, Identifiable, Codable, Sendable {
    case one = 1
    case two = 2

    var id: Int { rawValue }

    var displayName: String {
        switch self {
        case .one: return "1 request"
        case .two: return "2 requests"
        }
    }
}

/// Runs one or two independent OCR-only passes per page, reconciles when
/// double-checking, and grades locally. Successful readings are cached.
struct WorksheetOCR {
    static let defaultModel: OCRModelOption = .neon
    static let defaultThinkingLevel: OCRThinkingLevel = .low
    static let defaultPassCount: OCRPassCount = .one
    static let geminiModel = defaultModel.rawValue

    let apiKey: String
    let model: String
    var thinkingLevel: OCRThinkingLevel = Self.defaultThinkingLevel
    var passCount: OCRPassCount = Self.defaultPassCount
    var sessionOverride: URLSession? = nil

    struct Analysis {
        let review: Review
        let transcription: Transcription
        let verification: HandwritingVerification
    }

    func review(
        jpegData: Data,
        firstReading: Transcription? = nil,
        secondReading: Transcription? = nil,
        context: String = "worksheet",
        checkpoint: @escaping @Sendable (Transcription, Bool) async throws -> Void = { _, _ in }
    ) async throws -> Analysis {
        let transcription: Transcription
        let verification: HandwritingVerification
        let chosenTitle: String
        if passCount == .one {
            transcription = try await read(jpegData: jpegData, cached: firstReading, second: false,
                                           context: context, checkpoint: checkpoint)
            verification = Self.singlePassVerification(for: transcription)
            chosenTitle = Self.normalizeWorksheetTitle(transcription.worksheetTitle)
        } else {
            // Neither reader sees the other's output. Starting together both
            // removes first-pass anchoring and avoids a second serial API wait.
            async let first = read(jpegData: jpegData, cached: firstReading, second: false,
                                   context: context, checkpoint: checkpoint)
            async let second = read(jpegData: jpegData, cached: secondReading, second: true,
                                    context: context, checkpoint: checkpoint)
            let (firstResult, independent) = try await (first, second)
            transcription = firstResult
            verification = Self.reconcile(first: firstResult, second: independent)
            chosenTitle = Self.pickWorksheetTitle(first: firstResult.worksheetTitle, second: independent.worksheetTitle)
        }
        var review = try Self.buildReview(
            transcription: transcription,
            verification: verification,
            model: model,
            ocrPasses: passCount.rawValue,
            verificationPasses: passCount.rawValue
        )
        review.worksheetTitle = chosenTitle
        // A disagreement about the printed problem cannot receive an automatic
        // grade. Correcting the expression in Review clears this requirement.
        for index in review.problems.indices {
            if verification.problems[index].verificationNote.hasPrefix("Printed problem differs") {
                review.problems[index].requiresExpressionConfirmation = true
            }
        }
        review.problems = Self.sortedProblemIndices(review.problems).map { review.problems[$0] }
        review = Grader.gradeReview(review)
        return Analysis(review: review, transcription: transcription, verification: verification)
    }

    private func read(
        jpegData: Data, cached: Transcription?, second: Bool, context: String,
        checkpoint: @escaping @Sendable (Transcription, Bool) async throws -> Void
    ) async throws -> Transcription {
        if let cached { return cached }
        let label = second ? "independent-reading" : "first-reading"
        let effectiveThinking = OCRModelOption(rawValue: model)?.clampedThinkingLevel(thinkingLevel) ?? thinkingLevel
        let text = try await GeminiInteractionsClient(
            apiKey: apiKey,
            model: model,
            thinkingLevel: effectiveThinking.rawValue,
            sessionOverride: sessionOverride
        ).createStructuredInteraction(
            promptText: Prompts.transcription + (second ? "\n\nINDEPENDENT CHECK: Inspect every printed operand and the actual pencil strokes particularly carefully, including faint leading digits under the operator sign and the exact page code at the top-left. Do not reconstruct handwriting from what would make the equation correct." : ""),
            jpegData: jpegData, schema: GeminiSchemas.parsed(GeminiSchemas.transcription),
            label: label, context: context
        )
        let reading = try Self.decodeValidated(Transcription.self, from: text, label: label)
        try reading.validate()
        try await checkpoint(reading, second)
        return reading
    }

    static func normalizeWorksheetTitle(_ raw: String) -> String {
        let trimmed = raw
            .replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        // Collapse spaces in a leading sheet code like "B 156b" -> "B156b" and
        // separate an optional topic subtitle with " — ".
        let pattern = #"^([A-Z]{1,2})\s*(\d{1,4})\s*([aAbB])?(?:\s*(?:[-–—:·|]\s*|\s+)(.+))?$"#
        guard let regex = try? NSRegularExpression(pattern: pattern),
              let match = regex.firstMatch(in: trimmed, range: NSRange(trimmed.startIndex..., in: trimmed)),
              let prefixRange = Range(match.range(at: 1), in: trimmed),
              let digitsRange = Range(match.range(at: 2), in: trimmed)
        else { return trimmed }
        let prefix = String(trimmed[prefixRange]).uppercased()
        let digits = String(trimmed[digitsRange])
        let side = Range(match.range(at: 3), in: trimmed).map { String(trimmed[$0]).lowercased() } ?? ""
        let code = "\(prefix)\(digits)\(side)"
        if let restRange = Range(match.range(at: 4), in: trimmed) {
            let rest = String(trimmed[restRange]).trimmingCharacters(in: .whitespacesAndNewlines)
            if !rest.isEmpty { return "\(code) — \(rest)" }
        }
        return code
    }

    static func shortWorksheetTitle(_ raw: String) -> String {
        let normalized = normalizeWorksheetTitle(raw)
        if let range = normalized.range(of: " — ") {
            return String(normalized[..<range.lowerBound])
        }
        return normalized
    }

    private static func hasLeadingSheetCode(_ normalized: String) -> Bool {
        normalized.range(of: #"^[A-Z]{1,3}\d{1,4}[ab]?(?:\b| —)"#, options: .regularExpression) != nil
    }

    static func pickWorksheetTitle(first: String, second: String) -> String {
        let a = normalizeWorksheetTitle(first)
        let b = normalizeWorksheetTitle(second)
        let aHas = hasLeadingSheetCode(a)
        let bHas = hasLeadingSheetCode(b)
        if aHas && !bHas {
            if !a.contains(" — "), !b.isEmpty { return "\(a) — \(b)" }
            return a
        }
        if bHas && !aHas {
            if !b.contains(" — "), !a.isEmpty { return "\(b) — \(a)" }
            return b
        }
        if aHas && bHas {
            return a.count >= b.count ? a : b
        }
        return !a.isEmpty ? a : b
    }

    static func displayExpression(_ raw: String) -> String {
        let lines = raw
            .components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        guard !lines.isEmpty else { return raw.trimmingCharacters(in: .whitespacesAndNewlines) }
        var parts: [String] = []
        for (idx, line) in lines.enumerated() {
            if line.range(of: #"^[-_=─—]+$"#, options: .regularExpression) != nil {
                if idx < lines.count - 1 { parts.append("=") }
            } else {
                parts.append(line)
            }
        }
        var joined = parts.joined(separator: " ")
            .replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        joined = joined.replacingOccurrences(
            of: #"\s*=\s*(?:\[\s*\]\s*)*$"#,
            with: "",
            options: .regularExpression
        )
        return joined.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func normalizedAnswer(_ value: String) -> String {
        value.components(separatedBy: .whitespacesAndNewlines).joined()
    }

    static func sortedProblemIndices(_ problems: [Problem]) -> [Int] {
        func sortKey(_ number: String) -> (Int, Int, String) {
            if let range = number.range(of: #"[0-9]+"#, options: .regularExpression),
               let value = Int(number[range]) {
                return (0, value, number)
            }
            return (1, Int.max, number)
        }
        return problems.indices.sorted { lhs, rhs in
            let a = sortKey(problems[lhs].number)
            let b = sortKey(problems[rhs].number)
            if a.0 != b.0 { return a.0 < b.0 }
            if a.1 != b.1 { return a.1 < b.1 }
            return lhs < rhs
        }
    }

    static func singlePassVerification(for transcription: Transcription) -> HandwritingVerification {
        HandwritingVerification(problems: transcription.problems.enumerated().map { index, problem in
            let trimmed = problem.studentAnswer.trimmingCharacters(in: .whitespacesAndNewlines)
            let lowConfidence = problem.confidence < 0.85
            return HandwritingVerificationItem(
                index: index,
                studentAnswer: trimmed,
                confidence: problem.confidence,
                needsConfirmation: lowConfidence,
                verificationNote: lowConfidence ? "Faint or unclear handwriting. Check against the scan." : ""
            )
        })
    }

    static func reconcile(first: Transcription, second: Transcription) -> HandwritingVerification {
        func identity(_ value: String) -> String {
            value.lowercased().filter { $0.isLetter || $0.isNumber }
        }
        func expressionKey(_ value: String) -> String {
            displayExpression(value)
                .replacingOccurrences(of: "−", with: "-")
                .replacingOccurrences(of: "–", with: "-")
                .replacingOccurrences(of: "—", with: "-")
                .replacingOccurrences(of: #"(?:\[\s*\]\s*)+"#, with: "?", options: .regularExpression)
                .replacingOccurrences(of: #"[□☐]+"#, with: "?", options: .regularExpression)
                .replacingOccurrences(of: #"\s+"#, with: "", options: .regularExpression)
                .replacingOccurrences(of: "×", with: "*")
                .replacingOccurrences(of: "÷", with: "/")
                .replacingOccurrences(of: #"=\??$"#, with: "", options: .regularExpression)
        }
        let byNumber = Dictionary(grouping: second.problems, by: { identity($0.number) })
        let firstCounts = Dictionary(grouping: first.problems, by: { identity($0.number) })
        var result = first.problems.enumerated().map { index, initial in
            let id = identity(initial.number)
            let candidates = byNumber[id] ?? []
            guard !id.isEmpty, candidates.count == 1, firstCounts[id]?.count == 1,
                  let check = candidates.first else {
                return HandwritingVerificationItem(index: index, studentAnswer: initial.studentAnswer,
                    confidence: min(initial.confidence, 0.5), needsConfirmation: true,
                    verificationNote: "Could not match this problem. Check against the scan.")
            }
            let expressionMatches = expressionKey(initial.expression) == expressionKey(check.expression)
            let initialTrimmed = initial.studentAnswer.trimmingCharacters(in: .whitespacesAndNewlines)
            let checkTrimmed = check.studentAnswer.trimmingCharacters(in: .whitespacesAndNewlines)
            let answerMatches = normalizedAnswer(initialTrimmed) == normalizedAnswer(checkTrimmed)
            let confidence = min(initial.confidence, check.confidence)
            let answerNote = "Looked like \(initialTrimmed.isEmpty ? "blank" : initialTrimmed) or \(checkTrimmed.isEmpty ? "blank" : checkTrimmed). Check against the scan."
            let note: String
            if !expressionMatches && !answerMatches {
                note = "Printed problem differs between readings: \(displayExpression(check.expression)). \(answerNote)"
            } else if !expressionMatches {
                note = "Printed problem differs between readings: \(displayExpression(check.expression)). Confirm the expression."
            } else if !answerMatches {
                note = answerNote
            } else {
                note = ""
            }
            return HandwritingVerificationItem(index: index, studentAnswer: checkTrimmed,
                confidence: confidence, needsConfirmation: !expressionMatches || !answerMatches || confidence < 0.85,
                verificationNote: note)
        }
        if second.problems.count != first.problems.count {
            for index in result.indices {
                result[index].needsConfirmation = true
                if !result[index].verificationNote.hasPrefix("Printed problem differs") {
                    result[index].verificationNote = "Problem count differed. Check that the whole page was captured."
                }
            }
        }
        return HandwritingVerification(problems: result)
    }

    private static func decodeValidated<T: Decodable>(
        _ type: T.Type,
        from text: String,
        label: String
    ) throws -> T {
        guard let data = text.data(using: .utf8) else {
            throw GeminiInteractionsClient.ClientError.emptyOutput(label)
        }
        do {
            return try JSONDecoder().decode(type, from: data)
        } catch {
            throw GeminiInteractionsClient.ClientError.api(
                "Gemini returned a malformed \(label)"
            )
        }
    }

    static func buildReview(
        transcription: Transcription,
        verification: HandwritingVerification,
        model: String,
        reviewedAt: String = Timestamps.isoString(),
        ocrPasses: Int = 2,
        verificationPasses: Int = 2
    ) throws -> Review {
        var byIndex: [Int: HandwritingVerificationItem] = [:]
        for item in verification.problems {
            byIndex[item.index] = item
        }
        guard byIndex.count == transcription.problems.count else {
            throw ContractError.invalid(
                "Gemini returned duplicate or missing handwriting verification entries"
            )
        }

        var problems: [Problem] = []
        for (index, transcribed) in transcription.problems.enumerated() {
            guard let check = byIndex[index] else {
                throw ContractError.invalid("Gemini did not verify problem \(index + 1)")
            }
            problems.append(
                Problem(
                    number: transcribed.number,
                    expression: transcribed.expression,
                    studentAnswer: check.studentAnswer,
                    confidence: check.confidence,
                    correctAnswer: "",
                    isCorrect: false,
                    initialStudentAnswer: transcribed.studentAnswer,
                    handwritingVerified: !check.needsConfirmation && check.confidence >= 0.85,
                    verificationNote: check.verificationNote
                )
            )
        }

        let review = Review(
            schemaVersion: Contracts.sessionSchemaVersion,
            worksheetTitle: normalizeWorksheetTitle(transcription.worksheetTitle),
            summary: "",
            problems: problems,
            model: model,
            reviewedAt: reviewedAt,
            ocrPasses: ocrPasses,
            verificationPasses: verificationPasses,
            gradingMethod: .localArithmetic
        )
        return Grader.gradeReview(review)
    }
}
