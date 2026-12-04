#!/usr/bin/env python3
"""Offline .config gate, NOT a runtime probe or a socket destroy executor."""

import argparse
import json
from pathlib import Path
import re


SYMBOLS = ("CONFIG_INET_DIAG", "CONFIG_INET_TCP_DIAG", "CONFIG_INET_DIAG_DESTROY")
MODULES = {"CONFIG_INET_DIAG": "inet_diag", "CONFIG_INET_TCP_DIAG": "tcp_diag"}


def parse_config(text):
    values = {}
    errors = []
    for number, raw in enumerate(text.splitlines(), 1):
        line = raw.strip()
        # Only required symbols are interpreted; unrelated Kconfig values may be strings.
        token = re.match(r"(?:#\s*)?(CONFIG_[A-Za-z0-9_]+)\b", line)
        if not token or token[1] not in SYMBOLS:
            continue
        symbol = token[1]
        assigned = re.fullmatch(re.escape(symbol) + r"=([ymn])", line)
        disabled = re.fullmatch(r"# " + re.escape(symbol) + r" is not set", line)
        if not assigned and not disabled:
            errors.append(f"line {number}: invalid {symbol}")
            continue
        value = assigned[1] if assigned else "n"
        if symbol in values:
            errors.append(f"line {number}: duplicate {symbol}")
        if symbol == "CONFIG_INET_DIAG_DESTROY" and value == "m":
            errors.append(f"line {number}: {symbol} is bool, not tristate")
        values[symbol] = value
    for symbol in SYMBOLS:
        if symbol not in values:
            errors.append(f"missing {symbol}; require expanded .config")
    return values, errors


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("config", type=Path, help="explicit target expanded .config (plain UTF-8)")
    for option in ("modules", "tool"):
        parser.add_argument(
            f"--{option}-status", choices=("unknown", "present", "missing"), default="unknown",
            help="caller-supplied offline inventory only; never runtime evidence",
        )
    args = parser.parse_args()
    result = {
        "config": str(args.config),
        "scope": "offline_kconfig_and_declared_inventory",
        "runtime_verified": False,
        "disconnect_attempted": False,
        "inventory": {"modules": args.modules_status, "tool": args.tool_status},
    }
    try:
        values, errors = parse_config(args.config.read_text(encoding="utf-8"))
    except (OSError, UnicodeError, ValueError) as error:
        values, errors = {}, [f"cannot read config: {error}"]
    result["symbols"] = values
    result["required_modules"] = [module for symbol, module in MODULES.items() if values.get(symbol) == "m"]
    if errors:
        result.update(status="invalid_config", reasons=errors)
        code = 2
    else:
        absent = [symbol for symbol in SYMBOLS if values[symbol] == "n"]
        inventory = []
        if result["required_modules"] and args.modules_status != "present":
            inventory.append(f"required diag module inventory: {args.modules_status}")
        if args.tool_status != "present":
            inventory.append(f"dedicated destroy executor inventory: {args.tool_status}")
        # Compile-time absence takes precedence; inventory cannot repair it.
        if absent:
            result.update(status="blocked_compile", reasons=[f"{symbol}=n" for symbol in absent])
            code = 1
        elif inventory:
            result.update(status="blocked_inventory", reasons=inventory)
            code = 1
        else:
            result.update(status="static_prerequisites_only", reasons=[
                "Compile flags and declared inventory only; runtime support, privileges, safe selection and disconnect unverified."
            ])
            code = 0
    print(json.dumps(result, ensure_ascii=False, sort_keys=True))
    return code


if __name__ == "__main__":
    raise SystemExit(main())
