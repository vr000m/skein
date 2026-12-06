"""Plan format display and render-sha coverage."""

from dataclasses import replace
from pathlib import Path

import generate as G
import pytest


@pytest.mark.parametrize(
    ("body", "expected"),
    [
        ("", "1"),
        ("**Plan format**: 1", "1"),
        ("**Plan format**: 2", "2"),
        ("**Plan format**: two", "1"),
        ("**Plan format**:", "1"),
        ("**Plan format**: 3", "3"),
        ("**Plan format**: 0", "0"),
        ("**Plan format**: 2\n**Plan format**: 3", "2"),
        ("**Plan format**: \t\n**Plan format**: 2", "1"),
        ("## Objective\n**Plan format**: 2", "1"),
        (
            "## Objective\n<!-- reviewed: YYYY-MM-DD @ <hash> -->\n**Plan format**: 2",
            "1",
        ),
        (
            (
                f"<!-- reviewed: 2026-12-05 @ {'0' * 40} -->\n"
                "**Plan format**: 2\n## Progress"
            ),
            "1",
        ),
        ("<!-- reviewed: YYYY-MM-DD @ <hash> -->\n**Plan format**: 2", "1"),
        (
            "**Plan format**: 2\n<!-- reviewed: YYYY-MM-DD @ <hash> -->\n**Plan format**: 3",
            "2",
        ),
        ("**Plan format:**\t002 \t", "2"),
        ("```\n**Plan format**: 2\n```", "2"),
        ("**Plan format**: " + "0" * 5000 + "2", "2"),
    ],
)
def test_plan_format_display(tmp_path: Path, body: str, expected: str) -> None:
    path = tmp_path / "20260101-feature-example.md"
    path.write_text(f"# Example\n\n{body}\n", encoding="utf-8")
    plan = G.parse_plan(path)
    assert plan.plan_format == expected

    template = (Path(G.__file__).parent / "plan-template.html").read_text(
        encoding="utf-8"
    )
    page = G.render_plan_page(plan, {plan.slug: plan}, "abc1234", template, "", "")
    assert f"<span>Plan format <code>{expected}</code></span>" in page
    assert "{{PLAN_FORMAT}}" not in page


def test_plan_format_changes_render_sha(tmp_path: Path) -> None:
    plan = G.Plan("example", tmp_path / "example.md", "# Example\n", "0" * 64)
    assert plan.plan_format == "1"
    assert (
        plan.compute_render_sha() != replace(plan, plan_format="2").compute_render_sha()
    )
