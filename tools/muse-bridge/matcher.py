"""곡 목록 텍스트를 해석하고, 본체가 알려 준 파일 목록과 맞춰 본다. 표준 라이브러리만 쓴다."""
import re
import unicodedata

_NUM = re.compile(r"^\s*(?:\d{1,3}\s*[.)\]-]\s+|[-*•]\s+)")
_SEP = re.compile(r"\s+[-–—:|]\s+|\s*[–—]\s*")
_TRACKNO = re.compile(r"^\s*\d{1,3}\s*[.\-_)]*\s*")


def norm(text: str) -> str:
    t = unicodedata.normalize("NFKC", text).lower()
    t = re.sub(r"[\[\(].*?[\]\)]", " ", t)          # 괄호 안(리마스터 표기 등)은 비교에서 뺀다
    t = re.sub(r"[^0-9a-z가-힣ぁ-ヿ一-鿿 ]+", " ", t)
    return re.sub(r"\s+", " ", t).strip()


def tokens(text: str):
    return [w for w in norm(text).split(" ") if w]


def parse_list(text: str):
    """한 줄에 한 곡. "아티스트 - 제목" 또는 "제목". 번호·불릿·따옴표는 지운다."""
    items = []
    for raw in text.splitlines():
        line = _NUM.sub("", raw.strip()).strip().strip("\"'“”‘’")
        if not line:
            continue
        parts = _SEP.split(line, maxsplit=1)
        if len(parts) == 2 and parts[0].strip() and parts[1].strip():
            items.append({"artist": parts[0].strip(), "title": parts[1].strip(), "raw": raw.strip()})
        else:
            items.append({"artist": "", "title": line, "raw": raw.strip()})
    return items


def build_index(files):
    """files: [{sourceID, path, name}] → 비교용 토큰을 붙인 목록"""
    out = []
    for f in files:
        base = f["name"].rsplit(".", 1)[0]
        base = _TRACKNO.sub("", base)
        out.append({**f, "name_tokens": set(tokens(base)), "path_tokens": set(tokens(f["path"]))})
    return out


def match_one(item, index, margin=0.05):
    tt = tokens(item["title"])
    if not tt:
        return {"status": "missing", "candidates": []}
    at = tokens(item["artist"]) if item["artist"] else []
    cands = []
    for f in index:
        cover = sum(1 for w in tt if w in f["name_tokens"]) / len(tt)
        if cover < 0.99:
            continue
        a = (sum(1 for w in at if w in f["path_tokens"]) / len(at)) if at else 1.0
        if at and a < 0.5:
            continue
        cands.append((0.7 * cover + 0.3 * a, f))
    if not cands:
        return {"status": "missing", "candidates": []}
    cands.sort(key=lambda c: -c[0])
    top = cands[0][0]
    close = [c for c in cands if top - c[0] <= margin]
    # 다른 서버에 있는 같은 상대 경로(집·학교 거울 서버)는 한 곡으로 본다. 같은 서버 안의 다른 폴더(FLAC/DSD 등)는 다른 곡이다.
    kept = []
    for c in close:
        rest = c[1]["path"].split("/")[2:] if c[1]["path"].count("/") >= 3 else None
        if any(rest is not None and rest == k[0] and c[1]["sourceID"] != k[1] for k in kept):
            continue
        kept.append((rest, c[1]["sourceID"]))
    distinct = kept
    shown = [{"sourceID": c[1]["sourceID"], "path": c[1]["path"], "name": c[1]["name"], "score": round(c[0], 2)} for c in close[:5]]
    return {"status": "found" if len(distinct) == 1 else "ambiguous", "candidates": shown}


def match_list(text, files):
    index = build_index(files)
    results = []
    for item in parse_list(text):
        r = match_one(item, index)
        results.append({**item, **r})
    return results
