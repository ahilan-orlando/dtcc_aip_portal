@G2
Feature: G2 Activity & Settlement Gate
  AIP activity is matched to the pending Trade Order and approved before B&R completion. For response-required settling types, the approval sends the AIP 054 acknowledgement and a rejection sends a 055.

  @FR-24 @FR-21
  Scenario: Response-required capital call approved and acknowledged
    Given a released Trade Order for account "A123" security "NSCC0001" type CAPITAL_CALL amount 250000.00
    And AIP file "02530046" cycle "C3" contains a 050 with type 53, settlement indicator 1, debit firm, amount 250000.00
    When the G2 case is created
    Then check "G2-01" is "PASS" and the case is "PENDING_REVIEW"
    When user "maker1" approves and user "checker1" approves
    Then an outbox entry to "BR_COMPLETION" is created
    And a 054 Activity Acknowledgement is queued for the next firm input transmission

  @FR-24
  Scenario: Rejection sends 055 and nothing is booked
    Given a G2 case for a response-required settling 050 in state "PENDING_REVIEW"
    When user "maker1" rejects it with reason "AMOUNT_MISMATCH"
    Then a 055 Activity Reject is queued
    And no outbox entry to "BR_COMPLETION" exists

  @FR-26
  Scenario: Pass-through debit is flagged as moving money without a response
    Given AIP delivers a 050 with type 02, settlement indicator 1
    When the G2 case is created
    Then the case is flagged "MONEY_MOVES_WITHOUT_RESPONSE"
    And its SLA is due before the settlement date

  @FR-22
  Scenario: Unmatched activity raises an exception
    Given no pending Trade Order exists for account "A999"
    When AIP delivers a 050 for account "A999"
    Then an "UNMATCHED_ACTIVITY" case is created with check "G2-01" "FAIL"

  @FR-25
  Scenario: Acknowledgement deadline escalates
    Given a response-required G2 case received in cycle "C3" today
    When the time reaches the amber threshold before the next AIP business day C1
    Then the case SLA risk is "AMBER" and supervisors are notified
