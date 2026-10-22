#!/usr/bin/env python3
"""Extracts the A64 encodings from Arm's machine-readable ISA specification.

Input: the unpacked ISA_A64_xml_A_profile-<version> directory (one XML file
per instruction; docs/isa-diff/spec holds the tarball, see docs/isa-diff/README.md). Output: a JSON list with
one entry per encoding:

  name        encoding name (e.g. "ADD_32_addsub_imm")
  file        source XML file
  iclass      instruction class within the file
  instr_class docvar instr-class (general, float, fpsimd, advsimd, system,
              sve, sve2, mortlach, mortlach2)
  feature     architecture feature that introduces the encoding, or
              "ARMv8.0" for the base architecture
  mask, value fixed bits: (word & mask) == value
  sb_mask, sb_value
              should-be bits ("(0)"/"(1)" in the diagram): the encoding is
              CONSTRAINED UNPREDICTABLE when they differ
  fields      [{name, hi, width}] variable fields (named and anonymous)
  excludes    [{hi, width, value}] "!= value" constraints on fields
  decode      decode pseudocode (iclass Decode + shared decode), plain text
  execute     execute pseudocode, plain text
"""
import json
import os
import re
import sys
import xml.etree.ElementTree as ET


def text_of(elem):
    return "".join(elem.itertext())


def box_bits(box):
    """Returns (hi, width, name, cells) where cells is a list of per-bit
    strings ('0', '1', '', 'x', '(0)', '(1)') or a single '!= ...' entry."""
    hi = int(box.get("hibit"))
    width = int(box.get("width", "1"))
    name = box.get("name")
    cells = []
    for c in box.findall("c"):
        span = int(c.get("colspan", "1"))
        t = (c.text or "").strip()
        if span == 1:
            cells.append(t)
        elif t.startswith("!="):
            return hi, width, name, ["NE:" + t[2:].strip()]
        elif t and all(ch in "01x" for ch in t) and len(t) == span:
            cells.extend(list(t))
        else:
            cells.extend([""] * span)
    if len(cells) != width:
        cells = (cells + [""] * width)[:width]
    return hi, width, name, cells


def apply_boxes(bits, names, excludes, boxes):
    for box in boxes:
        hi, width, name, cells = box_bits(box)
        if len(cells) == 1 and cells[0].startswith("NE:"):
            value = cells[0][3:].replace(" ", "")
            excludes.append({"hi": hi, "width": width, "value": value})
            for i in range(width):
                bits[hi - i] = bits[hi - i] if bits[hi - i] in ("0", "1") else ""
                if name:
                    names[hi - i] = name
            continue
        for i, cell in enumerate(cells):
            pos = hi - i
            if cell in ("0", "1", "(0)", "(1)"):
                bits[pos] = cell
            elif cell in ("", "x", "z", "N", "Z"):
                if bits[pos] not in ("0", "1", "(0)", "(1)") or cell == "":
                    if bits[pos] not in ("0", "1", "(0)", "(1)"):
                        bits[pos] = ""
            if name:
                names[pos] = name


def ps_text(ps):
    return "\n".join(text_of(p) for p in ps.findall("pstext"))


def features(elem):
    av = elem.find("arch_variants")
    if av is None:
        return None
    out = []
    for v in av.findall("arch_variant"):
        out.append(v.get("feature") or v.get("name") or "")
    return " || ".join(f for f in out if f) or None


def docvar(elem, key):
    dv = elem.find("docvars")
    if dv is None:
        return None
    for d in dv.findall("docvar"):
        if d.get("key") == key:
            return d.get("value")
    return None


def parse_file(path):
    tree = ET.parse(path)
    root = tree.getroot()
    if root.tag != "instructionsection" or root.get("type") != "instruction":
        return []
    out = []
    # Shared decode / execute sections live at file level.
    shared_decode = []
    execute = []
    for ps in root.findall("ps_section/ps"):
        for p in ps.findall("pstext"):
            sec = p.get("section")
            if sec in ("Decode", "Postdecode"):
                shared_decode.append(text_of(p))
            elif sec == "Execute":
                execute.append(text_of(p))
    file_feature = features(root)
    for iclass in root.iter("iclass"):
        if iclass.get("isa") not in (None, "A64"):
            continue
        rd = iclass.find("regdiagram")
        if rd is None or rd.get("form") != "32":
            continue
        base_bits = [""] * 32
        base_names = [None] * 32
        base_excl = []
        apply_boxes(base_bits, base_names, base_excl, rd.findall("box"))
        iclass_decode = []
        for ps in iclass.findall("ps_section/ps"):
            for p in ps.findall("pstext"):
                if p.get("section") == "Decode":
                    iclass_decode.append(text_of(p))
        iclass_feature = features(iclass)
        for enc in iclass.findall("encoding"):
            bits = list(base_bits)
            names = list(base_names)
            excl = [dict(e) for e in base_excl]
            apply_boxes(bits, names, excl, enc.findall("box"))
            mask = value = sb_mask = sb_value = 0
            for pos in range(32):
                b = bits[pos]
                if b in ("0", "1"):
                    mask |= 1 << pos
                    value |= int(b) << pos
                elif b in ("(0)", "(1)"):
                    sb_mask |= 1 << pos
                    sb_value |= int(b[1]) << pos
            # Variable fields: maximal runs of non-fixed bits sharing a name.
            fields = []
            pos = 31
            while pos >= 0:
                if bits[pos] in ("0", "1", "(0)", "(1)"):
                    pos -= 1
                    continue
                name = names[pos]
                hi = pos
                while pos >= 0 and bits[pos] not in ("0", "1", "(0)", "(1)") and names[pos] == name:
                    pos -= 1
                fields.append({"name": name or "_", "hi": hi, "width": hi - pos})
            # Every named box (fixed bits included), as the pseudocode sees it.
            named = []
            pos = 31
            while pos >= 0:
                name = names[pos]
                hi = pos
                while pos >= 0 and names[pos] == name:
                    pos -= 1
                if name:
                    named.append({"name": name, "hi": hi, "width": hi - pos})
            feature = features(enc) or iclass_feature or file_feature or "ARMv8.0"
            out.append({
                "name": enc.get("name"),
                "file": os.path.basename(path),
                "iclass": iclass.get("id"),
                # A few encodings (LDRAA/LDRAB) carry no instr-class docvar.
                "instr_class": docvar(enc, "instr-class") or docvar(iclass, "instr-class") or docvar(root, "instr-class") or "general",
                "mnemonic": docvar(enc, "mnemonic") or docvar(root, "mnemonic"),
                "feature": feature,
                "mask": mask,
                "value": value,
                "sb_mask": sb_mask,
                "sb_value": sb_value,
                "fields": fields,
                "named": named,
                "excludes": excl,
                "decode": "\n".join(iclass_decode + shared_decode),
                "execute": "\n".join(execute),
            })
    return out


def main():
    if len(sys.argv) != 3:
        print("usage: spec.py <ISA_A64_xml dir> <out.json>", file=sys.stderr)
        return 2
    src, dst = sys.argv[1], sys.argv[2]
    encodings = []
    for name in sorted(os.listdir(src)):
        if not name.endswith(".xml") or name in ("encodingindex.xml", "shared_pseudocode.xml", "onebigfile.xml"):
            continue
        try:
            encodings.extend(parse_file(os.path.join(src, name)))
        except ET.ParseError as e:
            print(f"{name}: {e}", file=sys.stderr)
    with open(dst, "w") as f:
        json.dump(encodings, f, indent=0)
    by_class = {}
    for e in encodings:
        by_class[e["instr_class"]] = by_class.get(e["instr_class"], 0) + 1
    print(f"{len(encodings)} encodings: {by_class}", file=sys.stderr)


if __name__ == "__main__":
    sys.exit(main())
