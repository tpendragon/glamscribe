"""Run the OCR runner page classifier and script/orientation model on page images.

Needs onnxruntime, numpy and Pillow.
"""
import json, math, sys
import numpy as np, onnxruntime as ort
from PIL import Image

# python example.py <folder with the model files> page.jpg [more pages ...]
D = sys.argv[1]

# --- page classifier: one 512 px letterboxed thumbnail -------------------
router = ort.InferenceSession(f"{D}/router_uint8.onnx")
rspec = json.load(open(f"{D}/labels.json"))

def classify_page(img):
    img = img.convert("RGB")
    s = 512 / max(img.size)
    nw, nh = max(1, round(img.width * s)), max(1, round(img.height * s))
    canvas = Image.new("RGB", (512, 512), (255, 255, 255))
    canvas.paste(img.resize((nw, nh), Image.BILINEAR), ((512 - nw) // 2, (512 - nh) // 2))
    out = router.run(None, {"image_u8": np.asarray(canvas)[None]})  # uint8 NHWC; normalised in the graph
    o = dict(zip([x.name for x in router.get_outputs()], (a[0] for a in out)))
    cls = {x["name"]: x.get("classes") for x in rspec["outputs"]}
    return {
        "scripts": [c for c, p in zip(cls["scripts"], o["scripts"]) if p >= 0.5],
        "material": cls["material"][int(o["material"].argmax())],
        "layout": cls["layout"][int(o["layout"].argmax())],
        "has_text": bool(o["has_text"][0] >= 0.5),
    }

# --- script + orientation: 224 px windows at two scales, then a vote -------
crops = ort.InferenceSession(f"{D}/script_crops.onnx")
sspec = json.load(open(f"{D}/script_labels.json"))
SCRIPTS, ORIENT, V = sspec["outputs"]["script"], sspec["outputs"]["orientation"], sspec["vote"]

def offsets(n, size=224):
    if n <= size: return [0]
    k = math.ceil(n / size)
    return [math.floor(i * (n - size) / (k - 1) + 0.5) for i in range(k)]

def windows(img):
    for S in (1600, 800):
        s = S / max(img.size)
        page = img.resize((round(img.width * s), round(img.height * s)), Image.BILINEAR)
        canvas = Image.new("RGB", (max(page.width, 224), max(page.height, 224)), (255, 255, 255))
        canvas.paste(page, (0, 0))
        a = np.asarray(canvas)
        for y in offsets(canvas.height):
            for x in offsets(canvas.width):
                yield a[y:y + 224, x:x + 224]

def classify_script(img):
    p_script, p_orient = crops.run(None, {"crops": np.stack(list(windows(img.convert("RGB"))))})
    none = SCRIPTS.index("none")
    text_w = 1 - p_script[:, none]
    keep = text_w >= V["text_min"]
    if keep.sum() < V["min_text_windows"]:
        return {"has_text": False, "scripts": ["none"], "rotate": 0}
    w, ps, po = text_w[keep], np.delete(p_script[keep], none, 1), p_orient[keep]
    ps = ps / ps.sum(1, keepdims=True)
    share = (w[:, None] * ps).sum(0) / w.sum()
    names = [c for c in SCRIPTS if c != "none"]
    scripts = [names[i] for i in np.argsort(-share) if share[i] >= V["share_min"]] or [names[int(share.argmax())]]
    o = int((w[:, None] * np.log(po + 1e-6)).sum(0).argmax())
    votes = w[po.argmax(1) == o].sum() / w.sum()
    rotate = ORIENT[o] if o != 0 and votes >= V["rotate_votes"] else 0
    return {"has_text": True, "scripts": scripts,
            "shares": {names[i]: round(float(share[i]), 2) for i in np.argsort(-share)[:3]},
            "orientation": ORIENT[o], "orientation_votes": round(float(votes), 2), "rotate": rotate}

if __name__ == "__main__":
    for path in sys.argv[2:]:
        img = Image.open(path)
        print(path.split("/")[-1], json.dumps(classify_page(img), ensure_ascii=False), json.dumps(classify_script(img)))
