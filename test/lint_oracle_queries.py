#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
# Copyright (c) 2026 naturalTuna — https://github.com/naturalTuna/pgmover
"""sql/src_oracle.sql 이 oracle_fdw 로 보내는 쿼리의 SELECT 목록 검사 (오라클 없이)

  - 식에는 별칭이 있어야 하고, 컬럼 이름이 겹치면 안 됨 (ORA-00918 등)
  - ora_ft: foreign table 컬럼 수/이름 순서와 SELECT 목록이 같아야 함 (oracle_fdw 는 순서로 매칭)
"""
import os
import re
import sys

PATH = sys.argv[1] if len(sys.argv) > 1 else os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "sql", "src_oracle.sql")
SRC = open(PATH, encoding="utf-8").read()


def split_top(s):
    out, cur, depth, quoted = [], "", 0, False
    for ch in s:
        if ch == "'":
            quoted = not quoted
        if not quoted:
            depth += (ch == "(") - (ch == ")")
            if ch == "," and depth == 0:
                out.append(cur.strip())
                cur = ""
                continue
        cur += ch
    return out + [cur.strip()]


def select_list(q):
    """첫 SELECT 와 그 짝 FROM 사이 (괄호 안 FROM 은 무시)"""
    body = re.sub(r"^\s*SELECT\s", "", q, flags=re.I)
    depth, quoted = 0, False
    for i, ch in enumerate(body):
        if ch == "'":
            quoted = not quoted
        if quoted:
            continue
        depth += (ch == "(") - (ch == ")")
        if depth == 0 and re.match(r"\sFROM\s", body[i:], re.I):
            return split_top(body[:i])
    raise ValueError("FROM 을 못 찾음: " + q[:60])


def name_of(item):
    m = re.search(r"\sAS\s+(\w+)$", item, re.I) or re.match(r"^(?:\w+\.)?(\w+)$", item)
    return m.group(1).lower() if m and not m.group(1).isdigit() else None


def check(label, q, cols=None):
    bad = []
    names = [name_of(x) for x in select_list(q)]
    for n, x in zip(names, select_list(q)):
        if n is None:
            bad.append("별칭 없음: " + " ".join(x.split()))
    dup = {n for n in names if n and names.count(n) > 1}
    if dup:
        bad.append("이름 겹침: " + ", ".join(sorted(dup)))
    if cols is not None and len(cols) != len(names):
        bad.append(f"컬럼 수 다름: foreign {len(cols)} / SELECT {len(names)}")
    print(("FAIL " if bad else "ok   ") + label + "".join("\n     - " + b for b in bad))
    return not bad


ok, n = True, 0
for m in re.finditer(r"pgmover\.ora_ft\('(\w+)',\s*((?:'[^']*'\s*)+),\s*(?:\$o\$(.*?)\$o\$|'([^']*)')", SRC, re.S):
    cols = split_top("".join(re.findall(r"'([^']*)'", m.group(2))))
    ok &= check(m.group(1), m.group(3) or m.group(4), cols)
    n += 1
for m in re.finditer(r"ora_scalar3\(format\('((?:[^']|'')*)'", SRC):
    ok &= check("ora_scalar3: " + m.group(1)[:40], m.group(1), ["a", "b", "c"])
    n += 1
if n < 18:
    print(f"FAIL 쿼리를 {n}개만 찾음 (정규식이 코드와 안 맞음)")
    ok = False
print(f"{n}개 검사, " + ("전부 통과" if ok else "실패 있음"))
sys.exit(0 if ok else 1)
