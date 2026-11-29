@G5
Feature: G5 Pricing Gate
  The approved price drives daily position valuation, so no AIP price reaches SRPM without passing this gate.

  Background:
    Given security "12345A105" is a daily-priced NTR with tolerance band 3.0 percent
    And its last approved NAV is 10.00 as of 2026-12-01

  Scenario: Clean actual NAV is auto-approved under policy
    Given gate "G5" policy for "PRICE" is "AUTO_IF_CLEAN"
    When AIP 060 delivers an ACTUAL NAV of 10.12 for 2026-12-02
    Then checks "G5-01", "G5-02" and "G5-03" pass
    And the price is approved by "SYSTEM_POLICY" and released to SRPM before the cut-off

  Scenario: Move outside the band goes to review
    When AIP 060 delivers an ACTUAL NAV of 10.80 for 2026-12-02
    Then check "G5-02" is "FAIL" with change 8.0 percent
    And a "PRICE" case is "PENDING_REVIEW" showing held market value for the security

  Scenario: Estimated price is flagged
    When AIP 060 delivers an ESTIMATED NAV of 10.05 for 2026-12-02
    Then check "G5-05" warns "ESTIMATED"

  Scenario: Actual replaces estimated as a restatement
    Given an approved ESTIMATED NAV of 10.05 for 2026-12-02
    When AIP 060 delivers an ACTUAL NAV of 10.02 for 2026-12-02
    Then a "PRICE_RESTATEMENT" case shows the accounts affected and the change in market value
    And it needs a checker who is not the maker

  Scenario: No price by cut-off carries forward and alerts
    Given no approved price exists for "12345A105" for 2026-12-02
    And security "12345A105" has open positions
    When the valuation cut-off passes
    Then SRPM receives NAV 10.00 for 2026-12-02 with status "STALE_CARRY_FORWARD"
    And a "PRICE_MISSING" case is open and supervisors are alerted

  Scenario: Corroboration with the position file
    Given AIP 052 for 2026-12-02 implies a price of 10.11 for "12345A105"
    When AIP 060 delivers an ACTUAL NAV of 10.12 for 2026-12-02
    Then check "G5-06" passes

  Scenario Outline: Same release through any SRPM adapter
    Given the SRPM pricing adapter is "<adapter>"
    When a price for "12345A105" is approved
    Then exactly one outbox entry with an idempotency key is created
    And the SRPM read-back reconciliation confirms the price
    Examples:
      | adapter |
      | FILE    |
      | API     |
      | KAFKA   |
