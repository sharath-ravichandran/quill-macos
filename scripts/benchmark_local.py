"""Compare Quill cleanup and grammar on synthetic text, without fallback to another model."""
import json
import os
import statistics
import subprocess
import sys

binary = os.environ.get("QUILL_BINARY", ".build/debug/Quill")
samples = [
    "Can you send me the report?",
    "Um I was thinking we should meet on Tuesday actually Wednesday at 3 to discuss the report.",
    "She go to work yesterday.",
    "Can you send me the report?",
    "I need three things first the budget second the timeline third the vendors.",
    "Please send the revised dashboard to the finance team by Friday and make sure the total is 425 dollars.",
    "We need to discuss about the report before we sends it.",
    "Can you check if the DAX query is working in Power BI?",
    "Do not approve invoice 98450 until Friday.",
]
for model in sys.argv[1:]:
    print(model, flush=True)
    for mode, texts in [("--refine-text", samples), ("--check-text", [samples[i] for i in (2, 3, 6, 7, 8)])]:
        times = []
        for sample in texts:
            args = [binary, mode, model]
            if mode == "--refine-text":
                args.append("Work")
            result = json.loads(subprocess.check_output(args + [sample, "--current-profile", "--no-fallback"], timeout=45))
            if "error" in result:
                raise RuntimeError(result["error"])
            times.append(result["ms"])
            print(json.dumps(result, ensure_ascii=False), flush=True)
        print(mode, "first ms", times[0], "subsequent median ms", statistics.median(times[1:]), flush=True)
