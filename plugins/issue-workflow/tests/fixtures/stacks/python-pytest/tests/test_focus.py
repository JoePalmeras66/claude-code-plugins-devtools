import os
from pathlib import Path

import pytest

from calc.ops import add


def record_node(request):
    marker = os.environ.get("ISSUE_WORKFLOW_FIXTURE_MARKER")
    if marker:
        with Path(marker).open("a", encoding="utf-8") as output:
            output.write(f"{request.node.nodeid}\n")


@pytest.mark.parametrize(
    "a,b,expected",
    [(2, 3, 5), (0, 0, 0)],
    ids=["2-3-5", "0-0-0"],
)
def test_add_param(a, b, expected, request):
    record_node(request)
    assert add(a, b) == expected


class TestOps:
    def test_add_method(self, request):
        record_node(request)
        assert add(2, 3) == 5

    def test_marker(self, request):
        record_node(request)
        assert add(0, 0) == 0


def test_not_selected(request):
    record_node(request)
    assert add(2, 3) == 5
