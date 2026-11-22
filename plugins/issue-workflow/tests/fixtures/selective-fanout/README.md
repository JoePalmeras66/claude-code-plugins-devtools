# Issue #395 selective fanout fixture

`inventory-2526747.json` is a byte copy of `plugins/issue-workflow/tests/inventory/test-inventory.json` at commit `2526747`, the verification base for #395. `issue-395-changes.txt` contains the five modified paths from commit `573a816`.

Regenerate from the repository root:

```sh
git show 2526747:plugins/issue-workflow/tests/inventory/test-inventory.json > plugins/issue-workflow/tests/fixtures/selective-fanout/inventory-2526747.json
git show 573a816 --format= --name-status | awk '$1 == "M" { print "M " $2 }' > plugins/issue-workflow/tests/fixtures/selective-fanout/issue-395-changes.txt
```

Expected selection: 72 of 80 tests.
