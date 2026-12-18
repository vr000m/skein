"""Tests for subagent report parsing and schema validation."""

from __future__ import annotations

import textwrap

import pytest

from conduct import schema
from conduct.schema import (
    SchemaError,
    extract_last_json_block,
    parse_report,
    validate_report,
)


def _impl_report(**overrides):
    base = {
        "role": "implementer",
        "phase_position": 0,
        "phase_label": "1",
        "iteration": 0,
        "files_changed": ["src/a.py"],
        "summary": "did the thing",
        "flags": {
            "blocked": False,
            "test_contract_mismatch": False,
            "needs_test_coverage": [],
        },
    }
    base.update(overrides)
    return base


def test_extract_anchors_on_last_block():
    text = textwrap.dedent(
        """\
        Here is the schema for reference:

        ```json
        {"role": "implementer", "phase_position": 0}
        ```

        ...lots of work...

        ```json
        {"role": "implementer", "phase_position": 0, "summary": "real report"}
        ```
        """
    )
    body = extract_last_json_block(text)
    assert "real report" in body
    assert "schema for reference" not in body


def test_extract_raises_when_no_block():
    with pytest.raises(SchemaError, match="no fenced"):
        extract_last_json_block("just prose, no json fence")


def test_validate_implementer_happy_path():
    validate_report(_impl_report(), "implementer")


def test_validate_rejects_role_mismatch():
    with pytest.raises(SchemaError, match="role mismatch"):
        validate_report(_impl_report(role="test-writer"), "implementer")


def test_validate_rejects_missing_required_key():
    obj = _impl_report()
    del obj["summary"]
    with pytest.raises(SchemaError, match="missing required key: 'summary'"):
        validate_report(obj, "implementer")


def test_validate_rejects_wrong_type():
    obj = _impl_report(files_changed="not a list")
    with pytest.raises(SchemaError, match="files_changed.*expected list, got str"):
        validate_report(obj, "implementer")


def test_validate_allows_extra_keys():
    obj = _impl_report(future_field="ok")
    validate_report(obj, "implementer")


def test_parse_report_round_trip_implementer():
    text = textwrap.dedent(
        """\
        narrative...

        ```json
        {
          "role": "implementer",
          "phase_position": 2,
          "phase_label": "3a",
          "iteration": 1,
          "files_changed": ["src/x.py"],
          "summary": "ok",
          "flags": {
            "blocked": false,
            "test_contract_mismatch": false,
            "needs_test_coverage": []
          }
        }
        ```
        """
    )
    obj = parse_report(text, "implementer")
    assert obj["phase_label"] == "3a"
    assert obj["iteration"] == 1


def test_parse_report_invalid_json_raises():
    text = "```json\n{not valid json}\n```"
    with pytest.raises(SchemaError, match="did not parse"):
        parse_report(text, "implementer")


# Bodies Python's decoder refuses: a JSONDecodeError, and two refusals that
# raise outside it. Every one is a SchemaError for every role, so no caller
# that catches only SchemaError aborts on a hostile report.
_UNPARSEABLE_BODIES = {
    "syntax": "{not valid json}",
    "over-long-integer": '{"x": ' + "9" * 4_500 + "}",
    "nesting-past-recursion-limit": '{"x": ' + "[" * 20_000 + "]" * 20_000 + "}",
}


@pytest.mark.parametrize("role", sorted(schema._ROLE_SPEC))
@pytest.mark.parametrize(
    "body", _UNPARSEABLE_BODIES.values(), ids=list(_UNPARSEABLE_BODIES)
)
def test_parse_report_unparseable_body_is_schema_error(role, body):
    with pytest.raises(SchemaError, match="did not parse"):
        parse_report(f"```json\n{body}\n```", role)


def test_parse_report_test_writer_required_keys():
    text = textwrap.dedent(
        """\
        ```json
        {
          "role": "test-writer",
          "phase_position": 0,
          "phase_label": "1",
          "iteration": 0,
          "test_files_added": [],
          "test_commands": [],
          "coverage_summary": "none",
          "flags": {
            "blocked": false,
            "needs_impl_clarification": null
          }
        }
        ```
        """
    )
    obj = parse_report(text, "test-writer")
    assert obj["role"] == "test-writer"


def test_parse_report_unknown_role_raises():
    with pytest.raises(SchemaError, match="unknown expected_role"):
        parse_report("```json\n{}\n```", "narrator")


def test_validate_rejects_missing_impl_flag_key():
    obj = _impl_report()
    del obj["flags"]["test_contract_mismatch"]
    with pytest.raises(
        SchemaError, match="missing required flag: 'test_contract_mismatch'"
    ):
        validate_report(obj, "implementer")


def test_validate_rejects_wrong_type_impl_flag():
    obj = _impl_report()
    obj["flags"]["test_contract_mismatch"] = "nope"
    with pytest.raises(
        SchemaError, match="flag 'test_contract_mismatch' has wrong type"
    ):
        validate_report(obj, "implementer")


def test_validate_rejects_bare_empty_flags_for_implementer():
    obj = _impl_report(flags={})
    with pytest.raises(SchemaError, match="missing required flag"):
        validate_report(obj, "implementer")


def test_validate_test_writer_needs_impl_clarification_accepts_null_or_string():
    base = {
        "role": "test-writer",
        "phase_position": 0,
        "phase_label": "1",
        "iteration": 0,
        "test_files_added": [],
        "test_commands": [],
        "coverage_summary": "none",
        "flags": {"blocked": False, "needs_impl_clarification": None},
    }
    validate_report(base, "test-writer")
    base["flags"]["needs_impl_clarification"] = "need docstring"
    validate_report(base, "test-writer")
    base["flags"]["needs_impl_clarification"] = 42
    with pytest.raises(SchemaError, match="needs_impl_clarification"):
        validate_report(base, "test-writer")


def test_validate_reviewer_does_not_require_flags():
    obj = {
        "role": "reviewer",
        "phase_position": 0,
        "phase_label": "1",
        "findings": [],
    }
    validate_report(obj, "reviewer")


def test_validate_ci_parity_does_not_require_flags():
    obj = {
        "role": "ci-parity",
        "schema_version": 1,
        "plan_id": "plan-1",
        "request_written_at_unix": 1234567890,
        "status": "passed",
        "command_run": "pytest -q",
    }
    validate_report(obj, "ci-parity")


def test_validate_rejects_role_removed_from_role_spec(monkeypatch):
    # A role removed from the single _ROLE_SPEC registry is indistinguishable
    # from an unknown role — there is no separate table it could still be
    # present in, so this is the same "unknown expected_role" path a typo
    # would hit, not a distinct internal-drift error.
    monkeypatch.delitem(schema._ROLE_SPEC, "implementer")
    with pytest.raises(SchemaError, match="unknown expected_role"):
        validate_report(_impl_report(), "implementer")


def test_role_spec_flags_required_and_required_flags_key_agree():
    # A role with a flag schema must require a "flags" key, and vice versa —
    # co-located in one RoleSpec tuple, this is a data-shape fact to assert,
    # not a cross-table invariant to check at import time.
    for role, spec in schema._ROLE_SPEC.items():
        if spec.flags_required is not None:
            assert "flags" in spec.required, (
                f"{role!r} has flags_required but no 'flags' in required"
            )
        else:
            assert "flags" not in spec.required, (
                f"{role!r} has no flags_required but requires a 'flags' key"
            )
