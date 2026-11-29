@G4
Feature: G4 Product & Announcement Gate
  AIP security reference data (061 / 062 / 063) reaches the SRPM product catalog only after Ops approves it.
  Every AIP id is translated to the firm CUSIP / ISIN first.

  @XREF
  Scenario: Unknown AIP id opens an xref case and holds dependent records
    Given no xref exists for NSCC Security Issue Number "0000ABCD12345678"
    And the SRPM lookup returns no match
    When a 061 Security General Profile arrives for "0000ABCD12345678"
    Then an "XREF_UNRESOLVED" case is opened with check "G4-01" "FAIL"
    And any G1, G2, G3 or G5 record for that id is held until the xref is active

  @XREF
  Scenario: Ops maps the id with maker-checker and held records re-run
    Given an open "XREF_UNRESOLVED" case for "0000ABCD12345678"
    When user "maker1" proposes CUSIP "12345A105" and ISIN "US12345A1059"
    And user "checker1" approves the mapping
    Then the xref becomes "ACTIVE"
    And held records for "0000ABCD12345678" are re-checked

  Scenario: Product update shows a field diff and publishes on approval
    Given security "12345A105" exists in SRPM with minimum investment 25000
    When a 061 with a newer Last Updated arrives with minimum investment 50000
    Then a "PRODUCT_UPDATE" case shows the diff "minimumInvestment: 25000 -> 50000"
    When user "maker1" approves it
    Then a product update is released to SRPM through the configured adapter

  Scenario: Announcement window feeds order intake
    Given a 062 Security Announcement opens a subscription window for "12345A105" from 2026-12-01 to 2026-12-31
    When the "ANNOUNCEMENT" case is approved
    Then the window is published to SRPM
    And G1 check "G1-05" passes for a CAIS subscription on 2026-12-10
    And G1 check "G1-05" warns for a CAIS subscription on 2027-01-05

  Scenario: Invalid announcement dates are blocked
    When a 062 arrives with start date 2026-12-31 and end date 2026-12-01
    Then check "G4-05" is "FAIL" and nothing is released
