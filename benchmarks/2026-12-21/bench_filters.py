import json, base64, subprocess, time, os, concurrent.futures, threading

BACKUP = ".tmp/phone-backup-2026-12-21/Documents"
PREP = ".tmp/analysis-2026-12-21/preprocessed"
OUT_DIR = ".tmp/analysis-2026-12-21/runs_filters"
os.makedirs(OUT_DIR, exist_ok=True)

gt_data = json.load(open(".tmp/analysis-2026-12-21/ground_truth_16.json"))
SCHEMA = json.loads(open("ios/MathHomework/Gemini/GeminiSchemas.swift").read().split('static let transcription = """\n')[1].split('\n    """')[0])

# Clean, non-leaked prompt: zero test-set numbers used as examples.
PROMPT_CLEAN = """Transcribe this single math homework worksheet page. Read every visible printed math problem and the student's handwritten answer, ordered by ascending problem number.

DO NOT SOLVE, CHECK, GRADE, OR MENTALLY COMPLETE ANY PROBLEM. Your job is strictly literal visual transcription of the marks on the page. Students frequently make arithmetic mistakes (off-by-10, off-by-100, extra leading "1", carry/borrow errors, incomplete answers, or wrong digits). NEVER fix or adjust a handwritten digit to match the mathematically correct answer.

Note: The image may be a raw photo or a contrast/false-color enhanced scan where printed text and student handwriting appear in different colors (for example, black printed text with blue handwriting on white, or white printed text with yellow handwriting on a dark blue background). Treat all handwritten marks in the answer area equally regardless of color.

CRITICAL HANDWRITING RULES:
- studentAnswer contains ONLY marks physically handwritten by the student in the answer area.
- Inspect the handwriting digit by digit from left to right based strictly on stroke shape (e.g., closed loop vs straight vertical line vs flat top bar). For instance, if the student wrote "71" beneath "29 + 33", write "71", never "62".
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
- Format problem numbers without inner spaces, preserving stars or letter suffixes (e.g. "(1)", "(19)*"). Do not invent cropped or obscured problems. Return only the requested JSON."""

SECOND_SUFFIX = "\n\nINDEPENDENT CHECK: Inspect every printed operand and the actual handwritten strokes particularly carefully, including faint leading digits under the operator sign. Do not reconstruct handwriting from what would make the equation correct."

MODELS = [
    ("3.8f", "gemini-3.8-flash"),
    ("4h",   "gemini-4-hydrogen"),
    ("4n",   "gemini-4-neon"),
    ("4he",  "gemini-4-helium"),
]
VARIANTS = ["normal", "contrast", "blue_pencil", "blueprint"]

# Preload images
img_b64 = {}
for pg in gt_data["pages"]:
    pid = pg["id"]
    img_b64[(pid, "normal")] = base64.b64encode(open(f"{BACKUP}/{pg['rel']}.jpg", "rb").read()).decode()
    for v in ("contrast", "blue_pencil", "blueprint"):
        img_b64[(pid, v)] = base64.b64encode(open(f"{PREP}/{pid}__{v}.jpg", "rb").read()).decode()

jobs = []
for mshort, model in MODELS:
    for v in VARIANTS:
        for pg in gt_data["pages"]:
            for p_idx in (1, 2):
                jobs.append((mshort, model, v, pg["id"], p_idx))

lock = threading.Lock()
done = 0
total = len(jobs)

def run_job(job):
    global done
    mshort, model, variant, pid, p_idx = job
    out_path = f"{OUT_DIR}/{mshort}__{variant}__{pid}__p{p_idx}.json"
    if os.path.exists(out_path):
        with lock: done += 1
        return
    prompt = PROMPT_CLEAN + (SECOND_SUFFIX if p_idx == 2 else "")
    body = {
        "model": model,
        "store": False,
        "generation_config": {"thinking_level": "low"},
        "input": [
            {"type": "text", "text": prompt},
            {"type": "image", "data": img_b64[(pid, variant)], "mime_type": "image/jpeg", "resolution": "high"},
        ],
        "response_format": {"type": "text", "mime_type": "application/json", "schema": SCHEMA},
    }
    bpath = f"{OUT_DIR}/._tmp_{mshort}_{variant}_{pid}_{p_idx}_{threading.get_ident()}.json"
    json.dump(body, open(bpath, "w"))
    last_err = None
    for attempt in range(4):
        t0 = time.time()
        try:
            p = subprocess.run(
                ["gemini-api", "agent", "run", "--stream=false", "--output-format", "json", "--body", f"@{bpath}"],
                capture_output=True, text=True, timeout=120
            )
            dt = time.time() - t0
            if p.returncode != 0:
                last_err = p.stderr.strip()[:400]
                if any(c in last_err.lower() for c in ("429", "503", "500", "502", "504", "timeout", "unavailable", "resource_exhausted")):
                    time.sleep(2 ** attempt)
                    continue
                break
            resp = json.loads(p.stdout)
            text = ""
            for step in reversed(resp.get("steps", [])):
                if step.get("type") == "model_output":
                    text = "".join(c.get("text", "") for c in step.get("content", []) if c.get("type") == "text")
                    if text: break
            if not text:
                for o in resp.get("outputs", []):
                    if o.get("type") == "text": text += o.get("text", "")
            parsed = json.loads(text)
            u = resp.get("usage", {})
            rec = {
                "model_short": mshort, "model": model, "variant": variant,
                "page": pid, "pass": p_idx, "duration_s": round(dt, 3),
                "resp_model": resp.get("model"),
                "usage": {
                    "input": u.get("total_input_tokens"),
                    "output": u.get("total_output_tokens"),
                    "thought": u.get("total_thought_tokens"),
                    "image": next((x.get("tokens") for x in u.get("input_tokens_by_modality", []) if x.get("modality") == "image"), None),
                },
                "parsed": parsed,
            }
            json.dump(rec, open(out_path, "w"), indent=2)
            last_err = None
            break
        except Exception as e:
            last_err = str(e)
            time.sleep(2 ** attempt)
    if os.path.exists(bpath): os.remove(bpath)
    if last_err:
        json.dump({"model_short": mshort, "variant": variant, "page": pid, "pass": p_idx, "error": last_err}, open(out_path, "w"))
    with lock:
        done += 1
        if done % 25 == 0 or done == total or last_err:
            print(f"[{done:3d}/{total}] {mshort} {variant:11s} {pid:5s} p{p_idx} {'ERR: '+last_err[:80] if last_err else 'ok'}", flush=True)

t0 = time.time()
with concurrent.futures.ThreadPoolExecutor(max_workers=16) as ex:
    list(ex.map(run_job, jobs))
print(f"ALL DONE in {time.time()-t0:.1f}s")
