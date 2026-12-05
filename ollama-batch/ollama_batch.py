#!/usr/bin/env python3
"""用本機 Ollama 批次替文字檔做摘要與分類，結果存成 Excel（或 CSV）表格。

用法（在這個資料夾裡打開命令列）：
  python ollama_batch.py --list-models              # 列出已安裝模型
  python ollama_batch.py --demo                     # 用內附 5 個測試檔案試跑
  python ollama_batch.py 文字檔資料夾                # 用第一個模型處理全部檔案
  python ollama_batch.py 文字檔資料夾 --limit 5 --model qwen2.5:7b
  python ollama_batch.py 文字檔資料夾 --categories "客戶溝通,報價,施工,材料,其他"
"""
import argparse
import csv
import json
import sys
import time
import urllib.error
import urllib.request
from datetime import datetime
from pathlib import Path

DEFAULT_HOST = "http://localhost:11434"
TEXT_EXTS = {".txt", ".md", ".log"}
MAX_CHARS = 8000  # 太長的檔案只取前段，避免超過模型可讀長度
COLUMNS = ["檔名", "分類", "摘要", "關鍵字", "字數", "模型", "耗時(秒)", "狀態"]


def call_ollama(host, path, payload=None, timeout=600):
    data = json.dumps(payload).encode("utf-8") if payload is not None else None
    req = urllib.request.Request(
        host.rstrip("/") + path,
        data=data,
        headers={"Content-Type": "application/json"},
        method="POST" if data else "GET",
    )
    with urllib.request.urlopen(req, timeout=timeout) as resp:
        return json.loads(resp.read().decode("utf-8"))


def list_models(host):
    try:
        tags = call_ollama(host, "/api/tags", timeout=10)
    except (urllib.error.URLError, OSError) as e:
        sys.exit(f"連不到 Ollama（{host}）：{e}\n請確認 Ollama 已開啟。")
    return tags.get("models", [])


def read_text(path):
    raw = path.read_bytes()
    for enc in ("utf-8-sig", "cp950", "big5hkscs", "utf-16"):
        try:
            return raw.decode(enc)
        except UnicodeDecodeError:
            continue
    return raw.decode("utf-8", errors="replace")


def build_prompt(text, categories):
    if categories:
        cat_rule = "分類必須從以下選一個：" + "、".join(categories) + "。都不符合就填「其他」。"
    else:
        cat_rule = "分類請用 2 到 6 個字自行判斷，例如「客戶溝通」「工程報價」。"
    return (
        "請閱讀下面的文件，用繁體中文回答，只輸出 JSON。\n"
        f"- summary：100 字以內的摘要。\n- category：{cat_rule}\n"
        "- keywords：3 到 5 個關鍵字的陣列。\n\n"
        f"文件內容：\n\"\"\"\n{text}\n\"\"\""
    )


SCHEMA = {
    "type": "object",
    "properties": {
        "summary": {"type": "string"},
        "category": {"type": "string"},
        "keywords": {"type": "array", "items": {"type": "string"}},
    },
    "required": ["summary", "category", "keywords"],
}


def process_file(host, model, path, categories):
    text = read_text(path).strip()
    row = {"檔名": path.name, "字數": len(text), "模型": model}
    if not text:
        row.update({"狀態": "空白檔案", "耗時(秒)": 0})
        return row
    start = time.time()
    try:
        resp = call_ollama(host, "/api/chat", {
            "model": model,
            "messages": [{"role": "user", "content": build_prompt(text[:MAX_CHARS], categories)}],
            "format": SCHEMA,
            "stream": False,
            "options": {"temperature": 0.2},
        })
        result = json.loads(resp["message"]["content"])
        row.update({
            "分類": str(result.get("category", "")).strip(),
            "摘要": str(result.get("summary", "")).strip(),
            "關鍵字": "、".join(str(k) for k in result.get("keywords", [])),
            "狀態": "完成" if len(text) <= MAX_CHARS else f"完成（只讀前 {MAX_CHARS} 字）",
        })
    except Exception as e:  # 單一檔案失敗不影響其他檔案
        row["狀態"] = f"失敗：{e}"
    row["耗時(秒)"] = round(time.time() - start, 1)
    return row


def save(rows, out_path):
    if out_path.suffix.lower() == ".xlsx":
        try:
            from openpyxl import Workbook
            from openpyxl.styles import Alignment, Font
        except ImportError:
            out_path = out_path.with_suffix(".csv")
            print("（沒有安裝 openpyxl，改存成 CSV；安裝方式：pip install openpyxl）")
        else:
            wb = Workbook()
            ws = wb.active
            ws.title = "結果"
            ws.append(COLUMNS)
            for r in rows:
                ws.append([r.get(c, "") for c in COLUMNS])
            widths = {"A": 24, "B": 12, "C": 60, "D": 28, "E": 8, "F": 16, "G": 10, "H": 14}
            for col, w in widths.items():
                ws.column_dimensions[col].width = w
            for cell in ws[1]:
                cell.font = Font(bold=True)
            for row in ws.iter_rows(min_row=2):
                for cell in row:
                    cell.alignment = Alignment(wrap_text=True, vertical="top")
            ws.freeze_panes = "A2"
            wb.save(out_path)
            return out_path
    with open(out_path, "w", newline="", encoding="utf-8-sig") as f:  # utf-8-sig 讓 Excel 正確顯示中文
        w = csv.DictWriter(f, fieldnames=COLUMNS, extrasaction="ignore")
        w.writeheader()
        w.writerows(rows)
    return out_path


def main():
    ap = argparse.ArgumentParser(description="用本機 Ollama 批次摘要與分類文字檔")
    ap.add_argument("folder", nargs="?", help="放文字檔的資料夾")
    ap.add_argument("--list-models", action="store_true", help="只列出已安裝的模型")
    ap.add_argument("--model", help="要用的模型名稱，不填就用第一個")
    ap.add_argument("--categories", help="固定分類，用逗號分隔")
    ap.add_argument("--limit", type=int, help="只處理前幾個檔案（測試用）")
    ap.add_argument("--output", help="輸出檔案，預設為 結果_日期時間.xlsx")
    ap.add_argument("--host", default=DEFAULT_HOST, help="Ollama 位址")
    ap.add_argument("--demo", action="store_true", help="用內附的 5 個測試檔案試跑")
    args = ap.parse_args()
    if args.demo:
        args.folder = str(Path(__file__).with_name("測試檔案"))
        args.limit = args.limit or 5

    models = list_models(args.host)
    if args.list_models or not args.folder:
        if not models:
            print("沒有安裝任何模型。可先執行：ollama pull qwen2.5:7b")
        else:
            print("已安裝的模型：")
            for m in models:
                size = m.get("size", 0) / 1e9
                print(f"  {m['name']:<32} {size:5.1f} GB")
        return

    names = [m["name"] for m in models]
    if not names:
        sys.exit("沒有安裝任何模型。可先執行：ollama pull qwen2.5:7b")
    model = args.model or names[0]
    if model not in names and f"{model}:latest" not in names:
        sys.exit(f"找不到模型 {model}，已安裝的有：{', '.join(names)}")

    folder = Path(args.folder)
    files = sorted(p for p in folder.rglob("*") if p.is_file() and p.suffix.lower() in TEXT_EXTS)
    if args.limit:
        files = files[: args.limit]
    if not files:
        sys.exit(f"{folder} 裡沒有文字檔（支援 {', '.join(sorted(TEXT_EXTS))}）")
    categories = [c.strip() for c in args.categories.split(",") if c.strip()] if args.categories else None

    print(f"使用模型 {model}，共 {len(files)} 個檔案")
    rows = []
    for i, path in enumerate(files, 1):
        print(f"[{i}/{len(files)}] {path.name} ... ", end="", flush=True)
        row = process_file(args.host, model, path, categories)
        print(f"{row['狀態']}（{row['耗時(秒)']} 秒）")
        rows.append(row)

    out = Path(args.output or f"結果_{datetime.now():%Y%m%d_%H%M}.xlsx")
    out = save(rows, out)
    ok = sum(r["狀態"].startswith("完成") for r in rows)
    print(f"\n完成 {ok}/{len(rows)} 個，結果存在：{out.resolve()}")


if __name__ == "__main__":
    main()
