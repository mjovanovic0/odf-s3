#!/usr/bin/env python3
"""Checks the text people see against the copy rules in CLAUDE.md: ASD-STE100 and Flesch-Kincaid.

usage: check-copy.py [--list]

Covers string literals in the app and the core, the screens in docs/screens/*.html, and the public documents in DOCUMENTS. --list prints every text with its scores.
It tests the rules of ASD-STE100 that a script can test. The STE dictionary is not included, only WORDS below.
"""
import html, pathlib, re, sys

root = pathlib.Path(__file__).resolve().parent.parent
MAX_WORDS = 20          # STE: 20 words in an instruction, 25 in a description. The lower one is used for all.
MAX_SENTENCES = 6       # STE: six sentences in a paragraph.
MAX_GRADE, MIN_EASE = 8.0, 60.0   # for all texts together
MAX_GRADE_ONE = 10.0    # for one text of at least ten words, without technical names
# Read by anybody who finds the project. Each one must pass the total on its own.
DOCUMENTS = ["README.md", "CONTRIBUTING.md", "SECURITY.md", "CHANGELOG.md", "docs/design.md"]

# STE allows technical names. They are one easy word in the score of a single text, and count as they are in the total.
NAMES = {w for w in """administrator bucket buckets certificate certificates cluster clusters connection connections context contexts
encryption endpoint fingerprint inspector Keychain kubeconfig kubeconfigs kubernetes macos metadata namespace object objects openshift
permission permissions prefix prefixes preview previews project region route routes secret secrets server storage terminal
temporary version versions foundation data-foundation subfolder subfolders account accounts""".lower().split()}

# Not in the STE dictionary, or not with this meaning. The second part is what to write instead.
WORDS = {
    r"may|might|could|would|should": "can, must or will", r"ensure": "make sure", r"via": "through", r"in order to": "to",
    r"utili[sz]e": "use", r"perform": "do", r"prior to": "before", r"please": "(leave it out)", r"successfully": "(leave it out)",
    r"unable to": "cannot", r"allowed to|able to": "can, or 'permission'", r"etc": "(say it)", r"e\.g\.|i\.e\.": "for example, that is",
    r"currently": "now", r"however": "but", r"therefore|thus": "thus is approved; prefer 'so' in a new sentence", r"entire": "full, all",
    r"attempt": "try", r"obtain": "get", r"require[sd]?": "is necessary, need", r"verify": "make sure, check", r"whether": "if",
    r"provide[sd]?": "give, supply", r"contact": "speak to", r"happen(?:ed|s)?": "occur", r"such as": "for example", r"instead": "as an alternative",
    r"appears?": "show, seem", r"expose[sd]?": "make available", r"accept(?:ed|s)?": None, r"allow(?:ed|s)?": "let, permission",
}
WORDS = {k: v for k, v in WORDS.items() if v}
CONTRACTION = re.compile(r"\b\w+(?:n[’']t|[’'](?:re|ve|ll|d|m))\b|\b(?:it|that|there|what|who|here)[’']s\b", re.I)
PERFECT = re.compile(r"\b(?:has|have|had)\s+(?:not\s+|already\s+|just\s+|now\s+)?(?:been|\w+ed|sent|put|got|gone|become|made|set|lost|found|kept|written|read|taken|given|run)\b", re.I)
CONTINUOUS = re.compile(r"\b(?:is|are|was|were|be|been)\s+(?:not\s+|still\s+)?(?:being|(?!missing)\w{3,}ing)\b(?!\s+(?:command|text))", re.I)
PASSIVE = re.compile(r"\b(?:was|were|be|been|being)\s+(?:not\s+)?(?:\w+ed|sent|put|made|lost|found|kept|written|read|taken|given|built|understood)\b", re.I)


def swift_strings(text):
    """(line, text) of each literal. Interpolations become the word "name"."""
    text = re.sub(r"#if DEBUG.*?(?:#else|#endif)", lambda m: "\n" * m[0].count("\n"), text, flags=re.S)
    i, line, n = 0, 1, len(text)

    def literal(i, line):
        block = text.startswith('"""', i)
        i += 3 if block else 1
        out = ""
        while i < n:
            if text.startswith('"""', i) if block else text[i] == '"':
                return out, i + (3 if block else 1), line
            if text[i] == "\\" and text[i + 1] == "(":
                depth, i, inner = 1, i + 2, []
                while depth:
                    if text[i] == '"':
                        value, i, line = literal(i, line)
                        inner.append(value)
                        continue
                    depth += {"(": 1, ")": -1}.get(text[i], 0)
                    i += 1
                out += "name"
                found.extend((line, v) for v in inner)
                continue
            if text[i] == "\\":
                out += {"n": "\n", "t": " "}.get(text[i + 1], text[i + 1])
                i += 2
                continue
            line += text[i] == "\n"
            out += text[i]
            i += 1
        return out, i, line

    found = []
    while i < n:
        if text.startswith("//", i):
            i = text.find("\n", i) if "\n" in text[i:] else n
        elif text.startswith("/*", i):
            end = text.find("*/", i) + 2
            line += text.count("\n", i, end)
            i = end
        elif text[i] == "/" and text[i + 1:i + 2] not in " =" and re.match(r"/(?:[^/\n\\ ]|\\.)[^/\n]*/\)", text[i:]):
            i += re.match(r"/(?:[^/\n\\ ]|\\.)[^/\n]*/", text[i:]).end()
        elif text.startswith('#"', i):
            # Raw literals hold patterns here, not copy.
            i = text.find('"#', i + 2) + 2
        elif text[i] == '"':
            start = line
            value, i, line = literal(i, line)
            found.append((start, value))
        else:
            line += text[i] == "\n"
            i += 1
    return found


def is_copy(text):
    text = text.strip()
    if len(re.findall(r"[A-Za-z]{2,}", text)) < 3 or " " not in text:
        return False
    if re.fullmatch(r"[a-z0-9 ]+", text) and len(text.split()) > 6:
        return False  # Lists of file endings.
    # Code, addresses, commands and log lines.
    return not re.search(r"^[a-z]+[./:][a-z]|^(?:aws|oc) |://|[{}<>|]|^[-\w.]+=|\\|^[a-z]+ [a-z]+ \$|\bBEGIN\b|\bNOT NULL\b", text) and "%0" not in text


def texts():
    for path in sorted([*root.glob("App/**/*.swift"), *root.glob("Core/Sources/*/*.swift")]):
        if "Checks" in path.parts:
            continue
        for line, text in swift_strings(path.read_text()):
            for part in text.split("\n"):
                if is_copy(part):
                    yield f"{path.relative_to(root)}:{line}", " ".join(part.split())
    for path in sorted(root.glob("docs/screens/*.html")):
        for number, line in enumerate(path.read_text().split("\n"), 1):
            if "<" not in line or re.match(r"[.*:@a-z]", line):
                continue
            for part in re.split(r"</?(?:div|p|h[1-6]|td|th|tr|table|figure|figcaption|section|title)\b[^>]*>|<span class=\"(?:b|soft)[^>]*>|&nbsp;|·", line):
                text = " ".join(html.unescape(re.sub(r"<[^>]+>", "", part)).split())
                if is_copy(text):
                    yield f"{path.relative_to(root)}:{number}", text


def document(path):
    """(line, text) of each paragraph, list item and table cell. Code blocks and link targets are left out."""
    is_code, start, parts = False, 0, []

    def clean(text):
        text = re.sub(r"!?\[([^\]]*)\]\([^)]*\)", r"\1", text)
        text = re.sub(r"`[^`]*`", "name", text)
        return " ".join(html.unescape(re.sub(r"<[^>]+>|\*\*|(?<!\w)\*|\*(?!\w)", "", text)).split())

    for number, line in enumerate(path.read_text().split("\n") + [""], 1):
        text = line.strip()
        is_fence = text.startswith("```")
        is_new = is_fence or is_code or not text or re.match(r"#|[-*] |\d+\. |\||<", text)
        if is_new and parts:
            yield start, clean(" ".join(parts))
            parts = []
        if is_fence:
            is_code = not is_code
        elif not text or is_code or re.fullmatch(r"[|\s:-]+", text):
            continue
        elif text.startswith("|"):
            for cell in text.strip("|").split("|"):
                yield number, clean(cell)
        elif text.startswith("<"):
            for alt in re.findall(r'alt="([^"]*)"', text):
                yield number, alt
        else:
            if not parts:
                start = number
            parts.append(re.sub(r"^(?:#+|[-*]|\d+\.)\s+(?:\[[ x]\]\s+)?", "", text))


def words(text):
    # A path, key or address is one name, whatever is in it.
    text = re.sub(r"\S*(?:/|\w\.\w|_)\S*", "name", text)
    return re.findall(r"[A-Za-z]+(?:[’'-][A-Za-z]+)*|\d[\d,.:]*", text)


def syllables(word):
    word = re.sub(r"[^a-z]", "", word.lower())
    if not word or len(word) <= 3:
        return 1
    count = len(re.findall(r"[aeiouy]+", re.sub(r"(?:[^laeiouy]es|[^dt]ed|(?<![aeiouy]l)[^l]e)$", lambda m: m[0][0], word)))
    return max(1, count)


def sentences(text):
    return [s for s in re.split(r"(?<=[.?!:])\s+(?=[A-Z“\d])", text) if words(s)] or [text]


def score(groups):
    """Flesch reading ease and Flesch-Kincaid grade of [(sentences, words, syllables)]."""
    s, w, y = (sum(g[i] for g in groups) for i in range(3))
    return 206.835 - 1.015 * w / s - 84.6 * y / w, 0.39 * w / s + 11.8 * y / w - 15.59


def measure(text, forgives=False):
    found = words(text)
    return len(sentences(text)), len(found), sum(1 if forgives and w.lower() in NAMES else syllables(w) for w in found)


def problems(text):
    for sentence in sentences(text):
        if len(words(sentence)) > MAX_WORDS:
            yield f"{len(words(sentence))} words in a sentence"
    if len(sentences(text)) > MAX_SENTENCES:
        yield "too many sentences"
    for rule, name in [(CONTRACTION, "contraction"), (PERFECT, "tense, use simple past or present"), (CONTINUOUS, "tense, no -ing form"), (PASSIVE, "passive")]:
        if m := rule.search(text):
            yield f"{name}: {m[0]}"
    for word, better in WORDS.items():
        if m := re.search(rf"\b(?:{word})\b", text, re.I):
            yield f"word: {m[0]}. Write: {better}"
    if len(words(text)) >= 10 and (grade := score([measure(text, True)])[1]) > MAX_GRADE_ONE:
        yield f"grade {grade:.1f}"


def check(found):
    """Prints the texts to change. Returns how many, and the measures of all."""
    bad, groups = 0, []
    for place, text in found:
        issues = list(problems(text))
        if len(words(text)) >= 4:
            groups.append(measure(text))
        if "--list" in sys.argv:
            print(f"{place}\t{text}")
        if issues:
            bad += 1
            print(f"{place}\n    {text}\n    -> {'; '.join(issues)}")
    return bad, groups


failed = False
sources = [("App", list(dict.fromkeys(texts())))]
sources += [(name, [(f"{name}:{line}", text) for line, text in document(root / name) if len(words(text)) >= 3]) for name in DOCUMENTS]
for name, found in sources:
    bad, groups = check(found)
    ease, grade = score(groups)
    print(f"{name}: {len(found)} texts. Flesch reading ease {ease:.0f} (at least {MIN_EASE:.0f}), Flesch-Kincaid grade {grade:.1f} (at most {MAX_GRADE:.0f}). {bad} texts to change.")
    failed = failed or bool(bad) or ease < MIN_EASE or grade > MAX_GRADE
sys.exit(failed)
