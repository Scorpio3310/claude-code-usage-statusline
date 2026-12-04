#!/usr/bin/env bash
# Claude Usage Monitor — Claude Code statusline.
#
# Line 1: what's close to a limit — model, rate-limit meters, context, git, timer.
# Line 2: what it costs — this session, today (per model), this month, month-end
#         forecast, usage credits, burn rate, sparkline, cache hit rate, and up to
#         two warnings. (Fold into one line with LINES=1.)
#
# Claude Code only hands the statusline cost.total_cost_usd for the CURRENT session, so
# "today"/"month" are reconstructed from the token usage recorded in every transcript
# under ~/.claude/projects/ (including subagent and workflow transcripts), priced at
# published API rates (hence "≈"). Transcripts are append-only, so the cache keeps a
# byte offset per file and each render parses only the tail of what grew.
#
# The Fable meter and usage-credit balance are OFF unless REMOTE=1: Claude Code only puts
# five_hour and seven_day in the payload, so those come from the endpoint /usage reads.
# That fetch (and the git dirty count) run detached in the background — a render never
# blocks — read your existing OAuth token, never refresh it, and fail silently.
# The only other network touch is a daily new-version check (UPDATE=off disables it).
#
# Configure with:  bash statusline-usage.sh --configure     (full-screen live editor)
# Preview themes:  bash statusline-usage.sh --preview [theme] [palette] [plan|api|local]
# Health check:    bash statusline-usage.sh --doctor
# Spend history:   bash statusline-usage.sh --report [--projects]
# Presets:         bash statusline-usage.sh --save-preset/--preset/--presets
# Config file:     ~/.claude/statusline-usage.conf          (env CLAUDE_USAGE_* overrides)

command -v python3 >/dev/null 2>&1 || {
  echo "statusline-usage: python3 not found" >&2
  exit 0   # exit clean so Claude Code doesn't surface an error for a missing statusline
}

# Single source of truth for the version; the GitHub release workflow checks it
# against package.json and the git tag. Exported so the Python side can read it.
export STATUSLINE_VERSION="1.0.5"

CONF_PATH="${CLAUDE_USAGE_CONF:-$HOME/.claude/statusline-usage.conf}"

PY=$(cat <<'PYEOF'
import sys, json, time, os, glob, tempfile, re, unicodedata
from datetime import datetime, timezone, timedelta

HOME = os.path.expanduser("~/.claude")
_MODE = os.environ.get("USAGE_MODE", "render")
VERSION = os.environ.get("STATUSLINE_VERSION", "0")   # exported by the bash head

if _MODE == "render":
    try:
        d = json.load(sys.stdin)
    except Exception:
        sys.exit(0)
else:
    d = {}                    # preview builds its sample at the end; the rest need none

# ---- configuration ------------------------------------------------------------
# Everything the renderer needs is derived from one flat dict of strings, so the same
# code path serves env+file rendering AND the live TUI (which mutates the dict and
# re-applies it on every keystroke).
CONF_PATH_PY = os.environ.get("CLAUDE_USAGE_CONF") or os.path.join(HOME, "statusline-usage.conf")

DEFAULTS = {
    "THEME": "plain", "PALETTE": "default", "LINES": "2", "STYLE": "adaptive",
    "THRESHOLD": "80", "NOTICE": "50", "RESET": "auto",
    "SEGMENTS": "model,effort,5h,7d,quota,budget,ctx,time",
    "LINE2": "session,local,today,models,month,eom,credits,warn",
    "GIT": "branch", "REMOTE": "0", "NOTIFY": "off", "REMOTE_DEBUG": "0",
    "ICONS": "unicode", "RULE": "0", "BAR": "theme", "BARW": "8",
    "BUDGET_MONTH": "0", "BUDGET_DAY": "0", "CMD": "", "CMD_TTL": "30",
    "BAR_HEAT": "0", "FRAME": "round", "FRAME_TITLE": "off",
    "FRAME_COLOR": "dim", "TINT": "off", "MARGIN": "0", "UPDATE": "notify",
    "PROVIDER": "auto", "LOCAL_REF": "sonnet",
}
ENV_ALIASES = {"REMOTE": ("FABLE",), "REMOTE_DEBUG": ("FABLE_DEBUG",)}

def _load_conf_file(path=None):
    conf = {}
    try:
        with open(path or CONF_PATH_PY) as fh:
            for line in fh:
                line = line.strip()
                if not line or line.startswith("#") or "=" not in line:
                    continue
                k, v = line.split("=", 1)
                conf[k.strip().upper()] = v.strip().strip('"').strip("'")
    except Exception:
        pass
    return conf

def effective_conf():
    # env (CLAUDE_USAGE_*) > conf file > defaults
    out = dict(DEFAULTS)
    for k, v in _load_conf_file().items():
        if k in out and v:
            out[k] = v
    for k in out:
        for name in (k,) + ENV_ALIASES.get(k, ()):
            v = os.environ.get("CLAUDE_USAGE_" + name)
            if v:
                out[k] = v
                break
    return out

# ---- themes ---------------------------------------------------------------------
# A segment is data ({key, text, color, suffix, prio}); the theme decides how to paint
# it. Three modes: "sep" joins painted text with a separator, "joined" is a powerline
# train (arrow between blocks), "pills" wraps every segment in its own block.
THEMES = {
    "plain":     {"mode": "sep", "sep": "  ",  "open": "",   "close": "",
                  "bar": ("▉", "░"), "color": True,  "pad": False},
    "boxed":     {"mode": "sep", "sep": " │ ", "open": "│ ", "close": " │",
                  "bar": ("▰", "▱"), "color": True,  "pad": True},
    "frame":     {"mode": "sep", "sep": " · ",                 # walls come from FRAME_CH
                  "bar": ("▰", "▱"), "color": True,  "pad": True,
                  "frame": True},
    "dots":      {"mode": "sep", "sep": " · ", "open": "",   "close": "",
                  "bar": ("▰", "▱"), "color": True,  "pad": False},
    "prompt":    {"mode": "sep", "sep": " · ", "open": "",   "close": "",
                  "bar": ("▰", "▱"), "color": True,  "pad": False,
                  "connector": True},
    "gutter":    {"mode": "sep", "sep": " · ", "open": "",   "close": "",
                  "bar": ("▰", "▱"), "color": True,  "pad": False,
                  "gutter": True},
    "mono":      {"mode": "sep", "sep": " | ", "open": "",   "close": "",
                  "bar": ("#", "-"), "color": False, "pad": False},
    # Unicode fallbacks use only cell-metric characters: hard edges (no glyph at
    # all) or box-drawing ╱ │, which every monospace font draws full-cell. The
    # geometric shapes ▶ ◣ ▐ ▌ rendered with symbol metrics — notches and floating
    # triangles — so they are gone from the fallback path entirely.
    "powerline": {"mode": "joined", "arrow": "", "thin": "",
                  "arrow_alt": "", "thin_alt": "│",
                  "bar": ("▰", "▱"), "color": True,  "pad": False},
    "slant":     {"mode": "joined", "arrow": "", "thin": "",
                  "arrow_alt": "╱", "thin_alt": "╱", "slash_alt": True,
                  "bar": ("▰", "▱"), "color": True,  "pad": False},
    "capsule":   {"mode": "pills", "lcap": "", "rcap": "",
                  "lcap_alt": "", "rcap_alt": "", "wide_alt": True,
                  "bar": ("▰", "▱"), "color": True,  "pad": False},
    "badge":     {"mode": "pills", "lcap": "", "rcap": "",
                  "bar": ("▰", "▱"), "color": True,  "pad": False},
    "soft":      {"mode": "tinted", "tint": 238, "thin": "╱",
                  "bar": ("▰", "▱"), "color": True,  "pad": False},
    "rainbow":   {"mode": "joined", "arrow": "", "thin": "",
                  "arrow_alt": "", "thin_alt": "│", "rainbow": True,
                  "bar": ("▰", "▱"), "color": True,  "pad": False},
}

# Frame charsets: corners, horizontal, side wall, and the caps around an embedded
# title — all cell-metric box drawing, no font dependency.
FRAMES = {"round":  ("╭", "─", "╮", "╰", "╯", "│", "┤", "├"),
          "sharp":  ("┌", "─", "┐", "└", "┘", "│", "┤", "├"),
          "double": ("╔", "═", "╗", "╚", "╝", "║", "╡", "╞"),
          "heavy":  ("┏", "━", "┓", "┗", "┛", "┃", "┫", "┣"),
          "dashed": ("╭", "╌", "╮", "╰", "╯", "│", "┤", "├")}

ICONS = {
    "unicode": {"model": "⚡", "git": "⑂", "dir": "📁", "time": "⏱",
                "search": "🔍", "warn": "⚠", "pr": "#", "fast": "⚡",
                "local": "⌂", "remote": ""},
    "nerd":    {"model": "", "git": "", "dir": "", "time": "",
                "search": "", "warn": "", "pr": "", "fast": "",
                "local": "\uf015", "remote": "\uf0c2"},
    "none":    {"model": "", "git": "", "dir": "", "time": "", "search": "",
                "warn": "!", "pr": "#", "fast": "", "local": "", "remote": ""},
}

# Palettes remap the hues, never the meaning: the green-amber-red scale stays a scale.
PALETTES = {
    "default": {"red": 203, "amber": 214, "green": 114, "brand": 209, "money": 150,
                "dim": 245, "purple": 141, "blue": 75,  "tan": 180},
    "ocean":   {"red": 203, "amber": 179, "green": 80,  "brand": 39,  "money": 116,
                "dim": 244, "purple": 111, "blue": 45,  "tan": 109},
    "sunset":  {"red": 196, "amber": 208, "green": 150, "brand": 173, "money": 179,
                "dim": 245, "purple": 168, "blue": 132, "tan": 137},
    "forest":  {"red": 167, "amber": 178, "green": 71,  "brand": 107, "money": 108,
                "dim": 243, "purple": 139, "blue": 66,  "tan": 144},
    # 256-color ports of the classic schemes; hand-tuned so the severity scale survives.
    "nord":    {"red": 131, "amber": 179, "green": 108, "brand": 110, "money": 109,
                "dim": 245, "purple": 139, "blue": 67,  "tan": 173},
    "dracula": {"red": 203, "amber": 215, "green": 84,  "brand": 212, "money": 156,
                "dim": 245, "purple": 141, "blue": 117, "tan": 228},
    "gruvbox": {"red": 167, "amber": 214, "green": 142, "brand": 208, "money": 108,
                "dim": 245, "purple": 175, "blue": 109, "tan": 187},
    "catppuccin": {"red": 211, "amber": 216, "green": 151, "brand": 183, "money": 116,
                "dim": 245, "purple": 147, "blue": 111, "tan": 223},
}

# What local tokens would have cost on Claude — the "saved" counterfactual.
REF_MODELS = {"sonnet": ("claude-sonnet-5-5", "Sonnet"), "opus": ("claude-opus-5-5", "Opus"),
              "haiku": ("claude-haiku-5-5", "Haiku"), "fable": ("claude-fable-5-2", "Fable")}

# Meter bar styles — an axis of their own; "theme" keeps each theme's native pair.
BARS = {"boxes": ("▉", "░"), "slant": ("▰", "▱"), "shade": ("█", "▒"),
        "line": ("━", "╌"), "dots": ("●", "○"), "mini": ("▪", "▫"),
        "bars": ("▮", "▯"), "ascii": ("#", "-"), "dot": None}   # dot = one ● only

# Named background tones for TINT; the conf also accepts any raw 0-255 index.
TINT_TONES = {"ink": 233, "coal": 235, "graphite": 237, "slate": 238,
              "navy": 17, "ocean": 23, "plum": 53, "forest": 22}

def apply_config(conf):
    """Derive every renderer setting from a flat dict of strings."""
    global THEME_NAME, PALETTE, T, IC, STYLE, LINES, GIT, TH, NOTICE, SEGS, LINE2
    global REMOTE, RDEBUG, NOTIFY
    global C_RED, C_AMBER, C_GREEN, C_BRAND, C_MONEY, C_DIM, C_PURPLE, C_BLUE, C_TAN
    global MODEL_COLORS

    def s(k):   return str(conf.get(k, DEFAULTS[k])).strip()
    def lst(k): return [x.strip() for x in s(k).split(",") if x.strip()]
    def num(k):
        try:
            return float(s(k))
        except ValueError:
            return float(DEFAULTS[k])
    def flag(k):
        return s(k).lower() not in ("", "0", "false", "no", "off")

    THEME_NAME = s("THEME").lower()
    if THEME_NAME not in THEMES:
        THEME_NAME = "plain"
    PALETTE = s("PALETTE").lower()
    if PALETTE not in PALETTES:
        PALETTE = "default"
    T = THEMES[THEME_NAME]
    # Icons are their own axis: nothing renders tofu unless the user opts into nerd.
    global ICON_MODE, T_ARROW, T_THIN, T_LCAP, T_RCAP
    ICON_MODE = s("ICONS").lower()
    if ICON_MODE not in ("unicode", "nerd", "none"):
        ICON_MODE = "unicode"
    if THEME_NAME == "mono":
        ICON_MODE = "none"                    # mono's promise: plain ASCII
    IC = ICONS[ICON_MODE]
    nerd = ICON_MODE == "nerd"
    T_ARROW = T.get("arrow") if nerd else T.get("arrow_alt", T.get("arrow"))
    T_THIN  = T.get("thin")  if nerd else T.get("thin_alt",  T.get("thin"))
    T_LCAP  = T.get("lcap")  if nerd else T.get("lcap_alt",  T.get("lcap"))
    T_RCAP  = T.get("rcap")  if nerd else T.get("rcap_alt",  T.get("rcap"))
    global T_SLASH, T_WIDE
    # Slash joins draw a dark ╱ on the NEXT block's background — box-drawing chars
    # are full-cell in monospace fonts, so no notches, no floating triangles.
    T_SLASH = (not nerd) and bool(T.get("slash_alt"))
    T_WIDE  = (not nerd) and bool(T.get("wide_alt"))   # capsule sans caps: wider pills
    global RULE
    RULE = flag("RULE")
    global FRAME_CH, FRAME_TITLE, T_OPEN, T_CLOSE, T_PREFIX_W
    FRAME_CH = FRAMES.get(s("FRAME").lower(), FRAMES["round"])
    FRAME_TITLE = s("FRAME_TITLE").lower()
    if FRAME_TITLE not in ("session", "dir"):
        FRAME_TITLE = "off"
    # The frame's side walls must match the chosen charset; THEMES stays constant.
    T_OPEN, T_CLOSE = T.get("open", ""), T.get("close", "")
    if T.get("frame"):
        T_OPEN, T_CLOSE = FRAME_CH[5] + " ", " " + FRAME_CH[5]
    # prompt/gutter prefixes are prepended after fit/clip — reserve their width.
    T_PREFIX_W = 3 if T.get("connector") else (2 if T.get("gutter") else 0)
    global TINT
    t_ = s("TINT").lower()
    if t_ in TINT_TONES:
        TINT = TINT_TONES[t_]
    else:
        try:
            v_ = int(float(t_))
            TINT = v_ if 0 <= v_ <= 255 else None
        except ValueError:
            TINT = None
    # Same gate as BAR_HEAT: a band under block themes is invisible or wrong.
    if TINT is not None and not (T.get("mode", "sep") == "sep" and T["color"]):
        TINT = None
    global T_BAR, BARW
    bar_style = s("BAR").lower()
    if THEME_NAME == "mono":
        T_BAR = BARS["ascii"]                 # mono's promise: plain ASCII
    elif bar_style in BARS:
        T_BAR = BARS[bar_style]
    else:
        T_BAR = T["bar"]                      # "theme": the theme's native pair
    try:
        BARW = max(4, min(16, int(float(s("BARW")))))
    except ValueError:
        BARW = 8
    global MARGIN
    MARGIN = max(0, min(20, int(num("MARGIN"))))
    global BUDGET_MONTH, BUDGET_DAY, CMD, CMD_TTL, BAR_HEAT
    BUDGET_MONTH, BUDGET_DAY = num("BUDGET_MONTH"), num("BUDGET_DAY")
    # Heat needs embedded fg codes inside the segment text, which only sep-mode
    # colored themes render verbatim (blocks themes color by background; mono has none).
    BAR_HEAT = flag("BAR_HEAT") and T.get("mode", "sep") == "sep" and T["color"]
    CMD = conf.get("CMD", "") or ""
    CMD_TTL = max(5, num("CMD_TTL") or 30)
    STYLE = s("STYLE").lower()
    if STYLE not in ("adaptive", "full", "compact"):
        STYLE = "adaptive"
    global RESET
    RESET = s("RESET").lower()
    if RESET not in ("auto", "always", "time", "off"):
        RESET = "auto"
    LINES  = 1 if s("LINES") == "1" else 2
    GIT    = s("GIT").lower()
    TH     = num("THRESHOLD")
    NOTICE = num("NOTICE")
    SEGS   = lst("SEGMENTS")
    LINE2  = lst("LINE2")
    REMOTE = flag("REMOTE")
    RDEBUG = flag("REMOTE_DEBUG")
    NOTIFY = s("NOTIFY").lower()
    global UPDATE
    UPDATE = s("UPDATE").lower()
    if UPDATE not in ("notify", "auto", "off"):
        UPDATE = "notify"
    global PROVIDER, LOCAL_REF
    PROVIDER = s("PROVIDER").lower()
    if PROVIDER not in ("auto", "anthropic", "local"):
        PROVIDER = "auto"
    LOCAL_REF = s("LOCAL_REF").lower()
    if LOCAL_REF not in REF_MODELS and LOCAL_REF != "off":
        LOCAL_REF = "sonnet"

    p = PALETTES[PALETTE]
    C_RED, C_AMBER, C_GREEN = p["red"], p["amber"], p["green"]
    C_BRAND, C_MONEY, C_DIM = p["brand"], p["money"], p["dim"]
    C_PURPLE, C_BLUE, C_TAN = p["purple"], p["blue"], p["tan"]
    MODEL_COLORS = {"fable": C_PURPLE, "sonnet": C_BLUE, "haiku": C_GREEN, "opus": C_BRAND}
    global FRAME_COLOR, C_CHROME
    FRAME_COLOR = s("FRAME_COLOR").lower()
    if FRAME_COLOR not in ("dim", "zone", "model", "model+zone", "brand", "red",
                           "amber", "green", "blue", "purple", "tan", "money"):
        FRAME_COLOR = "dim"
    # zone/model are resolved per render (need meters/payload); until then dim.
    C_CHROME = C_DIM if FRAME_COLOR in ("dim", "zone", "model", "model+zone") else \
        {"brand": C_BRAND, "red": C_RED, "amber": C_AMBER, "green": C_GREEN,
         "blue": C_BLUE, "purple": C_PURPLE, "tan": C_TAN, "money": C_MONEY}[FRAME_COLOR]

apply_config(effective_conf())
MODE = _MODE                                    # only "render" may notify

try:
    WIDTH = int(os.environ.get("COLUMNS") or 0)     # Claude Code sets this for hooks
except ValueError:
    WIDTH = 0
if WIDTH and _MODE == "render":
    # Claude Code reports the full terminal width but draws the statusline in a
    # slightly narrower area (built-in margins + settings.json padding) and clips
    # the overflow with its own … — MARGIN shaves that difference off up front.
    WIDTH = max(20, WIDTH - MARGIN)
if not WIDTH:
    # Shells rarely export COLUMNS, so a --preview run in a live terminal would
    # otherwise render unpadded. Only succeeds when stdout is a real TTY; inside
    # Claude Code stdout is a pipe and COLUMNS comes from the environment anyway.
    try:
        WIDTH = os.get_terminal_size(sys.stdout.fileno()).columns
    except (OSError, ValueError):
        pass

# Priority decides what gets dropped first when the line is wider than the terminal.
# >= 90 is never dropped: the model, the meters and the warnings are the whole point.
PRIO = {"spark": 10, "update": 11, "title": 12, "dir": 15, "cmd": 16, "vim": 17, "agent": 18, "search": 20, "effort": 22, "proj": 24, "pr": 25,
        "cache": 28, "git": 30, "time": 35, "burn": 45, "ctx": 40, "eom": 48, "month": 50,
        "session": 60, "credits": 65, "today": 80, "model": 95, "meter": 92,
        "warn": 99, "hint": 99, "lbadge": 89, "local": 78, "tps": 27, "saved": 26}
LOCAL_PRIO = {"local": 86, "tps": 76, "saved": 70, "cache": 52, "today": 46,
              "month": 42, "eom": 38}

def seg(key, text, color=None, suffix="", prio=None):
    return {"key": key, "text": text, "color": color, "suffix": suffix,
            "prio": PRIO.get(prio or key, 50)}

ANSI_RE = re.compile(r"\033\[[0-9;]*m")
# Terminals disagree about the width of symbols; these are the ones we actually emit
# that are reliably double-width.
WIDE = {0x26A1, 0x1F4C1, 0x1F50D}

def vlen(s):
    s = ANSI_RE.sub("", s)
    w = 0
    for ch in s:
        if unicodedata.combining(ch):
            continue
        o = ord(ch)
        if o in WIDE or unicodedata.east_asian_width(ch) in ("W", "F") \
                or 0x1F300 <= o <= 0x1FAFF:
            w += 2
        else:
            w += 1
    return w

def paint(text, col):
    if not T["color"] or col is None or text == "":
        return text
    return f"\033[38;5;{col}m{text}\033[0m"

def seg_text(s):
    return s["text"] + (s["suffix"] or "")

def render_line(segs):
    if not segs:
        return ""
    mode = T.get("mode", "sep")
    if mode == "tinted":
        # One shared dark band; each segment keeps its semantic color as TEXT.
        # fg on a set background is immune to minimum-contrast adjustments.
        tint, thin = T.get("tint", 238), T.get("thin", "╱")
        band = f"\033[48;5;{tint}m"
        out = [band]
        for i, s in enumerate(segs):
            fg = s["color"] if s["color"] is not None else 250
            if i:
                out.append(f"{band}\033[38;5;245m{thin}")
            out.append(f"{band}\033[38;5;{fg}m {seg_text(s)} ")
        out.append("\033[0m")
        return "".join(out)
    if mode == "joined":
        # A powerline train: blocks share edges, a join marks each color change.
        # Without a Nerd Font the joins are hard edges (no glyph) or a dark ╱ on
        # the next block's background; only ICONS=nerd draws glyph joins + tail.
        arrow, thin = T_ARROW, T_THIN
        nerd_joins = bool(arrow) and not T_SLASH
        colors = None
        if T.get("rainbow"):
            p = PALETTES[PALETTE]
            cycle = [p["brand"], p["blue"], p["green"], p["amber"], p["purple"], p["tan"]]
            colors = [cycle[i % len(cycle)] for i in range(len(segs))]
        out = []
        for i, s in enumerate(segs):
            bg = colors[i] if colors else (s["color"] if s["color"] is not None else 238)
            if i + 1 < len(segs):
                nxt = colors[i + 1] if colors else segs[i + 1]["color"]
                if nxt is None:
                    nxt = 238
            else:
                nxt = None
            out.append(f"\033[48;5;{bg}m\033[38;5;232m {seg_text(s)} \033[0m")
            if nxt is None:
                if nerd_joins:
                    out.append(f"\033[38;5;{bg}m{arrow}\033[0m")   # pointed tail (nerd)
            elif nxt == bg:
                if thin:
                    out.append(f"\033[48;5;{bg}m\033[38;5;232m{thin}\033[0m")
            elif T_SLASH:
                out.append(f"\033[48;5;{nxt}m\033[38;5;232m{arrow}\033[0m")
            elif nerd_joins:
                out.append(f"\033[38;5;{bg}m\033[48;5;{nxt}m{arrow}\033[0m")
            # else: hard edge — the backgrounds butt against each other directly
        return "".join(out)
    if mode == "pills":
        # Every segment is its own block. Round caps need a Nerd Font; without one
        # the pills are simply wider (double padding) — an honest degradation that
        # cannot render as broken glyph metrics.
        lcap, rcap = T_LCAP, T_RCAP
        pad = "  " if T_WIDE else " "
        out = []
        for s in segs:
            bg = s["color"] if s["color"] is not None else 238
            pill = f"\033[48;5;{bg}m\033[38;5;232m{pad}{seg_text(s)}{pad}\033[0m"
            if lcap:
                pill = (f"\033[49m\033[38;5;{bg}m{lcap}\033[0m" + pill
                        + f"\033[49m\033[38;5;{bg}m{rcap}\033[0m")
            out.append(pill)
        return " ".join(out)
    body = T["sep"].join(paint(s["text"], s["color"]) + paint(s["suffix"], C_DIM)
                         for s in segs)
    opn, cls = T_OPEN, T_CLOSE
    if T.get("frame"):
        # unpainted side walls would sit brighter than the painted borders
        opn, cls = paint(opn, C_CHROME), paint(cls, C_CHROME)
    line = opn + body + cls
    if T["pad"] and WIDTH:
        short = WIDTH - vlen(line)
        if short > 0:
            line = opn + body + " " * short + cls
    if THEME_NAME == "mono":
        # mono promises plain ASCII — swap the typographic characters we emit.
        for a, b in (("≈", "~"), ("·", "-"), ("…", "..."), ("│", "|"), ("✓", "ok"),
                     ("✗", "x"), ("●", "*"), ("◌", "o")):
            line = line.replace(a, b)
    return line

def fit(segs):
    # Drop the least important segments until the line fits the terminal.
    if not WIDTH or not segs:
        return segs
    cur = list(segs)
    while vlen(render_line(cur)) > WIDTH - T_PREFIX_W:
        droppable = [i for i, s in enumerate(cur) if s["prio"] < 90]
        if not droppable:
            break
        cur.pop(min(droppable, key=lambda i: cur[i]["prio"]))
    return cur

def clip(line):
    # Last defence for a very narrow terminal: even the protected segments can overflow,
    # and a wrapped status line costs two rows instead of one.
    budget = WIDTH - T_PREFIX_W
    if not WIDTH or vlen(line) <= budget:
        return line
    # Re-append the closing wall so a clipped frame/boxed row keeps its right edge.
    cls = T_CLOSE or ""
    tail = (paint(cls, C_CHROME) if T.get("frame") else cls) if cls else ""
    budget -= vlen(cls)
    out, w, i = [], 0, 0
    while i < len(line):
        m = ANSI_RE.match(line, i)
        if m:
            out.append(m.group(0)); i = m.end(); continue
        cw = vlen(line[i])
        if w + cw > budget - 1:
            break
        out.append(line[i]); w += cw; i += 1
    return "".join(out) + "…\033[0m" + tail

# ---- small formatters -------------------------------------------------------
HOUR = 3600
WINDOW_5H = 5 * HOUR
WINDOW_7D = 7 * 24 * HOUR

def color_for(p):
    # THE zone rule — meter text, heat cells, gutter bar and frame ring all share
    # it: green below NOTICE, amber below THRESHOLD, red at or above.
    return C_GREEN if p < NOTICE else (C_AMBER if p < TH else C_RED)

def zone_color(meters):
    return color_for(max((m["pct"] for m in meters), default=0.0))

def model_color(d):
    md = d.get("model") or {}
    raw = (md.get("id") or "").strip()
    if raw and not is_claude(raw):
        return LOCAL_COLORS.get(local_label(raw, md.get("display_name") or "")[1], C_TAN)
    mid = canon_model(raw)
    for key in ("fable", "mythos", "sonnet", "haiku", "opus"):
        if key in mid:
            return MODEL_COLORS["fable" if key == "mythos" else key]
    return C_TAN

def bar(p, n=None):
    if T_BAR is None:                         # dot style: a single status dot
        return "●"
    on, off = T_BAR
    if T.get("mode") in ("joined", "pills"):
        # On a colored block the bar is drawn in the dark inverse fg: hatched empties
        # read as noise, but blank ones read as a stray tick — outline cells don't.
        on, off = "▰", "▱"
    n = n or BARW
    f = max(0, min(n, int(round(p / 100.0 * n))))
    return on * f + off * (n - f)

def heat_bar(p, n=None):
    # Cells colored by the zone they sit in, so the bar itself shows where the
    # danger band starts: green below NOTICE, amber below THRESHOLD, red above.
    if T_BAR is None:
        return None
    on, off = T_BAR
    n = n or BARW
    f = max(0, min(n, int(round(p / 100.0 * n))))
    out = []
    for i in range(n):
        if i < f:
            col = color_for((i + 1) / n * 100)
            out.append(f"\033[38;5;{col}m{on}")
        else:
            out.append(f"\033[38;5;{C_DIM}m{off}")
    return "".join(out) + "\033[0m"

def dur(seconds):
    s = int(max(0, seconds))
    if s < 60:  return f"{s}s"
    m = s // 60
    if m < 60:  return f"{m}m"
    h = m // 60
    if h < 24:  return f"{h}h" if m % 60 == 0 else f"{h}h {m % 60}m"
    return f"{h // 24}d" if h % 24 == 0 else f"{h // 24}d {h % 24}h"

def countdown(ts):
    try:
        diff = float(ts) - time.time()
    except Exception:
        return ""
    if diff <= 0: return "now"
    m = int(diff // 60)
    if m < 60:  return f"{m}m"
    h = m // 60
    if h < 48:  return f"{h}h"
    return f"{h // 24}d"

def clock(ts):
    # The reset as a local wall-clock stamp: 14:00 within a day, Mon 09:00 within
    # a week, Aug 2 beyond that.
    try:
        t = float(ts)
        diff = t - time.time()
    except Exception:
        return ""
    if diff <= 0: return "now"
    lt = time.localtime(t)
    if diff < 24 * HOUR:     return time.strftime("%H:%M", lt)
    if diff < 7 * 24 * HOUR: return time.strftime("%a %H:%M", lt)
    return time.strftime("%b ", lt) + str(lt.tm_mday)

def money(v):
    return f"${v:,.2f}" if abs(v) < 100 else f"${v:,.0f}"

def tokens(n):
    # 1.4M / 12M / 262k — one decimal only where it carries information
    if n >= 1000000:
        return (f"{n / 1e6:.1f}".rstrip("0").rstrip(".") if n < 10_000_000
                else f"{n / 1e6:.0f}") + "M"
    if n >= 1000:    return f"{n // 1000}k"
    return str(n)

# ---- model helpers ----------------------------------------------------------
FAMILIES = (("fable", "Fable"), ("mythos", "Fable"), ("sonnet", "Sonnet"),
            ("haiku", "Haiku"), ("opus", "Opus"))

def model_family(model):
    m = canon_model(model)
    for key, name in FAMILIES:
        if key in m:
            return name
    return "other"

# Local / third-party models: a short label, the family's identity color and the
# quantization, parsed from whatever id the server reports — oMLX "Qwen4-35B-A3B-oQ6e-mtp",
# Ollama "qwen3-coder:30b-a3b-q4_K_M", LM Studio "qwen/qwen3-coder-30b", GGUF files,
# mlx-community repos, OpenRouter "z-ai/glm-4.6". Colors avoid the severity scale and
# the Claude family hues.
LOCAL_FAMILIES = (
    ("nemotron", r"nemotron", 142), ("deepseek", r"deepseek", 63),
    ("qwen", r"qwen|qwq", 44), ("glm", r"glm|z-ai/|zai-org/|zhipu", 36),
    ("kimi", r"kimi|moonshot", 146), ("gemma", r"gemma|gemini", 38),
    ("llama", r"(?<!o)llama", 212),
    ("mistral", r"mi(?:ni)?stral|mixtral|devstral|magistral|codestral|pixtral|voxtral", 227),
    ("gpt-oss", r"gpt", 254), ("phi", r"(?:^|[/:_\-\s])phi", 218),
    ("minimax", r"minimax", 198), ("granite", r"granite", 109),
)
LOCAL_COLORS = dict([(f, c) for f, _, c in LOCAL_FAMILIES] + [("other", 250)])
LABEL_MAX = 22
QUANT_RX = re.compile(
    r"(?<![a-z0-9])(?:"
    r"o(?P<oq>q\d+(?:\.\d+)?)e?"                    # oMLX  oQ4e, oQ3.5e
    r"|(?:ud-)?(?P<gg>[it]?q\d)(?:_[a-z0-9]+)*"     # GGUF  Q4_K_M, IQ2_XXS, UD-Q4_K_XL
    r"|(?P<mlx>\d+(?:\.\d+)?)[-_]?bits?"            # MLX   4bit, 8-bit
    r"|(?P<fmt>mxfp4|nvfp4|fp8|fp16|bf16|f16|f32|fp32|int4|int8|w4a16|w8a8)"
    r"|(?P<how>qat|awq|gptq|dwq|exl2|exl3|bnb)"     # a method without a bit count
    r")(?![a-z0-9])", re.I)
L_NOISE = {"instruct", "it", "chat", "gguf", "mlx", "hf", "latest", "cloud", "free",
           "mtp", "ud", "imatrix", "i1", "nitro", "floor", "online", "extended", "beta",
           "distill", "unsloth", "lmstudio", "community"}
L_ORGS = {"meta", "nvidia", "ibm", "microsoft", "google", "openai", "mistralai",
          "moonshotai", "zai", "ai", "org", "thudm", "minimaxai"}
L_CANON = {"qwen": "Qwen", "qwq": "QwQ", "deepseek": "DeepSeek", "glm": "GLM",
           "kimi": "Kimi", "gemma": "Gemma", "gemini": "Gemini", "llama": "Llama",
           "codellama": "CodeLlama", "mistral": "Mistral", "mixtral": "Mixtral",
           "devstral": "Devstral", "magistral": "Magistral", "codestral": "Codestral",
           "ministral": "Ministral", "pixtral": "Pixtral", "gpt-oss": "gpt-oss",
           "gpt": "GPT", "phi": "Phi", "minimax": "MiniMax", "granite": "Granite",
           "nemotron": "Nemotron", "olmo": "OLMo", "smollm": "SmolLM", "vl": "VL",
           "moe": "MoE", "exp": "Exp"}
L_GLUED = {"qwen", "qwq", "gpt"}                     # Qwen3 stays glued; llama3.3 splits
L_SIZE  = re.compile(r"(?:\d+x)?\d+(?:\.\d+)?[bmtk]|e\d+(?:\.\d+)?b", re.I)
L_ACT   = re.compile(r"a\d+(?:\.\d+)?b|\d+e", re.I)   # A3B active / 16E experts
L_VER   = re.compile(r"v?\d+(?:\.\d+)*[a-z]?|[a-z]\d+(?:\.\d+)*", re.I)

def _lcase(t, family):
    lt = t.lower()
    if lt in L_CANON:
        return L_CANON[lt]
    if L_SIZE.fullmatch(t) or L_ACT.fullmatch(t):
        return t.upper().replace("X", "x")           # 8x7B
    if re.fullmatch(r"v\d+(?:\.\d+)*", lt):            # DeepSeek V3.1, Nemotron v2
        return ("V" if family == "deepseek" else "v") + lt[1:]
    if re.fullmatch(r"[a-z]\d+(?:\.\d+)*", lt):        # K2, R1, M2
        return lt.upper()
    if t.islower():
        m = re.match(r"([a-z]+)(.*)", t)
        if m:
            return L_CANON.get(m.group(1), m.group(1).capitalize()) + m.group(2)
    return t

def _ltrim(s):
    return s if len(s) <= LABEL_MAX else s[:LABEL_MAX - 1] + "…"

def local_label(model_id, display_name=""):
    """Raw model id -> (label, family, quant). label is never empty; quant may be ""."""
    mid = (model_id or "").strip()
    disp = re.sub(r"\s*\([^)]*\)\s*$", "", (display_name or "").strip())
    src = mid or disp
    if not src:
        return ("?", "other", "")
    low = (mid + " " + disp).lower()
    family = next((f for f, rx, _ in LOCAL_FAMILIES if re.search(rx, low)), "other")
    s = re.sub(r"\[[^\]]*\]", "", src).strip()
    s = re.sub(r"\.(?:gguf|safetensors|bin|pt)$", "", s, flags=re.I)
    s = re.sub(r"-\d{5}-of-\d{5}", "", s)
    name, _, tag = s.partition(":")                    # ollama size tag / OpenRouter :free
    name = name.rstrip("/").rsplit("/", 1)[-1] or name
    base = name + ("-" + tag if tag else "")
    quant, method = "", ""
    for m in QUANT_RX.finditer(base):
        if m.group("oq") or m.group("mlx"):
            quant = quant or "Q" + (m.group("oq") or "q" + m.group("mlx"))[1:]
        elif m.group("gg") or m.group("fmt"):
            quant = quant or (m.group("gg") or m.group("fmt")).upper()
        else:
            method = method or m.group("how").upper()
    quant = quant or method
    if disp and disp != mid and " " in disp and "/" not in disp and len(disp) <= LABEL_MAX:
        return (disp, family, quant)                   # a human display name beats a parse
    s = QUANT_RX.sub("-", base)
    s = re.sub(r"(?<=\d)_(?=\d)", ".", s)              # nvidia "3_3" -> "3.3"
    s = re.sub(r"(?<!\d)20\d\d-\d\d-\d\d(?!\d)", "", s)
    out, raw, dropped, skip_ver = [], [], [], False
    for t in re.findall(r"gpt-oss|gpt-\d[\w.]*|[^-_\s]+", s, re.I):
        lt = t.lower()
        if skip_ver:
            skip_ver = False
            if re.fullmatch(r"\d+(?:\.\d+)*", t):
                continue
        if lt in L_NOISE or lt in L_ORGS or re.fullmatch(r"\d{4}(?:\d{2}){0,2}", t):
            dropped.append(lt)
            continue
        if family in ("deepseek", "nemotron") and re.fullmatch(r"(?:llama|qwen)[\d.]*", lt):
            skip_ver = True                            # R1-Distill-Qwen-32B, Llama-3.1-Nemotron
            continue
        raw.append(t)
        m = re.fullmatch(r"([a-z]{3,})(\d+(?:\.\d+)*[a-z]?)", t, re.I)
        parts = [m.group(1), m.group(2)] if m and m.group(1).lower() not in L_GLUED else [t]
        for p in parts:
            if out and out[-1].isalpha() and p.lower().startswith(out[-1].lower()):
                out[-1] = p                            # bartowski "Qwen_Qwen3"
            else:
                out.append(p)
    if len(out) == 1 and dropped and dropped[0] in ("chat", "instruct"):
        out.append(dropped[0])                         # deepseek-chat -> DeepSeek Chat
    out = [_lcase(t, family) for t in out]
    parts, size_i = [], None
    for t in out:
        if parts and size_i == len(parts) - 1 and L_ACT.fullmatch(t) and "-" not in parts[-1]:
            parts[-1] += "-" + t
        else:
            if size_i is None and L_SIZE.fullmatch(t):
                size_i = len(parts)
            parts.append(t)
    if not parts or (family == "other" and size_i is None):
        return (_ltrim("-".join(raw) or name or src), family, quant)   # unknown shape
    rx = dict((f, r) for f, r, _ in LOCAL_FAMILIES).get(family)
    fam_i = next((i for i, p in enumerate(parts) if rx and re.search(rx, p.lower())), 0)
    keep = {fam_i, size_i}
    if fam_i + 1 < len(parts) and fam_i + 1 != size_i and L_VER.fullmatch(parts[fam_i + 1]):
        keep.add(fam_i + 1)
    label = lambda: " ".join(p for p in parts if p)
    # Too long: shed words after the size, the expert count, variant words before
    # the size, then the active-parameter count — never family, version or size.
    after = [i for i in reversed(range(len(parts))) if size_i is not None and i > size_i]
    before = [i for i in reversed(range(len(parts)))
              if (size_i is None or i < size_i) and i not in keep]
    steps = ([("drop", i) for i in after] + [("cut", r"-\d+E$")]
             + [("drop", i) for i in before] + [("cut", r"-A[\d.]+B$")])
    for kind, arg in steps:
        if len(label()) <= LABEL_MAX:
            break
        if kind == "drop":
            parts[arg] = ""
        elif size_i is not None:
            parts[size_i] = re.sub(arg, "", parts[size_i])
    return (_ltrim(label()) or _ltrim(name or src), family, quant)

def model_seg(d):
    md   = d.get("model") or {}
    raw  = (md.get("id") or "").strip()
    mid  = raw.lower()
    disp = (md.get("display_name") or "").strip()
    col  = model_color(d)
    icon = (IC["model"] + " ") if IC["model"] else ""

    if raw and not is_claude(raw):
        # Local / third-party: a short readable name in the family's color; the
        # quantization rides along dimmed. No ·1M tag — the ctx segment states the
        # window, and for these models it is whatever Claude Code was told.
        label, _, quant = local_label(raw, disp)
        return seg("model", icon + label, col, (" " + quant) if quant else "")

    label = disp
    cmid = canon_model(mid)
    if not label:
        m = re.search(r"claude-([a-z]+)", cmid)
        label = m.group(1).capitalize() if m else (mid or "?")
    # "Opus 5 (1M context)" -> "Opus 5"; the marker comes back as a compact ·1M below
    label = re.sub(r"\s*\([^)]*(?:1m|context)[^)]*\)\s*$", "", label, flags=re.I).strip()
    mm = re.search(r"claude-[a-z]+-(\d+(?:-\d{1,2}(?!\d))?)", cmid)
    if mm:
        ver = mm.group(1).replace("-", ".")
        if ver not in label:
            label += " " + ver
    if len(label) > 24:
        # an ARN or a gateway alias: the tail is the readable part, and it keeps an
        # AWS account id off the screen
        label = "…" + re.split(r"[/:]", label)[-1][-23:]

    # An oversized window arrives three ways: a "[1m]" id tag, a "(1M context)"
    # display suffix, or the window size itself. Size wins the label, so a future
    # 2M model reads "·2M" rather than a hardcoded 1M.
    cw   = d.get("context_window") or {}
    size = cw.get("context_window_size") or 0
    tag  = re.search(r"\[(\d+)m\]", mid) or re.search(r"\((\d+)\s*m\b", disp, re.I)
    big  = tokens(size) if size >= 1000000 else (tag.group(1) + "M" if tag else "")
    if big and big.lower() not in label.lower():
        label += "·" + big
    return seg("model", icon + label, col)

# ---- provider: where this session's requests go ------------------------------
# Claude Code puts no provider in the payload, but the statusline inherits its
# environment. The base URL's host decides local vs third-party; the model id decides
# whether the session is Claude at all. The desktop app sets ANTHROPIC_BASE_URL even
# for first-party sessions, so it is the host that counts, never the variable's presence.
LOCAL_PORTS = {11434: "Ollama", 1234: "LM Studio", 9931: "llama.cpp", 4000: "LiteLLM",
               3456: "CCR"}

def _truthy(v):
    return str(v or "").strip().lower() not in ("", "0", "false", "no", "off")

def _host_is_local(host):
    import ipaddress
    h = (host or "").strip("[]").lower()
    if not h:
        return False
    if h == "localhost" or h.endswith((".localhost", ".local", ".lan", ".home.arpa",
                                       ".internal", ".ts.net")) or ("." not in h and ":" not in h):
        return True
    try:
        return not ipaddress.ip_address(h).is_global  # loopback, RFC1918, CGNAT/Tailscale, ::1
    except ValueError:
        return False

def _omlx_port():
    # oMLX keeps its server port in settings.json; only that key is read.
    base = os.environ.get("OMLX_BASE_PATH") or os.path.expanduser("~/.omlx")
    try:
        with open(os.path.join(base, "settings.json")) as fh:
            return int(((json.load(fh) or {}).get("server") or {}).get("port") or 0), base
    except Exception:
        return 0, base

def provider_info(d):
    """kind: anthropic | local | remote; plus host/port/server name and whether a
    Claude.ai subscription can be behind this session (rate_limits, REMOTE)."""
    from urllib.parse import urlsplit
    url = (d.get("_base_url") or os.environ.get("ANTHROPIC_BASE_URL") or "").strip()
    cloud = next((n for n, v in (("Bedrock", "CLAUDE_CODE_USE_BEDROCK"),
                                 ("Vertex", "CLAUDE_CODE_USE_VERTEX"),
                                 ("Foundry", "CLAUDE_CODE_USE_FOUNDRY"))
                  if _truthy(os.environ.get(v))), "")
    host, port = "", 0
    if url:
        try:
            u = urlsplit(url if "://" in url else "http://" + url)
            host, port = (u.hostname or ""), (u.port or 0)
        except ValueError:
            host = ""
    if cloud:
        kind = "remote"
    elif not host or host == "anthropic.com" or host.endswith(".anthropic.com"):
        kind = "anthropic"
    elif _host_is_local(host):
        kind = "local"
    else:
        kind = "remote"
    server = cloud
    if kind == "local":
        op, base = _omlx_port()
        if port and port == op:
            server = "oMLX"
        else:
            server = LOCAL_PORTS.get(port, "")
    mid = ((d.get("model") or {}).get("id") or "").strip()
    claude = is_claude(mid) if mid else True
    override = PROVIDER
    local_ui = (override == "local") or (override == "auto" and not claude)
    if override == "anthropic":
        local_ui = False
    key_auth = bool(d.get("_api_key") or os.environ.get("ANTHROPIC_API_KEY")
                    or os.environ.get("ANTHROPIC_AUTH_TOKEN"))
    return {"kind": kind, "host": host, "port": port, "server": server,
            "claude": claude, "local_ui": local_ui,
            # rate_limits and the OAuth usage endpoint only exist for a Claude.ai login
            # talking to Anthropic directly
            "plan": kind == "anthropic" and claude and not key_auth and not local_ui,
            "quiet": _truthy(os.environ.get("CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC"))}

def provider_seg(prov):
    # The badge after a local / third-party model: where the tokens come from.
    if prov["claude"] and not prov["local_ui"]:
        return None                           # Claude, wherever it runs: nothing to add
    host, port, name = prov["host"], prov["port"], prov["server"]
    if prov["kind"] == "remote":
        icon = IC.get("remote", "")
        where = name or re.sub(r"^(?:api|www)\.", "", host) or "gateway"
        return seg("lbadge", (icon + " " if icon else "via ") + where, C_DIM)
    icon = IC.get("local", "")
    loopback = (not host) or host in ("localhost", "::1") or host.startswith("127.")
    if loopback:
        where = name or ("local" + (f" :{port}" if port else ""))
    else:                                     # a LAN box: say which one
        where = (name + " " if name else "") + host + (f":{port}" if port else "")
    return seg("lbadge", (icon + " " if icon else "") + where, C_GREEN)

# ---- git (branch is free; the dirty count refreshes in the background) -------
GIT_CACHE = os.path.join(HOME, ".usage-git-cache.json")
GIT_LOCK  = os.path.join(HOME, ".usage-git-cache.lock")

def git_dir(start):
    p = os.path.abspath(start or ".")
    while True:
        g = os.path.join(p, ".git")
        if os.path.isdir(g):
            return g
        if os.path.isfile(g):                 # linked worktree: a pointer file
            try:
                with open(g) as fh:
                    line = fh.read().strip()
            except Exception:
                return None
            if line.startswith("gitdir:"):
                gd = line.split(":", 1)[1].strip()
                return gd if os.path.isabs(gd) else os.path.normpath(os.path.join(p, gd))
            return None
        parent = os.path.dirname(p)
        if parent == p:
            return None
        p = parent

def git_branch(gd):
    try:
        with open(os.path.join(gd, "HEAD")) as fh:
            head = fh.read().strip()
    except Exception:
        return None
    if head.startswith("ref: refs/heads/"):
        return head[len("ref: refs/heads/"):]
    return head[:7] if re.fullmatch(r"[0-9a-f]{7,40}", head) else None

def git_state_key(gd):
    parts = []
    for name in ("index", "HEAD"):
        try:
            parts.append(str(os.stat(os.path.join(gd, name)).st_mtime))
        except OSError:
            parts.append("-")
    return "|".join(parts)

def refresh_git_cache(cwd, gd, key):
    import subprocess
    dirty = staged = ahead = behind = None
    try:
        out = subprocess.run(["git", "-C", cwd, "status", "--porcelain", "-b"],
                             capture_output=True, text=True, timeout=10)
        if out.returncode == 0:
            dirty = staged = ahead = behind = 0
            for line in out.stdout.splitlines():
                if line.startswith("## "):
                    m = re.search(r"ahead (\d+)", line)
                    ahead = int(m.group(1)) if m else 0
                    m = re.search(r"behind (\d+)", line)
                    behind = int(m.group(1)) if m else 0
                elif line.strip():
                    dirty += 1
                    if line[:1] not in (" ", "?"):
                        staged += 1
    except Exception:
        pass
    cache = _read_json(GIT_CACHE) or {}
    repos = cache.get("repos", {}) if isinstance(cache, dict) else {}
    repos[gd] = {"key": key, "dirty": dirty, "staged": staged,
                 "ahead": ahead, "behind": behind, "at": time.time()}
    _write_json(GIT_CACHE, {"version": 1, "repos": repos})

def git_seg(d):
    if GIT == "off" or "git" not in SEGS:
        return None
    cwd = d.get("cwd") or (d.get("workspace") or {}).get("current_dir") or os.getcwd()
    gd = git_dir(cwd)
    if not gd:
        return None
    branch = git_branch(gd)
    if not branch:
        return None
    text = (IC["git"] + " " if IC["git"] else "") + branch
    suffix = ""
    if GIT == "dirty":
        key = git_state_key(gd)
        entry = ((_read_json(GIT_CACHE) or {}).get("repos") or {}).get(gd) or {}
        if entry.get("key") != key:
            _spawn_detached(GIT_LOCK, lambda: refresh_git_cache(cwd, gd, key))
        bits = []
        if entry.get("dirty"):
            bits.append(f"!{entry['dirty']}")
        if entry.get("staged"):
            bits.append(f"+{entry['staged']}")
        arrows = ""
        if entry.get("ahead"):
            arrows += f"↑{entry['ahead']}"
        if entry.get("behind"):
            arrows += f"↓{entry['behind']}"
        if arrows:
            bits.append(arrows)
        if bits:
            suffix = " " + " ".join(bits)
    return seg("git", text, C_DIM if not suffix else C_AMBER, suffix)

# ---- custom command segment (runs detached, never on the render path) --------
CMD_CACHE = os.path.join(HOME, ".usage-cmd-cache.json")
CMD_LOCK  = os.path.join(HOME, ".usage-cmd.lock")

def _cmd_hash(cmd):
    import hashlib
    return hashlib.sha1(cmd.encode()).hexdigest()[:12]

def refresh_cmd_cache(cmd):
    import subprocess
    out = None
    try:
        r = subprocess.run(cmd, shell=True, capture_output=True, text=True, timeout=10)
        if r.returncode == 0:
            first = (r.stdout or "").strip().split("\n")[0].strip()
            out = first[:60] if first else None
    except Exception:
        pass
    _write_json(CMD_CACHE, {"version": 1, "hash": _cmd_hash(cmd),
                            "out": out, "at": time.time()})

def cmd_seg():
    if not CMD or "cmd" not in SEGS:
        return None
    try:
        c = _read_json(CMD_CACHE) or {}
        fresh = c.get("hash") == _cmd_hash(CMD)
        if not fresh or time.time() - float(c.get("at") or 0) >= CMD_TTL:
            _spawn_detached(CMD_LOCK, lambda: refresh_cmd_cache(CMD), ttl=15)
        if fresh and c.get("out"):
            return seg("cmd", c["out"], C_DIM)
    except Exception:
        pass
    return None

# ---- shared json cache helpers ---------------------------------------------
def _read_json(path):
    try:
        with open(path) as fh:
            c = json.load(fh)
        return c if isinstance(c, dict) else None
    except Exception:
        return None

def _write_json(path, payload):
    try:
        fd, tmp = tempfile.mkstemp(dir=HOME, prefix=".usage-tmp-")
        os.fchmod(fd, 0o600)
        with os.fdopen(fd, "w") as fh:
            json.dump(payload, fh)
        os.replace(tmp, path)
    except Exception:
        pass

def _take_lock(path, ttl):
    try:
        if time.time() - os.stat(path).st_mtime < ttl:
            return False
        os.unlink(path)                      # stale lock from a process that died
    except FileNotFoundError:
        pass
    except Exception:
        return False
    try:
        os.close(os.open(path, os.O_CREAT | os.O_EXCL | os.O_WRONLY, 0o600))
        return True
    except Exception:
        return False                         # lost the race; someone else is running

def _spawn_detached(lock_path, fn, ttl=30):
    # Run fn in a fully detached grandchild so a render never waits on it.
    # Returns True when the work was actually handed off (lock taken, fork ok).
    if not _take_lock(lock_path, ttl):
        return False
    try:
        pid = os.fork()
    except Exception:
        try: os.unlink(lock_path)
        except Exception: pass
        return False
    if pid != 0:
        return True                          # parent: carry on rendering
    try:
        os.setsid()
        if os.fork() != 0:
            os._exit(0)                      # worker is reparented to init
        # Release the inherited stdout, or Claude Code waits on EOF for the work.
        devnull = os.open(os.devnull, os.O_RDWR)
        for fd in (0, 1, 2):
            os.dup2(devnull, fd)
        fn()
    except Exception:
        pass
    try: os.unlink(lock_path)
    except Exception: pass
    os._exit(0)                              # _exit: never flush inherited buffers

# ---- remote (opt-in): Fable window + usage credits --------------------------
USAGE_URL     = "https://api.anthropic.com/api/oauth/usage"
RCACHE        = os.path.join(HOME, ".usage-remote-cache.json")
RLOCK         = os.path.join(HOME, ".usage-remote-cache.lock")
R_TTL, R_MAX_AGE = 120, 1800

def _epoch(v):
    if isinstance(v, (int, float)):
        return float(v)
    if isinstance(v, str):
        try:
            dt = datetime.fromisoformat(v.replace("Z", "+00:00"))
            if dt.tzinfo is None:
                dt = dt.replace(tzinfo=timezone.utc)
            return dt.timestamp()
        except Exception:
            return None
    return None

def _oauth_token():
    # Read-only. We never run the refresh flow: rotating the token could break the
    # live Claude Code session that owns it.
    try:
        with open(os.path.join(HOME, ".credentials.json")) as fh:
            tok = ((json.load(fh) or {}).get("claudeAiOauth") or {}).get("accessToken")
        if tok:
            return tok
    except Exception:
        pass
    try:
        import subprocess
        # Token comes back on stdout; it never appears in argv where ps could see it.
        out = subprocess.run(
            ["security", "find-generic-password", "-s", "Claude Code-credentials", "-w"],
            capture_output=True, text=True, timeout=5)
        if out.returncode == 0:
            raw = out.stdout.strip()
            try:
                return ((json.loads(raw) or {}).get("claudeAiOauth") or {}).get("accessToken")
            except Exception:
                return raw or None
    except Exception:
        pass
    return None

def _parse_usage(data):
    # limits[] holds one entry per window; per-model ones carry a scope:
    #   {"kind": "weekly_scoped", "percent": 11, "resets_at": "2026-08-02T07:00:00+00:00",
    #    "scope": {"model": {"display_name": "Fable"}}, "is_active": true}
    # percent is 0-100, same scale as the sibling five_hour/seven_day utilization fields.
    out = {"buckets": [], "fable": None, "credits": None, "dollars": None}
    for entry in (data or {}).get("limits") or []:
        if not isinstance(entry, dict):
            continue
        name = ((entry.get("scope") or {}).get("model") or {}).get("display_name") or ""
        if not name:
            continue                          # unscoped window: five_hour / seven_day
        v = entry.get("percent")
        if v is None:
            v = entry.get("utilization")
        try:
            v = float(v)
        except (TypeError, ValueError):
            continue
        # The endpoint names the bucket by family ("Fable"): it is the shared Fable 5.x
        # pool, and Claude Code itself labels it the "Fable limit" — so no version.
        label = name.strip()
        bucket = {"key": name.strip().lower().split()[0], "label": label,
                  "pct": max(0.0, min(100.0, v)), "resets_at": _epoch(entry.get("resets_at"))}
        out["buckets"].append(bucket)
        if bucket["key"] == "fable":
            out["fable"] = bucket             # kept so older configs keep working
    eu = (data or {}).get("extra_usage")
    if isinstance(eu, dict):
        out["credits"] = {"enabled": bool(eu.get("is_enabled")), "used": eu.get("used_credits"),
                          "limit": eu.get("monthly_limit"), "utilization": eu.get("utilization"),
                          "currency": eu.get("currency") or "USD"}
    # Some plans denominate the weekly window in dollars. Claude Code ignores these
    # fields; when present they are the most useful number on the line.
    wk = (data or {}).get("seven_day")
    if isinstance(wk, dict) and wk.get("remaining_dollars") is not None:
        out["dollars"] = {"remaining": wk.get("remaining_dollars"), "limit": wk.get("limit_dollars"),
                          "used": wk.get("used_dollars"), "resets_at": _epoch(wk.get("resets_at"))}
    return out

def refresh_remote_cache():
    import urllib.request, urllib.error
    prev = _read_json(RCACHE) or {}
    keep = {k: prev.get(k) for k in ("fable", "buckets", "credits", "dollars", "reading_at")}
    now = time.time()

    tok = _oauth_token()
    if not tok:
        _write_json(RCACHE, {"version": 2, "fetched_at": now, "retry_after": now + 900, **keep})
        return
    req = urllib.request.Request(USAGE_URL, headers={
        "Authorization": "Bearer " + tok, "Content-Type": "application/json",
        "anthropic-beta": "oauth-2025-04-20"})
    try:
        with urllib.request.urlopen(req, timeout=5) as resp:
            data = json.loads(resp.read().decode("utf-8", "replace"))
    except urllib.error.HTTPError as e:
        # 401/403 means the token expired — Claude Code refreshes it on its own
        # schedule, so back off rather than retry on every render.
        back = 900 if e.code in (401, 403) else 300
        _write_json(RCACHE, {"version": 2, "fetched_at": now, "retry_after": now + back, **keep})
        return
    except Exception:
        _write_json(RCACHE, {"version": 2, "fetched_at": now, "retry_after": now + 300, **keep})
        return

    if RDEBUG:
        # 0600 like every other cache — the response describes the account.
        _write_json(os.path.join(HOME, ".usage-remote-debug.json"), data)

    parsed = _parse_usage(data)
    if not parsed["buckets"] and parsed["credits"] is None:
        _write_json(RCACHE, {"version": 2, "fetched_at": now, "retry_after": now + 3600,
                             "buckets": [], "fable": None, "credits": None,
                             "dollars": None, "reading_at": None})
        return
    _write_json(RCACHE, {"version": 2, "fetched_at": now, "retry_after": 0,
                         "reading_at": now, **parsed})

def remote_state(prov=None):
    # Only a Claude.ai login talking to Anthropic has quotas to fetch; a local or
    # gateway session must not show (or spend a request on) some other account's.
    if not REMOTE or (prov and (not prov["plan"] or prov["quiet"])):
        return {}
    try:
        c = _read_json(RCACHE) or {}
        if c.get("version") != 2:
            c = {}
        now = time.time()
        stale = (now - float(c.get("fetched_at") or 0)) >= R_TTL
        if stale and now >= float(c.get("retry_after") or 0):
            _spawn_detached(RLOCK, refresh_remote_cache)
        # Don't keep using a reading nobody has managed to refresh — a stale quota
        # shown as current is worse than no quota at all.
        if (now - float(c.get("reading_at") or 0)) > R_MAX_AGE:
            return {}
        return c
    except Exception:
        return {}

# ---- update check -------------------------------------------------------------
# The only network touch besides REMOTE: at most once a day, fully detached,
# UPDATE=off turns it off entirely.
UCACHE, ULOCK, U_TTL = (os.path.join(HOME, ".usage-update-cache.json"),
                        os.path.join(HOME, ".usage-update.lock"), 86400)
GH_RAW  = "https://raw.githubusercontent.com/Scorpio3310/claude-code-usage-statusline/main/"

def _vtuple(v):
    try:
        return tuple(int(x) for x in str(v).strip().split("."))
    except (TypeError, ValueError):
        return ()

def refresh_update_cache():
    import urllib.request
    latest = None
    try:
        with urllib.request.urlopen(GH_RAW + "package.json", timeout=5) as r:
            latest = (json.load(r).get("version") or "").strip()
    except Exception:
        pass
    _write_json(UCACHE, {"version": 1, "checked_at": time.time(), "latest": latest})
    if UPDATE == "auto" and latest and _vtuple(latest) > _vtuple(VERSION):
        # Opt-in self-update: replaces only the INSTALLED copy, and only when the
        # download really is the announced version and looks like this script.
        try:
            with urllib.request.urlopen(GH_RAW + "statusline-usage.sh", timeout=15) as r:
                body = r.read()
            if body.startswith(b"#!/usr/bin/env bash") and \
                    ('STATUSLINE_VERSION="%s"' % latest).encode() in body:
                fd, tmp = tempfile.mkstemp(dir=HOME)
                with os.fdopen(fd, "wb") as fh:
                    fh.write(body)
                os.chmod(tmp, 0o755)
                os.replace(tmp, os.path.join(HOME, "statusline-usage.sh"))
        except Exception:
            pass

def update_available():
    # CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC (set by e.g. `omlx launch claude` and
    # offline setups) counts as UPDATE=off.
    if UPDATE == "off" or MODE != "render" or \
            _truthy(os.environ.get("CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC")):
        return None
    try:
        c = _read_json(UCACHE) or {}
        if time.time() - float(c.get("checked_at") or 0) >= U_TTL:
            _spawn_detached(ULOCK, refresh_update_cache, ttl=60)
        latest = c.get("latest")
        if latest and _vtuple(latest) > _vtuple(VERSION):
            return latest
    except Exception:
        pass
    return None

# ---- meters -----------------------------------------------------------------
def build_meters(d, remote, month_total=0.0, today_total=0.0):
    out = []
    rl = d.get("rate_limits") or {}

    def add(key, label, win, window):
        if key not in SEGS or not isinstance(win, dict):
            return
        p = win.get("used_percentage")
        if p is None:
            return
        out.append({"key": key, "slot": key, "label": label, "pct": float(p),
                    "resets_at": win.get("resets_at"), "window": window})

    add("5h", "5h", rl.get("five_hour"), WINDOW_5H)
    add("7d", "7d", rl.get("seven_day"), WINDOW_7D)

    # Per-model weekly windows from limits[]. "quota" takes whatever the account has;
    # naming a bucket explicitly (fable, opus, sonnet …) picks just that one, which is
    # what existing configs written before this did. "slot" records which SEGMENTS
    # entry the meter renders under, so reordering in the config is honest.
    buckets = (remote or {}).get("buckets")
    for b in buckets or []:
        if not isinstance(b, dict) or b.get("pct") is None:
            continue
        key = b.get("key") or "quota"
        if key in SEGS:
            slot = key
        elif "quota" in SEGS:
            slot = "quota"
        else:
            continue
        out.append({"key": key, "slot": slot, "label": b.get("label") or "quota",
                    "pct": float(b["pct"]), "resets_at": b.get("resets_at"),
                    "window": WINDOW_7D})

    # Self-imposed dollar budgets ride the same meter machinery: threshold colors,
    # adaptive visibility, warnings, and the runs-out-before-reset projection.
    if "budget" in SEGS and (BUDGET_MONTH > 0 or BUDGET_DAY > 0):
        local = datetime.now().astimezone()
        if BUDGET_MONTH > 0:
            m_start = local.replace(day=1, hour=0, minute=0, second=0, microsecond=0)
            m_next = (m_start + timedelta(days=32)).replace(day=1)
            out.append({"key": "budget", "slot": "budget", "label": "budget",
                        "pct": month_total / BUDGET_MONTH * 100,
                        "resets_at": m_next.timestamp(),
                        "window": (m_next - m_start).total_seconds(),
                        "note": money(max(0.0, BUDGET_MONTH - month_total)) + " left"})
        if BUDGET_DAY > 0:
            d_start = local.replace(hour=0, minute=0, second=0, microsecond=0)
            d_next = d_start + timedelta(days=1)
            out.append({"key": "budget", "slot": "budget", "label": "budget/d",
                        "pct": today_total / BUDGET_DAY * 100,
                        "resets_at": d_next.timestamp(), "window": 86400.0,
                        "note": money(max(0.0, BUDGET_DAY - today_total)) + " left"})
    return out

def meter_slots(meters):
    # Decide which meters are drawn and in what form, then group the rendered segments
    # by the SEGMENTS slot they belong to — line 1 places them where the config says.
    if STYLE == "full":
        drawn = [(m, True) for m in meters]
    elif STYLE == "compact":
        drawn = [(m, False) for m in meters]
    else:
        drawn = [(m, m["pct"] >= TH) for m in meters if m["pct"] >= NOTICE]
        if not drawn and meters:
            # Never go completely blind: keep the highest meter in numeric form.
            drawn = [(max(meters, key=lambda m: m["pct"]), False)]
    slots = {}
    for m, full in drawn:
        slots.setdefault(m["slot"], []).append(meter_seg(m, full))
    return slots

def reset_str(m):
    # RESET decides how a meter's reset is shown: countdown (·39m), local clock
    # (·14:00 with RESET=time), or nothing (RESET=off).
    if RESET == "off":
        return ""
    txt = clock(m.get("resets_at")) if RESET == "time" else countdown(m.get("resets_at"))
    return f"·{txt}" if txt else ""

def meter_seg(m, full):
    p, c = m["pct"], color_for(m["pct"])
    if not full:
        # Compact/numeric form stays reset-free unless the user opts in.
        sfx = reset_str(m) if RESET in ("always", "time") else ""
        return seg(m["key"], f"{m['label']} {p:.0f}%", c, sfx, prio="meter")
    warn = (IC["warn"] + " ") if p >= TH and IC["warn"] else ""
    suffix = reset_str(m)
    if m.get("note"):
        suffix += " " + m["note"]
    if BAR_HEAT:
        hb = heat_bar(min(p, 100))
        if hb is not None:
            # Colors live inside the text, so the segment itself stays uncolored;
            # label and percentage keep the level color.
            lvl = f"\033[38;5;{c}m"
            return seg(m["key"],
                       f"{lvl}{warn}{m['label']}\033[0m {hb} {lvl}{p:.0f}%\033[0m",
                       None, suffix, prio="meter")
    return seg(m["key"], f"{warn}{m['label']} {bar(min(p, 100))} {p:.0f}%", c,
               suffix, prio="meter")

# Claude Code compacts when input+cache_creation+cache_read reaches
#   context_window − min(max_output, 20000) − 13000
# and every current model has max_output ≥ 20k, so the reserve is a constant. It starts
# warning 20k earlier; we use the same band.
COMPACT_RESERVE, COMPACT_BAND = 33000, 20000

def compact_left(d):
    cw = d.get("context_window") or {}
    size, used = cw.get("context_window_size") or 0, cw.get("total_input_tokens") or 0
    if not size or not used:
        return None                           # no size in the payload: don't guess
    mid = ((d.get("model") or {}).get("id") or "").strip()
    if mid and not is_claude(mid):
        return None                           # the reserve math is Claude's; see local_ctx_warn
    return (size - COMPACT_RESERVE) - used

def eta_to_limit(m, now):
    # How long until this window hits 100% at the pace used so far, or None when it
    # won't happen before the reset (or it is too early in the window to tell).
    r, w, p = m.get("resets_at"), m.get("window"), m.get("pct")
    try:
        r, w, p = float(r), float(w), float(p)
    except (TypeError, ValueError):
        return None
    if p <= 0 or p >= 100:
        return None
    remaining = r - now
    if remaining <= 0:
        return None
    elapsed = w - remaining
    if elapsed < w * 0.10:
        return None                          # just reset: any burn looks extreme
    eta = elapsed * (100.0 - p) / p
    return eta if eta < remaining else None

def build_warnings(meters, remote, now, d, eom_over=None):
    out = []
    credits = (remote or {}).get("credits") or {}
    burning = bool(credits.get("enabled")) and (credits.get("used") or 0) > 0
    for m in meters:
        if m["pct"] >= 100:
            out.append(f"{m['label']} limit reached" + (" — burning usage credits" if burning else ""))
    # ETAs right after hard limits: "runs out in ~2h" is the most actionable
    # warning, so it must not be the one the two-slot cap always truncates.
    for m in meters:
        eta = eta_to_limit(m, now)
        if eta is not None:
            out.append(f"{m['label']} limit in ~{dur(eta)}")
    util = credits.get("utilization")
    if util is not None and credits.get("limit"):
        try:
            if float(util) >= TH:
                out.append(f"usage credits {float(util):.0f}% of {money(float(credits['limit']))}")
        except (TypeError, ValueError):
            pass
    if eom_over is not None:
        out.append(f"projected over budget (eom ≈{money(eom_over)})")
    left = compact_left(d)
    if left is not None and left <= COMPACT_BAND:
        out.append("auto-compact now" if left <= 0 else f"auto-compact in ~{tokens(left)} tokens")
    lw = local_ctx_warn(d)
    if lw:
        out.append(lw)
    return out[:2]

def local_ctx_warn(d):
    # A local model's real limit is often memory, not the window Claude Code assumes,
    # and Claude Code's percentage is already relative to its compaction window.
    mid = ((d.get("model") or {}).get("id") or "").strip()
    try:
        p = float((d.get("context_window") or {}).get("used_percentage"))
    except (TypeError, ValueError):
        return None
    if not mid or is_claude(mid) or p < TH:
        return None
    return f"ctx {p:.0f}% — /compact soon"

# ---- spend reconstruction ---------------------------------------------------
# Per-model $/token (input, output, cache read). Cache read = 0.1x input, except
# Opus 5.5 / Sonnet 5.5 at 0.05x and Fable / Mythos 5.1+ at 0.025x ($0.25/Mtok on
# 5.1, $0.20 on 5.2); cache write = 1.25x (5m) / 2x (1h) input everywhere. Standard
# sticker rates; a reconstruction, so it will be close to but not identical to
# Claude Code cost.total_cost_usd.
#
# Only Claude is priced. Anything else in a transcript — a Qwen on oMLX, a model
# behind Ollama / LM Studio / llama.cpp, a DeepSeek or GLM through a gateway — costs
# $0 here and is counted as tokens instead: local inference is free, and a third-party
# bill is not ours to guess. (Before v1.0.5 they were priced as Opus.)
SEARCH_COST = 10.0 / 1000    # web search is billed per request, on top of tokens
TIER_PROMPT = 100_000        # Haiku 5.5's second rate card starts above this prompt size

def canon_model(m):
    # One spelling for every route to the same Claude model: Bedrock
    # ("us.anthropic.claude-opus-5-5-v1:0"), Vertex ("claude-opus-5-5@20261101"),
    # OpenRouter ("anthropic/claude-opus-5.5"), claude-code-router ("prov,model"),
    # dated snapshots and the "[1m]" tag all reduce to "claude-opus-5-5".
    m = re.sub(r"\[\d+m\]$", "", (m or "").lower().strip())
    m = m.rsplit("/", 1)[-1].rsplit(",", 1)[-1]
    m = re.sub(r"^(?:[a-z][a-z-]{1,9}\.)?anthropic\.", "", m)   # us. eu. us-gov. global.
    m = re.sub(r":[a-z][a-z-]*$", "", m)                       # OpenRouter ":thinking"
    m = re.sub(r"-v\d+(?::\d+)?$", "", m)
    m = re.sub(r"[@-]20\d{6}$", "", m)
    return re.sub(r"(?<=\d)\.(?=\d)", "-", m)

def is_claude(model):
    # Starts-with, not contains: community finetunes such as
    # "Qwen3.5-27B-Claude-4.6-Opus-Distill" are local models, not Anthropic bills.
    # A Bedrock application-inference-profile ARN hides the model but is Claude.
    raw = (model or "").lower()
    return canon_model(model).startswith("claude-") or raw.startswith("arn:aws:bedrock")

def model_rates(model, speed=None, prompt=0):
    # None for anything that isn't Claude: the caller counts its tokens at $0.
    if not is_claude(model):
        return None
    m = canon_model(model)
    if m.endswith("-fast"):                  # Foundry names its fast deployments
        m, speed = m[:-5], "fast"
    def per(i, o, read=0.1): return (i / 1e6, o / 1e6, i * read / 1e6)
    if "haiku" in m:
        if "3-5-haiku" in m or "haiku-3-5" in m:  return per(0.80, 4.0)
        if "3-haiku" in m or "haiku-3" in m:      return per(0.25, 1.25)
        if "haiku-5" in m:
            # Two rate cards, picked by the whole prompt (uncached + cache read +
            # cache write): $0.10/$0.50 up to 100k tokens, five times that above.
            return per(0.50, 2.50) if prompt > TIER_PROMPT else per(0.10, 0.50)
        return per(1.0, 5.0)                 # haiku 4.5
    fm = re.search(r"(?:fable|mythos)-5(?:-(\d+))?", m)
    if fm or "fable" in m or "mythos" in m:
        # no "-5-N" at all (a future major): price it like the newest card
        minor = int(fm.group(1)) if fm and fm.group(1) else (0 if fm else 2)
        if minor == 0:                       # the original Fable 5: cache at 0.1x
            return per(10.0, 50.0, 0.1)
        if minor == 1:
            return per(10.0, 50.0, 0.025)
        # 5.2 onward: $8/$40, reads at 0.025x; fast mode doubles the rate.
        return per(16.0, 80.0, 0.025) if speed == "fast" else per(8.0, 40.0, 0.025)
    if "sonnet-5-5" in m:                    return per(2.0, 10.0, 0.05)
    if "sonnet-5" in m:                      return per(2.0, 10.0)
    if "sonnet" in m:                        return per(3.0, 15.0)  # sonnet 3.x-4.6
    if re.search(r"opus-4(?:-[01])?$", m) or "3-opus" in m:
        return per(15.0, 75.0)               # opus 3 / 4 / 4.1
    # Fast mode runs the same model at double the rate where it is supported;
    # the cache multipliers stack on top of the fast price.
    if "opus-5-5" in m:
        return per(8.0, 40.0, 0.05) if speed == "fast" else per(4.0, 20.0, 0.05)
    if "opus-5" in m or "opus-4-8" in m:
        return per(10.0, 50.0) if speed == "fast" else per(5.0, 25.0)
    return per(5.0, 25.0)                    # opus 4.5-4.7 and unknown Claude ids

def _tok(v):
    # A token count as a non-negative int; anything else (null, "12", junk) -> 0/int.
    try:
        return max(0, int(v or 0))
    except (TypeError, ValueError):
        return 0

def usage_tokens(usage):
    # (input, cache read, cache write 5m, cache write 1h, output). The cache_creation
    # dict is authoritative when it adds up; local servers (oMLX, llama.cpp) fill only
    # the flat count and leave the dict at zero, so the remainder counts as 5m writes.
    flat = _tok(usage.get("cache_creation_input_tokens"))
    cc = usage.get("cache_creation")
    if isinstance(cc, dict):
        d5, d1 = _tok(cc.get("ephemeral_5m_input_tokens")), _tok(cc.get("ephemeral_1h_input_tokens"))
        w5, w1 = max(d5, flat - d1), d1
    else:
        w5, w1 = flat, 0
    return (_tok(usage.get("input_tokens")), _tok(usage.get("cache_read_input_tokens")),
            w5, w1, _tok(usage.get("output_tokens")))

def msg_cost(usage, model):
    # (dollars, web searches); dollars is 0.0 for a model we don't price.
    if not isinstance(usage, dict): return 0.0, 0
    inp, read, w5, w1, out = usage_tokens(usage)
    stu = usage.get("server_tool_use")
    searches = _tok(stu.get("web_search_requests")) if isinstance(stu, dict) else 0
    rates = model_rates(model, usage.get("speed"), inp + read + w5 + w1)
    if rates is None:
        return 0.0, searches
    ir, orate, rr = rates
    c = inp * ir + read * rr + w5 * ir * 1.25 + w1 * ir * 2.0 + out * orate
    return c + searches * SEARCH_COST, searches

def local_stamp(ts):
    # ISO 8601 like 2026-07-02T09:07:06.416Z -> (local YYYY-MM-DD, local YYYY-MM-DDTHH)
    try:
        s = ts.replace("Z", "+00:00")
        dt = datetime.fromisoformat(s)
        if dt.tzinfo is None:
            dt = dt.replace(tzinfo=timezone.utc)
        dt = dt.astimezone()
        return dt.strftime("%Y-%m-%d"), dt.strftime("%Y-%m-%dT%H")
    except Exception:
        return None, None

def _stamp(ts):
    # ISO 8601 -> (local YYYY-MM-DD, local YYYY-MM-DDTHH, epoch) or (None, None, None)
    try:
        dt = datetime.fromisoformat(ts.replace("Z", "+00:00"))
        if dt.tzinfo is None:
            dt = dt.replace(tzinfo=timezone.utc)
        lt = dt.astimezone()
        return lt.strftime("%Y-%m-%d"), lt.strftime("%Y-%m-%dT%H"), dt.timestamp()
    except Exception:
        return None, None, None

REQ_RE = re.compile(rb'"id"\s*:\s*"([^"]+)"')
TS_RE  = re.compile(rb'"timestamp"\s*:\s*"([^"]+)"')
SEEN_MAX, REQS_MAX = 64, 16

def file_costs(path, start=0, prev=None):
    # Transcripts are append-only JSONL, so we resume from the byte offset we stopped at
    # instead of re-reading a file that can grow past 60 MB in a long session; a
    # trailing partial line is left unconsumed so the next pass picks it up whole.
    #
    # Claude Code writes one line per content block (thinking, text, each tool_use),
    # and every one of them repeats the SAME message.id with the full usage of the
    # whole response — so a response is credited once, by id. A few older versions
    # wrote a growing output_tokens on the early lines; a later, larger line credits
    # the difference. The last SEEN_MAX ids survive in the cache, so a response split
    # across two parses is still credited once.
    #
    # Returns the per-file entry: Claude $ per day/family and per hour, web searches,
    # Claude tokens (cache hit rate), non-Claude tokens per day/model at $0, and
    # request->reply timings of non-Claude replies (tokens/s without asking the server).
    prev = prev or {}
    days = {day: dict(f) for day, f in (prev.get("days") or {}).items()}
    hours = dict(prev.get("hours") or {})
    searches = dict(prev.get("searches") or {})
    toks = {day: dict(t) for day, t in (prev.get("toks") or {}).items()}
    ltoks = {day: {k: dict(v) for k, v in m.items()} for day, m in (prev.get("ltoks") or {}).items()}
    lspeed = {h: list(v) for h, v in (prev.get("lspeed") or {}).items()}
    seen = dict(prev.get("seen") or {})
    reqs = dict(prev.get("reqs") or {})

    def credit(sign, rec):
        day, hour, kind, key, cost, i, r, w, o, s = rec
        if s:
            searches[day] = searches.get(day, 0) + sign * s
        if kind == "c":
            t = toks.setdefault(day, {"in": 0, "read": 0, "write": 0, "out": 0})
            t["in"] += sign * i; t["read"] += sign * r; t["write"] += sign * w; t["out"] += sign * o
            if cost:
                b = days.setdefault(day, {})
                b[key] = b.get(key, 0.0) + sign * cost
                hours[hour] = hours.get(hour, 0.0) + sign * cost
        else:
            t = ltoks.setdefault(day, {}).setdefault(
                key, {"in": 0, "read": 0, "write": 0, "out": 0, "n": 0})
            t["in"] += sign * i; t["read"] += sign * r; t["write"] += sign * w; t["out"] += sign * o
            t["n"] += sign
            if i + r + w > TIER_PROMPT:
                # the share from long prompts, for references with a second rate card
                for k, v in (("big_in", i), ("big_read", r), ("big_write", w), ("big_out", o)):
                    t[k] = t.get(k, 0) + sign * v

    consumed = start
    try:
        with open(path, "rb") as fh:
            fh.seek(start)
            for raw in fh:
                if not raw.endswith(b"\n"):
                    break                     # still being written
                consumed += len(raw)
                head = raw[:240]
                if b'"api-request"' in head:
                    # request start: remembered so the reply's requestRef can be timed
                    mi, mt = REQ_RE.search(raw, 0, 600), TS_RE.search(raw, 0, 600)
                    if mi and mt:
                        _, _, ep = _stamp(mt.group(1).decode("ascii", "replace"))
                        if ep:
                            reqs[mi.group(1).decode("ascii", "replace")] = ep
                            while len(reqs) > REQS_MAX:
                                reqs.pop(next(iter(reqs)))
                    continue
                if b"usage" not in raw:       # cheap prefilter
                    continue
                try:
                    o = json.loads(raw.decode("utf-8", "replace"))
                except Exception:
                    continue
                # Everything that can trip over an odd line happens before the first
                # credit(); a bad line is skipped, never the rest of the file (the
                # offset would move past it for good).
                try:
                    msg = o.get("message") if isinstance(o, dict) else None
                    if not isinstance(msg, dict):
                        continue
                    usage = msg.get("usage")
                    model = msg.get("model") or ""
                    if not isinstance(usage, dict) or not isinstance(model, str) \
                            or model == "<synthetic>":
                        continue
                    day, hour, ep = _stamp(str(o.get("timestamp") or ""))
                    if not day:
                        continue
                    mid = str(msg.get("id") or o.get("uuid") or "")
                    old = seen.get(mid)
                    i, r, w5, w1, out = usage_tokens(usage)
                    if old is not None and out <= old[8]:
                        continue              # another block of a response already counted
                    claude = is_claude(model)
                    cost, n_search = msg_cost(usage, model)
                except Exception:
                    continue
                if old is not None:
                    day, hour = old[0], old[1]   # keep the response on its first stamp
                rec = [day, hour, "c" if claude else "l",
                       model_family(model) if claude else model,
                       cost, i, r, w5 + w1, out, n_search]
                if old is not None:
                    credit(-1, old)
                credit(1, rec)
                seen.pop(mid, None)
                seen[mid] = rec
                while len(seen) > SEEN_MAX:
                    seen.pop(next(iter(seen)))
                if old is None and not claude and ep and out:
                    t0 = reqs.get(str(o.get("requestRef") or ""))
                    if t0 and 0 < ep - t0 <= 1800:
                        sp = lspeed.setdefault(hour, [0, 0.0])
                        sp[0] += out
                        sp[1] += ep - t0
    except Exception:
        # Keep what was consumed, not start — resuming from start would re-add
        # the lines already merged into the aggregates above.
        pass
    if len(hours) > 48:                       # only the last two days matter for burn
        hours = {k: hours[k] for k in sorted(hours)[-48:]}
    if len(lspeed) > 48:
        lspeed = {k: lspeed[k] for k in sorted(lspeed)[-48:]}
    return {"offset": consumed, "days": days, "hours": hours, "searches": searches,
            "toks": toks, "ltoks": ltoks, "lspeed": lspeed, "seen": seen, "reqs": reqs}

COST_CACHE_VERSION = 8   # bump whenever the rate table or the entry shape changes

def spend_all():
    # Merged view over every transcript — including subagent and workflow transcripts
    # nested under projects/<slug>/: per-day Claude cost by model family, per-day
    # Claude tokens, per-day searches, hourly buckets for the burn rate, per-project
    # totals (the project is the projects/<slug> path component), and the same per-day
    # tokens + request timings for non-Claude (local / third-party) models.
    out = {"days": {}, "hours": {}, "searches": {}, "toks": {}, "projects": {},
           "ltoks": {}, "lspeed": {}}
    base = os.path.join(HOME, "projects")
    files = glob.glob(os.path.join(base, "**", "*.jsonl"), recursive=True)
    if not files:
        return out
    cache_path = os.path.join(HOME, ".usage-cost-cache.json")
    cache = _read_json(cache_path) or {}
    # Day/hour stamps are local time frozen at parse time; after a timezone change
    # (travel, DST) old entries would silently mix two clocks — invalidate instead.
    # The version bumps whenever the rate table or the entry shape changes
    # (v7: one credit per response, Fable 5.2 / Sonnet 5.5 rates, non-Claude at $0;
    #  v8: long-prompt share of local tokens kept apart for tiered references).
    tz_off = time.localtime().tm_gmtoff
    entries = cache.get("files", {}) \
        if cache.get("version") == COST_CACHE_VERSION and cache.get("tz") == tz_off else {}

    now = time.time()
    new_entries, dirty = {}, False
    for path in files:
        try:
            st = os.stat(path)
        except OSError:
            continue
        prev = entries.get(path) or {}
        offset = prev.get("offset")
        if prev.get("mtime") == st.st_mtime and prev.get("size") == st.st_size \
                and isinstance(offset, int):
            e = prev
        elif isinstance(offset, int) and 0 < offset <= st.st_size:
            e = file_costs(path, offset, prev)                        # appended
            dirty = True
        else:
            e = file_costs(path)                                      # new
            dirty = True
        e["mtime"], e["size"] = st.st_mtime, st.st_size
        if now - st.st_mtime > 3600:
            # A file idle for an hour won't continue a half-written response —
            # drop its dedupe tail so the cache stays small.
            e.pop("seen", None); e.pop("reqs", None)
        new_entries[path] = e
        proj = os.path.relpath(path, base).split(os.sep)[0]
        for day, fams in (e.get("days") or {}).items():
            if isinstance(fams, dict):
                agg = out["days"].setdefault(day, {})
                total = 0.0
                for fam, c in fams.items():
                    agg[fam] = agg.get(fam, 0.0) + c
                    total += c
                if total:
                    p_agg = out["projects"].setdefault(proj, {})
                    p_agg[day] = p_agg.get(day, 0.0) + total
        for hour, c in (e.get("hours") or {}).items():
            out["hours"][hour] = out["hours"].get(hour, 0.0) + c
        for day, n in (e.get("searches") or {}).items():
            out["searches"][day] = out["searches"].get(day, 0) + n
        for day, t in (e.get("toks") or {}).items():
            agg = out["toks"].setdefault(day, {"in": 0, "read": 0, "write": 0, "out": 0})
            for k in agg:
                agg[k] += t.get(k, 0)
        for day, per_model in (e.get("ltoks") or {}).items():
            dm = out["ltoks"].setdefault(day, {})
            for mdl, t in per_model.items():
                agg = dm.setdefault(mdl, {"in": 0, "read": 0, "write": 0, "out": 0, "n": 0})
                for k, v in t.items():
                    agg[k] = agg.get(k, 0) + v
        for hour, (o_, s_) in (e.get("lspeed") or {}).items():
            sp = out["lspeed"].setdefault(hour, [0, 0.0])
            sp[0] += o_; sp[1] += s_

    # A live session marks the cache dirty on every render (its transcript grew);
    # throttle those rewrites — a skipped write only means re-parsing the same
    # few KB of tail next time. New/removed files always write through.
    if len(new_entries) != len(entries) or \
            (dirty and now - (cache.get("written_at") or 0) > 5):
        _write_json(cache_path, {"version": COST_CACHE_VERSION, "tz": tz_off,
                                 "written_at": now, "files": new_entries})
    return out

def project_label(slug, all_slugs):
    # Slugs are munged cwds ("-Users-nik-Sites-my-repo"); strip the prefix shared by
    # every project (typically the home dir) and keep the tail readable.
    slugs = list(all_slugs)
    if len(slugs) > 1:
        common = os.path.commonprefix(slugs)
        cut = common.rfind("-") + 1           # cut at a separator, not mid-word
        if cut > 0 and len(slug) > cut:
            slug = slug[cut:]
    return slug if len(slug) <= 24 else "…" + slug[-23:]

def eom_projection(month_total, now_local):
    # Straight-line month-end forecast; meaningless in the first days of a month.
    if now_local.day < 3 or month_total <= 0:
        return None
    m_start = now_local.replace(day=1, hour=0, minute=0, second=0, microsecond=0)
    m_next = (m_start + timedelta(days=32)).replace(day=1)
    frac = (now_local - m_start).total_seconds() / (m_next - m_start).total_seconds()
    return month_total / frac if frac > 0 else None

def cache_hit_rate(toks_day):
    # Share of input tokens served from the prompt cache. High is good: a low number
    # means you are paying full price for context that could have been cached.
    if not toks_day:
        return None
    total = toks_day.get("in", 0) + toks_day.get("read", 0) + toks_day.get("write", 0)
    return (toks_day.get("read", 0) / total * 100) if total else None

def burn_rate(hours):
    # $/h from hourly buckets: extrapolate the current hour once it has enough signal,
    # otherwise report the last complete one.
    now = datetime.now().astimezone()
    cur = hours.get(now.strftime("%Y-%m-%dT%H"))
    if cur and now.minute >= 10:
        return cur * 60.0 / now.minute
    return hours.get((now - timedelta(hours=1)).strftime("%Y-%m-%dT%H"))

SPARK = "▁▂▃▄▅▆▇█"

def sparkline(per_day):
    now = datetime.now().astimezone()
    vals = [per_day.get((now - timedelta(days=i)).strftime("%Y-%m-%d"), 0.0)
            for i in range(6, -1, -1)]
    top = max(vals)
    if top <= 0:
        return ""
    return "".join(SPARK[min(7, int(v / top * 7.999))] for v in vals)

# ---- local models -----------------------------------------------------------
def omlx_speed(base, model_id):
    # oMLX records every request in usage.sqlite3 (hourly rows, flushed every few
    # seconds): generation and prefill tokens/s for this model, current hour first,
    # else the previous one, else today. Read-only and ~2 ms; immutable=1 only when
    # there is no WAL (it would hide unflushed rows otherwise).
    import sqlite3
    from urllib.parse import quote
    db = os.path.join(base, "usage.sqlite3")
    if not os.path.exists(db):
        return None
    live = os.path.exists(db + "-wal")
    try:
        con = sqlite3.connect("file:%s?mode=ro%s" % (quote(db), "" if live else "&immutable=1"),
                              uri=True, timeout=0.1)
    except Exception:
        return None
    try:
        now = datetime.now()
        hour = int(now.replace(minute=0, second=0, microsecond=0).timestamp())
        day = int(now.replace(hour=0, minute=0, second=0, microsecond=0).timestamp())
        for since in (hour, hour - 3600, day):
            row = con.execute(
                "SELECT SUM(prompt_tokens), SUM(completion_tokens), SUM(cached_tokens),"
                " SUM(prefill_seconds), SUM(generation_seconds) FROM model_usage_hourly"
                " WHERE timestamp_hour >= ? AND model_id = ?", (since, model_id)).fetchone()
            p, c, ca, ps, gs = [x or 0 for x in row]
            if gs >= 3 and c:
                pre = (p - ca) / ps if ps > 0 and p > ca else None
                return {"gen": c / gs, "pre": pre}
    except Exception:
        return None
    finally:
        con.close()
    return None

def local_tps(prov, model_id, lspeed):
    # (generation tok/s, prefill tok/s or None, exact?) — oMLX's own numbers when it
    # is the server, else request->reply timing from the transcripts (prefill
    # included, so lower).
    if prov.get("server") == "oMLX" and model_id:
        sp = omlx_speed(_omlx_port()[1], model_id)
        if sp:
            return sp["gen"], sp.get("pre"), True
    now = datetime.now().astimezone()
    for h in (now, now - timedelta(hours=1)):
        o_, s_ = (lspeed or {}).get(h.strftime("%Y-%m-%dT%H")) or (0, 0.0)
        if s_ >= 20 and o_:
            return o_ / s_, None, False
    return None

def local_saved(ltoks_day, ref):
    # Today's local tokens priced at a Claude model — what this would have cost. Long
    # prompts are kept apart, so a tiered reference (Haiku 5.5) gets each request's
    # own rate card, not the day's average.
    if ref not in REF_MODELS or not ltoks_day:
        return 0.0
    rid = REF_MODELS[ref][0]
    total = 0.0
    for t in ltoks_day.values():
        big = [t.get("big_" + k, 0) for k in ("in", "read", "write", "out")]
        small = [t.get(k, 0) - b for k, b in zip(("in", "read", "write", "out"), big)]
        for (i, r, w, o), prompt in ((small, 0), (big, TIER_PROMPT + 1)):
            ir, orate, rr = model_rates(rid, None, prompt)
            total += i * ir + r * rr + w * ir * 1.25 + o * orate
    return total

def ltok_sum(ltoks_day, model=None):
    rows = [ltoks_day.get(model)] if model else list((ltoks_day or {}).values())
    return sum(t.get(k, 0) for t in rows if t for k in ("in", "read", "write", "out"))

def local_segs(prov, d, ltoks_day, lspeed, with_tps=True):
    # line 2 for local models: tokens today · tokens/s · saved vs a Claude model
    out = []
    total = ltok_sum(ltoks_day)
    if total:
        out.append(seg("local", f"local {tokens(total)} tok", C_GREEN))
    mid = ((d.get("model") or {}).get("id") or "").strip()
    if with_tps and prov.get("local_ui"):
        tps = local_tps(prov, mid, lspeed)
        if tps:
            gen, pre, exact = tps
            sfx = f" · prefill {tokens(int(pre))}/s" if pre and pre >= 1000 else ""
            out.append(seg("tps", ("" if exact else "~") + f"{gen:.0f} tok/s", C_DIM, sfx))
    if LOCAL_REF != "off" and total and prov.get("local_ui"):
        saved = local_saved(ltoks_day, LOCAL_REF)
        if saved >= 0.01:
            out.append(seg("saved", f"saved ≈{money(saved)}", C_MONEY,
                           " vs " + REF_MODELS[LOCAL_REF][1]))
    return out

# ---- line 2 pieces ----------------------------------------------------------
def credits_seg(remote):
    c = (remote or {}).get("credits")
    if not isinstance(c, dict):
        return None
    if not c.get("enabled"):
        return seg("credits", "credits off", C_DIM)
    used = c.get("used")
    if used is None:
        return None
    limit = c.get("limit")
    if limit is None:
        return seg("credits", f"credits {money(float(used))}", C_MONEY, " of unlimited")
    try:
        util = float(c.get("utilization") or 0)
    except (TypeError, ValueError):
        util = 0.0
    return seg("credits", f"credits {money(float(used))}", color_for(util),
               f"/{money(float(limit))} ({util:.0f}%)")

def dollars_seg(remote):
    dl = (remote or {}).get("dollars")
    if not isinstance(dl, dict) or dl.get("remaining") is None:
        return None
    sfx = " left this week"
    if RESET in ("always", "time"):
        sfx += reset_str(dl)
    return seg("credits", money(float(dl["remaining"])), C_MONEY, sfx)

# ---- report -----------------------------------------------------------------
def run_report():
    try:
        days = max(1, int(os.environ.get("REPORT_DAYS") or 30))
    except ValueError:
        days = 30
    fmt = (os.environ.get("REPORT_FORMAT") or "text").lower()
    data = spend_all()
    now_local = datetime.now().astimezone()
    if os.environ.get("REPORT_PROJECTS"):
        today_k = now_local.strftime("%Y-%m-%d")
        keys = {(now_local - timedelta(days=i)).strftime("%Y-%m-%d") for i in range(days)}
        rows = []
        for slug, per_day in data["projects"].items():
            in_range = sum(v for day, v in per_day.items() if day in keys)
            if in_range <= 0:
                continue
            rows.append({"project": project_label(slug, data["projects"].keys()),
                         "today": round(per_day.get(today_k, 0.0), 2),
                         "range": round(in_range, 2),
                         "all_time": round(sum(per_day.values()), 2)})
        rows.sort(key=lambda r: -r["range"])
        if fmt == "json":
            print(json.dumps({"days_window": days, "projects": rows}, indent=2)); return
        cols = ["project", "today", "range", "all_time"]
        heads = {"range": f"last_{days}d"}
        if fmt == "csv":
            print(",".join(heads.get(c, c) for c in cols))
            for r in rows:
                print(",".join(str(r[c]) for c in cols))
            return
        w = {c: max(len(heads.get(c, c)), *(len(str(r[c])) for r in rows)) if rows
             else len(heads.get(c, c)) for c in cols}
        print("  ".join(heads.get(c, c).ljust(w[c]) if c == "project"
                        else heads.get(c, c).rjust(w[c]) for c in cols))
        for r in rows:
            print("  ".join(str(r[c]).ljust(w[c]) if c == "project"
                            else str(r[c]).rjust(w[c]) for c in cols))
        return
    now = datetime.now().astimezone()
    keys = [(now - timedelta(days=i)).strftime("%Y-%m-%d") for i in range(days - 1, -1, -1)]
    fams = sorted({f for day in keys for f in data["days"].get(day, {})
                   if data["days"].get(day, {}).get(f)})
    rows = []
    ltoks = data.get("ltoks") or {}
    for day in keys:
        per_fam = data["days"].get(day, {})
        tok = data["toks"].get(day) or {}
        total = sum(per_fam.values())
        ltot = ltok_sum(ltoks.get(day, {}))
        if not total and not tok and not ltot:
            continue
        rows.append({"day": day, **{f: round(per_fam.get(f, 0.0), 2) for f in fams},
                     "total": round(total, 2),
                     "searches": data["searches"].get(day, 0),
                     "cache_pct": round(cache_hit_rate(tok) or 0.0, 1),
                     "tokens": sum(tok.values()) if tok else 0,
                     "local_tokens": ltot})
    # Local / third-party models: tokens only ($0), per model over the window.
    lmodels = {}
    for day in keys:
        for mid, t in (ltoks.get(day) or {}).items():
            lmodels[mid] = lmodels.get(mid, 0) + ltok_sum({mid: t})
    lsaved = (sum(local_saved(ltoks.get(day, {}), LOCAL_REF) for day in keys)
              if LOCAL_REF in REF_MODELS else 0.0)

    if fmt == "json":
        mtd = sum(sum(f.values()) for day, f in data["days"].items()
                  if day.startswith(now.strftime("%Y-%m")))
        last7 = [sum(data["days"].get((now - timedelta(days=i)).strftime("%Y-%m-%d"), {}).values())
                 for i in range(7)]
        proj_val = eom_projection(mtd, now_local)
        print(json.dumps({"generated_at": now.isoformat(),
                          "days": rows,
                          "month_to_date": round(mtd, 2),
                          "last7_avg_per_day": round(sum(last7) / 7, 2),
                          "projected_month_end": round(proj_val, 2) if proj_val else None,
                          "local": {"tokens": sum(lmodels.values()),
                                    "models": {m: n for m, n in sorted(
                                        lmodels.items(), key=lambda kv: -kv[1])},
                                    "saved_vs": LOCAL_REF if LOCAL_REF in REF_MODELS else None,
                                    "saved_usd": round(lsaved, 2)}},
                         indent=2))
        return
    # local_tokens goes last and only when there are any, so existing CSV
    # consumers keep their columns.
    cols = (["day"] + fams + ["total", "searches", "cache_pct", "tokens"]
            + (["local_tokens"] if lmodels else []))
    if fmt == "csv":
        print(",".join(cols))
        for r in rows:
            print(",".join(str(r.get(c, 0)) for c in cols))
        return

    width = {c: max(len(c), *(len(f"{r.get(c, 0)}") for r in rows)) if rows else len(c)
             for c in cols}
    print("  ".join(c.rjust(width[c]) if c != "day" else c.ljust(width[c]) for c in cols))
    for r in rows:
        print("  ".join((str(r.get(c, 0)).rjust(width[c]) if c != "day"
                         else r["day"].ljust(width["day"])) for c in cols))
    if rows:
        mtd = sum(sum(f.values()) for day, f in data["days"].items()
                  if day.startswith(now.strftime("%Y-%m")))
        last7 = [sum(data["days"].get((now - timedelta(days=i)).strftime("%Y-%m-%d"), {}).values())
                 for i in range(7)]
        print()
        tail = (f"month to date ≈{money(mtd)} · last 7 days ≈{money(sum(last7) / 7)}/day "
                f"· {len(rows)} active days in the last {days}")
        proj_val = eom_projection(mtd, now_local)
        if proj_val is not None:
            tail += f" · projected month end ≈{money(proj_val)}"
        print(tail)
        if lmodels:
            top = sorted(lmodels.items(), key=lambda kv: -kv[1])
            ltail = ("local models: %s tok, $0 — " % tokens(sum(lmodels.values()))
                     + ", ".join("%s %s" % (local_label(m)[0], tokens(n)) for m, n in top[:4])
                     + (" …" if len(top) > 4 else ""))
            if lsaved >= 0.01:
                ltail += " · ≈%s at %s rates" % (money(lsaved), REF_MODELS[LOCAL_REF][1])
            print(ltail)

# ---- doctor -----------------------------------------------------------------
def run_doctor():
    import shutil
    ok, bad, na = "✓", "✗", "–"
    def line(mark, label, detail=""):
        print(f" {mark} {label}" + (f" — {detail}" if detail else ""))

    print("tools")
    line(ok, "version", "v" + VERSION)
    line(ok, "python3", sys.version.split()[0])
    line(ok if shutil.which("git") else bad, "git",
         "needed only for the dirty-file count")
    notifier = ("osascript" if sys.platform == "darwin" and shutil.which("osascript")
                else ("notify-send" if shutil.which("notify-send") else None))
    line(ok if notifier else na, "notifier", notifier or "none found; NOTIFY would do nothing")

    print("\nconfig")
    conf_path = os.environ.get("CLAUDE_USAGE_CONF") or os.path.join(HOME, "statusline-usage.conf")
    line(ok if os.path.exists(conf_path) else na, conf_path,
         "" if os.path.exists(conf_path) else "not created yet; defaults in use")
    print(f"   effective: THEME={THEME_NAME} PALETTE={PALETTE} LINES={LINES} STYLE={STYLE} "
          f"THRESHOLD={TH:.0f} NOTICE={NOTICE:.0f} RESET={RESET} GIT={GIT} "
          f"REMOTE={int(REMOTE)} NOTIFY={NOTIFY} PROVIDER={PROVIDER} LOCAL_REF={LOCAL_REF}")
    ec = effective_conf()
    tint_req = str(ec.get("TINT", "off")).strip().lower()
    print(f"   looks    : FRAME={str(ec.get('FRAME')).lower()} FRAME_TITLE={FRAME_TITLE} "
          f"FRAME_COLOR={FRAME_COLOR} TINT={tint_req} ICONS={ICON_MODE} "
          f"BAR={str(ec.get('BAR')).lower()} BARW={BARW} BAR_HEAT={int(bool(BAR_HEAT))} "
          f"RULE={int(RULE)} MARGIN={MARGIN}")
    print(f"   segments : {','.join(SEGS)}")
    print(f"   line2    : {','.join(LINE2)}")
    if tint_req not in ("", "off", "0") and TINT is None:
        line(na, "TINT ignored", f"'{THEME_NAME}' is not a sep theme (plain/boxed/frame/dots/prompt/gutter)")
    heat_req = str(ec.get("BAR_HEAT", "0")).strip().lower() not in ("", "0", "false", "no", "off")
    if heat_req and not BAR_HEAT:
        line(na, "BAR_HEAT ignored", f"'{THEME_NAME}' is not a sep theme")
    if RULE and T.get("frame"):
        line(na, "RULE ignored", f"'{THEME_NAME}' draws its own frame border")
    raw = _load_conf_file()
    unknown = sorted(k for k in raw if k not in DEFAULTS)
    if unknown:
        line(na, "unknown conf keys", ", ".join(unknown) + " — ignored (typo?)")
    valid = {"THEME": set(THEMES), "PALETTE": set(PALETTES), "FRAME": set(FRAMES),
             "ICONS": {"unicode", "nerd", "none"}, "STYLE": {"adaptive", "full", "compact"},
             "FRAME_TITLE": {"off", "session", "dir"},
             "FRAME_COLOR": {"dim", "zone", "model", "model+zone", "brand", "red",
                             "amber", "green", "blue", "purple", "tan", "money"},
             "NOTIFY": {"off", "threshold", "all"}, "GIT": {"off", "branch", "dirty"},
             "RESET": {"auto", "always", "time", "off"},
             "PROVIDER": {"auto", "local", "anthropic"},
             "LOCAL_REF": set(REF_MODELS) | {"off"}}
    for k, vals in valid.items():
        v = (raw.get(k) or "").strip().lower()
        if v and v not in vals:
            line(na, f"{k}={raw[k]}", "not a valid value — the default is used")
    line(ok if WIDTH else na, "terminal width",
         f"COLUMNS={WIDTH}" if WIDTH else "not set here; Claude Code sets it when it runs the statusline")

    print("\nregistration")
    settings = os.path.join(HOME, "settings.json")
    try:
        sl = (_read_json(settings) or {}).get("statusLine") or {}
        cmd = sl.get("command") or ""
        installed = os.path.join(HOME, "statusline-usage.sh")
        line(ok if cmd else bad, "settings.json statusLine", cmd or "not registered")
        try:
            import shlex
            parts = shlex.split(cmd)
        except ValueError:
            parts = []
        if parts and os.path.basename(parts[0]) in ("bash", "sh", "zsh"):
            parts = parts[1:]
        target = os.path.expanduser(os.path.expandvars(parts[0])) if parts else ""
        if cmd and os.path.realpath(target) != os.path.realpath(installed):
            line(na, "points elsewhere", f"expected {installed}")
    except Exception as e:
        line(bad, "settings.json", str(e))

    print("\ndata")
    files = glob.glob(os.path.join(HOME, "projects", "**", "*.jsonl"), recursive=True)
    size = sum(os.path.getsize(f) for f in files if os.path.exists(f))
    line(ok if files else bad, "transcripts", f"{len(files)} files, {size / 1e6:.0f} MB")
    cc = _read_json(os.path.join(HOME, ".usage-cost-cache.json")) or {}
    if cc.get("version") == COST_CACHE_VERSION:
        line(ok, "cost cache", f"v{COST_CACHE_VERSION}, {len(cc.get('files', {}))} files tracked")
    else:
        line(na, "cost cache", f"version {cc.get('version', 'missing')} — next render re-reads everything once")
    try:
        # Model ids in the newest transcripts. Local / third-party ones count as tokens
        # at $0; a Claude id from an unknown family would silently get the Opus rate.
        ids = set()
        for p in sorted(files, key=os.path.getmtime)[-5:]:
            with open(p, "rb") as fh:
                fh.seek(max(0, os.path.getsize(p) - 400_000))
                ids |= set(re.findall(rb'"model"\s*:\s*"([^"]+)"', fh.read()))
        ids = {b.decode("utf-8", "replace") for b in ids} - {"<synthetic>"}
        local_ids = sorted(m for m in ids if not is_claude(m))
        odd = sorted(m for m in ids if is_claude(m) and model_family(m) == "other")
        if local_ids:
            line(ok, "local / third-party models",
                 ", ".join(local_label(m)[0] for m in local_ids[:6])
                 + (" …" if len(local_ids) > 6 else "") + " — tokens counted, $0")
        if odd:
            line(na, "unrecognized Claude models", ", ".join(odd) + " — priced at the Opus fallback")
    except Exception:
        pass

    print("\nprovider (this shell — Claude Code sessions may set their own)")
    prov = provider_info({})
    url = (os.environ.get("ANTHROPIC_BASE_URL") or "").strip()
    if url:
        # Scheme, host and port only: a URL can carry credentials or a path token.
        shown = ("%s:%d" % (prov["host"], prov["port"])) if prov["port"] else prov["host"]
        line(ok, "ANTHROPIC_BASE_URL", "%s → %s%s" % (shown or "?", prov["kind"],
                                                        (" (" + prov["server"] + ")") if prov["server"] else ""))
    else:
        line(ok, "ANTHROPIC_BASE_URL", "not set — Anthropic directly")
    if prov["kind"] == "remote" and prov["server"]:
        line(ok, "cloud provider", prov["server"])
    line(ok, "PROVIDER", PROVIDER + {"auto": " — local layout whenever the model isn't Claude",
                                     "local": " — local layout always",
                                     "anthropic": " — never the local layout"}.get(PROVIDER, ""))
    mct = os.environ.get("CLAUDE_CODE_MAX_CONTEXT_TOKENS")
    if mct:
        line(ok, "CLAUDE_CODE_MAX_CONTEXT_TOKENS", mct + " — ctx % uses this window")
    elif prov["kind"] == "local":
        line(na, "CLAUDE_CODE_MAX_CONTEXT_TOKENS", "not set — Claude Code assumes a 1M window "
             "for unknown models, so ctx % and auto-compact run late on smaller ones")
    op, obase = _omlx_port()
    if op:
        db = os.path.join(obase, "usage.sqlite3")
        line(ok, "oMLX", f"port {op}" + (", usage db found — exact tok/s" if os.path.exists(db)
                                          else ", no usage db — tok/s from transcript timing"))
    if os.environ.get("DOCTOR_NET") and prov["kind"] == "local":
        import urllib.request, urllib.error
        base = "http://%s:%d" % (prov["host"], prov["port"] or 80)
        for path in ("/health", "/api/version", "/v1/models"):
            try:
                with urllib.request.urlopen(base + path, timeout=1.5) as r:
                    line(ok, "local server", f"{base}{path} → HTTP {r.status}")
                    break
            except urllib.error.HTTPError as e:
                if e.code in (401, 403):
                    line(ok, "local server", f"{base}{path} → HTTP {e.code} (up, needs auth)")
                    break
            except Exception as e:
                line(bad, "local server", f"{base} — {type(e).__name__}")
                break

    print("\nremote (Fable + usage credits)")
    if not REMOTE:
        line(na, "disabled", "set REMOTE=1 to enable")
    else:
        tok_src = "credentials file" if os.path.exists(os.path.join(HOME, ".credentials.json")) else None
        if not tok_src and sys.platform == "darwin":
            try:
                import subprocess   # exit code only: the secret itself is never asked for
                if subprocess.run(["security", "find-generic-password", "-s",
                                   "Claude Code-credentials"], capture_output=True,
                                  timeout=3).returncode == 0:
                    tok_src = "keychain"
            except Exception:
                pass
        if not provider_info({})["plan"] or provider_info({})["quiet"]:
            line(na, "skipped here", "this shell talks to a local server, an API key or a cloud "
                 "provider (or nonessential traffic is off) — sessions like it never fetch")
        line(ok if tok_src else bad, "oauth token", f"found via {tok_src}" if tok_src else "not found")
        rc = _read_json(RCACHE) or {}
        if rc:
            age = time.time() - float(rc.get("reading_at") or 0)
            back = float(rc.get("retry_after") or 0) - time.time()
            line(ok if rc.get("reading_at") else na, "last reading",
                 f"{dur(age)} ago" if rc.get("reading_at") else "never succeeded")
            if back > 0:
                line(na, "backing off", f"retries in {dur(back)}")
            line(ok if rc.get("buckets") else na, "per-model buckets",
                 ", ".join(f"{b['label']} {b['pct']:.0f}%" for b in rc.get("buckets") or []) or "none")
            cr = rc.get("credits") or {}
            line(ok if cr.get("enabled") else na, "usage credits",
                 f"{money(float(cr.get('used') or 0))} used" if cr.get("enabled") else "off for this account")
        else:
            line(na, "cache", "empty; the next render starts a background fetch")
        if os.environ.get("DOCTOR_NET"):
            import urllib.request, urllib.error
            t = _oauth_token()
            if not t:
                line(bad, "endpoint", "no token to try with")
            else:
                try:
                    req = urllib.request.Request(USAGE_URL, headers={
                        "Authorization": "Bearer " + t, "Content-Type": "application/json",
                        "anthropic-beta": "oauth-2025-04-20"})
                    with urllib.request.urlopen(req, timeout=5) as r:
                        line(ok, "endpoint", f"HTTP {r.status}")
                except urllib.error.HTTPError as e:
                    line(bad, "endpoint", f"HTTP {e.code}")
                except Exception as e:
                    line(bad, "endpoint", type(e).__name__)

    print("\nupdate")
    if UPDATE == "off":
        line(na, "disabled", "UPDATE=off — no version checks")
    else:
        uc = _read_json(UCACHE) or {}
        latest = uc.get("latest")
        if latest:
            newer = _vtuple(latest) > _vtuple(VERSION)
            line(na if newer else ok, "latest",
                 "v%s — update: npx claude-usage-statusline@latest --update" % latest
                 if newer else "v%s (up to date)" % latest)
        else:
            line(na, "latest", "not checked yet — the next render checks in the background"
                 if not uc else "last check failed; retries daily")

    print("\ngit")
    cwd = os.environ.get("DOCTOR_CWD") or os.getcwd()
    gd = git_dir(cwd)
    if gd:
        line(ok, "repository", f"{git_branch(gd) or '?'} ({gd})")
        gc = ((_read_json(GIT_CACHE) or {}).get("repos") or {}).get(gd) or {}
        line(ok if gc else na, "dirty count",
             f"{gc.get('dirty')} changed" if gc.get("dirty") is not None else "not cached yet")
    else:
        line(na, "repository", f"none found above {cwd}")

    print("\nglyphs — if any of these are boxes, pick a different theme")
    print("   plain/full bars  ▉▉▉░░░░░")
    print("   boxed bars       ▰▰▰▱▱▱▱▱   frame │ ╭╮╰╯ ┌┐ ╔╗ ┏┓ ╌   dots ·   joins ╱ │")
    print("   frame titles     ┤├ ╡╞ ┫┣   prompt ╭─ ├─ ╰─ ╶─   gutter ▌")
    print("   bar styles       " + "  ".join(f"{k} {v[0]}{v[0]}{v[1]}{v[1]}" for k, v in BARS.items() if v) + "  dot ●")
    print("   powerline   · slant  · capsule  · icons    (need a Nerd Font)")
    print("   icons            ⚡ ⑂ 📁 🔍 ⚠ ⏱   sparkline ▁▂▃▄▅▆▇█")
    if sys.stdout.isatty():
        # Swatches only on a live terminal; piped doctor output stays ANSI-free.
        print("\npalettes")
        for name, p in PALETTES.items():
            dots = " ".join("\033[38;5;%dm●\033[0m" % p[k]
                            for k in ("red", "amber", "green", "brand", "money",
                                      "purple", "blue", "tan", "dim"))
            print("   %-11s %s" % (name, dots))

if MODE == "report":
    run_report(); sys.exit(0)
if MODE == "doctor":
    run_doctor(); sys.exit(0)
if MODE == "themes":
    print(" ".join(THEMES)); sys.exit(0)      # single source of truth for the gallery

# ---- notifications (opt-in) -------------------------------------------------
# Fires on the *transition*, not on the state: once a key stops being true it re-arms.
# Delivery is detached, so a notification can never hold up a render.
NSTATE, NLOCK, NCOOLDOWN = (os.path.join(HOME, ".usage-notify-state.json"),
                            os.path.join(HOME, ".usage-notify.lock"), 600)

def _deliver(title, message):
    import subprocess, shutil
    try:
        if sys.platform == "darwin" and shutil.which("osascript"):
            subprocess.run(["osascript", "-e", "display notification %s with title %s"
                            % (json.dumps(message), json.dumps(title))],
                           capture_output=True, timeout=10)
        elif shutil.which("notify-send"):
            subprocess.run(["notify-send", title, message], capture_output=True, timeout=10)
    except Exception:
        pass

def maybe_notify(meters, remote, d, now):
    if MODE != "render" or NOTIFY not in ("threshold", "all"):
        return
    events = []
    for m in meters:
        if m["pct"] >= 100:
            events.append((f"{m['key']}:limit", f"{m['label']} limit reached"))
        elif m["pct"] >= TH:
            events.append((f"{m['key']}:{int(TH)}", f"{m['label']} at {m['pct']:.0f}%"))
    credits = (remote or {}).get("credits") or {}
    try:
        if credits.get("limit") and float(credits.get("utilization") or 0) >= TH:
            events.append(("credits", f"usage credits at {float(credits['utilization']):.0f}%"))
    except (TypeError, ValueError):
        pass
    left = compact_left(d)
    if left is not None and left <= COMPACT_BAND:
        events.append(("compact", "context auto-compact is close"))
    if NOTIFY == "all":
        for m in meters:
            eta = eta_to_limit(m, now)
            if eta is not None:
                events.append((f"{m['key']}:eta", f"{m['label']} runs out in ~{dur(eta)}"))

    try:
        fired = ((_read_json(NSTATE) or {}).get("fired")) or {}
        active = {k for k, _ in events}
        due = [(k, msg) for k, msg in events if now - float(fired.get(k) or 0) > NCOOLDOWN]
        kept = {k: v for k, v in fired.items() if k in active}   # inactive keys re-arm
        if due:
            text = "; ".join(msg for _, msg in due)
            # Stamp the cooldown only when the worker actually spawned — a lost
            # lock race must not mute the key for NCOOLDOWN with nothing shown.
            # ttl outlives _deliver's 10s osascript timeout.
            if _spawn_detached(NLOCK, lambda: _deliver("Claude usage", text), ttl=15):
                for k, _ in due:
                    kept[k] = now
        if kept != fired:
            _write_json(NSTATE, {"version": 1, "fired": kept})
    except Exception:
        pass

# ---- assemble ---------------------------------------------------------------
def frame_title(d):
    # Text embedded in the frame's top border; sources mirror the title/dir segments.
    if FRAME_TITLE == "session":
        return (d.get("session_name") or "").strip()
    if FRAME_TITLE == "dir":
        ws = d.get("workspace") or {}
        return ((ws.get("repo") or {}).get("name")
                or os.path.basename((ws.get("project_dir") or ws.get("current_dir") or "").rstrip("/")))
    return ""

def render_status(d):
    now = time.time()
    prov = provider_info(d)
    local_ui = prov["local_ui"]
    remote = remote_state(prov)

    _now = datetime.now().astimezone()
    TODAY, MONTH = _now.strftime("%Y-%m-%d"), _now.strftime("%Y-%m")
    spend = {"days": {}, "hours": {}, "searches": {}, "toks": {}, "projects": {},
             "ltoks": {}, "lspeed": {}}
    need_spend = any(k in LINE2 for k in ("today", "models", "month", "burn", "local",
                                          "spark", "search", "cache", "proj", "eom")) \
        or ("budget" in SEGS and (BUDGET_MONTH > 0 or BUDGET_DAY > 0)) \
        or (local_ui and "session" in LINE2)
    if need_spend:
        try:
            spend = spend_all()
        except Exception:
            pass
    per_day = {day: sum(f.values()) for day, f in spend["days"].items()}
    today_by_family = spend["days"].get(TODAY, {})
    today_total = sum(today_by_family.values())
    month_total = sum(v for day, v in per_day.items() if day.startswith(MONTH))
    hours_all = spend["hours"]
    searches_today = spend["searches"].get(TODAY, 0)
    ltoks_today = spend.get("ltoks", {}).get(TODAY, {})

    meters = build_meters(d, remote, month_total, today_total)
    if FRAME_COLOR in ("zone", "model", "model+zone"):
        global C_CHROME
        if FRAME_COLOR == "model":
            C_CHROME = model_color(d)
        elif FRAME_COLOR == "zone":
            C_CHROME = zone_color(meters)
        else:
            # model+zone: the model's identity color while every meter is still
            # in the green band; the zone color takes over once one heats up.
            worst = max((m["pct"] for m in meters), default=0.0)
            C_CHROME = model_color(d) if worst < NOTICE else zone_color(meters)
    slots = meter_slots(meters)
    ws = d.get("workspace") or {}

    line1, hint_done = [], False
    for key in SEGS:
        if key == "title":
            name = (d.get("session_name") or "").strip()
            if name:
                line1.append(seg("title", name if len(name) <= 28 else name[:27] + "…", C_DIM))
        elif key == "model":
            line1.append(model_seg(d))
            if d.get("fast_mode"):
                line1.append(seg("model", (IC["fast"] + "fast") if IC["fast"] else "fast", C_AMBER))
            badge = provider_seg(prov)
            if badge:
                line1.append(badge)
        elif key == "effort":
            lvl = (d.get("effort") or {}).get("level")
            if lvl:
                line1.append(seg("effort", lvl, C_DIM))
        elif key == "dir":
            name = os.path.basename((ws.get("project_dir") or ws.get("current_dir") or "").rstrip("/"))
            repo = (ws.get("repo") or {}).get("name")
            label = repo or name
            if label:
                line1.append(seg("dir", (IC["dir"] + " " if IC["dir"] else "") + label, C_DIM))
        elif key == "git":
            g = git_seg(d)
            if g:
                line1.append(g)
        elif key == "pr":
            pr = d.get("pr") or {}
            if pr.get("number"):
                mark = {"approved": "✓", "changes_requested": "✗",
                        "pending": "●", "draft": "◌"}.get(pr.get("review_state"), "")
                col = {"approved": C_GREEN, "changes_requested": C_RED}.get(pr.get("review_state"), C_DIM)
                line1.append(seg("pr", f"{IC['pr']}{pr['number']} {mark}".strip(), col))
        elif key == "ctx":
            cw = d.get("context_window") or {}
            p = cw.get("used_percentage")
            if p is not None:
                size = cw.get("context_window_size") or 0
                tail = f" of {tokens(size)}" if size else ""
                left = compact_left(d)
                col = color_for(p)
                if left is not None and left <= COMPACT_BAND:
                    tail += " · compact now" if left <= 0 else f" · compact in ~{tokens(left)}"
                    col = C_RED if left <= 0 else C_AMBER
                line1.append(seg("ctx", f"ctx {p:.0f}%", col, tail))
        elif key == "time":
            ms = (d.get("cost") or {}).get("total_duration_ms")
            if ms:
                line1.append(seg("time", (IC["time"] + " " if IC["time"] else "") +
                                 dur(int(ms) // 1000), C_DIM))
        elif key == "vim":
            mode = (d.get("vim") or {}).get("mode")
            if mode:
                line1.append(seg("vim", "vim " + mode,
                                 C_DIM if mode == "INSERT" else C_AMBER))
        elif key == "agent":
            name = (d.get("agent") or {}).get("name")
            if name:
                line1.append(seg("agent", name, C_PURPLE))
        elif key == "cmd":
            s_ = cmd_seg()
            if s_:
                line1.append(s_)
        else:
            # A meter slot: 5h, 7d, quota, or a bucket named outright. Meters render
            # exactly where the config puts them.
            line1.extend(slots.pop(key, []))
            # rate_limits only ever arrive for a Claude.ai login, after its first
            # reply: once there was a reply without them, this isn't such a session.
            cw_ = d.get("context_window") or {}
            replied = ((d.get("cost") or {}).get("total_cost_usd") or 0) > 0 \
                or (cw_.get("total_input_tokens") or 0) > 0
            if not hint_done and not meters and not (d.get("rate_limits") or {}) \
                    and prov["plan"] and not replied and key in ("5h", "7d"):
                line1.append(seg("hint", "5h/7d after first reply", C_DIM))
                hint_done = True

    line2 = []
    for key in LINE2:
        if key == "session":
            if local_ui:
                # Claude Code prices an unknown model at Anthropic list rates — a
                # number with no meaning here. Old configs without "local" get the
                # local group in its place.
                if "local" not in LINE2:
                    line2.extend(local_segs(prov, d, ltoks_today, spend.get("lspeed")))
                continue
            sess = (d.get("cost") or {}).get("total_cost_usd")
            if isinstance(sess, (int, float)) and sess > 0:
                line2.append(seg("session", f"session {money(sess)}", C_MONEY))
        elif key == "local":
            # In a local session: tokens today · tok/s · saved. In a Claude session
            # only the token count, and only on a day local models were used.
            line2.extend(local_segs(prov, d, ltoks_today, spend.get("lspeed"),
                                    with_tps=local_ui) if (local_ui or ltoks_today) else [])
        elif key == "today" and today_total > 0:
            suffix = ""
            if "models" in LINE2 and not local_ui:
                top = [(k, v) for k, v in sorted(today_by_family.items(), key=lambda kv: -kv[1])[:2]
                       if v > 0 and k != "other"]
                if len(top) > 1:
                    suffix = " (" + " · ".join(f"{k} {money(v)}" for k, v in top) + ")"
            line2.append(seg("today", ("claude " if local_ui else "") +
                             f"today ≈{money(today_total)}", C_MONEY, suffix))
        elif key == "month" and month_total > 0 and not (local_ui and today_total <= 0):
            line2.append(seg("month", f"month ≈{money(month_total)}", C_MONEY))
        elif key == "eom" and not (local_ui and today_total <= 0):
            proj_val = eom_projection(month_total, _now)
            if proj_val is not None:
                over = BUDGET_MONTH > 0 and proj_val > BUDGET_MONTH
                line2.append(seg("eom", f"eom ≈{money(proj_val)}",
                                 C_RED if over else C_DIM))
        elif key == "proj" and spend["projects"]:
            by_today = sorted(((p, d.get(TODAY, 0.0)) for p, d in spend["projects"].items()),
                              key=lambda kv: -kv[1])
            if by_today and by_today[0][1] > 0:
                name = project_label(by_today[0][0], spend["projects"].keys())
                line2.append(seg("proj", f"top {name}", C_DIM,
                                 " " + money(by_today[0][1])))
        elif key == "spark":
            s = sparkline(per_day)
            if s:
                line2.append(seg("spark", s, C_DIM))
        elif key == "burn":
            b = burn_rate(hours_all)
            if b:
                line2.append(seg("burn", f"≈{money(b)}/h", C_DIM))
        elif key == "search" and searches_today:
            line2.append(seg("search", (IC["search"] + " " if IC["search"] else "search ") +
                             str(searches_today), C_DIM))
        elif key == "cache":
            if local_ui:
                # the local server's prefix cache: how much prefill it skipped
                mid_ = ((d.get("model") or {}).get("id") or "").strip()
                hit = cache_hit_rate(ltoks_today.get(mid_) or
                                     {k: sum(t.get(k, 0) for t in ltoks_today.values())
                                      for k in ("in", "read", "write")})
            else:
                hit = cache_hit_rate(spend["toks"].get(TODAY))
            if hit is not None:
                # Inverted scale: a high cache-hit rate is the good outcome.
                col = C_GREEN if hit >= 90 else (C_AMBER if hit >= 70 else C_RED)
                line2.append(seg("cache", f"cache {hit:.0f}%", col))
        elif key == "credits":
            for s in (dollars_seg(remote), credits_seg(remote)):
                if s:
                    line2.append(s)
        elif key == "warn":
            _eov = eom_projection(month_total, _now) if not (local_ui and today_total <= 0) else None
            eom_over = _eov if (BUDGET_MONTH > 0 and _eov and _eov > BUDGET_MONTH) else None
            for w in build_warnings(meters, remote, now, d, eom_over):
                line2.append(seg("warn", (IC["warn"] + " " if IC["warn"] else "") + w, C_RED))

    if local_ui:
        # In a local session the local numbers are the point; Claude spend is the
        # first thing to give up when the terminal is narrow.
        for sg in line2:
            sg["prio"] = LOCAL_PRIO.get(sg["key"], sg["prio"])

    up = update_available()
    if up:
        line2.append(seg("update", "update v%s — npx claude-usage-statusline" % up, C_DIM))

    if LINES == 1:
        out = [render_line(fit(line1 + line2))]
    else:
        out = [render_line(fit(line1)), render_line(fit(line2))]
    out = [clip(l) for l in out if l.strip()]
    if TINT is not None and out:
        # Background band under the content rows only: re-arm after every embedded
        # reset (paint, heat cells, clip's tail); the chrome added below stays clear.
        band = "\033[48;5;%dm" % TINT
        out = [band + l.replace("\033[0m", "\033[0m" + band) + "\033[0m" for l in out]
    if T.get("connector") and out:
        # p10k-style connector; a lone row gets a stub instead of a dangling corner.
        pre = ["╶─ "] if len(out) == 1 else \
              ["╭─ "] + ["├─ "] * (len(out) - 2) + ["╰─ "]
        out = [paint(p, C_CHROME) + l for p, l in zip(pre, out)]
    elif T.get("gutter") and out:
        # One accent bar, colored by the worst zone across every meter.
        gc = zone_color(meters)
        out = [paint("▌ ", gc) + l for l in out]
    if T.get("frame") and out:
        # A real box: corners and borders from the FRAME charset. Claude Code trims
        # each line, but the borders aren't whitespace, so they survive.
        tl, hz, tr, bl, br, _, tcl, tcr = FRAME_CH
        w = WIDTH or (max(vlen(l) for l in out) if out else 80)
        top = tl + hz * max(0, w - 2) + tr
        title = frame_title(d)
        if title and w >= 12:
            room = w - 8                          # tl hz tcl sp <title> sp tcr fill≥1 tr
            if vlen(title) > room:
                while title and vlen(title) > room - 1:
                    title = title[:-1]
                title += "…"
            top = (tl + hz + tcl + " " + title + " " + tcr
                   + hz * max(0, w - 7 - vlen(title)) + tr)
        out = [paint(top, C_CHROME)] + out + [paint(bl + hz * max(0, w - 2) + br, C_CHROME)]
    elif RULE and out:
        # A quiet horizontal rule as the last line: the visual boundary between this
        # usage block and Claude Code's own footer below it.
        ch = "-" if THEME_NAME == "mono" else "─"
        out.append(paint(ch * (WIDTH or 80), C_DIM))
    text = "\n".join(out)
    return text, meters, remote, now

# ---- TUI configurator ---------------------------------------------------------
# A live, full-screen editor in the spirit of ccstatusline, with zero dependencies:
# raw-mode /dev/tty + the alternate screen buffer. Every keystroke re-applies the
# config and re-renders the preview with the real renderer, in-process.
CONF_TEMPLATE = """\
# Claude Code usage statusline — configuration.
# Every key can be overridden per-session with the matching CLAUDE_USAGE_<KEY> env var.
# Re-run the configurator any time:  bash ~/.claude/statusline-usage.sh --configure

# plain · boxed · frame · dots · prompt · gutter · mono (ASCII, no color)
# badge · soft (block styles, any font)
# powerline · slant · capsule · rainbow (best with a Nerd Font; degrade cleanly without)
THEME={THEME}

# frame theme only — border charset: round ╭─╮ · sharp ┌─┐ · double ╔═╗ · heavy ┏━┓
# · dashed ╭╌╮. FRAME_TITLE embeds a name in the top border: off · session · dir
FRAME={FRAME}
FRAME_TITLE={FRAME_TITLE}

# frame borders + prompt connectors: dim · zone (the worst meter's green/amber/red,
# a one-glance health ring) · model (the current model's color) · model+zone (model
# color until a meter heats up) · or a hue: brand red amber green blue purple tan money
FRAME_COLOR={FRAME_COLOR}

# Color palette: default · ocean · sunset · forest · nord · dracula · gruvbox · catppuccin
PALETTE={PALETTE}

# Background band behind the lines, sep themes only (plain/boxed/frame/dots/prompt/gutter):
# off · ink · coal · graphite · slate · navy · ocean · plum · forest · any 0-255 index
TINT={TINT}

# unicode = ⚡ ⑂ ⏱ symbols that render in any font (powerline/slant/capsule fall back
# to hard edges and ╱) · nerd = native Nerd Font glyphs (needs the font) · none = text
ICONS={ICONS}

# 1 = draw a dim ─ rule as the last line, separating usage from Claude Code's footer
# (the frame theme draws its own bottom border and ignores this)
RULE={RULE}

# Columns shaved off the width Claude Code reports — its UI draws the statusline in
# a slightly narrower area, so full-width themes (frame/boxed) get clipped with …
# by Claude Code itself. Raise this until the right edge survives (2-4 is typical).
MARGIN={MARGIN}

# Meter bar style: theme (each theme's own) · boxes ▉░ · slant ▰▱ · shade █▒
# · line ━╌ · dots ●○ · mini ▪▫ · bars ▮▯ · ascii #- · dot (a single ●)
# BARW = width in cells (4-16). BAR_HEAT=1 colors cells by zone (sep themes only).
BAR={BAR}
BARW={BARW}
BAR_HEAT={BAR_HEAT}

# Your own $ targets (0 = off). With the "budget" segment enabled this draws a meter
# with $ left, threshold warnings and a runs-out-before-reset projection.
BUDGET_MONTH={BUDGET_MONTH}
BUDGET_DAY={BUDGET_DAY}

# A command whose first line of stdout becomes the "cmd" segment. Runs in the
# background (never blocks a render), cached for CMD_TTL seconds.
CMD={CMD}
CMD_TTL={CMD_TTL}

# 1 = fold the money line into the status line, 2 = keep them separate
LINES={LINES}

# adaptive = show a meter only once it matters (see NOTICE/THRESHOLD)
# full     = always draw every meter with its bar
# compact  = always draw every meter, numbers only, no bars
STYLE={STYLE}

# At or above THRESHOLD a meter turns red, gets a bar and a warning marker.
# Between NOTICE and THRESHOLD it is amber, below NOTICE green — one zone rule
# shared by meter text, heat bars, the gutter bar and FRAME_COLOR=zone.
THRESHOLD={THRESHOLD}
# adaptive only: below NOTICE a meter is hidden. The highest one is always shown.
NOTICE={NOTICE}

# Reset display on the 5h/7d/quota/budget meters: auto = countdown (·39m) on full
# bars only · always = also on compact/numeric meters · time = the local clock of
# the reset (·14:00, ·Mon 09:00) instead of a countdown · off = never shown
RESET={RESET}

# Line 1 segments, in order: title, model, effort, git, dir, pr, vim, agent, cmd,
# 5h, 7d, quota, budget, ctx, time
# (quota = every per-model window the account has; or name one: fable, opus, sonnet)
SEGMENTS={SEGMENTS}

# Line 2 parts, in order:
#   session = this session   local = local-model tokens today · tok/s · saved
#   today/models = today, split per model   month = month to date
#   eom = month-end forecast   proj = priciest project today   burn = $/h
#   spark = last 7 days   cache = prompt-cache hit rate   search = web searches
#   credits = usage credits (REMOTE)   warn = up to two warnings
LINE2={LINE2}

# off = no git segment · branch = branch name only (free) · dirty = also count changes
GIT={GIT}

# Local / third-party models — a Qwen on oMLX, anything behind Ollama, LM Studio,
# llama.cpp, vLLM or a gateway — are recognized by the model id and ANTHROPIC_BASE_URL.
# Only Claude is ever priced: their tokens cost $0 here and show up as "local" tokens.
# In such a session the Pro/Max hint, session $ and quota fetch are dropped and the
# model gets a short name plus a badge (⌂ oMLX, ⌂ local :8080, via openrouter.ai).
# PROVIDER: auto · local (always use the local layout) · anthropic (never)
PROVIDER={PROVIDER}
# What today's local tokens would have cost on Claude ("saved ≈$4.80 vs Sonnet"):
# sonnet · opus · haiku · fable · off
LOCAL_REF={LOCAL_REF}

# 1 = also fetch per-model quotas (Fable, Opus, ...) and the usage-credit balance
# from api.anthropic.com. Besides the UPDATE check below, the only part of the
# script that touches the network.
REMOTE={REMOTE}
# 1 = write each successful /usage response to ~/.claude/.usage-remote-debug.json
REMOTE_DEBUG={REMOTE_DEBUG}

# Desktop notification when something crosses THRESHOLD, fired once per crossing:
# off | threshold | all (all also warns when a limit is projected to run out)
NOTIFY={NOTIFY}

# New-version check against GitHub, at most once a day, detached (never blocks):
# notify = dim "update vX.Y" hint on line 2 · auto = also self-update the installed
# copy in ~/.claude (opt-in!) · off = never touch the network for this
UPDATE={UPDATE}
"""

PRESET_DIR = os.path.join(HOME, "statusline-presets")

def write_conf_file(conf, path=None):
    path = path or CONF_PATH_PY
    os.makedirs(os.path.dirname(path) or ".", exist_ok=True)
    with open(path, "w") as fh:
        fh.write(CONF_TEMPLATE.format(**{k: conf.get(k, DEFAULTS[k]) for k in DEFAULTS}))

def list_presets():
    try:
        return sorted(f[:-5] for f in os.listdir(PRESET_DIR) if f.endswith(".conf"))
    except OSError:
        return []

SAMPLES = ("plan", "api", "local")
SAMPLE_NAMES = {"plan": "Pro/Max session", "api": "API-key session", "local": "local-model session"}

def _latest_local_model():
    # The local model used most on the most recent day with any — so the local
    # preview shows the user's own Qwen/Llama, not a stand-in.
    try:
        lt = spend_all().get("ltoks") or {}
        for day in sorted(lt, reverse=True):
            if lt[day]:
                return max(lt[day], key=lambda m: ltok_sum(lt[day], m))
    except Exception:
        pass
    return ""

def _sample_payload(kind="plan"):
    now = time.time()
    cwd = os.environ.get("TUI_CWD") or os.getcwd()
    d = {
        "session_name": "usage statusline",
        "model": {"id": "claude-opus-5-5", "display_name": "Opus 5.5"},
        "effort": {"level": "high"},
        "cwd": cwd,
        "workspace": {"current_dir": cwd, "project_dir": cwd},
        "pr": {"number": 42, "review_state": "approved"},
        "context_window": {"used_percentage": 12, "context_window_size": 1000000},
        "cost": {"total_cost_usd": 2.10, "total_duration_ms": 4260000},
        "rate_limits": {"five_hour": {"used_percentage": 34, "resets_at": now + 2340},
                        "seven_day": {"used_percentage": 83, "resets_at": now + 200000}},
    }
    if kind == "api":
        d.pop("rate_limits")
        d["model"] = {"id": "claude-sonnet-5-5", "display_name": "Sonnet 5.5"}
        d["_base_url"] = "https://api.anthropic.com"
        d["_api_key"] = True
    elif kind == "local":
        d.pop("rate_limits"); d.pop("effort"); d.pop("pr")
        mid = _latest_local_model() or "Qwen4-35B-A3B-oQ6e-mtp"
        d["model"] = {"id": mid, "display_name": mid}
        d["context_window"] = {"used_percentage": 23, "context_window_size": 262144,
                               "total_input_tokens": 60000}
        d["cost"] = {"total_cost_usd": 1.21, "total_duration_ms": 720000}
        port = _omlx_port()[0]
        d["_base_url"] = "http://127.0.0.1:%d" % (port or 11434)
    return d

def detect_profile():
    """(profile, [reasons]) — a best guess for the first-run question."""
    why = []
    url_kind = provider_info({"model": {"id": "claude-x"}})["kind"]
    if url_kind == "local":
        why.append("ANTHROPIC_BASE_URL points at a local server")
    local_days = claude_days = 0
    try:
        sp = spend_all()
        today = datetime.now().astimezone()
        last7 = {(today - timedelta(days=i)).strftime("%Y-%m-%d") for i in range(7)}
        local_days = sum(1 for d_ in last7 if ltok_sum(sp["ltoks"].get(d_, {})))
        claude_days = sum(1 for d_ in last7 if sum(sp["days"].get(d_, {}).values()) > 0)
        if local_days:
            m = _latest_local_model()
            why.append("local models in your transcripts (%s)" % (local_label(m)[0] if m else "?"))
        if claude_days:
            why.append("Claude on %d of the last 7 days" % claude_days)
    except Exception:
        pass
    login = os.path.exists(os.path.join(HOME, ".credentials.json"))
    if not login and sys.platform == "darwin":
        try:
            import subprocess
            login = subprocess.run(["security", "find-generic-password", "-s",
                                    "Claude Code-credentials"], capture_output=True,
                                   timeout=3).returncode == 0
        except Exception:
            pass
    if login:
        why.append("Claude.ai login found")
    # A gateway URL, a key or token, or a cloud provider: billed per token either way.
    api = url_kind == "remote" or bool(os.environ.get("ANTHROPIC_API_KEY")
                                       or os.environ.get("ANTHROPIC_AUTH_TOKEN"))
    if api:
        why.append("API key / gateway / cloud provider in the environment")
    if url_kind == "local" or (local_days and not claude_days):
        return "local", why
    if api and not login:
        return "api", why
    return "plan", why

# First-run profiles: what a fresh config shows for each way of using Claude Code.
# Only segment lists and REMOTE — the look (theme, palette…) stays as it is.
PROFILES = {
    "plan": ("Pro / Max subscription",
             "5h · 7d · per-model meters, spend at API prices",
             {"SEGMENTS": "model,effort,5h,7d,quota,budget,ctx,time",
              "LINE2": "session,local,today,models,month,eom,credits,warn"}),
    "api": ("API key · Bedrock · Vertex · gateway",
            "real $: session, today, month, burn rate — no plan meters",
            {"SEGMENTS": "model,effort,budget,ctx,time,git",
             "LINE2": "session,local,today,models,month,eom,burn,cache,warn",
             "REMOTE": "0"}),
    "local": ("Local models",
              "Qwen, Llama… on oMLX · Ollama · LM Studio · llama.cpp: tokens, tok/s, $0",
              {"SEGMENTS": "model,ctx,time,git,dir",
               "LINE2": "local,today,cache,warn", "REMOTE": "0"}),
}

CATALOG1 = ["title", "model", "effort", "git", "dir", "pr", "vim", "agent", "cmd",
            "5h", "7d", "quota", "budget", "ctx", "time"]
CATALOG2 = ["session", "local", "today", "models", "month", "eom", "proj", "burn", "spark",
            "cache", "search", "credits", "warn"]
TUI_ENUMS = {
    "THEME": list(THEMES.keys()), "PALETTE": list(PALETTES.keys()),
    "ICONS": ["unicode", "nerd", "none"],
    "BAR": ["theme", "boxes", "slant", "shade", "line", "dots", "mini", "bars", "ascii", "dot"],
    "BAR_HEAT": ["0", "1"],
    "FRAME": ["round", "sharp", "double", "heavy", "dashed"],
    "FRAME_TITLE": ["off", "session", "dir"],
    "FRAME_COLOR": ["dim", "zone", "model", "model+zone", "brand", "red",
                    "amber", "green", "blue", "purple", "tan", "money"],
    "TINT": ["off", "ink", "coal", "graphite", "slate", "navy", "ocean", "plum", "forest"],
    "LINES": ["2", "1"], "STYLE": ["adaptive", "full", "compact"],
    "RESET": ["auto", "always", "time", "off"],
    "RULE": ["0", "1"],
    "GIT": ["branch", "dirty", "off"], "REMOTE": ["0", "1"],
    "NOTIFY": ["off", "threshold", "all"],
    "UPDATE": ["notify", "auto", "off"],
    "PROVIDER": ["auto", "local", "anthropic"],
    "LOCAL_REF": ["sonnet", "opus", "haiku", "fable", "off"],
}
TUI_HELP = {
    "THEME": "soft/rainbow/badge work in ANY font · without a Nerd Font powerline/rainbow=hard edges, slant=╱ cuts, capsule=wide pills",
    "PALETTE": "recolors every theme; green→amber→red always keeps its meaning",
    "ICONS": "unicode = ⚡ ⑂ ⏱ everywhere · nerd = Nerd Font glyphs (needs the font!) · none = text only",
    "BAR": "meter bar style: theme keeps each theme's own · ▉░ ▰▱ █▒ ━╌ ●○ ▪▫ ▮▯ #-",
    "BARW": "meter bar length in cells (4-16)",
    "BAR_HEAT": "color bar cells by zone (green/amber/red) — sep themes only (plain/boxed/dots/frame/prompt/gutter)",
    "FRAME": "frame theme only: border charset — round ╭─ · sharp ┌─ · double ╔═ · heavy ┏━ · dashed ╭╌",
    "FRAME_TITLE": "frame theme only: session name (/rename) or repo/dir name in the top border",
    "FRAME_COLOR": "frame/prompt chrome: dim · zone = worst meter's color · model = current model's color · model+zone = model until a meter heats up · or a hue",
    "TINT": "dark background band behind the lines — sep themes only; any 0-255 index works in the conf file",
    "eom": "straight-line month-end forecast; red + warning when it beats your monthly budget",
    "proj": "the most expensive project today (from transcript folders)",
    "BUDGET_MONTH": "monthly $ target: adds a budget meter with $ left, warnings and a runs-out projection (0 = off)",
    "BUDGET_DAY": "daily $ target, same meter per day (0 = off)",
    "budget": "your own $ target as a meter (set Budget $/mo or $/day)",
    "cmd": "output of your own command (set CMD= in the conf file; cached, never blocks)",
    "LINES": "2 = usage on top, money below · 1 = everything on one line",
    "STYLE": "adaptive shows a meter only once it matters; full always draws bars",
    "THRESHOLD": "at this % a meter turns red, gets a bar and a warning",
    "NOTICE": "meters turn amber here; with adaptive density, meters below it stay hidden",
    "RESET": "reset display on meters: auto = countdown on full bars · always = also on compact meters · time = local clock instead of countdown · off = hidden",
    "RULE": "adds a ─ rule as the last line — separates usage from Claude Code's own footer",
    "MARGIN": "columns shaved off the reported width — raise (2-4) if Claude Code clips the line with …",
    "GIT": "branch is read from .git/HEAD (free); dirty also counts changes in the background",
    "REMOTE": "fetches Fable/Opus quotas + usage credits from api.anthropic.com (cached, opt-in)",
    "NOTIFY": "desktop notification when something crosses the threshold",
    "UPDATE": "daily new-version check: notify = dim hint on line 2 · auto = self-update the installed copy · off = no network",
    "PROVIDER": "auto = local layout whenever the model isn't Claude (Qwen on oMLX/Ollama/LM Studio…) · local = always · anthropic = never",
    "LOCAL_REF": "what today's local tokens would have cost on this Claude model — the 'saved ≈$' figure (off hides it)",
    "local": "local-model tokens today · tok/s · saved vs Claude (in a Claude session: just the tokens)",
    "title": "session name set with /rename", "model": "current model + fast-mode badge",
    "effort": "reasoning effort level", "git": "branch (+ changed files with GIT=dirty)",
    "dir": "project / repo name", "pr": "open PR for this branch",
    "vim": "vim editor mode (only in vim mode)", "agent": "agent name (claude --agent)",
    "5h": "5-hour subscription window", "7d": "7-day subscription window",
    "quota": "every per-model weekly window the account has (needs Remote)",
    "ctx": "context window use + auto-compact countdown", "time": "session wall-clock",
    "session": "this session's cost as Claude Code reports it",
    "today": "all local sessions today, reconstructed at API prices",
    "models": "today split per model family", "month": "month to date",
    "burn": "current $/hour", "spark": "last 7 days as a sparkline",
    "cache": "prompt-cache hit rate (high is good)", "search": "web searches today",
    "credits": "usage credits burned this month (needs Remote)",
    "warn": "up to two warnings: limits, credits, auto-compact, projections",
}
TUI_NUMS = {"THRESHOLD": (5, 50, 100), "NOTICE": (5, 0, 95), "BARW": (1, 4, 16),
            "MARGIN": (1, 0, 20),
            "BUDGET_MONTH": (50, 0, 1000000), "BUDGET_DAY": (10, 0, 100000)}

def run_tui():
    import termios, select

    try:
        tin = open("/dev/tty", "rb", buffering=0)
        tout = open("/dev/tty", "w")
    except OSError:
        # Never clobber an existing config just because there is no terminal (a
        # --configure from Claude Code's ! prompt or Bash tool lands here).
        if os.path.exists(CONF_PATH_PY):
            print("No terminal available — kept " + CONF_PATH_PY +
                  " (run --configure in a real terminal to edit it)")
        else:
            write_conf_file(dict(DEFAULTS))
            print("No terminal available — wrote defaults to " + CONF_PATH_PY)
        return

    conf = dict(DEFAULTS)
    for k, v in _load_conf_file().items():
        if k in conf and v:
            conf[k] = v

    def mklist(key, catalog):
        cur = [x.strip() for x in conf[key].split(",") if x.strip()]
        items = [[k, True] for k in cur]
        items += [[k, False] for k in catalog if k not in cur]
        return items
    items1, items2 = mklist("SEGMENTS", CATALOG1), mklist("LINE2", CATALOG2)
    # First run (no config yet, or --setup): ask how Claude Code is used before the
    # full editor. The detected answer is preselected and picks the preview sample.
    had_conf = os.path.exists(CONF_PATH_PY)
    first_run = not had_conf or bool(os.environ.get("TUI_SETUP"))
    # The first scan of a large transcript history takes a few seconds; say so
    # instead of sitting on a blank line.
    tout.write("\r reading your Claude Code transcripts…\033[K")
    tout.flush()
    guess, guess_why = detect_profile()
    tout.write("\r\033[K")
    tout.flush()
    sample = guess

    opt_keys = ["THEME", "FRAME", "FRAME_TITLE", "FRAME_COLOR", "TINT", "RULE",
                "PALETTE", "ICONS", "BAR", "BARW", "BAR_HEAT", "LINES", "STYLE",
                "NOTICE", "THRESHOLD", "RESET", "MARGIN", "BUDGET_MONTH",
                "BUDGET_DAY", "GIT", "PROVIDER", "LOCAL_REF", "REMOTE", "NOTIFY", "UPDATE"]
    # Rows drawn as a tree under the row whose value decides their visibility.
    CHILD_OF = {"FRAME": "THEME", "FRAME_TITLE": "THEME", "FRAME_COLOR": "THEME",
                "TINT": "THEME", "RULE": "THEME",
                "BARW": "BAR", "BAR_HEAT": "BAR", "NOTICE": "STYLE",
                "LOCAL_REF": "PROVIDER"}

    def visible(k):
        # Only rows the current config can actually feel; mirrors apply_config's gates.
        th = conf.get("THEME", "plain").lower()
        t = THEMES[th if th in THEMES else "plain"]
        sep_color = t.get("mode", "sep") == "sep" and t["color"]
        if k in ("FRAME", "FRAME_TITLE"):
            return bool(t.get("frame"))
        if k == "FRAME_COLOR":
            return bool(t.get("frame") or t.get("connector"))
        if k in ("TINT", "BAR_HEAT"):
            return sep_color
        if k == "RULE":
            # The frame theme draws its own bottom border; the rule never fires there.
            return not t.get("frame")
        if k == "BARW":
            return conf.get("BAR", "theme").lower() != "dot"
        if k == "LOCAL_REF":
            return conf.get("PROVIDER", "auto").lower() != "anthropic"
        return True

    def build_rows():
        r = [("opt", k) for k in opt_keys if visible(k)]
        r.append(("head", "Line 1   space toggle · K/J move up/down"))
        r += [("seg", (items1, i)) for i in range(len(items1))]
        r.append(("head", "Line 2"))
        r += [("seg", (items2, i)) for i in range(len(items2))]
        return r

    def row_id(row):
        # Stable identity across rebuilds — the cursor survives rows appearing/vanishing.
        kind, ref = row
        if kind == "seg":
            lst, i = ref
            return ("seg", 0 if lst is items1 else 1, i)
        return (kind, ref)

    def resolve(rows, cid, prev):
        ids = [row_id(r) for r in rows]
        if cid in ids:
            return ids.index(cid)
        cand = [i for i, r in enumerate(rows) if r[0] != "head"]
        return min(cand, key=lambda i: abs(i - prev))

    def move(rows, idx, step):
        i = idx
        for _ in range(len(rows)):
            i = (i + step) % len(rows)
            if rows[i][0] != "head":
                return i
        return idx

    LABELS = {"THEME": "Theme", "FRAME": "Frame", "FRAME_TITLE": "Frame title",
              "FRAME_COLOR": "Frame color", "TINT": "Tint",
              "PALETTE": "Palette", "ICONS": "Icons",
              "BAR": "Bar", "BARW": "Bar width", "BAR_HEAT": "Heat bar",
              "LINES": "Lines", "STYLE": "Density", "THRESHOLD": "Threshold",
              "NOTICE": "Notice", "RESET": "Reset time",
              "RULE": "Rule line", "MARGIN": "Margin", "GIT": "Git",
              "BUDGET_MONTH": "Budget $/mo", "BUDGET_DAY": "Budget $/day",
              "REMOTE": "Remote fetch", "NOTIFY": "Notify", "UPDATE": "Updates",
              "PROVIDER": "Local models", "LOCAL_REF": "Saved vs"}
    ENUM_NAMES = {"REMOTE": {"0": "off", "1": "on"}, "RULE": {"0": "off", "1": "on"},
                  "BAR_HEAT": {"0": "off", "1": "on"}}

    def state_conf():
        c = dict(conf)
        c["SEGMENTS"] = ",".join(k for k, on in items1 if on)
        c["LINE2"] = ",".join(k for k, on in items2 if on)
        return c

    pv_cache = {}

    def preview_lines(width, sc=None, kind=None):
        # Memoized: cursor-only keystrokes must not re-scan every transcript.
        sc = sc or state_conf()
        kind = kind or sample
        ck = (width, kind, tuple(sorted(sc.items())))
        hit = pv_cache.get(ck)
        if hit is not None:
            return hit
        globals()["WIDTH"] = max(20, width)
        try:
            apply_config(sc)
            text, _, _, _ = render_status(_sample_payload(kind))
            out = text.split("\n") or [""]
        except Exception as e:
            out = ["(preview failed: %s)" % type(e).__name__]
        if len(pv_cache) >= 32:
            pv_cache.clear()
        pv_cache[ck] = out
        return out

    rows = build_rows()
    cursor, top, msg = 0, 0, ""
    cur_id, prev_idx = row_id(rows[0]), 0
    preset_idx = -1
    saved_state, ever_saved, pending = state_conf(), False, ""
    avail_last, last_size = 10, None

    def draw():
        nonlocal top, last_size
        try:
            cols, lines_n = os.get_terminal_size(tout.fileno())
        except OSError:
            cols, lines_n = 80, 24
        last_size = (cols, lines_n)
        buf = ["\033[H\033[2J"]
        if lines_n < 10 or cols < 40:
            buf.append("Terminal too small for the configurator — enlarge the window,\r\n"
                       "or press q to quit.\r\n")
            tout.write("".join(buf)); tout.flush()
            return None
        pv = preview_lines(cols - 2)
        head_h, foot_h = 2, 5 + len(pv)
        avail = max(3, lines_n - head_h - foot_h)

        if cursor < top: top = cursor
        if cursor >= top + avail: top = cursor - avail + 1

        dirty = state_conf() != saved_state
        title = " Claude statusline — configurator"
        mod = " · modified" if dirty else ""
        hint = "   s save · q quit"
        hint = hint[:max(0, cols - 1 - len(title) - len(mod))]
        buf.append("\033[1m" + title + "\033[0m"
                   + ("\033[38;5;179m" + mod + "\033[0m" if mod else "")
                   + "\033[38;5;245m" + hint + "\033[0m\r\n")

        def rule(cnt, arrow):
            # Scroll hint lives inside the rule so the layout height never changes.
            txt = (" %s %d more " % (arrow, cnt)) if cnt > 0 else ""
            body = "──" + ("\033[38;5;245m%s\033[38;5;238m" % txt if txt else "")
            return ("\033[38;5;238m" + body
                    + "─" * max(0, cols - 3 - len(txt)) + "\033[0m\r\n")

        buf.append(rule(top, "↑"))
        pal = PALETTES.get(conf.get("PALETTE", "default").lower(), PALETTES["default"])
        brand, green = pal["brand"], pal["green"]
        CHIP = "\033[48;5;%dm\033[38;5;232m %%s \033[0m" % brand
        # The highlight background wraps ONLY the label and is closed before anything
        # else is drawn — re-arming it after resets is what smeared the option row.
        # branch is the tree connector ("├ "/"└ ") for child rows; the label narrows
        # by its width so the value column stays aligned across the whole list.
        def label_cell(text, cur, branch=""):
            w = 13 - len(branch)
            pre = ("\033[38;5;245m%s\033[0m" % branch) if branch else ""
            if cur:
                return ("\033[38;5;%dm▸\033[0m" % brand + pre
                        + "\033[48;5;237m\033[1m %-*s \033[0m" % (w, text))
            return "  " + pre + "%-*s " % (w, text)
        for idx in range(top, min(len(rows), top + avail)):
            kind, ref = rows[idx]
            cur = (idx == cursor)
            if kind == "head":
                buf.append("\033[38;5;245m " + ref + "\033[0m\r\n")
            elif kind == "opt":
                val = conf[ref]
                if ref in TUI_ENUMS:
                    opts = TUI_ENUMS[ref]
                    names = [ENUM_NAMES.get(ref, {}).get(o, o) for o in opts]
                    sel = opts.index(val) if val in opts else None
                    plain_len = 18 + sum(len(n) + 3 for n in names)
                    if sel is None:
                        # hand-edited value outside the enum (raw TINT index, custom
                        # entry): still its own chip, never a silently blank row
                        body = ("\033[38;5;245m‹\033[0m " + CHIP % val
                                + " \033[38;5;245m›\033[0m")
                    elif plain_len > cols:           # narrow terminal: chip with ‹ ›
                        body = ("\033[38;5;245m‹\033[0m " + CHIP % names[sel]
                                + " \033[38;5;245m›\033[0m")
                    else:
                        # selected value = colored chip, the rest dim, no background
                        body = " ".join(CHIP % n if j == sel
                                        else "\033[38;5;245m %s \033[0m" % n
                                        for j, n in enumerate(names))
                else:
                    body = CHIP % val
                    if ref in TUI_NUMS:
                        body += " \033[38;5;245m%d–%d\033[0m" % TUI_NUMS[ref][1:]
                branch = ""
                par = CHILD_OF.get(ref)
                if par:
                    sibs = [k for k in opt_keys if CHILD_OF.get(k) == par and visible(k)]
                    branch = "└ " if ref == sibs[-1] else "├ "
                buf.append(" %s %s\r\n" % (label_cell(LABELS[ref], cur, branch), body))
            else:
                lst, i = ref
                k, on = lst[i]
                off_note = ""
                if k in ("quota", "credits") and \
                        conf.get("REMOTE", "0").lower() in ("", "0", "false", "no", "off"):
                    off_note = "\033[38;5;245m (needs Remote — off)\033[0m"
                if cur:
                    # one self-contained span: fg changes inside use 38;5;N / 39,
                    # a single reset closes the whole cell
                    box = ("\033[38;5;%dm[x]\033[39m" % green) if on else "[ ]"
                    buf.append("   \033[38;5;%dm▸\033[0m\033[48;5;237m\033[1m %s %s \033[0m%s\r\n"
                               % (brand, box, k, off_note))
                elif off_note:
                    box = "[x]" if on else "[ ]"
                    buf.append("     \033[38;5;245m%s %s\033[0m%s\r\n" % (box, k, off_note))
                else:
                    box = ("\033[38;5;%dm[x]\033[0m" % green) if on else "\033[38;5;245m[ ]\033[0m"
                    buf.append("     %s %s\r\n" % (box, k))
        buf.append(rule(len(rows) - (top + avail), "↓"))
        kind_c, ref_c = rows[cursor]
        help_key = ref_c if kind_c == "opt" else (ref_c[0][ref_c[1]][0] if kind_c == "seg" else "")
        # Always emit the help line, even empty — a stable layout doesn't jump.
        buf.append("\033[38;5;245m " + TUI_HELP.get(help_key, "")[:cols - 2] + "\033[0m\r\n")
        # Every key, most important first, cut to the width — save and quit
        # can never fall off the edge (the title line repeats them too).
        keys = (" s save · q quit · ↑↓ move · ←→ change · space toggle · K/J reorder"
                " · v sample · tab section · p/P presets · r reset")
        buf.append("\033[38;5;245m" + keys[:cols - 1] + "\033[0m\r\n")
        buf.append("\033[38;5;245m preview — %s sample, your real spend (v switches)"
                   % SAMPLE_NAMES.get(sample, sample)
                   + ("   " + msg if msg else "") + "\033[0m\r\n")
        for line in pv:
            buf.append(" " + line + "\r\n")
        tout.write("".join(buf)); tout.flush()
        return avail

    KEYMAP = {b"A": "up", b"B": "down", b"C": "right", b"D": "left",
              b"H": "home", b"F": "end", b"5~": "pgup", b"6~": "pgdn",
              b"1~": "home", b"7~": "home", b"4~": "end", b"8~": "end"}

    def read_key():
        # Consume WHOLE escape sequences; unknown ones are ignored ("") — an
        # unmapped PgUp must never decode as "esc" and quit the editor.
        b = tin.read(1)
        if not b:
            return ""
        if b != b"\x1b":
            return b.decode("latin1", "replace")
        if not select.select([tin], [], [], 0.05)[0]:
            return "esc"                              # bare ESC
        nxt = tin.read(1)
        if nxt == b"O":                               # SS3 (application cursor keys)
            fin = tin.read(1) if select.select([tin], [], [], 0.05)[0] else b""
            return KEYMAP.get(fin, "")
        if nxt != b"[":
            return ""                                 # Alt-chord etc.
        seq = b""
        while select.select([tin], [], [], 0.05)[0]:
            c = tin.read(1)
            seq += c
            if 0x40 <= c[0] <= 0x7E:                  # CSI final byte
                break
        return KEYMAP.get(seq, "")

    def wait_key():
        # Block on input, but wake up every 0.4s to notice a window resize.
        nonlocal last_size
        while True:
            if select.select([tin], [], [], 0.4)[0]:
                k = read_key()
                if k != "":
                    return k
                continue
            try:
                size = tuple(os.get_terminal_size(tout.fileno()))
            except OSError:
                size = None
            if size != last_size:
                return None                           # redraw tick

    def cycle(key, step):
        if key in TUI_ENUMS:
            opts = TUI_ENUMS[key]
            if conf[key] in opts:
                conf[key] = opts[(opts.index(conf[key]) + step) % len(opts)]
            else:
                conf[key] = opts[0]          # hand-edited value: step back onto the enum
        elif key in TUI_NUMS:
            inc, lo, hi = TUI_NUMS[key]
            try:
                v = int(float(conf[key]))
            except ValueError:
                v = int(DEFAULTS[key])
            conf[key] = str(max(lo, min(hi, v + step * inc)))

    def choose_profile():
        # The one question of the first run. Each answer previews immediately with
        # that profile's segments and a matching sample session.
        nonlocal sample, last_size
        order = ["plan", "api", "local"]
        idx = order.index(guess) if guess in order else 0
        brand = PALETTES["default"]["brand"]
        while True:
            try:
                cols, lines_n = os.get_terminal_size(tout.fileno())
            except OSError:
                cols, lines_n = 80, 24
            last_size = (cols, lines_n)
            if lines_n < 12 or cols < 40:
                tout.write("\033[H\033[2JTerminal too small for setup — enlarge the window,\r\n"
                           "or press q to quit.\r\n")
                tout.flush()
                key = wait_key()
                if key in ("q", "\x03", "esc"):
                    return "quit", None
                continue
            prof = order[idx]
            sc = state_conf()
            sc.update(PROFILES[prof][2])
            pv = preview_lines(cols - 2, sc, prof)
            dim, rst = "\033[38;5;245m", "\033[0m"
            buf = ["\033[H\033[2J",
                   "\033[1m Claude statusline — setup" + rst
                   + dim + "   one question, then the full editor" + rst + "\r\n",
                   "\033[38;5;238m" + "─" * max(0, cols - 1) + rst + "\r\n",
                   " How do you use Claude Code?\r\n"]
            if guess_why:
                buf.append(dim + (" detected: " + " · ".join(guess_why))[:cols - 1] + rst + "\r\n")
            buf.append("\r\n")
            for i, k in enumerate(order):
                name, desc, _ = PROFILES[k]
                desc += "  (detected)" if k == guess and guess_why else ""
                room = cols - 44
                tail = (" " + desc[:room]) if room >= 12 else ""
                if i == idx:
                    buf.append(" \033[38;5;%dm▸%s\033[48;5;237m\033[1m %d %-36s%s%s%s%s\r\n"
                               % (brand, rst, i + 1, name, rst, dim, tail, rst))
                else:
                    buf.append("   %d %-36s%s%s%s\r\n" % (i + 1, name, dim, tail, rst))
            buf.append("\r\n" + dim + " Mixed? Pick the one you use most — a session on a local model"
                       " switches to the local layout by itself."[:cols - 1] + rst + "\r\n")
            if had_conf:
                buf.append(dim + " A profile only picks the segments on both lines — your theme,"
                           " palette and other settings stay."[:cols - 1] + rst + "\r\n")
            buf.append("\033[38;5;238m" + "─" * max(0, cols - 1) + rst + "\r\n")
            buf.append(dim + " preview — %s sample, your real spend" % SAMPLE_NAMES[prof] + rst + "\r\n")
            for line in pv:
                buf.append(" " + line + "\r\n")
            buf.append("\r\n" + dim + (" ↑↓ choose · enter → open the editor with it · s → save it"
                                       " and finish · q quit")[:cols - 1] + rst + "\r\n")
            tout.write("".join(buf)); tout.flush()
            key = wait_key()
            if key is None:
                continue                              # resized: redraw
            if key in ("up", "k"):
                idx = (idx - 1) % len(order)
            elif key in ("down", "j", "\t"):
                idx = (idx + 1) % len(order)
            elif key in ("1", "2", "3"):
                idx = int(key) - 1
            elif key in ("\r", "\n", " ", "right"):
                sample = prof
                return "edit", prof
            elif key == "s":
                sample = prof
                return "save", prof
            elif key in ("q", "\x03", "esc"):
                return "quit", None

    fd = tin.fileno()
    old = termios.tcgetattr(fd)
    raw = termios.tcgetattr(fd)
    # lflags: no echo, no line buffering, no signals — Ctrl-C arrives as \x03 and
    # takes the normal quit path (with its unsaved-changes prompt), never a traceback.
    raw[3] &= ~(termios.ECHO | termios.ICANON | termios.ISIG)
    raw[6][termios.VMIN], raw[6][termios.VTIME] = 1, 0
    tout.write("\033[?1049h\033[?25l")
    tout.flush()
    try:
        termios.tcsetattr(fd, termios.TCSADRAIN, raw)
        go = True
        if first_run:
            action, prof = choose_profile()
            if action == "quit":
                go = False
            else:
                conf.update(PROFILES[prof][2])
                items1[:], items2[:] = mklist("SEGMENTS", CATALOG1), mklist("LINE2", CATALOG2)
                if action == "save":
                    write_conf_file(state_conf())
                    saved_state, ever_saved, go = state_conf(), True, False
                else:
                    msg = "profile: %s — tweak anything, s saves" % PROFILES[prof][0]
        while go:
            rows = build_rows()
            cursor = resolve(rows, cur_id, prev_idx)
            cur_id, prev_idx = row_id(rows[cursor]), cursor
            avail_last = draw() or avail_last
            key = wait_key()
            if key is None:
                continue                     # window resized — just redraw
            msg = ""
            was_pending, pending = pending, ""
            kind, ref = rows[cursor]
            dirty = state_conf() != saved_state
            if key in ("q", "\x03", "esc"):
                if dirty and was_pending != "quit":
                    pending, msg = "quit", "unsaved changes — press again to discard"
                else:
                    break
            elif key == "s":
                write_conf_file(state_conf())
                saved_state, ever_saved = state_conf(), True
                msg = "saved ✓ — " + CONF_PATH_PY
            elif key == "r":
                if dirty and was_pending != "reset":
                    pending, msg = "reset", "reset discards unsaved changes — press r again"
                else:
                    conf = dict(DEFAULTS)
                    items1[:], items2[:] = mklist("SEGMENTS", CATALOG1), mklist("LINE2", CATALOG2)
                    msg = "reset to defaults"
            elif key == "p":
                names = list_presets()
                if not names:
                    msg = "no presets yet — press P to save one"
                elif dirty and was_pending not in ("preset",):
                    pending, msg = "preset", "loading a preset discards unsaved changes — press p again"
                else:
                    preset_idx = (preset_idx + 1) % len(names)
                    loaded = _load_conf_file(os.path.join(PRESET_DIR, names[preset_idx] + ".conf"))
                    conf = dict(DEFAULTS)
                    conf.update({k: v for k, v in loaded.items() if k in conf and v})
                    items1[:], items2[:] = mklist("SEGMENTS", CATALOG1), mklist("LINE2", CATALOG2)
                    pending, msg = "preset", "preset: " + names[preset_idx]
            elif key == "P":
                # one-line name prompt in the footer; Enter saves, Esc cancels
                name = ""
                while True:
                    tout.write("\033[999;1H\033[2K save preset as: %s\033[K" % name)
                    tout.flush()
                    ch = read_key()
                    if ch in ("\r", "\n"):
                        break
                    if ch in ("esc", "\x03"):
                        name = ""
                        break
                    if ch in ("\x7f", "\x08"):
                        name = name[:-1]
                    elif len(ch) == 1 and (ch.isalnum() or ch in "-_"):
                        name += ch.lower()
                if name:
                    write_conf_file(state_conf(), os.path.join(PRESET_DIR, name + ".conf"))
                    msg = "saved preset: " + name
            elif key == "v":
                sample = SAMPLES[(SAMPLES.index(sample) + 1) % len(SAMPLES)] \
                    if sample in SAMPLES else SAMPLES[0]
                msg = "sample: " + SAMPLE_NAMES[sample]
            elif key == "\t":
                # jump to the next section: options → line 1 → line 2 → options
                starts = [0] + [i + 1 for i, r in enumerate(rows) if r[0] == "head"]
                cur_id = row_id(rows[next((s for s in starts if s > cursor), starts[0])])
            elif key in ("up", "k"):
                cur_id = row_id(rows[move(rows, cursor, -1)])
            elif key in ("down", "j"):
                cur_id = row_id(rows[move(rows, cursor, 1)])
            elif key == "pgup":
                i = max(0, cursor - avail_last)
                cur_id = row_id(rows[i if rows[i][0] != "head" else move(rows, i, 1)])
            elif key == "pgdn":
                i = min(len(rows) - 1, cursor + avail_last)
                cur_id = row_id(rows[i if rows[i][0] != "head" else move(rows, i, -1)])
            elif key == "home":
                cur_id = row_id(rows[0 if rows[0][0] != "head" else move(rows, 0, 1)])
            elif key == "end":
                i = len(rows) - 1
                cur_id = row_id(rows[i if rows[i][0] != "head" else move(rows, i, -1)])
            elif key in ("left", "right") and kind == "opt":
                cycle(ref, 1 if key == "right" else -1)
            elif key in ("+", "=") and kind == "opt":
                cycle(ref, 1)
            elif key == "-" and kind == "opt":
                cycle(ref, -1)
            elif key == " " and kind == "seg":
                lst, i = ref
                lst[i][1] = not lst[i][1]
            elif key in ("K", "J") and kind == "seg":
                lst, i = ref
                j = i - 1 if key == "K" else i + 1
                if 0 <= j < len(lst):
                    lst[i], lst[j] = lst[j], lst[i]
                    cur_id = ("seg", 0 if lst is items1 else 1, j)
    finally:
        termios.tcsetattr(fd, termios.TCSADRAIN, old)
        tout.write("\033[?1049l\033[?25h")
        tout.flush()
    print(("✓ wrote " + CONF_PATH_PY + "\n  The statusline picks it up on its next refresh.")
          if ever_saved else "Nothing written.")

# ---- entry ----------------------------------------------------------------------
if MODE == "tui":
    run_tui()
else:
    if MODE == "preview":
        _k = os.environ.get("PREVIEW_KIND", "plan")
        d = _sample_payload(_k if _k in SAMPLES else "plan")
    text, meters, remote, now = render_status(d)
    if MODE == "render":
        maybe_notify(meters, remote, d, now)
    print(text)
PYEOF
)

render_preview() { # render_preview KEY=VAL ...   (PREVIEW_KIND=plan|api|local)
  # Piped stdout hides the terminal size from Python, so measure it here; the -2
  # leaves room for the gallery's two-space indent.
  local _cols="${COLUMNS:-$(stty size < /dev/tty 2>/dev/null | awk '{print $2}')}"
  env USAGE_MODE=preview TUI_CWD="$PWD" COLUMNS=$(( ${_cols:-102} - 2 )) "$@" \
    python3 -c "$PY" < /dev/null
}

case "${1:-}" in
  --configure|--setup)
    # Live TUI editor (raw /dev/tty, zero deps). --setup starts with the
    # "how do you use Claude Code?" question even when a config exists. Without
    # a terminal it writes defaults, but never over an existing config.
    setup=""; [ "$1" = "--setup" ] && setup=1
    USAGE_MODE=tui TUI_CWD="$PWD" TUI_SETUP="$setup" python3 -c "$PY" < /dev/null
    exit $? ;;
  --preview)
    # --preview [theme] [palette] [plan|api|local] — the sample kind may come
    # anywhere after the flag, so "--preview local" works on its own.
    kind=plan; th=""; pal=""
    shift
    for a in "$@"; do
      case "$a" in
        plan|api|local) kind="$a" ;;
        *) if [ -z "$th" ]; then th="$a"; elif [ -z "$pal" ]; then pal="$a"; fi ;;
      esac
    done
    if [ -n "$th" ]; then
      render_preview PREVIEW_KIND="$kind" CLAUDE_USAGE_THEME="$th" ${pal:+CLAUDE_USAGE_PALETTE="$pal"}
    else
      for t in $(USAGE_MODE=themes python3 -c "$PY" < /dev/null); do
        printf '%s:\n' "$t"
        render_preview PREVIEW_KIND="$kind" CLAUDE_USAGE_THEME="$t" | sed 's/^/  /'; echo
      done
    fi
    exit 0 ;;
  --save-preset|--preset|--presets)
    PRESET_DIR="$HOME/.claude/statusline-presets"
    case "$1" in
      --presets)
        ls "$PRESET_DIR" 2>/dev/null | sed -n 's/\.conf$//p' | sed 's/^/  /'
        [ -d "$PRESET_DIR" ] && [ -n "$(ls "$PRESET_DIR" 2>/dev/null)" ] \
          || echo "no presets yet — save one with: $0 --save-preset <name>"
        exit 0 ;;
      --save-preset)
        name="${2:-}"
        case "$name" in
          ''|*[!a-z0-9_-]*) echo "usage: $0 --save-preset <name>  (a-z 0-9 _ -)"; exit 1 ;;
        esac
        [ -f "$CONF_PATH" ] || { echo "no config yet — run: $0 --configure"; exit 1; }
        mkdir -p "$PRESET_DIR"
        cp "$CONF_PATH" "$PRESET_DIR/$name.conf"
        echo "✓ saved preset '$name' from $CONF_PATH"
        exit 0 ;;
      --preset)
        name="${2:-}"
        case "$name" in
          ''|*[!a-z0-9_-]*) echo "usage: $0 --preset <name>"; exit 1 ;;
        esac
        [ -f "$PRESET_DIR/$name.conf" ] || {
          if [ -n "$(ls "$PRESET_DIR" 2>/dev/null)" ]; then
            echo "no such preset '$name' — available:"
            ls "$PRESET_DIR" | sed -n 's/\.conf$//p' | sed 's/^/  /'
          else
            echo "no presets saved yet — save one with: $0 --save-preset <name>"
          fi
          exit 1
        }
        cp "$PRESET_DIR/$name.conf" "$CONF_PATH"
        echo "✓ activated preset '$name' → $CONF_PATH (new Claude Code session to see it)"
        exit 0 ;;
    esac ;;
  --doctor)
    net=""; [ "${2:-}" = "--net" ] && net=1
    USAGE_MODE=doctor DOCTOR_NET="$net" DOCTOR_CWD="$PWD" python3 -c "$PY" < /dev/null
    exit 0 ;;
  --report)
    days=30; fmt=text
    shift
    while [ $# -gt 0 ]; do
      case "$1" in
        --days) days="${2:-30}"; shift; [ $# -gt 0 ] && shift || true ;;
        --json) fmt=json; shift ;;
        --csv)  fmt=csv;  shift ;;
        --projects) proj=1; shift ;;
        *) shift ;;
      esac
    done
    USAGE_MODE=report REPORT_DAYS="$days" REPORT_FORMAT="$fmt" REPORT_PROJECTS="${proj:-}" \
      python3 -c "$PY" < /dev/null
    exit 0 ;;
  --help|-h)
    echo "claude-usage-statusline v$STATUSLINE_VERSION"
    echo "usage: statusline-usage.sh [command]"
    echo "  (no arguments)         read the Claude Code statusline JSON on stdin and render"
    echo "  --configure            full-screen live editor (arrows, space, J/K, s to save)"
    echo "  --setup                the editor, starting with the profile question"
    echo "                         (subscription · API key · local models)"
    echo "  --preview [theme] [palette] [plan|api|local]"
    echo "                         draw a sample; themes: plain boxed frame dots prompt gutter"
    echo "                         mono powerline slant capsule badge soft rainbow"
    echo "                         palettes: default ocean sunset forest nord dracula gruvbox catppuccin"
    echo "  --doctor [--net]       check config, caches, token, git and glyphs"
    echo "  --report [--days N] [--json|--csv] [--projects]"
    echo "                         per-day spend by model, tokens, searches, cache hit rate;"
    echo "                         --projects splits the same window per project"
    echo "  --save-preset <name> / --preset <name> / --presets"
    echo "                         snapshot, activate or list named configurations"
    echo "  --help                 this text"
    exit 0 ;;
  --*|-*)
    echo "unknown option: $1 (try --help)" >&2
    exit 2 ;;
esac

input=$(cat)
printf '%s' "$input" | python3 -c "$PY"
