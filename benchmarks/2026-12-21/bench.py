import json, base64, subprocess, time, os, re, concurrent.futures, threading

BACKUP = ".tmp/phone-backup-2026-12-21/Documents"
OUT_DIR = ".tmp/analysis-2026-12-21/runs"
os.makedirs(OUT_DIR, exist_ok=True)

gt_data = json.load(open(".tmp/analysis-2026-12-21/ground_truth.json"))

PROMPT_CUR = open("ios/MathHomework/Gemini/Prompts.swift").read().split('static let transcription = """\n')[1].split('\n    """')[0]
SCHEMA = json.loads(open("ios/MathHomework/Gemini/GeminiSchemas.swift").read().split('static let transcription = """\n')[1].split('\n    """')[0])

PROMPT_V2 = """Transcribe this single math homework worksheet page. Read every visible printed math problem and the student's handwritten answer, ordered by ascending problem number.

DO NOT SOLVE, CHECK, GRADE, OR MENTALLY COMPLETE ANY PROBLEM. Your job is strictly literal visual transcription of the ink and pencil pixels on the page. Students frequently make arithmetic errors (off-by-10, off-by-100, extra leading "1", carry/borrow mistakes, or wrong digits). NEVER fix or adjust a handwritten digit to match the mathematically correct answer.

CRITICAL HANDWRITING RULES:
- studentAnswer contains ONLY marks physically written by the student in the answer area.
- Inspect the handwriting digit by digit from left to right based strictly on stroke shape (e.g., closed loop vs straight vertical line vs flat top bar). Do NOT turn "116" into "106", "86" into "80", "111" into "121", or "982" into "782".
- Check the leftmost (hundreds) column carefully, including directly beneath the "+" or "-" sign! Students sometimes write a light-pencil leading "1" (for example, "186" or "196" on a 2-digit sum). Never drop a handwritten leading digit.
- Ignore very faint erased ghost marks when the student clearly erased and rewrote a darker digit (do not double-count an erased ghost "0" as "1005" when "105" is written). Ignore large diagonal grading slashes/X marks, checkmarks, and stray margin doodles.
- Never copy a printed equals sign, printed problem number, printed operator, carry mark, or neighboring problem into studentAnswer.
- Use an empty string for a blank answer. If a digit is genuinely ambiguous or heavily overwritten, record your closest literal visual reading and lower confidence below 0.85.

CANONICAL EXPRESSION FORMAT:
- For vertical/column arithmetic, ALWAYS write it on a single line as "top op bottom" (e.g. "58 + 25", "562 - 118"). Never include newlines, horizontal answer bars ("---", "___"), trailing "=", or empty answer boxes at the end.
- For missing-number equations (vertical or horizontal), ALWAYS write the complete single-line equation with "[]" for the missing number (adjacent digit boxes form ONE number), e.g. "83 - [] = 42", "23 + [] = 58". Always include the printed result below the bar. Never substitute the student's writing into expression.
- If an answer area mixes blank boxes with a pre-printed digit (e.g. "[ ][ ] 0"), write the equation with that printed digit shown (e.g. "50 + 50 = []0") and put only the handwritten digits in studentAnswer.
- For number sequences, preserve the printed numbers and each missing term in order (e.g. "98, 100, 102, [], []"), and put the handwritten missing terms in order separated by commas in studentAnswer.
- For word problems, include only the printed question text (omit "(Show your work.)" and "(Ans.) ___ units" boilerplate) and put the student's final answer in studentAnswer.
- Format problem numbers without inner spaces, preserving stars or letter suffixes (e.g. "(1)", "(19)*"). Do not invent cropped or obscured problems. Return only the requested JSON."""

SECOND_SUFFIX = "\n\nINDEPENDENT CHECK: Inspect every printed operand and the actual pencil strokes particularly carefully, including faint leading digits under the operator sign. Do not reconstruct handwriting from what would make the equation correct."

CONFIGS = [
    ("3.8f_ultra_cur",  "gemini-3.8-flash",  "ultra_high", "low",    "cur"),
    ("4h_high_v2",      "gemini-4-hydrogen", "high",       "low",    "v2"),
    ("4h_ultra_v2",     "gemini-4-hydrogen", "ultra_high", "low",    "v2"),
    ("4n_high_cur",     "gemini-4-neon",     "high",       "low",    "cur"),
    ("4n_high_v2",      "gemini-4-neon",     "high",       "low",    "v2"),
    ("4n_ultra_v2",     "gemini-4-neon",     "ultra_high", "low",    "v2"),
]

# Preload base64 images
b64_cache = {}
for pg in gt_data["pages"]:
    b64_cache[pg["id"]] = base64.b64encode(open(f"{BACKUP}/{pg['rel']}.jpg", "rb").read()).decode()

lock = threading.Lock()
done_count = 0
total_jobs = len(CONFIGS) * len(gt_data["pages"]) * 2

def run_job(job):
    global done_count
    cfg_name, model, res, think, pver, pg_id, pass_idx = job
    out_path = f"{OUT_DIR}/{cfg_name}__{pg_id}__p{pass_idx}.json"
    if os.path.exists(out_path):
        with lock:
            done_count += 1
        return
    base_prompt = PROMPT_CUR if pver == "cur" else PROMPT_V2
    prompt = base_prompt + (SECOND_SUFFIX if pass_idx == 2 else "")
    img_obj = {"type": "image", "data": b64_cache[pg_id], "mime_type": "image/jpeg"}
    if res:
        img_obj["resolution"] = res
    body = {
        "model": model,
        "store": False,
        "generation_config": {"thinking_level": think},
        "input": [{"type": "text", "text": prompt}, img_obj],
        "response_format": {"type": "text", "mime_type": "application/json", "schema": SCHEMA},
    }
    bpath = f"{OUT_DIR}/._tmp_{cfg_name}_{pg_id}_{pass_idx}_{threading.get_ident()}.json"
    json.dump(body, open(bpath, "w"))
    last_err = None
    for attempt in range(3):
        t0 = time.time()
        try:
            p = subprocess.run(
                ["gemini-api", "agent", "run", "--stream=false", "--output-format", "json", "--body", f"@{bpath}"],
                capture_output=True, text=True, timeout=120
            )
            dt = time.time() - t0
            if p.returncode != 0:
                last_err = p.stderr.strip()[:400]
                if "429" in last_err or "503" in last_err or "500" in last_err or "timeout" in last_err.lower():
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
                "config": cfg_name, "model": model, "resolution": res, "thinking": think,
                "prompt": pver, "page": pg_id, "pass": pass_idx,
                "duration_s": round(dt, 3), "resp_model": resp.get("model"),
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
    if os.path.exists(bpath):
        os.remove(bpath)
    if last_err:
        json.dump({"config": cfg_name, "page": pg_id, "pass": pass_idx, "error": last_err}, open(out_path, "w"))
    with lock:
        done_count += 1
        if done_count % 15 == 0 or done_count == total_jobs or last_err:
            print(f"[{done_count:3d}/{total_jobs}] {cfg_name} {pg_id} p{pass_idx} {'ERR: '+last_err[:80] if last_err else 'ok'}", flush=True)

jobs = []
for cfg in CONFIGS:
    for pg in gt_data["pages"]:
        for pass_idx in (1, 2):
            jobs.append((*cfg, pg["id"], pass_idx))

t_start = time.time()
with concurrent.futures.ThreadPoolExecutor(max_workers=10) as ex:
    list(ex.map(run_job, jobs))
print(f"ALL DONE in {time.time()-t_start:.1f}s")
