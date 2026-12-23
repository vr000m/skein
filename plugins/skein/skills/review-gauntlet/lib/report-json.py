"""Validate fixer-report JSON at publication and design-delta collection."""

import json
import math
import sys

# Also fits within jq's finite numeric range and Python's integer conversion limit.
MAX_INTEGER_DIGITS = 308


def parse_integer(token):
    if len(token.lstrip("-")) > MAX_INTEGER_DIGITS:
        raise ValueError("integer exceeds digit limit")
    return int(token)


def parse_float(token):
    value = float(token)
    if not math.isfinite(value):
        raise ValueError("non-finite number")
    return value


def reject_constant(token):
    raise ValueError(token)


def validate_strings(value):
    if isinstance(value, str):
        value.encode("utf-8", errors="strict")
    elif isinstance(value, list):
        for item in value:
            validate_strings(item)


def validated_object(pairs):
    for key, value in pairs:
        validate_strings(key)
        validate_strings(value)
    return dict(pairs)


def main():
    mode = sys.argv[1]
    try:
        report = json.loads(
            sys.stdin.buffer.read().decode("utf-8"),
            parse_int=parse_integer,
            parse_float=parse_float,
            parse_constant=reject_constant,
            object_pairs_hook=validated_object,
        )
        if not isinstance(report, dict):
            raise TypeError("expected a JSON object")
        deltas = report.get("design_deltas", [])
        if not isinstance(deltas, list):
            if mode == "deltas":
                sys.exit(f"warning: non-array design_deltas skipped: {sys.argv[2]}")
            sys.exit(1)
        if mode == "deltas":
            report = deltas
        print(json.dumps(report, allow_nan=False, separators=(",", ":")))
    except (OSError, ValueError, TypeError, RecursionError):
        if mode == "deltas":
            sys.exit(f"warning: malformed fixer report skipped: {sys.argv[2]}")
        sys.exit(1)


if __name__ == "__main__":
    main()
