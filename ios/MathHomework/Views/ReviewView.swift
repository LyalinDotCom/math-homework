import SwiftUI

/// One page's extracted work: compare against the scan, fix anything the OCR
/// misread, and override grades with a swipe. Corrections regrade locally on
/// save, exactly like the desktop app.
struct ReviewView: View {
    @Environment(AppModel.self) private var model
    let sessionId: String
    let page: SessionPage

    private enum ProblemFilter: String, CaseIterable, Identifiable {
        case all
        case issues
        var id: String { rawValue }
    }

    @State private var review: Review
    @State private var savedReview: Review
    @State private var filter: ProblemFilter = .all
    @State private var showsSaved = false
    @State private var showsZoom = false
    @State private var thumbnail: UIImage?
    @State private var saveError: String?
    @FocusState private var focusedField: String?

    init(sessionId: String, page: SessionPage) {
        self.sessionId = sessionId
        self.page = page
        _review = State(initialValue: page.review)
        _savedReview = State(initialValue: page.review)
    }

    private var isDirty: Bool { review != savedReview }

    private var orderedIndices: [Int] {
        WorksheetOCR.sortedProblemIndices(review.problems)
    }

    private func isNeedsCheck(_ problem: Problem) -> Bool {
        if problem.manualIsCorrect != nil { return false }
        return problem.calculatedIsCorrect == nil || problem.handwritingVerified == false
    }

    private func isWrong(_ problem: Problem) -> Bool {
        !problem.isCorrect && !(problem.calculatedIsCorrect == nil && problem.manualIsCorrect == nil)
    }

    private var displayedIndices: [Int] {
        switch filter {
        case .all:
            return orderedIndices
        case .issues:
            return orderedIndices.filter { idx in
                let p = review.problems[idx]
                return isWrong(p) || isNeedsCheck(p)
            }
        }
    }

    var body: some View {
        let issueCount = review.problems.filter { isWrong($0) || isNeedsCheck($0) }.count
        let showFilter = issueCount > 0 && issueCount < review.problems.count

        List {
            Section {
                header
            }

            if showFilter {
                Section {
                    Picker("Filter", selection: $filter) {
                        Text("All (\(review.problems.count))").tag(ProblemFilter.all)
                        Text("Needs attention (\(issueCount))").tag(ProblemFilter.issues)
                    }
                    .pickerStyle(.segmented)
                    .listRowInsets(EdgeInsets(top: 0, leading: 0, bottom: 0, trailing: 0))
                    .listRowBackground(Color.clear)
                }
            }

            Section {
                if review.problems.isEmpty {
                    Text("No readable math problems were found on this page.")
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(displayedIndices, id: \.self) { index in
                        problemRow(index: index)
                    }
                }
            } header: {
                Text("Problems")
            } footer: {
                if !review.problems.isEmpty {
                    Text("Tap a value to edit a typo. Swipe right for correct, left for wrong.")
                }
            }
        }
        .listStyle(.insetGrouped)
        .scrollDismissesKeyboard(.interactively)
        .safeAreaInset(edge: .bottom) {
            if isDirty || showsSaved {
                saveBar
            }
        }
        .toolbar {
            ToolbarItemGroup(placement: .keyboard) {
                Spacer()
                Button("Done") { focusedField = nil }
            }
        }
        .fullScreenCover(isPresented: $showsZoom) {
            ZoomableImageScreen(imageURL: page.imageURL)
        }
        .alert(
            "Could not save changes",
            isPresented: Binding(
                get: { saveError != nil },
                set: { if !$0 { saveError = nil } }
            )
        ) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(saveError ?? "")
        }
        .task(id: page.id) {
            let url = page.imageURL
            thumbnail = await Task.detached(priority: .utility) {
                Thumbnailer.thumbnail(from: url, maxPixel: 480)
            }.value
        }
    }

    // MARK: - Header

    private var header: some View {
        let correct = review.problems.filter(\.isCorrect).count
        let wrong = review.problems.filter(isWrong).count
        let toCheck = review.problems.filter(isNeedsCheck).count
        return HStack(spacing: 14) {
            Button {
                showsZoom = true
            } label: {
                HStack(spacing: 14) {
                    PageThumbnail(image: thumbnail)
                        .frame(width: 52, height: 68)
                    VStack(alignment: .leading, spacing: 6) {
                        Text("\(correct) of \(review.problems.count) correct")
                            .font(.title3.weight(.semibold))
                            .monospacedDigit()
                            .foregroundStyle(.primary)
                        HStack(spacing: 8) {
                            if wrong > 0 {
                                statusPill("\(wrong) wrong", color: .red)
                            }
                            if toCheck > 0 {
                                statusPill("\(toCheck) to check", color: .orange)
                            }
                            if wrong == 0 && toCheck == 0 && !review.problems.isEmpty {
                                statusPill("All good", color: .green)
                            }
                        }
                        Label("Tap to view scan", systemImage: "plus.magnifyingglass")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
            }
            .buttonStyle(.plain)

            Spacer(minLength: 4)

            Button {
                model.recheckPage(sessionId: sessionId, page: page)
            } label: {
                Label("Rescan", systemImage: "arrow.clockwise")
                    .font(.subheadline.weight(.medium))
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .disabled(isDirty)
        }
        .padding(.vertical, 2)
    }

    private func statusPill(_ text: String, color: Color) -> some View {
        Text(text)
            .font(.caption.weight(.semibold))
            .monospacedDigit()
            .foregroundStyle(color)
            .padding(.horizontal, 7)
            .padding(.vertical, 2)
            .background(color.opacity(0.14), in: Capsule())
    }

    // MARK: - Problem rows

    private func formattedNumber(_ raw: String, fallbackIndex: Int) -> String {
        let stripped = raw
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet(charactersIn: "()"))
            .replacingOccurrences(of: #"\s+"#, with: "", options: .regularExpression)
        return stripped.isEmpty ? "\(fallbackIndex + 1)" : stripped
    }

    private func expressionBinding(_ index: Int) -> Binding<String> {
        Binding {
            WorksheetOCR.displayExpression(review.problems[index].expression)
        } set: { newValue in
            let currentDisplay = WorksheetOCR.displayExpression(review.problems[index].expression)
            guard currentDisplay != newValue else { return }
            review.problems[index].expression = newValue
            review.problems[index].requiresExpressionConfirmation = false
            if review.problems[index].verificationNote?.hasPrefix("Printed problem differs") == true {
                review.problems[index].verificationNote = ""
            }
            regradeInPlace(index)
        }
    }

    private func answerBinding(_ index: Int) -> Binding<String> {
        Binding {
            review.problems[index].studentAnswer
        } set: { newValue in
            guard review.problems[index].studentAnswer != newValue else { return }
            review.problems[index].studentAnswer = newValue
            review.problems[index].handwritingVerified = true
            review.problems[index].verificationNote = ""
            regradeInPlace(index)
        }
    }

    private func regradeInPlace(_ index: Int) {
        review.problems[index] = Grader.gradeProblem(review.problems[index])
    }

    private func friendlyNote(for problem: Problem) -> String? {
        if problem.manualIsCorrect != nil { return nil }
        let needsAttention = problem.handwritingVerified == false || problem.requiresExpressionConfirmation == true
        guard needsAttention else { return nil }
        let raw = (problem.verificationNote ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        if raw.hasPrefix("Printed problem differs between readings:") {
            let rest = raw
                .replacingOccurrences(of: "Printed problem differs between readings:", with: "")
                .replacingOccurrences(of: "Confirm the expression.", with: "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .trimmingCharacters(in: CharacterSet(charactersIn: "."))
            if !rest.isEmpty {
                return "Check problem — also looked like \(WorksheetOCR.displayExpression(rest))"
            }
            return "Check the printed problem against the scan"
        }
        if raw.hasPrefix("Independent readings disagree") {
            if let initAns = problem.initialStudentAnswer?.trimmingCharacters(in: .whitespacesAndNewlines),
               !initAns.isEmpty,
               WorksheetOCR.normalizedAnswer(initAns) != WorksheetOCR.normalizedAnswer(problem.studentAnswer) {
                let cur = problem.studentAnswer.trimmingCharacters(in: .whitespacesAndNewlines)
                return "Check scan — looked like \(initAns) or \(cur.isEmpty ? "blank" : cur)"
            }
            return "Check scan — unclear handwriting"
        }
        if raw.hasPrefix("Looked like ") {
            return "Check scan — \(raw.prefix(1).lowercased() + raw.dropFirst())"
                .replacingOccurrences(of: ". Check against the scan.", with: "")
        }
        if raw.localizedCaseInsensitiveContains("could not uniquely match") || raw.localizedCaseInsensitiveContains("Could not match") {
            return "Check scan — couldn't match this problem cleanly"
        }
        if raw.localizedCaseInsensitiveContains("different problem counts") || raw.localizedCaseInsensitiveContains("Problem count differed") {
            return "Check scan — make sure the whole page is visible"
        }
        if !raw.isEmpty {
            return raw
        }
        return "Check scan — faint or unclear handwriting"
    }

    private func problemRow(index: Int) -> some View {
        let problem = review.problems[index]
        let pending = problem.calculatedIsCorrect == nil && problem.manualIsCorrect == nil
        let needsCheck = isNeedsCheck(problem)
        let wrong = isWrong(problem)
        let accent: Color = pending ? .orange : (wrong ? .red : (needsCheck ? .orange : .green))
        let note = friendlyNote(for: problem)

        let initAns = problem.initialStudentAnswer?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let curAns = problem.studentAnswer.trimmingCharacters(in: .whitespacesAndNewlines)
        let showChoiceButtons = problem.handwritingVerified == false
            && problem.manualIsCorrect == nil
            && !initAns.isEmpty
            && !curAns.isEmpty
            && WorksheetOCR.normalizedAnswer(initAns) != WorksheetOCR.normalizedAnswer(curAns)

        return HStack(alignment: .top, spacing: 12) {
            Text(formattedNumber(problem.number, fallbackIndex: index))
                .font(.caption.weight(.semibold))
                .monospacedDigit()
                .foregroundStyle(.secondary)
                .frame(minWidth: 26, minHeight: 26)
                .background(Color(.tertiarySystemFill), in: Circle())
                .padding(.top, 1)

            VStack(alignment: .leading, spacing: 8) {
                TextField("Problem", text: expressionBinding(index))
                    .font(.body.weight(.semibold).monospacedDigit())
                    .keyboardType(.numbersAndPunctuation)
                    .autocorrectionDisabled()
                    .focused($focusedField, equals: "expression-\(index)")

                HStack(spacing: 8) {
                    Text("Wrote")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)

                    TextField("Blank", text: answerBinding(index))
                        .font(.body.weight(wrong ? .semibold : .medium).monospacedDigit())
                        .foregroundStyle(wrong ? Color.red : Color.primary)
                        .keyboardType(.numbersAndPunctuation)
                        .autocorrectionDisabled()
                        .fixedSize(horizontal: true, vertical: false)
                        .frame(minWidth: 44, alignment: .leading)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(
                            (wrong ? Color.red : (needsCheck ? Color.orange : Color(.tertiarySystemFill)))
                                .opacity(wrong || needsCheck ? 0.12 : 1),
                            in: RoundedRectangle(cornerRadius: 6)
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: 6)
                                .strokeBorder(
                                    (wrong ? Color.red : (needsCheck ? Color.orange : Color(.separator)))
                                        .opacity(wrong || needsCheck ? 0.35 : 0.4),
                                    lineWidth: 0.75
                                )
                        )
                        .focused($focusedField, equals: "answer-\(index)")

                    if wrong, !problem.correctAnswer.isEmpty, problem.correctAnswer != "Check manually" {
                        HStack(spacing: 4) {
                            Text("Should be")
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                            Text(problem.correctAnswer)
                                .font(.body.weight(.bold).monospacedDigit())
                                .foregroundStyle(.green)
                        }
                    } else if pending {
                        Text("Needs check")
                            .font(.subheadline.weight(.medium))
                            .foregroundStyle(.orange)
                    }
                }

                if let note {
                    Label(note, systemImage: "exclamationmark.triangle.fill")
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.orange)
                }

                if showChoiceButtons {
                    HStack(spacing: 8) {
                        Button("Wrote \(initAns)") {
                            chooseAnswer(index: index, value: initAns)
                        }
                        Button("Wrote \(curAns)") {
                            chooseAnswer(index: index, value: curAns)
                        }
                    }
                    .font(.caption.weight(.semibold).monospacedDigit())
                    .buttonStyle(.bordered)
                    .controlSize(.mini)
                    .tint(.orange)
                }

                if problem.requiresExpressionConfirmation == true {
                    Button("Problem looks right") {
                        review.problems[index].requiresExpressionConfirmation = false
                        review.problems[index].verificationNote = ""
                        regradeInPlace(index)
                        Haptics.tap()
                    }
                    .font(.caption.weight(.semibold))
                    .buttonStyle(.bordered)
                    .controlSize(.mini)
                    .tint(.orange)
                }
            }

            Spacer(minLength: 4)

            gradeMenu(index: index)
        }
        .padding(.vertical, 6)
        .listRowBackground(
            accent
                .opacity(wrong || pending || needsCheck ? 0.08 : 0.0)
                .background(Color(.secondarySystemGroupedBackground))
        )
        .swipeActions(edge: .leading, allowsFullSwipe: true) {
            Button {
                override(index: index, manual: true)
            } label: {
                Label("Correct", systemImage: "checkmark")
            }
            .tint(.green)
        }
        .swipeActions(edge: .trailing, allowsFullSwipe: false) {
            Button {
                override(index: index, manual: false)
            } label: {
                Label("Wrong", systemImage: "xmark")
            }
            .tint(.red)
            if problem.manualIsCorrect != nil {
                Button {
                    override(index: index, manual: nil)
                } label: {
                    Label("Auto", systemImage: "arrow.uturn.backward")
                }
            }
        }
    }

    private func chooseAnswer(index: Int, value: String) {
        review.problems[index].studentAnswer = value
        review.problems[index].handwritingVerified = true
        review.problems[index].verificationNote = ""
        regradeInPlace(index)
        Haptics.tap()
    }

    private func gradeMenu(index: Int) -> some View {
        let problem = review.problems[index]
        let pending = problem.calculatedIsCorrect == nil && problem.manualIsCorrect == nil
        let needsCheck = isNeedsCheck(problem)
        let symbol: String
        let color: Color
        if pending {
            symbol = "questionmark.circle.fill"
            color = .orange
        } else if problem.isCorrect {
            symbol = needsCheck ? "exclamationmark.circle.fill" : "checkmark.circle.fill"
            color = needsCheck ? .orange : .green
        } else {
            symbol = "xmark.circle.fill"
            color = .red
        }
        return Menu {
            Button {
                override(index: index, manual: true)
            } label: {
                Label("Mark Correct", systemImage: "checkmark.circle")
            }
            Button {
                override(index: index, manual: false)
            } label: {
                Label("Mark Wrong", systemImage: "xmark.circle")
            }
            Button {
                override(index: index, manual: nil)
            } label: {
                Label("Use Automatic Grade", systemImage: "arrow.uturn.backward")
            }
        } label: {
            VStack(spacing: 2) {
                Image(systemName: symbol)
                    .font(.title2)
                    .foregroundStyle(color)
                if problem.manualIsCorrect != nil {
                    Text("manual")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            }
        }
    }

    private func override(index: Int, manual: Bool?) {
        review.problems[index].manualIsCorrect = manual
        if manual != nil {
            review.problems[index].handwritingVerified = true
            review.problems[index].requiresExpressionConfirmation = false
            review.problems[index].verificationNote = ""
        }
        regradeInPlace(index)
        Haptics.tap()
    }

    // MARK: - Save

    private var saveBar: some View {
        HStack(spacing: 12) {
            Text(showsSaved ? "Saved." : "Unsaved edits")
                .font(.subheadline)
                .foregroundStyle(.secondary)
            Spacer()
            Button {
                save()
            } label: {
                if showsSaved {
                    Label("Saved", systemImage: "checkmark")
                        .font(.headline)
                } else {
                    Text("Save")
                        .font(.headline)
                }
            }
            .buttonStyle(.borderedProminent)
            .disabled(!isDirty)
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 10)
        .background(.bar)
        .transition(.move(edge: .bottom).combined(with: .opacity))
    }

    private func save() {
        focusedField = nil
        do {
            let saved = try model.saveReview(sessionId: sessionId, pageId: page.id, review: review)
            review = saved
            savedReview = saved
            Haptics.success()
            withAnimation { showsSaved = true }
            Task {
                try? await Task.sleep(nanoseconds: 1_600_000_000)
                withAnimation { showsSaved = false }
            }
        } catch {
            saveError = error.localizedDescription
        }
    }
}
