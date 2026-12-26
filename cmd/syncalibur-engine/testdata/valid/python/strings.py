#!/usr/bin/env python3
"""It's a docstring with (one bracket."""
import re

name = "x"
greeting = f'hello {name}'
raw = r'C:\dir\{'
pattern = re.compile(r"[\"'(]")
floor = (7 // 2, 7 % 2)  # don't (
byte = b'(' + b"'"


def f(a, *, b=1) -> str:
    return f"{a!r:>{b}} {'('}"
