"""The ticket-number-in-a-comment trap of block-write-traps.sh.

Reads the PreToolUse payload on stdin. Prints, one a line, each comment line this write
ADDS to a code file that carries a ticket reference; prints nothing when there is none.

Only what the write adds is judged: for a Write, the lines the file on disk does not
already hold; for an Edit, the lines of new_string that old_string does not hold. A
file full of old ticket numbers can still be edited.

Measured on the estate this came from (2026-12-23), over 1,770 stored reviews: the
reviewer wrote 159 findings naming a ticket number in a comment the change had added.
The project's own instructions already said never to, and the fix rounds went on adding
them: 20 of 129 comment lines a fix round added carried one.
"""
import json, os, re, sys

CODE = (".ts", ".tsx", ".js", ".jsx", ".mjs", ".cjs", ".css", ".scss", ".sh", ".py",
        ".sql", ".prisma", ".yml", ".yaml", ".go", ".rs", ".rb", ".java", ".kt", ".swift")
HASH = (".sh", ".py", ".yml", ".yaml", ".rb")

# `#1234` or `#12345` standing alone: a hex colour of only digits has 3, 6 or 8. Every one
# of the 8,357 comment lines this refused in the stored changes was a ticket reference. A
# word form ("issue 2026") was tried and dropped: it matched one line, and that was a date.
TICKET = re.compile(r"(?<![\w&#])#\d{4,5}\b(?![\w-])")


def comment_text(line, path):
    """The comment on one source line, or None."""
    s = line.strip()
    if path.endswith(HASH):
        m = re.search(r"(?:^|\s)#(?!!)\s?(.*)$", s)
        return m.group(1) if m else None
    if path.endswith(".sql"):
        m = re.search(r"--\s?(.*)$", s)
        return m.group(1) if m else None
    if s.startswith(("//", "/*", "*", "{/*")):
        return re.sub(r"^(\{?/\*+|\*+/?|//+)\s?", "", s)
    m = re.search(r"(?<![:'\"`])//\s(.*)$", s)
    return m.group(1) if m else None


def offending(path, new, old):
    """The comment lines `new` adds over `old` that carry a ticket reference."""
    if not path.endswith(CODE):
        return []
    had = set((old or "").splitlines())
    out = []
    for line in (new or "").splitlines():
        if line in had:
            continue
        c = comment_text(line, path)
        if c and TICKET.search(c):
            out.append(line.strip())
    return out


def main():
    try:
        p = json.load(sys.stdin)
    except Exception:
        return
    ti = p.get("tool_input") or {}
    path = ti.get("file_path") or ""
    if "new_string" in ti:
        new, old = ti.get("new_string") or "", ti.get("old_string") or ""
    else:
        new = ti.get("content") or ""
        try:
            old = open(path, errors="replace").read() if os.path.isfile(path) else ""
        except OSError:
            old = ""
    for line in offending(path, new, old)[:3]:
        print(line[:200])


if __name__ == "__main__":
    main()
