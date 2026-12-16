#!/usr/bin/env python3
"""Patch the Supermicro X9DRW-7TPF BIOS 3.3 ACPI tables for Windows 8+.

Input:  DSDT.dsl and SSDT.dsl produced by:
    sudo acpidump -b
    iasl -d dsdt.dat
    iasl -d ssdt.dat

The changes are deliberately minimal and preserve all OEM table IDs:
  * Processor() children use an integer _UID (Windows 8+ rejects strings);
  * the obsolete ACPI 2.0 _PLD package is removed (Windows 8+ expects Buffer);
  * the 48 dead _PSS fallback branches return a valid package;
  * two unused resource-template placeholders get a legal Length value;
  * AMI's MOSC/PRAD dynamic-SSDT loader is disabled, because Windows 8+
    sets PURE=1 and HEC2._INI then fails on the absent PRAD table.

The two AML files become slightly smaller than the originals.  That is useful
for the legacy in-place loader, but the normal OpenCore package simply replaces
the tables through ACPI -> Add / Delete.
"""

from __future__ import annotations

import argparse
import re
from pathlib import Path


def patch_dsdt(text: str) -> str:
    lines = text.splitlines()
    proc_ids: dict[str, str] = {}

    for line in lines:
        match = re.search(
            r"Processor \((C[0-9A-F]+), (0x[0-9A-F]+|Zero|One),", line
        )
        if match:
            proc_ids[match.group(1)] = match.group(2)

    if not proc_ids:
        raise SystemExit("DSDT: no Processor() declarations found")

    out: list[str] = []
    current_processor: str | None = None
    lines_left = 0

    for line in lines:
        match = re.search(r"Processor \((C[0-9A-F]+),", line)
        if match:
            current_processor = match.group(1)
            lines_left = 8
        elif current_processor is not None and lines_left >= 0:
            uid = re.match(r'(\s*)Name \(_UID, "([^"]+)"\)(\s*//.*)?$', line)
            if uid:
                proc_id = proc_ids[current_processor]
                line = (
                    f"{uid.group(1)}Name (_UID, {proc_id})"
                    "  // _UID: Unique ID"
                )
                current_processor = None
            lines_left -= 1
        out.append(line)

    result = "\n".join(out) + "\n"
    if 'Name (_UID, "PCI' in result:
        raise SystemExit("DSDT: failed to convert a Processor _UID")

    # ACPI 2.0 _PLD was a Package of 16 integers.  Windows 8+ USB stack asks
    # for a Buffer and can bugcheck with ACPI_BIOS_ERROR on this old form.
    result, pld_count = re.subn(
        r"\n[ \t]*Name \(_PLD, Package \(0x10\)[^{]*\{.*?\}\)"
        r"[ \t]*(?://[^\n]*)?(?=\n)",
        "",
        result,
        flags=re.S,
    )
    if pld_count != 16:
        raise SystemExit(f"DSDT: expected 16 _PLD blocks, removed {pld_count}")

    # Static values in PCI0/PCI1 CRS1 are overwritten by _CRS at runtime, but
    # iasl rejects Length > Max-Min+1.  Fix the unused initializer.
    old = "                    0xFDFC0000,         // Length"
    new = (
        "                    0xFDE00000,         // Length "
        "(fixed invalid 0xFDFC0000; overwritten by _CRS)"
    )
    if result.count(old) != 2:
        raise SystemExit("DSDT: expected two 0xFDFC0000 placeholders")
    result = result.replace(old, new)
    result = neutralize_mosc(result)
    return result


def neutralize_mosc(text: str) -> str:
    """Disable AMI's PRAD dynamic-table loader.

    On Windows 8+ the root _OSC path sets PURE=1 because _OSI(
    "Processor Aggregator Device") is supported. HEC2._INI then calls
    LoadTable("PRAD", ...), but BIOS 3.3 has no PRAD table. The failed
    LoadTable returns STATUS_OBJECT_NAME_NOT_FOUND and Windows bugchecks
    0xA5 (Parameter 1 = 0x03, method _INI). Neutralizing MOSC keeps PURE=0
    and makes HEC2._INI just set FHEC=1, exactly as on Windows 7.
    """
    match = re.search(
        r"(?m)^([ \t]*)Method \(MOSC, 4, NotSerialized\)\s*\n",
        text,
    )
    if not match:
        raise SystemExit("DSDT: MOSC method not found")
    indent = match.group(1)
    brace = text.find("{", match.end())
    if brace < 0:
        raise SystemExit("DSDT: MOSC body not found")
    depth = 0
    end = None
    for pos in range(brace, len(text)):
        char = text[pos]
        if char == "{":
            depth += 1
        elif char == "}":
            depth -= 1
            if depth == 0:
                end = pos + 1
                break
    if end is None:
        raise SystemExit("DSDT: unterminated MOSC method")
    replacement = (
        f"{indent}Method (MOSC, 4, NotSerialized)\n"
        f"{indent}{{\n"
        f"{indent}    Return (Zero)\n"
        f"{indent}}}"
    )
    result = text[: match.start()] + replacement + text[end:]
    if result.count("Method (MOSC, 4, NotSerialized)") != 1:
        raise SystemExit("DSDT: unexpected MOSC replacement")
    return result


def patch_ssdt(text: str) -> str:
    # _PSS has 48 copies: only processors in populated sockets have it.
    pattern = re.compile(
        r"Method \(_PSS, 0, NotSerialized\)[^\n]*\n"
        r"(        \{\n)"
        r"            If \(\(\(CFGD & One\) == One\)\)\n"
        r"            \{\n"
        r"                Return \(NPSS\)[^\n]*\n"
        r"            \}\n\n"
        r"            Return \(Package \(0x01\)\n"
        r"            \{\n"
        r"                Zero\n"
        r"            \}\)\n"
        r"        \}"
    )
    replacement = (
        "Method (_PSS, 0, NotSerialized)"
        "  // _PSS: Performance Supported States\n"
        "        {\n"
        "            Return (NPSS)\n"
        "        }"
    )
    result, count = pattern.subn(replacement, text)
    if count != 48:
        raise SystemExit(f"SSDT: expected 48 _PSS methods, patched {count}")
    return result


def main() -> None:
    parser = argparse.ArgumentParser()
    parser.add_argument("dsdt", type=Path)
    parser.add_argument("ssdt", type=Path)
    parser.add_argument("--out-dir", type=Path, default=Path("."))
    args = parser.parse_args()
    args.out_dir.mkdir(parents=True, exist_ok=True)

    dsdt = patch_dsdt(args.dsdt.read_text())
    ssdt = patch_ssdt(args.ssdt.read_text())
    (args.out_dir / "DSDT-fixed.dsl").write_text(dsdt)
    (args.out_dir / "SSDT-fixed.dsl").write_text(ssdt)
    print(f"wrote {args.out_dir / 'DSDT-fixed.dsl'}")
    print(f"wrote {args.out_dir / 'SSDT-fixed.dsl'}")


if __name__ == "__main__":
    main()
