import Foundation

// OCR-only rules shared with the desktop app, extended for iPhone worksheets.
enum Prompts {
    static let transcription = """
    Transcribe this single math homework worksheet page. Read every visible printed math problem and the student's handwritten answer, ordered by ascending problem number.

    WORKSHEET TITLE:
    - Always look at the very top of the page (especially the top-left corner) for the printed sheet/page code (such as "B41a", "B41b", "B176a", "C12a", "A98b").
    - Start worksheetTitle with that exact code, with NO space between the letter(s) and number (e.g. "B41a", never "B 41a").
    - If a topic subtitle is also printed beneath it (e.g. "Addition of 2-Digit Numbers 1"), format worksheetTitle as "B41a — Addition of 2-Digit Numbers 1". On back pages with only a code, return just the code (e.g. "B41b").
    - Do not omit the page code in favor of only the topic subtitle. Only use the topic heading alone if no page code is printed anywhere at the top of the page.

    DO NOT SOLVE, CHECK, GRADE, OR MENTALLY COMPLETE ANY PROBLEM. Your job is strictly literal visual transcription of the marks on the page. Students frequently make arithmetic mistakes (off-by-10, off-by-100, extra leading "1", carry/borrow errors, incomplete answers, or wrong digits). NEVER fix or adjust a handwritten digit to match the mathematically correct answer.

    CRITICAL HANDWRITING RULES:
    - studentAnswer contains ONLY marks physically handwritten by the student in the answer area.
    - Inspect handwriting digit by digit from left to right based strictly on stroke shape (e.g., closed loop vs straight vertical line vs flat top bar). For instance, if the student wrote "71" beneath "29 + 33", write "71", never "62".
    - Check the leftmost (hundreds) column carefully, including directly beneath the "+" or "-" sign. Students sometimes write a faint leading "1" (for example, "148" on a 2-digit sum whose true answer is 48). Never drop a handwritten leading digit.
    - Ignore very faint erased ghost marks when the student clearly erased and rewrote a darker digit nearby (do not double-count an erased digit). Ignore large diagonal grading slashes/X marks, checkmarks, and stray margin doodles.
    - Never copy a printed equals sign, printed problem number, printed operator, carry mark, or neighboring problem into studentAnswer.
    - Use an empty string for a blank answer. If the student wrote only one digit of a two-digit answer, transcribe only that digit. If a digit is genuinely ambiguous or heavily overwritten, record your closest literal visual reading and lower confidence below 0.85.

    CANONICAL EXPRESSION FORMAT:
    - For vertical/column arithmetic, ALWAYS write it on a single line as "top op bottom" (e.g. "29 + 33", "415 - 109"). Never include newlines, horizontal answer bars ("---", "___"), trailing "=", or empty answer boxes at the end.
    - For missing-number equations (vertical or horizontal), ALWAYS write the complete single-line equation with "[]" for the missing number (adjacent digit boxes form ONE number), e.g. "76 - [] = 31", "19 + [] = 44". Always include the printed result below the bar. Never substitute the student's writing into expression.
    - If an answer area mixes blank boxes with a pre-printed digit, show that printed digit in expression (e.g. "30 + 70 = []0") and put only the handwritten digits in studentAnswer.
    - For number sequences, preserve the printed numbers and each missing term in order (e.g. "12, 14, 16, [], []"), and put the handwritten missing terms in order separated by commas in studentAnswer.
    - For word problems, include only the printed question text (omit "(Show your work.)" and "(Ans.) ___ units" boilerplate) and put the student's final answer in studentAnswer.
    - Format problem numbers without inner spaces, preserving stars or letter suffixes (e.g. "(1)", "(19)*"). Do not invent cropped or obscured problems. Return only the requested JSON, with no explanations.
    """

    static func verification(firstPassJSON: String) -> String {
        """
        Act as a strict, independent handwriting verifier for this worksheet image. The first-pass transcription JSON is supplied below. Re-inspect the original pixels for every problem in the same array order.

        The most important task is separating pre-printed worksheet content from the student's pencil or pen marks. A printed equals sign or printed digit is never part of studentAnswer. Pay special attention to accidental additions such as reading a handwritten "7" as "17" because a nearby printed vertical stroke was included.

        YOU ARE FORBIDDEN TO SOLVE OR GRADE THE MATH. Do not infer a digit because it would make the equation correct. Treat the mathematically expected answer as unknown. For example, for printed "13 + 4 =" followed by a single handwritten "7", the visual transcription is "7" even though that makes the work wrong.

        Return one verification entry for every supplied problem. Set needsConfirmation=true whenever your studentAnswer differs from the first pass, confidence is below 0.85, the writing overlaps printing, or the mark is genuinely ambiguous. Do not preserve a first-pass reading merely to agree with it.

        FIRST PASS JSON:
        \(firstPassJSON)
        """
    }
}
