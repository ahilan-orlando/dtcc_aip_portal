@G1
Feature: G1 Order Intake Gate
  CAIS order events are held until Ops approves them. Only then does the Trade Order API create or cancel the pending trade.

  Background:
    Given gate "G1" policy for "ORDER_CREATE" is "MANUAL" with checker required above 1000000.00

  @FR-10 @FR-12
  Scenario: Clean create waits for approval
    Given account "A123" is open in Books and Records
    And security "NSCC0001" is on the approved ALT shelf
    When CAIS event "E1" ORDER_CREATED arrives for order "C-1" account "A123" security "NSCC0001" amount 50000.00
    Then a G1 case is created in state "PENDING_REVIEW" and marked clean
    And nothing is published to "mop.order.released"

  @FR-14
  Scenario: Approval releases the create
    Given a clean G1 case for CAIS order "C-1" in state "PENDING_REVIEW"
    When user "maker1" approves it
    Then a message for "C-1" is published to "mop.order.released" with idempotency key "<caseId>:<decisionId>"
    And the case moves to "RELEASED"

  @FR-40
  Scenario: Large order needs a different checker
    Given a clean G1 case for CAIS order "C-2" amount 2500000.00
    When user "maker1" approves it
    Then the case moves to "PENDING_CHECKER"
    And user "maker1" cannot approve it as checker

  @FR-15
  Scenario: Cancel supersedes an unreleased create
    Given a G1 case for CAIS order "C-3" in state "PENDING_REVIEW"
    When CAIS event ORDER_CANCELLED arrives for order "C-3"
    Then the create case moves to "SUPERSEDED"
    And nothing for "C-3" is ever published to "mop.order.released"

  @FR-10
  Scenario: Duplicate event is ignored
    Given CAIS event "E1" has already been processed
    When CAIS event "E1" arrives again
    Then no new case is created
