package com.example.demo;

import org.junit.jupiter.api.Assertions;
import org.junit.jupiter.api.Assumptions;
import org.junit.jupiter.api.Test;

class IntentionalFailureTest {

    @Test
    void intentionalFailure() {
        // Keep the fixture passing unless the failure case is explicitly enabled.
        Assumptions.assumeTrue("1".equals(System.getenv("ISSUE_WORKFLOW_FIXTURE_FAIL")),
                "Set ISSUE_WORKFLOW_FIXTURE_FAIL=1 to enable this failure");
        Assertions.fail("intentional failure for the issue-workflow fixture");
    }
}
