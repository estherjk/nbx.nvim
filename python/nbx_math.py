# /// script
# requires-python = ">=3.9"
# dependencies = ["ziamath>=0.13,<0.14", "ziafont>=0.11,<0.12", "latex2mathml>=3.81,<4"]
# ///
"""nbx math worker.

Turns LaTeX math into something a terminal can show. Neovim writes one JSON
request per line to stdin ({"id", "method": "render", "params"}) and reads one
reply per line from stdout ({"id", "result" | "error"}).

Every reply has the formula as one line of Unicode (or null if it does not fit
on one line, like a matrix). Requests with "image" also get a PNG padded to
whole terminal cells, so that the terminal never has to rescale it.
"""

from __future__ import annotations

import base64
import json
import math
import os
import re
import shutil
import signal
import subprocess
import sys
import xml.etree.ElementTree as ET

PROTO = os.fdopen(os.dup(1), "w", buffering=1, encoding="utf-8")
os.dup2(2, 1)

import ziamath  # noqa: E402
from latex2mathml.commands import MATRICES  # noqa: E402
from ziamath.tex import tex2mml  # noqa: E402

# Draw each glyph as a path: ImageMagick's own SVG renderer drops <use>.
ziamath.config.svg2 = False

MAX_INPUT = 20000
TIMEOUT = 10  # seconds per formula
# Cells are drawn at least this many pixels high, so images stay sharp when
# the terminal reports its size in points.
MIN_CELL_HEIGHT = 40
# Larger images could not be shown: the terminal takes at most 297 cells either
# way, and nbx shrinks them to half their size at most.
MAX_CELLS = 600
MAX_PIXELS = 25_000_000


class Unsupported(Exception):
    """The formula cannot be shown this way."""


ENVIRONMENTS = {name.lstrip("\\") for name in MATRICES} | {"aligned", "equation", "equation*"}
# The names that LaTeX's xcolor always has. A fixed list, because ImageMagick
# may take a word it does not know for a file name.
COLOR = re.compile(
    "#[0-9a-fA-F]{3}(?:[0-9a-fA-F]{3})?|none|black|blue|brown|cyan|darkgray|gray|green|lightgray"
    "|lime|magenta|olive|orange|pink|purple|red|teal|violet|white|yellow"
)
ALIASES = {
    **dict.fromkeys(["alignat", "alignat*", "alignedat", "flalign", "flalign*"], "align*"),
    **dict.fromkeys(["gather", "gather*", "gathered", "multline", "multline*"], "matrix"),
    **dict.fromkeys(["eqnarray", "eqnarray*"], "matrix"),
    "dcases": "cases",
}
TEXT = re.compile(r"\\(?:text\w*|mbox)\s*\{[^{}]*\}")


def clean(tex: str) -> str:
    """Remove numbering and work around gaps in latex2mathml."""
    tex = re.sub(r"\\(?:tag\*?|label)\s*\{[^{}]*\}|\\(?:nonumber|notag)(?![A-Za-z])", "", tex)
    tex = re.sub(r"\\begin\{(?:alignat\*?|alignedat)\}\s*\{\d+\}", r"\\begin{align*}", tex)
    tex = re.sub(
        r"\\(begin|end)\{(\w+\*?)\}",
        lambda m: rf"\{m[1]}{{{ALIASES.get(m[2], m[2])}}}",
        tex,
    )
    # It drops the names of environments it does not know and keeps the rest.
    for name in re.findall(r"\\begin\s*\{([^}]*)\}", tex):
        if name not in ENVIRONMENTS:
            raise Unsupported(f"unknown environment {name}")
    # It copies text into the XML unescaped.
    return TEXT.sub(lambda m: m[0].replace("&", "&amp;").replace("<", "&lt;"), tex)


def parse(tex: str, display: bool) -> ET.Element:
    root = ET.fromstring(tex2mml(clean(tex), inline=not display))
    for el in root.iter():
        el.tag = el.tag.split("}")[-1]
        # Commands that latex2mathml does not know come out as their own name.
        if el.tag != "mtext" and re.match(r"\\[A-Za-z]", el.text or ""):
            raise Unsupported(f"unknown command {el.text}")
        # Formulas may come from anywhere. Their colors end up in the SVG, so
        # keep only plain ones, and nothing that can hold a path or URL.
        for name in ("mathcolor", "mathbackground"):
            if not COLOR.fullmatch(el.get(name, "none")):
                del el.attrib[name]
        for name in ("style", "class", "href", "border-color"):
            el.attrib.pop(name, None)
        if el.tag == "mstyle" and not el.attrib:
            el.tag = "mrow"  # ziamath trips over a bare <mstyle>
    return root


# One line of Unicode --------------------------------------------------------

SUP = dict(
    zip(
        "0123456789+-=()abcdefghijklmnoprstuvwxyzTβγδθφχ",
        "⁰¹²³⁴⁵⁶⁷⁸⁹⁺⁻⁼⁽⁾ᵃᵇᶜᵈᵉᶠᵍʰⁱʲᵏˡᵐⁿᵒᵖʳˢᵗᵘᵛʷˣʸᶻᵀᵝᵞᵟᶿᵠᵡ",
    )
)
SUB = dict(zip("0123456789+-=()aehijklmnoprstuvxβγρφχ", "₀₁₂₃₄₅₆₇₈₉₊₋₌₍₎ₐₑₕᵢⱼₖₗₘₙₒₚᵣₛₜᵤᵥₓᵦᵧᵨᵩᵪ"))
SUP["−"], SUB["−"] = SUP["-"], SUB["-"]
SUP["⊤"] = SUP["T"]
PRIMES = set("′″‴⁗'")
SCRIPTS = "".join(set(SUP.values()) | set(SUB.values()) | PRIMES)
DOUBLE_STRUCK = {"C": "ℂ", "H": "ℍ", "N": "ℕ", "P": "ℙ", "Q": "ℚ", "R": "ℝ", "Z": "ℤ"}
ACCENTS = {
    "^": "\u0302", "ˆ": "\u0302", "\u0302": "\u0302",
    "~": "\u0303", "˜": "\u0303", "\u0303": "\u0303",
    "¯": "\u0304", "‾": "\u0304", "―": "\u0304", "_": "\u0304",
    "˙": "\u0307", "¨": "\u0308", "→": "\u20d7", "⃗": "\u20d7", "ˇ": "\u030c",
}  # fmt: skip
RELATIONS = set("=<>≤≥≠≈≡∼≃≅∝∈∉∋⊂⊆⊃⊇→←↔⇒⇐⇔⟹⟸⟺⟶⟵↦≪≫∣⊢⊨≔⩽⩾")
BINARY = set("+-−±∓×÷·⋅∗∘∪∩∧∨⊕⊗∖")
BIG = set("∑∏∫∬∭∮⋃⋂⨁⨂")
OPEN, CLOSE = set("([{⟨⌊⌈"), set(")]}⟩⌋⌉,.;:!?")
INVISIBLE = re.compile("[\u200b\u2061-\u2064]")
SPACES = re.compile(r"\s+")


def script(text: str, table: dict[str, str], mark: str) -> str:
    text = text.replace(" ", "")
    if not text or set(text) <= PRIMES:
        return text
    if all(c in table for c in text):
        return "".join(table[c] for c in text)
    return mark + (text if len(text) == 1 else f"({text})")


def is_atom(text: str) -> bool:
    """A number, a symbol with its scripts, or one bracketed group."""
    if re.fullmatch(rf"\d+(\.\d+)?|\w[\u0300-\u036f\u20d7]?[{re.escape(SCRIPTS)}]*", text):
        return True
    return re.fullmatch(r"\([^()]*\)|‖[^‖]*‖|\|[^|]*\||\[[^][]*\]", text) is not None


def group(text: str) -> str:
    return text if is_atom(text) else f"({text})"


def leaf(el: ET.Element) -> str:
    text = INVISIBLE.sub("", el.text or "")
    if el.tag == "mtext":
        return text.replace("\u00a0", " ")
    text = text.strip()
    if el.get("mathvariant") == "double-struck":
        text = "".join(
            DOUBLE_STRUCK.get(c) or (chr(0x1D538 + ord(c) - 65) if "A" <= c <= "Z" else c)
            for c in text
        )
    return text


def with_scripts(base: str, sub: str | None, sup: str | None) -> str:
    if len(base) > 1 and not is_atom(base) and not base.isalpha():
        base = f"({base})"
    if sub is not None:
        base += script(sub, SUB, "_")
    if sup is not None:
        base += script(sup, SUP, "^")
    return base


def is_operator(el: ET.Element | None) -> bool:
    """Whether el (or None, the end) keeps a fraction next to it readable."""
    if el is None:
        return True
    text = leaf(el)
    return el.tag == "mo" and (text in RELATIONS or text in BINARY or text in CLOSE or not text)


def row(children: list[ET.Element]) -> str:
    out = ""
    word = False
    for i, el in enumerate(children):
        text = linear(el)
        if not text:
            continue
        following = children[i + 1] if i + 1 < len(children) else None
        before = out.rstrip()[-1:]
        operand = before and before not in OPEN | RELATIONS | BINARY | {","}
        if el.tag == "mo" and (text in RELATIONS or (text in BINARY and operand)):
            out = out.rstrip() + f" {text} "
            continue
        if el.tag == "mo" and text == ",":
            out = out.rstrip() + ", "
            continue
        if el.tag == "mfrac" and "/" in text:
            touching = word or out[-1:].isalnum() or out[-1:] in SCRIPTS or out[-1:] in CLOSE
            if (out and touching) or not is_operator(following):
                text = f"({text})"
        # Names such as "sin" and big operators need air around them.
        word = re.match(r"[^\W\d_]{2,}", text) and el.tag != "mrow" and el.tag != "mtext"
        if word and out[-1:] and (out[-1].isalnum() or out[-1] in SCRIPTS or out[-1] in ")]"):
            out += " "
        elif re.search(r"[_^]\w$", out) and text[0].isalnum():
            out += " "
        out += text
        if (word or text[0] in BIG) and following is not None and leaf(following)[:1] not in OPEN:
            out += " "
    return out


def linear(el: ET.Element) -> str:
    tag, kids = el.tag, list(el)
    if tag in ("mi", "mn", "mo", "mtext"):
        return leaf(el)
    if tag in ("math", "mrow", "mstyle", "mpadded", "merror"):
        return row(kids)
    if tag == "mspace":
        width = re.match(r"(-?[\d.]+)em", el.get("width", ""))
        return " " if width and float(width[1]) > 0.1 else ""
    if tag == "mphantom":
        return ""
    if tag == "menclose" and el.get("notation", "box") == "box":
        return f"[{row(kids)}]"
    if tag == "mfrac" and el.get("linethickness") not in ("0", "0px", "0em"):
        top, bottom = (linear(k).strip() for k in kids)
        if re.search(r"[\s+\-−/]", top) and not is_atom(top):
            top = f"({top})"
        differential = re.fullmatch(rf"[d∂]\w[{re.escape(SCRIPTS)}]*", bottom)
        return f"{top}/{bottom if differential else group(bottom)}"
    if tag == "msqrt":
        return "√" + group(row(kids).strip())
    if tag == "mroot":
        base, index = (linear(k).strip() for k in kids)
        return script(index, SUP, "^") + "√" + group(base)
    if tag in ("msub", "munder"):
        base, sub = map(linear, kids)
        if sub in set("⏟⎵⏝_"):
            raise Unsupported("brace below")
        return with_scripts(base, sub, None)
    if tag == "msup":
        base, sup = map(linear, kids)
        return with_scripts(base, None, sup)
    if tag == "mover":
        base, over = map(linear, kids)
        if over in set("⏞⎴⏜"):
            raise Unsupported("brace above")
        if over in ACCENTS and len(base) == 1:
            return base + ACCENTS[over]
        if base and base[0] in BIG:
            return with_scripts(base, None, over)
    if tag in ("msubsup", "munderover"):
        base, sub, sup = map(linear, kids)
        return with_scripts(base, sub, sup)
    raise Unsupported(f"<{tag}> does not fit on one line")


def to_text(root: ET.Element) -> str | None:
    try:
        return SPACES.sub(" ", linear(root)).strip() or None
    except (Unsupported, ValueError):
        return None


# Images ---------------------------------------------------------------------

MAGICK = shutil.which("magick") or shutil.which("convert")


NO_DATES = ["-define", "png:exclude-chunks=date,time"]


def check(svg: ET.Element) -> None:
    """Let nothing but shapes, numbers and colors through to ImageMagick."""
    for el in svg.iter():
        if el.tag not in ("svg", "g", "path", "rect", "line", "polyline"):
            raise Unsupported(f"unexpected <{el.tag}>")
        for name, value in el.attrib.items():
            allowed = COLOR if name in ("fill", "stroke") else re.compile(r"[\w\s.,+-]*")
            if not name.startswith("xmlns") and not allowed.fullmatch(value):
                raise Unsupported(f"unexpected {name}={value!r}")


def to_image(root: ET.Element, color: str, cell: tuple[float, float], scale: float) -> dict:
    if not re.fullmatch(r"#[0-9a-fA-F]{6}", color):
        raise ValueError(f"bad color {color!r}")
    zoom = max(1.0, MIN_CELL_HEIGHT / cell[1])
    width, height = cell[0] * zoom, cell[1] * zoom
    root.set("mathcolor", color)
    svg = ziamath.Math(root, size=height * 0.85 * scale).svgxml()
    x, y, w, h = (float(v) for v in svg.get("viewBox", "").split())
    cols, rows = max(1, math.ceil(w / width)), max(1, math.ceil(h / height))
    full_w, full_h = cols * width, rows * height
    if max(cols, rows) > MAX_CELLS or full_w * full_h > MAX_PIXELS:
        raise Unsupported("too large")
    svg.set("viewBox", f"{x:.3f} {y - (full_h - h) / 2:.3f} {full_w:.3f} {full_h:.3f}")
    svg.set("width", f"{round(full_w)}")
    svg.set("height", f"{round(full_h)}")
    check(svg)
    # msvg: is ImageMagick's own renderer, the same one on every machine. Without
    # timestamps the same formula always gives the same bytes.
    png = subprocess.run(
        [MAGICK, "-background", "none", "msvg:-", "-strip", *NO_DATES, "png:-"],
        input=ET.tostring(svg),
        capture_output=True,
        timeout=TIMEOUT,
    )
    if png.returncode != 0 or not png.stdout:
        raise RuntimeError(png.stderr.decode(errors="replace").strip() or "no image")
    return {"png": base64.b64encode(png.stdout).decode(), "cols": cols, "rows": rows}


def render(params: dict) -> dict:
    tex, display = params["tex"].strip(), bool(params.get("display"))
    if not tex or len(tex) > MAX_INPUT:
        raise Unsupported("empty or too long")
    root = parse(tex, display)
    result = {"text": to_text(root)}
    if params.get("image") and MAGICK:
        try:
            cell = (float(params["cell_width"]), float(params["cell_height"]))
            result.update(to_image(root, params["color"], cell, float(params.get("scale", 1))))
        except Exception as e:  # the one-line text may still do
            print("[nbx] no image:", tex[:200], repr(e), file=sys.stderr, flush=True)
    if result["text"] is None and "png" not in result:
        raise Unsupported("needs an image")
    return result


def on_alarm(*_) -> None:
    raise TimeoutError("took too long")


def main() -> None:
    alarm = getattr(signal, "alarm", None)
    if alarm:
        signal.signal(signal.SIGALRM, on_alarm)
    for line in sys.stdin:
        request = json.loads(line)
        reply = {"id": request["id"]}
        try:
            if alarm:
                alarm(TIMEOUT)
            reply["result"] = render(request["params"])
        except Exception as e:
            reply["error"] = f"{type(e).__name__}: {e}"
        finally:
            if alarm:
                alarm(0)
        PROTO.write(json.dumps(reply, ensure_ascii=False) + "\n")


if __name__ == "__main__":
    main()
