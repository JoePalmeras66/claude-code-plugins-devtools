// Skipped unless ISSUE_WORKFLOW_FIXTURE_FAIL=1.
const run = process.env.ISSUE_WORKFLOW_FIXTURE_FAIL === '1' ? test : test.skip;

run('intentional failure', () => {
  expect(1 + 1).toBe(3);
});
