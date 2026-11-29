# DTCC AIP Middle-Office Portal (MOP)

A middle-office gating portal for ALT orders. It gives Operations a single view across CAIS, DTCC AIP activity and positions, the internal Trade System and Books & Records. Ops can **approve each item before** downstream systems create, complete or reconcile it.

> Status: **plan and specs only.** No application code yet. This repo follows a *spec-first* approach: contracts, rules and acceptance criteria are written under `specs/` before any code.

## The three gates

| Gate | Checks | Releases |
|---|---|---|
| **G1 Order Intake** | CAIS create / cancel / NIGO events | Pending Trade Order creation / cancellation |
| **G2 Activity & Settlement** | AIP 050 / 007 / 070 records | B&R order completion; AIP 054 Ack / 055 Reject |
| **G3 Position Recon** | AIP 052 vs internal Positions vs B&R | Accepted position or break ticket |
| **G4 Product & Announcement** | AIP 061 / 062 / 063 vs SRPM product catalog | Product create/update and offering windows to SRPM |
| **G5 Pricing** (key control) | AIP 060 Valuation + corroborating evidence | Approved daily NAV to SRPM, which drives position valuation |

All gates key on the firm CUSIP / ISIN through a **security xref** that translates AIP's 16-byte NSCC Security Issue Number (spec §18.3).

## Repository layout

```
docs/
  MOP_Design_Spec_and_Dev_Plan.md   design spec, dev plan, archival, scale path
  diagrams/MOP_Component_Diagram.drawio
  adr/                              architecture decision records
  tdd/TDD-001-AIP-Generic-Store.md                  Feature 1: fetch and land every AIP record (generic store)
  tdd/TDD-002-Product-and-Pricing-Curation.md       Feature 2: product and price curation, G4 / G5 gates, SRPM
  tdd/img/                                          rendered diagrams (PNG) for viewers without Mermaid
specs/
  openapi/mop-v1.yaml               Gate Decision API (public contract for UI and future vendor)
  asyncapi/mop-events.yaml          inbound CAIS + outbound MOP events
  schemas/canonical/                canonical Order / Activity / Position / Case schemas
  reference/aip-activity-types.csv  AIP 050 type codes → flow class / MOP category
  rules/catalogue.yaml              G1 / G2 / G3 check catalogue
  features/*.feature                Gherkin acceptance criteria, tagged by FR id
  db/migrations/                    Oracle DDL (Flyway)
  placeholders/README.md            inputs still to be supplied
  fixtures/                         golden files (AIP, CAIS) – to come
```

## Planned stack
Java 25 / Spring Boot (modular monolith) · Spring Batch · Kafka · Oracle · React + TypeScript.

## Inputs still needed
See [`specs/placeholders/README.md`](specs/placeholders/README.md): the CAIS order event format, the internal Pending Orders, Positions, Trade Order and B&R APIs, the DTCC AIP data dictionary record layouts, the SRPM product and pricing interfaces, the identifier translation source and the valuation cut-off.

## Delivery order
The build follows the AIP record processing groups, so reference data comes first (spec §13):

0. **Generic AIP store**: fetch and land every record (Feature 1, TDD-001)
1. Security xref + **G4 Product & Announcement** (AIP 061 / 062 / 063) (Feature 2, TDD-002)
2. **G5 Pricing** (AIP 060) (Feature 2, TDD-002)
3. **G3 Position Recon** (AIP 052, valued with approved prices)
4. **G2 Activity & Settlement** (AIP 050 / 070)
5. **G1 Order Intake** (CAIS orders)

## Next steps
1. Fill in the placeholders and confirm the assumptions (spec §15). Product and pricing inputs come first (PLACEHOLDER-09 to 13).
2. Feature 1: generic AIP store (TDD-001), then Feature 2: product and pricing (TDD-002).
