"""tcli: a small CLI used as the "original program" in zig-anything tests.

Commands:
  upper <words...>   ASCII upper case of the words joined by one space
  len <s>            number of code points in <s>
  div <a> <b>        floor division of two integers (Python int() rules)
  words              word counts of stdin, most frequent first, then by word
  copy <src> <dst>   copy a file and report the byte count
  now                current UTC time and process id (changes every run)
"""

import datetime
import os
import sys


def ascii_upper(s):
    return "".join(chr(ord(c) - 32) if "a" <= c <= "z" else c for c in s)


def main(argv):
    if not argv:
        print("usage: tcli <upper|len|div|words|copy|now> ...", file=sys.stderr)
        return 2
    cmd, rest = argv[0], argv[1:]
    if cmd == "upper":
        print(ascii_upper(" ".join(rest)))
        return 0
    if cmd == "len":
        if len(rest) != 1:
            print("error: len needs one argument", file=sys.stderr)
            return 2
        print(len(rest[0]))
        return 0
    if cmd == "div":
        if len(rest) != 2:
            print("error: div needs two arguments", file=sys.stderr)
            return 2
        try:
            a, b = int(rest[0]), int(rest[1])
        except ValueError:
            print("error: invalid integer", file=sys.stderr)
            return 2
        if b == 0:
            print("error: division by zero", file=sys.stderr)
            return 2
        print(a // b)
        return 0
    if cmd == "words":
        counts = {}
        for w in sys.stdin.read().split():
            counts[w] = counts.get(w, 0) + 1
        for w, n in sorted(counts.items(), key=lambda kv: (-kv[1], kv[0])):
            print(n, w)
        return 0
    if cmd == "copy":
        if len(rest) != 2:
            print("error: copy needs two arguments", file=sys.stderr)
            return 2
        try:
            with open(rest[0], "rb") as f:
                data = f.read()
        except OSError:
            print("error: cannot read " + rest[0], file=sys.stderr)
            return 1
        try:
            with open(rest[1], "wb") as f:
                f.write(data)
        except OSError:
            print("error: cannot write " + rest[1], file=sys.stderr)
            return 1
        print("copied %d bytes" % len(data))
        return 0
    if cmd == "now":
        print("time:", datetime.datetime.now(datetime.timezone.utc).isoformat())
        print("pid:", os.getpid())
        return 0
    print("error: unknown command: " + cmd, file=sys.stderr)
    return 2


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
