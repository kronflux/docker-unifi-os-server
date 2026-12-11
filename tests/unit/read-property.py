"""Prints the value of one key of a Java .properties file.

Usage: read-property.py <file> <key>

Follows the rules of java.util.Properties.load: comment lines, the key
terminators "=", ":" and white space, backslash escapes and continuation
lines. Used by the tests as a reader that shares no code with the shell
helpers.
"""
import sys


def logical_lines(text):
    pending = ""
    for raw in text.split("\n"):
        raw = raw.rstrip("\r")
        if not pending:
            stripped = raw.lstrip(" \t\f")
            if not stripped or stripped[0] in "#!":
                continue
        line = pending + (raw.lstrip(" \t\f") if pending else raw)
        trailing = len(line) - len(line.rstrip("\\"))
        if trailing % 2 == 1:
            pending = line[:-1]
            continue
        pending = ""
        yield line
    if pending:
        yield pending


def unescape(text):
    out = []
    i = 0
    while i < len(text):
        c = text[i]
        if c == "\\" and i + 1 < len(text):
            i += 1
            c = text[i]
            if c == "u":
                out.append(chr(int(text[i + 1:i + 5], 16)))
                i += 4
            else:
                out.append({"t": "\t", "n": "\n", "f": "\f", "r": "\r"}.get(c, c))
        else:
            out.append(c)
        i += 1
    return "".join(out)


def parse(text):
    values = {}
    for line in logical_lines(text):
        line = line.lstrip(" \t\f")
        i = 0
        while i < len(line):
            if line[i] == "\\":
                i += 2
                continue
            if line[i] in "=: \t\f":
                break
            i += 1
        key = line[:i]
        rest = line[i:].lstrip(" \t\f")
        if rest[:1] in ("=", ":"):
            rest = rest[1:].lstrip(" \t\f")
        values[unescape(key)] = unescape(rest)
    return values


def main():
    with open(sys.argv[1], encoding="latin-1", newline="") as handle:
        values = parse(handle.read())
    sys.stdout.write(values.get(sys.argv[2], ""))


if __name__ == "__main__":
    main()
