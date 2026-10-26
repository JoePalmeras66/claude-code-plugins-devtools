#[test]
fn intentional_failure() {
    if std::env::var("ISSUE_WORKFLOW_FIXTURE_FAIL").as_deref() == Ok("1") {
        panic!("intentional failure: ISSUE_WORKFLOW_FIXTURE_FAIL=1");
    }
}
