from dataclasses import dataclass, field
from pathlib import Path

from conduct.runner import TestResult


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
