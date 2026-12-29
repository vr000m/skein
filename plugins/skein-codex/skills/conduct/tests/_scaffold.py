import subprocess
import sys
from dataclasses import dataclass, field
from pathlib import Path

from conduct.runner import TestResult


def assembled_skill() -> str:
    """SKILL.md with its split-out references expanded in place."""
    skill_file = Path(__file__).resolve().parents[1] / "SKILL.md"
    root = skill_file.parents[4]
    return subprocess.check_output(
        [sys.executable, root / "scripts/assemble-skill.py", skill_file],
        text=True,
    )


@dataclass
class StubTestRunner:
    queue: list[TestResult] = field(default_factory=list)
    calls: list[tuple[str, float]] = field(default_factory=list)
    working_dirs: list[Path] = field(default_factory=list)

    def __call__(self, cmd: str, timeout: float, cwd: Path) -> TestResult:
        self.calls.append((cmd, timeout))
        self.working_dirs.append(cwd)
        if not self.queue:
            raise AssertionError(f"test runner exhausted (cmd={cmd!r})")
        return self.queue.pop(0)
