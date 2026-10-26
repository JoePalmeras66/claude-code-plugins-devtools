import os

import pytest

from calc.ops import add


def test_add_handles_zero():
    assert add(0, 3) == 3


@pytest.mark.skipif(
    os.environ.get("ISSUE_WORKFLOW_FIXTURE_FAIL") != "1",
    reason="intentional failure disabled",
)
def test_intentional_failure():
    assert False, "intentional failure"
