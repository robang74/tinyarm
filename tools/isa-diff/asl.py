#!/usr/bin/env python3
"""Concrete evaluator for the decode pseudocode (ASL) of A64 encodings.

The paper this toolkit follows solves the decode constraints symbolically to
generate inputs; here the generated words are concrete, so the decode ASL
is simply run on each word's field values to say what the specification
requires of it, for an ARMv8.0 EL0 context (every Have*() feature check is
false):

  OK                 a defined instruction
  UNDEFINED          must raise an Undefined Instruction exception
  UNPREDICTABLE:<k>  CONSTRAINED UNPREDICTABLE (ConstrainUnpredictable(k)),
                     or plain UNPREDICTABLE: implementations may differ
  NOP                EndOfInstruction() in decode
  TRAP               a system access trap to EL1 (SIGILL at EL0)
  SEE                the word belongs to another encoding
  None               the evaluator could not decide (unsupported construct)

Only the subset of ASL used by A64 decode sections is supported; values the
evaluator cannot compute (execution-time functions) are opaque and only
fail the evaluation when a condition depends on them.
"""
import re


class Undefined(Exception):
    pass


class Unpredictable(Exception):
    pass


class See(Exception):
    pass


class EndInsn(Exception):
    pass


class Trap(Exception):
    pass


class Unsupported(Exception):
    pass


class Bits:
    __slots__ = ("n", "v")

    def __init__(self, n, v):
        self.n = n
        self.v = v & ((1 << n) - 1) if n > 0 else 0

    def __eq__(self, other):
        if isinstance(other, Pat):
            return other == self
        if isinstance(other, Bits):
            return self.n == other.n and self.v == other.v
        if isinstance(other, Opaque):
            raise Unsupported("compare opaque")
        return NotImplemented

    def __ne__(self, other):
        r = self.__eq__(other)
        return r if r is NotImplemented else not r

    def __hash__(self):
        return hash((self.n, self.v))

    def __repr__(self):
        return "'" + format(self.v, f"0{self.n}b") + "'" if self.n else "''"


class Pat:
    __slots__ = ("n", "mask", "v")

    def __init__(self, text):
        text = text.replace(" ", "")
        self.n = len(text)
        self.mask = int("".join("0" if c == "x" else "1" for c in text) or "0", 2)
        self.v = int(text.replace("x", "0") or "0", 2)

    def __eq__(self, other):
        if isinstance(other, Bits):
            return other.n == self.n and (other.v & self.mask) == self.v
        if isinstance(other, Opaque):
            raise Unsupported("compare opaque")
        return NotImplemented

    def __ne__(self, other):
        r = self.__eq__(other)
        return r if r is NotImplemented else not r

    def __hash__(self):
        return hash((self.n, self.mask, self.v))


class Opaque:
    """A value the evaluator cannot compute."""

    def __repr__(self):
        return "<opaque>"


OPAQUE = Opaque()


def lit(text):
    text = text.replace(" ", "")
    if "x" in text:
        return Pat(text)
    return Bits(len(text), int(text, 2) if text else 0)


# ------------------------------------------------------------------ lexer

TOKEN = re.compile(r"""
    (?P<ws>[ \t]+)
  | (?P<bits>'[01x ]*')
  | (?P<str>"[^"]*")
  | (?P<num>0x[0-9A-Fa-f_]+|\d+(\.\d+)?)
  | (?P<id>[A-Za-z_][A-Za-z0-9_]*(\.[A-Za-z_][A-Za-z0-9_]*)*)
  | (?P<op>==|!=|<=|>=|<<|>>|&&|\|\||\+:|[-+*/<>!:;,(){}\[\]=^.])
""", re.X)


def lex(text):
    out = []
    pos = 0
    prev_end_ident = False
    while pos < len(text):
        m = TOKEN.match(text, pos)
        if not m:
            raise Unsupported(f"lex {text[pos:pos + 20]!r}")
        kind = m.lastgroup
        tok = m.group(kind)
        pos = m.end()
        if kind == "ws":
            prev_end_ident = False
            continue
        if kind == "op" and tok == "<" and prev_end_ident:
            out.append(("slice<", tok))
        else:
            out.append((kind, tok))
        prev_end_ident = kind in ("id",) or (kind == "op" and tok in (")", "]"))
    return out


# ----------------------------------------------------------------- parser

class Parser:
    def __init__(self, tokens):
        self.t = tokens
        self.i = 0

    def peek(self, k=0):
        j = self.i + k
        return self.t[j] if j < len(self.t) else ("eof", "")

    def take(self, value=None):
        tok = self.peek()
        if value is not None and tok[1] != value:
            raise Unsupported(f"expected {value!r}, got {tok[1]!r}")
        self.i += 1
        return tok

    def at(self, value):
        return self.peek()[1] == value

    # expr := 'if' expr 'then' expr 'else' expr | or
    def expr(self):
        if self.at("if"):
            self.take()
            c = self.expr()
            self.take("then")
            a = self.expr()
            self.take("else")
            b = self.expr()
            return ("ite", c, a, b)
        return self.binary(0)

    LEVELS = [
        ("||",), ("&&",), ("==", "!=", "<", ">", "<=", ">=", "IN"), (":",), ("OR", "EOR"), ("AND",),
        ("<<", ">>"), ("+", "-"), ("*", "/", "DIV", "MOD", "DIVRM", "^"),
    ]

    def binary(self, level):
        if level == len(self.LEVELS):
            return self.unary()
        left = self.binary(level + 1)
        while True:
            tok = self.peek()
            if tok[0] in ("op", "id") and tok[1] in self.LEVELS[level]:
                op = self.take()[1]
                if op == "IN":
                    right = self.setlit()
                else:
                    right = self.binary(level + 1)
                left = ("bin", op, left, right)
            else:
                return left

    def setlit(self):
        self.take("{")
        items = []
        while not self.at("}"):
            items.append(self.expr())
            if self.at(","):
                self.take()
        self.take("}")
        return ("set", items)

    def unary(self):
        if self.at("!"):
            self.take()
            return ("not", self.unary())
        if self.at("-"):
            self.take()
            return ("neg", self.unary())
        if self.at("NOT"):
            self.take()
            return ("call", "NOT", [self.unary()])
        return self.postfix(self.primary())

    def postfix(self, node):
        while True:
            tok = self.peek()
            if tok[0] == "slice<":
                self.take()
                parts = []
                while True:
                    hi = self.binary(4)  # stop before ':' (concatenation level)
                    lo = None
                    if self.at(":"):
                        self.take()
                        lo = self.binary(4)
                    elif self.at("+:"):
                        self.take()
                        width = self.binary(4)
                        lo = ("width", hi, width)
                    parts.append((hi, lo))
                    if self.at(","):
                        self.take()
                        continue
                    break
                self.take(">")
                node = ("slice", node, parts)
            elif tok[1] == "[" and node[0] == "id":
                self.take()
                args = []
                while not self.at("]"):
                    args.append(self.expr())
                    if self.at(","):
                        self.take()
                self.take("]")
                node = ("index", node[1], args)
            else:
                return node

    def primary(self):
        kind, tok = self.peek()
        if kind == "bits":
            self.take()
            return ("lit", lit(tok[1:-1]))
        if kind == "num":
            self.take()
            if "." in tok:
                raise Unsupported("real literal")
            return ("lit", int(tok.replace("_", ""), 0))
        if kind == "str":
            self.take()
            return ("lit", tok[1:-1])
        if tok == "(":
            self.take()
            items = [self.expr()]
            while self.at(","):
                self.take()
                items.append(self.expr())
            self.take(")")
            return items[0] if len(items) == 1 else ("tuple", items)
        if kind == "id":
            self.take()
            if self.peek()[1] == "UNKNOWN":
                self.take()
                return ("lit", OPAQUE)
            if tok == "bits" and self.at("("):
                # bits(N) UNKNOWN
                depth = 0
                while True:
                    t = self.take()[1]
                    depth += t == "("
                    depth -= t == ")"
                    if depth == 0:
                        break
                if self.peek()[1] == "UNKNOWN":
                    self.take()
                    return ("lit", OPAQUE)
                raise Unsupported("bits(...) expression")
            if self.at("("):
                self.take()
                args = []
                while not self.at(")"):
                    args.append(self.expr())
                    if self.at(","):
                        self.take()
                self.take(")")
                return ("call", tok, args)
            return ("id", tok)
        raise Unsupported(f"primary {tok!r}")


# --------------------------------------------------------------- builtins

def to_int(x):
    if isinstance(x, bool):
        raise Unsupported("bool as int")
    if isinstance(x, int):
        return x
    if isinstance(x, Bits):
        return x.v
    raise Unsupported(f"int of {x!r}")


def highest_set_bit(b):
    return b.v.bit_length() - 1


def replicate(b, n):
    out = 0
    for i in range(n // b.n):
        out |= b.v << (i * b.n)
    return Bits(n, out)


def ror(b, shift):
    shift %= b.n
    return Bits(b.n, (b.v >> shift) | (b.v << (b.n - shift)))


def decode_bit_masks(immN, imms, immr, immediate, M):
    M = to_int(M)
    concat = (immN.v << 6) | ((~imms.v) & 0x3F)
    length = Bits(7, concat).v.bit_length() - 1
    if length < 1:
        raise Undefined()
    levels = (1 << length) - 1
    if immediate and (imms.v & levels) == levels:
        raise Undefined()
    s = imms.v & levels
    r = immr.v & levels
    diff = (s - r) & levels
    esize = 1 << length
    d = diff & ((1 << length) - 1)
    welem = Bits(esize, (1 << (s + 1)) - 1)
    telem = Bits(esize, (1 << (d + 1)) - 1)
    wmask = replicate(ror(welem, r), M)
    tmask = replicate(telem, M)
    return ("tuple", [wmask, tmask])


TINYARM_HAVE = {
    "HaveCRCExt", "HaveAtomicExt", "HaveLSE2Ext", "HaveAESExt", "HaveSHA256Ext", "HaveSHA512Ext", "HaveSHA3Ext",
    "HaveQRDMLAHExt", "HaveDOTPExt", "HaveFCADDExt", "HaveFJCVTZSExt", "HaveRCPCExt", "HaveRCPC2Ext",
    "HaveFlagManipulateExt", "HaveFlagFormatExt", "HaveFrintExt", "HaveSBExt", "HaveDITExt", "HaveDPBExt", "HaveDPB2Ext",
}


def builtin(name, args):
    short = name.split(".")[-1]
    if short in TINYARM_HAVE:
        return True
    if short.startswith("Have") or short in ("IsFeatureImplemented", "Halted", "HaltingAllowed", "ELUsingAArch32",
                                             "EL2Enabled", "IsInHost", "UsingAArch32"):
        return False
    if short == "UInt":
        return to_int(args[0])
    if short == "SInt":
        b = args[0]
        return b.v - (1 << b.n) if b.v >> (b.n - 1) else b.v
    if short in ("ZeroExtend", "SignExtend"):
        b = args[0]
        n = to_int(args[1]) if len(args) > 1 else None
        if n is None or isinstance(b, Opaque):
            return OPAQUE
        if short == "SignExtend" and b.v >> (b.n - 1):
            return Bits(n, b.v | (((1 << n) - 1) ^ ((1 << b.n) - 1)))
        return Bits(n, b.v)
    if short == "Zeros":
        return Bits(to_int(args[0]), 0) if args else OPAQUE
    if short == "Ones":
        return Bits(to_int(args[0]), -1) if args else OPAQUE
    if short == "IsZero":
        return to_int(args[0]) == 0
    if short == "IsOnes":
        return args[0].v == (1 << args[0].n) - 1
    if short == "BitCount":
        return bin(args[0].v).count("1")
    if short == "HighestSetBit":
        return highest_set_bit(args[0])
    if short == "LowestSetBit":
        v = args[0].v
        return (v & -v).bit_length() - 1 if v else args[0].n
    if short == "Min":
        return min(to_int(a) for a in args)
    if short == "Max":
        return max(to_int(a) for a in args)
    if short == "Abs":
        return abs(to_int(args[0]))
    if short == "NOT":
        return Bits(args[0].n, ~args[0].v)
    if short == "Replicate":
        return replicate(args[0], to_int(args[1])) if len(args) > 1 else OPAQUE
    if short == "DecodeBitMasks":
        return decode_bit_masks(*args)
    if short == "ConstrainUnpredictable":
        raise Unpredictable(str(args[0]) if args else "")
    if short in ("EndOfInstruction", "EndOfDecode"):
        raise EndInsn()
    if short == "ReservedValue":
        raise Undefined()
    if short in ("SystemAccessTrap",):
        raise Trap()
    if short in ("CheckSystemAccess", "CheckFPAdvSIMDEnabled", "CheckFPEnabled", "CheckSVEEnabled"):
        return OPAQUE
    return OPAQUE


ENUM = re.compile(r"^[A-Z][A-Za-z0-9]*_[A-Za-z0-9_]+$")
CONSTS = {
    "TRUE": True, "FALSE": False, "EL0": Bits(2, 0), "EL1": Bits(2, 1), "EL2": Bits(2, 2), "EL3": Bits(2, 3),
    "PSTATE.EL": Bits(2, 0), "PSTATE.SP": Bits(1, 0), "EDSCR.HDE": Bits(1, 0), "SCTLR_EL1.UMA": Bits(1, 0),
    "HCR_EL2.TGE": Bits(1, 0),
}


# -------------------------------------------------------------- evaluator

class Env:
    def __init__(self, fields):
        self.vars = dict(fields)

    def get(self, name):
        if name in self.vars:
            return self.vars[name]
        if name in CONSTS:
            return CONSTS[name]
        if ENUM.match(name):
            return name
        return OPAQUE


def truth(x):
    if isinstance(x, bool):
        return x
    if isinstance(x, Bits) and x.n == 1:
        return x.v == 1
    raise Unsupported(f"truth of {x!r}")


def ev(node, env):
    kind = node[0]
    if kind == "lit":
        return node[1]
    if kind == "id":
        return env.get(node[1])
    if kind == "ite":
        return ev(node[2], env) if truth(ev(node[1], env)) else ev(node[3], env)
    if kind == "not":
        return not truth(ev(node[1], env))
    if kind == "neg":
        v = ev(node[1], env)
        return OPAQUE if isinstance(v, Opaque) else -to_int(v)
    if kind == "tuple":
        return ("tuple", [ev(x, env) for x in node[1]])
    if kind == "set":
        return [ev(x, env) for x in node[1]]
    if kind == "index":
        return OPAQUE
    if kind == "call":
        args = [ev(a, env) for a in node[2]]
        if node[1] in ("ConstrainUnpredictable",) or not any(isinstance(a, Opaque) for a in args):
            return builtin(node[1], args)
        short = node[1].split(".")[-1]
        if short.startswith("Have") or short in ("Halted", "HaltingAllowed", "IsFeatureImplemented"):
            return False
        return OPAQUE
    if kind == "slice":
        base = ev(node[1], env)
        if isinstance(base, Opaque):
            return OPAQUE
        value = base.v if isinstance(base, Bits) else to_int(base)
        out_n, out_v = 0, 0
        for hi, lo in node[2]:
            h = to_int(ev(hi, env))
            if lo is None:
                l = h
            elif lo[0] == "width":
                l = h
                h = l + to_int(ev(lo[2], env)) - 1
            else:
                l = to_int(ev(lo, env))
            n = h - l + 1
            out_v = (out_v << n) | ((value >> l) & ((1 << n) - 1))
            out_n += n
        return Bits(out_n, out_v)
    if kind == "bin":
        op = node[1]
        if op == "&&":
            return truth(ev(node[2], env)) and truth(ev(node[3], env))
        if op == "||":
            return truth(ev(node[2], env)) or truth(ev(node[3], env))
        a = ev(node[2], env)
        b = ev(node[3], env)
        if op == "IN":
            if isinstance(a, Opaque):
                raise Unsupported("IN opaque")
            return any(a == x for x in b)
        if op in ("==", "!="):
            if isinstance(a, Opaque) or isinstance(b, Opaque):
                raise Unsupported("compare opaque")
            eq = a == b
            if eq is NotImplemented:
                raise Unsupported("compare types")
            return eq if op == "==" else not eq
        if isinstance(a, Opaque) or isinstance(b, Opaque):
            if op in ("<", ">", "<=", ">="):
                raise Unsupported("compare opaque")
            return OPAQUE
        if op == ":":
            if not (isinstance(a, Bits) and isinstance(b, Bits)):
                raise Unsupported("concat types")
            return Bits(a.n + b.n, (a.v << b.n) | b.v)
        if op in ("AND", "OR", "EOR"):
            fn = {"AND": lambda x, y: x & y, "OR": lambda x, y: x | y, "EOR": lambda x, y: x ^ y}[op]
            if isinstance(a, Bits):
                return Bits(a.n, fn(a.v, b.v))
            return fn(to_int(a), to_int(b))
        x, y = to_int(a), to_int(b)
        if op == "<":
            return x < y
        if op == ">":
            return x > y
        if op == "<=":
            return x <= y
        if op == ">=":
            return x >= y
        if op == "+":
            return Bits(a.n, a.v + y) if isinstance(a, Bits) else x + y
        if op == "-":
            return Bits(a.n, a.v - y) if isinstance(a, Bits) else x - y
        if op == "*":
            return x * y
        if op in ("DIV", "/"):
            return x // y if y else OPAQUE
        if op == "MOD":
            return x % y if y else OPAQUE
        if op == "<<":
            return x << y
        if op == ">>":
            return x >> y
        if op == "^":
            return x ** y
    raise Unsupported(f"node {kind}")


# ------------------------------------------------------------- statements

TYPE_DECL = re.compile(r"^(constant\s+)?(integer|boolean|bit|bits\s*\([^)]*\)|[A-Z][A-Za-z0-9_]*)\s+([A-Za-z_]\w*(\s*,\s*[A-Za-z_]\w*)*)\s*(=\s*(.*))?$")


def split_statements(text):
    """Splits on ';' outside parentheses and quotes."""
    out, depth, cur, quote = [], 0, [], None
    for ch in text:
        if quote:
            cur.append(ch)
            if ch == quote:
                quote = None
            continue
        if ch in "'\"":
            quote = ch
        elif ch in "({[":
            depth += 1
        elif ch in ")}]":
            depth -= 1
        if ch == ";" and depth == 0:
            out.append("".join(cur).strip())
            cur = []
        else:
            cur.append(ch)
    rest = "".join(cur).strip()
    if rest:
        out.append(rest)
    return [s for s in out if s]


def logical_lines(text):
    """(indent, text) per logical line, comments stripped, continuation
    lines (unbalanced parentheses) joined."""
    out = []
    pending = None
    for raw in text.split("\n"):
        line = re.sub(r"//.*$", "", raw).rstrip()
        if not line.strip():
            continue
        if pending is not None:
            pending = (pending[0], pending[1] + " " + line.strip())
        else:
            pending = (len(line) - len(line.lstrip()), line.strip())
        t = pending[1]
        if t.count("(") <= t.count(")") and t.count("{") <= t.count("}"):
            out.append(pending)
            pending = None
    if pending is not None:
        out.append(pending)
    return out


def parse_expr(text):
    p = Parser(lex(text))
    e = p.expr()
    if p.peek()[0] != "eof":
        raise Unsupported(f"trailing {p.peek()[1]!r} in {text!r}")
    return e


def run_simple(stmt, env):
    s = stmt.strip()
    if not s:
        return
    if s == "UNDEFINED":
        raise Undefined()
    if s == "UNPREDICTABLE":
        raise Unpredictable("UNPREDICTABLE")
    if s.startswith("SEE"):
        raise See(s)
    if s.startswith("assert") or s.startswith("return"):
        return
    m = TYPE_DECL.match(s)
    if m and m.group(2) not in ("UNDEFINED",):
        names = [n.strip() for n in m.group(3).split(",")]
        if m.group(6) is not None:
            value = ev(parse_expr(m.group(6)), env)
            env.vars[names[0]] = value
        else:
            for n in names:
                env.vars.setdefault(n, OPAQUE)
        return
    m = re.match(r"^\(([^)]*)\)\s*=\s*(.*)$", s)
    if m:
        names = [n.strip() for n in m.group(1).split(",")]
        value = ev(parse_expr(m.group(2)), env)
        if isinstance(value, tuple) and value[0] == "tuple":
            for n, v in zip(names, value[1]):
                env.vars[n] = v
        else:
            for n in names:
                env.vars[n] = OPAQUE
        return
    m = re.match(r"^([A-Za-z_][\w.]*)\s*=\s*(.*)$", s)
    if m and not s.startswith("if "):
        env.vars[m.group(1)] = ev(parse_expr(m.group(2)), env)
        return
    m = re.match(r"^([A-Za-z_][\w.]*)(<[^>]*>|\[[^\]]*\])\s*=\s*(.*)$", s)
    if m:
        env.vars[m.group(1)] = OPAQUE
        return
    # A call or other expression statement.
    ev(parse_expr(s), env)


def run_inline(text, env):
    """Statements on one line, possibly an inline if."""
    t = text.strip()
    if t.startswith("if "):
        m = re.match(r"^if\s+(.*?)\s+then\s+(.*)$", t)
        if not m:
            raise Unsupported(f"inline if {t!r}")
        cond, rest = m.group(1), m.group(2)
        then_part, else_part = rest, None
        em = re.search(r"\belse\b", rest)
        if em:
            then_part, else_part = rest[:em.start()], rest[em.end():]
        if truth(ev(parse_expr(cond), env)):
            run_inline(then_part, env)
        elif else_part is not None:
            run_inline(else_part, env)
        return
    for s in split_statements(t):
        run_simple(s, env)


def run_block(lines, start, indent, env):
    """Runs lines[start:] while their indent >= indent; returns next index."""
    i = start
    while i < len(lines) and lines[i][0] >= indent:
        ind, text = lines[i]
        if text.startswith("if ") and re.search(r"\bthen$", text):
            cond = text[3:-4].strip()
            taken = truth(ev(parse_expr(cond), env))
            body_indent = lines[i + 1][0] if i + 1 < len(lines) else ind + 1
            j = i + 1
            if taken:
                j = run_block(lines, j, body_indent, env) if body_indent > ind else j
            else:
                j = skip_block(lines, j, ind)
            done = taken
            while j < len(lines) and lines[j][0] == ind and (lines[j][1].startswith("elsif ") or lines[j][1].startswith("else")):
                t = lines[j][1]
                if t.startswith("elsif "):
                    c = re.match(r"^elsif\s+(.*?)\s+then\s*(.*)$", t)
                    if not c:
                        raise Unsupported(f"elsif {t!r}")
                    if not done and truth(ev(parse_expr(c.group(1)), env)):
                        done = True
                        if c.group(2):
                            run_inline(c.group(2), env)
                        j = run_block(lines, j + 1, ind + 1, env)
                    else:
                        if c.group(2) == "" or True:
                            j = skip_block(lines, j + 1, ind)
                else:
                    rest = t[4:].strip()
                    if not done:
                        done = True
                        if rest:
                            run_inline(rest, env)
                        j = run_block(lines, j + 1, ind + 1, env)
                    else:
                        j = skip_block(lines, j + 1, ind)
            i = j
            continue
        if text.startswith("case ") and text.endswith(" of"):
            subject = ev(parse_expr(text[5:-3]), env)
            j = i + 1
            matched = False
            while j < len(lines) and lines[j][0] > ind:
                wind, wt = lines[j]
                if wt.startswith("when ") or wt.startswith("otherwise"):
                    if wt.startswith("when "):
                        pats, rest = split_when(wt[5:])
                        hit = not matched and any(case_match(subject, ev(parse_expr(p), env)) for p in pats)
                    else:
                        rest = wt[len("otherwise"):].strip()
                        hit = not matched
                    if hit:
                        matched = True
                        if rest:
                            run_inline(rest, env)
                        j = run_block(lines, j + 1, wind + 1, env)
                    else:
                        j = skip_block(lines, j + 1, wind)
                else:
                    raise Unsupported(f"in case: {wt!r}")
            i = j
            continue
        if text.startswith("case ") or text.startswith("for ") or text.startswith("while "):
            raise Unsupported(text)
        run_inline(text, env)
        i += 1
    return i


def skip_block(lines, start, indent):
    i = start
    while i < len(lines) and lines[i][0] > indent:
        i += 1
    return i


def split_when(text):
    """'<pat>, <pat> <stmts>' -> ([pat, ...], stmts)."""
    pats = []
    rest = text.strip()
    while True:
        m = re.match(r"^('[01x ]*'|[A-Za-z_][\w.]*|\d+)\s*", rest)
        if not m:
            raise Unsupported(f"when {text!r}")
        pats.append(m.group(1))
        rest = rest[m.end():]
        if rest.startswith(","):
            rest = rest[1:].strip()
            continue
        return pats, rest.strip()


def case_match(subject, pat):
    if isinstance(subject, Opaque):
        raise Unsupported("case on opaque")
    return subject == pat


def evaluate(decode_text, fields):
    """fields: name -> Bits. Returns one of the outcome strings or None."""
    env = Env(fields)
    try:
        lines = logical_lines(decode_text)
        run_block(lines, 0, 0, env)
        return "OK"
    except Undefined:
        return "UNDEFINED"
    except Unpredictable as e:
        kind = str(e).replace("Unpredictable_", "")
        return f"UNPREDICTABLE:{kind}"
    except See:
        return "SEE"
    except EndInsn:
        return "NOP"
    except Trap:
        return "TRAP"
    except (Unsupported, RecursionError, ZeroDivisionError, AttributeError, TypeError, IndexError, ValueError):
        return None


def word_fields(enc, word):
    """Field name -> Bits for a word of an encoding (fields as in spec.py),
    plus every named box of the diagram."""
    out = {}
    # Variable fields first, then the named boxes: a named field with fixed
    # bits (size = 'x0') must be seen whole, not as its variable part.
    for f in enc["fields"] + enc.get("named", []):
        lo = f["hi"] - f["width"] + 1
        out[f["name"]] = Bits(f["width"], word >> lo)
    return out
