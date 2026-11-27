@G3
Feature: G3 Position Reconciliation Gate

  @FR-30 @FR-31
  Scenario: Matching positions reconcile automatically
    Given AIP 052 reports account "A123" security "NSCC0001" quantity 1000.0000
    And the internal Positions API reports quantity 1000.0000
    When the 052 file is processed
    Then the recon result is "MATCHED" and no case is opened

  @FR-31 @FR-32
  Scenario: Quantity break opens a case
    Given AIP 052 reports quantity 1000.0000 and internal reports 950.0000
    When the 052 file is processed
    Then a "POSITION_BREAK" case is opened with check "G3-01" "FAIL"

  @FR-32
  Scenario: Break explained by open activity is tagged as timing
    Given a quantity break of 50.0000 for account "A123" security "NSCC0001"
    And an open G2 case for the same account and security with 50.0000 shares
    When the recon runs
    Then the break is tagged "TIMING" and linked to the G2 case
