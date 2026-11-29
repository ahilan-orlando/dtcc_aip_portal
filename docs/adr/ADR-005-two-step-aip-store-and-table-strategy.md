# ADR-005: Two-step AIP store, generic landing and purpose-built curated tables

- Status: Proposed
- Date: 2026-11-28
- Context documents: `docs/tdd/TDD-001-AIP-Generic-Store.md` (Feature 1, step 1), `docs/tdd/TDD-002-Product-and-Pricing-Curation.md` §7 (Feature 2, step 2); spec v0.3 §13 and §18

## Context
We are starting small, with product announcements (AIP 061/062/063) and pricing (AIP 060). We already know which record and activity types come next (spec §13):

| Phase | AIP records | Variety |
|---|---|---|
| Now | 061 Security General Profile, 062 Security Announcement, 063 Security Contact, 060 Valuation | 4 record types |
| G3 | 052 Position | 1 record type |
| G2 | 050 Activity & Distribution, with **69 activity transaction types** (see `specs/reference/aip-activity-types.csv`; 27 pass-through, 40 response-required when settling, 72 and 74 TBD); 054/055/056 responses; 070/071/072 settlement; 104/105 reminders | many codes, one record type |
| G1 and order lifecycle | 001/002/005/006/007/008/009/010/011, 025/026/027 registration, 018 exchange, 042 contract note, 082/083/085/108 reminders | ~20 record types |
| Later (not planned yet) | 051 Commission, 201-206 Account Transfer, E-Doc, Document Transfer | further types |

Every Records Output file mixes all of these. Two questions need an answer before we build:
1. Do we store AIP data in one step (parse straight into business tables) or two (land raw, then curate)?
2. Are business tables generic (one shape for all record types) or purpose-built (one shape per business entity)?

## Decision

### 1. Store in two steps, delivered as two features
- **Step 1, Land**: every AIP record of every type is stored as received in one **generic** table, `mop_aip_record` (file id, line number, record type, raw text, business date, cycle, `curation_status`). The raw file is kept in object storage. Step 1 checks only file integrity, never business rules.
- Step 1 is delivered first, on its own, as **Feature 1** (TDD-001). It goes live before any parsing exists.
- **Step 2, Curate** (**Feature 2**, TDD-002): record types that a live gate needs are parsed by a layout-driven parser into **purpose-built** tables. All other types stay `DEFERRED` in landing until their phase starts.

### 2. Purpose-built curated tables, with two controlled generic parts
- Curated tables are designed per **business entity**: security, product version, announcement, contact, price candidate, approved price. Later: activity, position, settlement, order event.
- Inside those tables, two parts stay generic:
  - an **identifier table** (`mop_security_identifier`: id type + value), so new identifier types (NSCC SIN, series NSCC SIN, CUSIP, ISIN, SRPM id, others) need no DDL;
  - an **`ext_attrs` JSON column** for record fields not yet needed as columns.
- Workflow tables (case, check result, decision, outbox, audit) are shared by all gates and stay generic.

### 3. Rules for adding new record and activity types
1. **Land first, always.** A new AIP record type is landed automatically (`DEFERRED`) with no code change beyond a layout registry entry.
2. **Promote when gated.** A record type gets curated (layout file + mapper + table) only when a gate or report needs it.
3. **One table per record family, not per code.** All 69 activity types of record 050 share one `mop_aip_activity` table. The activity type code is a column, and behaviour (pass-through vs response-required, MOP category, gate routing) comes from the reference table `mop_ref_aip_activity_type`, not from separate tables or code branches per type. The same applies to settlement (070/071/072 → one table plus trailers), reminders (one table) and order lifecycle records (one order-event table keyed by record type).
4. **Promote a field to a column when** a check, diff, match, index or downstream consumer needs it. Until then it lives in `ext_attrs`.
5. **Version every layout.** Each curated row stores `layout_version`; when DTCC changes a layout, re-parse from landing.
6. **Time series get partitioning from day one** (prices, positions, activity by business/as-of date).

## Alternatives considered
| Option | Why not chosen |
|---|---|
| A. Single step, parse into purpose-built tables only | Bad records can fail whole files; history for later phases would need re-fetching; no record-level evidence; layout changes need re-ingest |
| B. Fully generic (one JSON/EAV store for everything, including price) | Pricing drives valuation and needs strict numeric types, uniqueness per (security, date, price type) and fast time-series queries; product needs reliable diffs and history. Generic storage makes those slow and error-prone |
| C. Table per activity type (e.g. 69 activity tables) | Many near-identical tables and code paths; behaviour differences are data (reference table), not structure |
| D. Land in Kafka only (no landing table) | Kafka retention is not evidence and is awkward to query for Ops triage; still useful later as a feed, not as the store |

## Consequences
- One extra table and batch job (J2) and about 10-30 MB/day of landing data, purged after 90 days (raw files stay archived).
- Later phases (positions, activity, settlement, orders) start with history already landed, and add one curated table per record family.
- The reference table becomes a controlled artefact: adding or re-classifying an activity type is a reviewed data change (maker-checker), not a code release.
- Parsers depend on layout files from the DTCC data dictionary (PLACEHOLDER-09). Synthetic fixtures are used until they arrive.

## Review triggers
Revisit if daily landed volume exceeds ~500k records, if DTCC moves AIP output to a non-file format (e.g. API/messaging), or if SRPM becomes the system of record for the identifier mapping.
