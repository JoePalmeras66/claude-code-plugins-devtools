package com.example.demo;

import org.junit.jupiter.api.Test;
import org.junit.jupiter.api.condition.EnabledIfEnvironmentVariable;

import static org.junit.jupiter.api.Assertions.assertEquals;

@EnabledIfEnvironmentVariable(named = "ISSUE_WORKFLOW_FIXTURE_FAIL", matches = "1")
class IntentionalFailureTest {

    @Test
    void failsIntentionally() {
        assertEquals(1, 2, "intentional fixture failure");
    }
}
