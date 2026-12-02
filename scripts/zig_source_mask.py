"""Mask Zig comments and string contents while preserving text positions.

The boundary checker matches raw source text. Without masking, a comment that
explains why ``std.time`` is forbidden would itself fail the purity gate, and
an ``@import`` quoted inside a string would be mistaken for a real import.
"""

# Minimal Zig lexer states: code, line comment, block comment, multiline
# string (``\\...`` lines), ordinary string, and char literal.


def mask_non_code(text):
    """Blank comments and string/char contents, preserving positions/newlines.

    Real ``@import`` keywords survive in code, so callers can match the
    original text and discard matches whose keyword was masked away.
    """
    out = list(text)
    size = len(text)
    i = 0
    state = "code"
    depth = 0
    while i < size:
        ch = text[i]
        next_ch = text[i + 1] if i + 1 < size else ""
        if state == "code":
            if ch == "/" and next_ch == "/":
                out[i] = out[i + 1] = " "
                i += 2
                state = "line"
            elif ch == "/" and next_ch == "*":
                out[i] = out[i + 1] = " "
                i += 2
                state = "block"
                depth = 1
            elif ch == "\\" and next_ch == "\\" and (i == 0 or text[i - 1] in "\n \t"):
                out[i] = out[i + 1] = " "
                i += 2
                state = "multiline"
            elif ch in ('"', "'"):
                out[i] = " "
                i += 1
                state = "string" if ch == '"' else "char"
            else:
                i += 1
        elif state == "line":
            if ch == "\n":
                state = "code"
            else:
                out[i] = " "
            i += 1
        elif state == "block":
            if ch == "/" and next_ch == "*":
                out[i] = out[i + 1] = " "
                i += 2
                depth += 1
            elif ch == "*" and next_ch == "/":
                out[i] = out[i + 1] = " "
                i += 2
                depth -= 1
                if depth == 0:
                    state = "code"
            else:
                if ch != "\n":
                    out[i] = " "
                i += 1
        elif state == "multiline":
            if ch == "\n":
                state = "code"
            else:
                out[i] = " "
            i += 1
        else:  # string or char literal contents
            if ch == "\\":
                out[i] = " "
                if i + 1 < size and text[i + 1] != "\n":
                    out[i + 1] = " "
                i += 2
            else:
                if (state == "string" and ch == '"') or (state == "char" and ch == "'"):
                    state = "code"
                if ch != "\n":
                    out[i] = " "
                i += 1
    return "".join(out)
