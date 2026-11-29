# Inputs still to be supplied

Each item matches a `⟦PLACEHOLDER-xx⟧` marker in `docs/MOP_Design_Spec_and_Dev_Plan.md`. When an input arrives, add it under `specs/` and update the canonical mapping. Then remove the placeholder.

| ID | Item | Target location | Status |
|---|---|---|---|
| 01 | CAIS order event format (create, cancel, NIGO) | `specs/asyncapi/` + `specs/fixtures/cais/` | Pending |
| 02 | Internal Pending ALT Orders API | `specs/external/pending-orders.yaml` | Pending |
| 03 | Trade Order create/cancel API (current consumer contract) | `specs/external/trade-order.yaml` | Pending |
| 04 | Internal ALT Positions API | `specs/external/positions.yaml` | Pending |
| 05 | Books & Records interfaces (account master, trade lookup, completion, adjustment) | `specs/external/books-records.yaml` | Pending |
| 06 | CAIS write-back / notification API (if any) | `specs/external/cais-writeback.yaml` | Pending |
| 07 | Investor eligibility / suitability data source | TBD | Pending |
| 08 | Cash / funding availability source | TBD | Pending |
| 09 | DTCC AIP Data Dictionary record layouts (050, 052, 007, 070-072, 054, 055, 060, 061, 062, 063, 064) | `specs/schemas/aip/` | Pending |
| 10 | SRPM product interface (file extract / API / Kafka) | `specs/external/srpm-product.*` | Pending |
| 11 | SRPM pricing interface (file extract / API / Kafka) | `specs/external/srpm-pricing.*` | Pending |
| 12 | Identifier translation source (NSCC Security Issue Number → CUSIP / ISIN) | `specs/external/security-master.*` | Pending |
| 13 | Daily valuation batch schedule and price cut-off time | `specs/rules/catalogue.yaml` (G5 params) | Pending |
