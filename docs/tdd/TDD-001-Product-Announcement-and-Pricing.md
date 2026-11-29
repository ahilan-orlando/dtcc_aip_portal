# TDD-001: Product Announcement & Pricing (first slice)

| | |
|---|---|
| Status | Draft for review |
| Date | 28 Nov 2026 |
| Parent spec | `docs/MOP_Design_Spec_and_Dev_Plan.md` v0.3, §13 Phases 1-2 and §18 |
| Decisions | ADR-005 (two-step store, generic landing + purpose-built curated tables) |
| Scope | AIP 061 Security General Profile, 062 Security Announcement, 063 Security Contact, 060 Valuation; security xref; gates G4 and G5; publishing to SRPM |

> `⟦PLACEHOLDER-xx⟧` markers refer to the spec's placeholder list. Field-level AIP layouts (PLACEHOLDER-09) are not in the supplied PDFs, so parsers are **layout-driven** (§4.3) and the layout files are filled in when the DTCC data dictionary arrives.

---

## 1. Goals and non-goals

**Goals**
1. Product and price data from AIP reaches SRPM only after it passes a gate: G4 for products and announcements, G5 for prices.
2. Every AIP security is translated from the 16-byte NSCC Security Issue Number to the firm CUSIP / ISIN / SRPM id.
3. Ops has one place to review product changes, offering windows and daily prices, with a price coverage view before the valuation cut-off.
4. The ingestion and storage foundation is built so the later phases (positions, activity, settlement, orders) plug in with no rework.

**Non-goals for this slice**
- Orders (G1), activity and settlement (G2), position recon (G3). Their record types are **landed but not curated** (§5).
- Choosing the SRPM integration path. All three adapters are designed; one is built once SRPM decides (§8).
- An external vendor UI.

---

## 2. Context

```mermaid
flowchart LR
  AIP[DTCC AIP SFTP<br/>Records Output 0046<br/>PROD 02530046 / PSE 02980046] --> FETCH
  subgraph MOP-batch
    FETCH[Job 1 Fetch] --> LAND[Job 2 Land<br/>step 1 store]
    LAND --> CUR[Job 3 Curate<br/>step 2 store]
    CUR --> GATE[Case creation + checks]
    CUTOFF[Job 5 Price cut-off]
    RECON[Job 6 SRPM read-back]
  end
  subgraph MOP-service
    API[Gate Decision API]
    WF[Case workflow / maker-checker]
    OUT[Outbox relay - Job 4]
  end
  GATE --> WF
  UI[React Ops Portal] --> API --> WF
  WF --> OUT --> SRPM[(SRPM product catalog<br/>file / API / Kafka)]
  SRPM -. id lookup .-> CUR
  POS[Internal Positions API] -. held securities .-> CUR
  OBJ[(Object storage<br/>raw files)]
  FETCH --> OBJ
  ORA[(Oracle MOP schema)]
  LAND --> ORA
  CUR --> ORA
```

---

## 3. Components and code layout

One Maven multi-module repo, two deployables (`mop-service`, `mop-batch`) sharing modules. Java 25, Spring Boot, Spring Batch 5, Spring Modulith (or ArchUnit) to enforce module boundaries.

| Module | Contents | Deployed in |
|---|---|---|
| `mop-common` | Canonical model (Product, Announcement, Price, SecurityXref), ids, clock/calendar, problem types | both |
| `mop-aip-ingest` | SFTP fetch, file control, landing writer, layout-driven record parser, layout registry | batch |
| `mop-refdata` | Security xref, product versioning (SCD2), announcement, contact, G4 checks | both |
| `mop-pricing` | Price candidates, golden-price selection, G5 checks, tolerance bands, cut-off, coverage | both |
| `mop-gate-core` | Case, check result, decision, maker-checker, gate policy, audit, outbox (shared with later gates) | both |
| `mop-srpm-adapter` | `SrpmPublisher` port + `FileSrpmPublisher`, `RestSrpmPublisher`, `KafkaSrpmPublisher`, `SrpmLookup` | both |
| `mop-api` | Gate Decision API controllers (`/mop/v1`), generated from `specs/openapi/mop-v1.yaml` | service |
| `mop-ui` | React + TypeScript; client generated from the same OpenAPI file | static, behind gateway |

---

## 4. Batch design

All jobs use a Spring Batch `JobRepository` in Oracle (schema `MOP_BATCH`), so every run is restartable and visible. Singleton scheduling uses ShedLock on Oracle, so only one `mop-batch` instance runs a job at a time.

### 4.1 Schedule
AIP production output cycles (ET, Mon-Fri) `[AIP aip119]`: C1 06:10, C2 09:10, C3 11:10, C4 12:10, C5 14:10, C6 16:10, C7 17:10, C98 19:00; Saturday C98 05:10. Records Output is produced in **every** cycle.

| Job | Trigger | Purpose |
|---|---|---|
| **J1 `aipFetch`** | Each cycle + 10 min, then retry every 10 min up to +60 min | Pull Records Output files from SFTP |
| **J2 `aipLand`** | Chained after J1 (one run per file) | Step 1 store: validate file, split into records, land raw |
| **J3 `aipCurate`** | Chained after J2; also on demand ("re-parse") | Step 2 store: parse in-scope record types, curate, xref, create cases, run checks |
| **J4 `srpmRelease`** | Every 1 min (outbox relay); file adapter also at fixed extract times | Publish approved products / prices to SRPM |
| **J5 `priceCutoff`** | Daily at valuation cut-off ⟦PLACEHOLDER-13⟧ minus 30 min (warning) and at cut-off | Stale carry-forward, missing-price cases, final extract |
| **J6 `srpmReadback`** | Daily after SRPM load, ⟦time TBD⟧ | Confirm SRPM holds approved values; open mismatch cases |
| **J7 `priceCoverage`** | 07:00 ET and hourly to cut-off | Held-but-unpriced list from the Positions API (PLACEHOLDER-04) |
| **J8 `housekeeping`** | Nightly | Partition maintenance, landing purge, archive hand-off (spec §16) |

### 4.2 J1 Fetch
- Lists the SFTP inbox for the Records Output product id of the environment (PSE 02980046 in lower environments, PROD 02530046).
- Downloads to a temp area, computes SHA-256, and **writes the file unchanged to object storage** (§6.1) *before* any parsing.
- Inserts `mop_file_ingest` (unique on SHA-256, so a re-delivered file is detected and skipped).
- Alerts if no file has arrived by cycle + 60 min (FR-46).

### 4.3 J2 Land (store step 1)
- Reads the file line by line (`FlatFileItemReader`, chunk 1,000).
- Validates file control: header/trailer present, record counts match ⟦exact control fields per PLACEHOLDER-09⟧. A failed file control marks the file `CONTROL_FAILED`. Nothing is curated from that file, and Ops is alerted.
- Each record is written to the generic landing table `mop_aip_record` with: file id, line number, **record type** (the 3-digit AIP record code), raw text, received timestamp, business date, cycle, `curation_status`.
- `curation_status` is set from the layout registry: `PENDING` for in-scope types (060, 061, 062, 063), **`DEFERRED` for every other type** (050, 052, 005-007, 070-072, reminders…). Deferred records are kept, so later phases can curate history without re-fetching.
- Idempotency: unique key (`file_id`, `line_no`).

### 4.4 J3 Curate (store step 2)
- Reads `mop_aip_record` where `curation_status = 'PENDING'`, ordered by AIP processing group: **061 → 063/062 → 060**. This mirrors AIP's own group order, so a new product exists before its announcement or price is processed.
- **Layout-driven parser**: each record type has a layout file `specs/schemas/aip/<type>.yaml` (field name, start, length, type, required, code list). One generic `FixedWidthRecordParser` turns raw text into a typed map; a small per-type mapper turns that into the canonical object. A new record type needs a layout file plus a mapper, not a new parser.
- `layout_version` is stored on each curated row. When DTCC changes a layout, a new version is added and J3 can **re-parse** landed records from the raw text.
- Parse error on one record → that record goes `PARSE_FAILED` with the error, an `INGEST_EXCEPTION` case opens, and the rest of the file carries on.
- After parsing: xref resolution (§7) → curated write (§5.2) → case creation and G4/G5 checks → `curation_status = CURATED`.
- Chunk size 500, `faultTolerant()` with skip on `RecordParseException` (skips are logged as cases, never silently dropped).

### 4.5 J4 SRPM release
- Reads `mop_release_outbox` rows with target `SRPM_PRODUCT` / `SRPM_PRICE` and status `PENDING`, using `SELECT … FOR UPDATE SKIP LOCKED`.
- Calls the configured adapter (§8). Success → `SENT`; adapter ack → `CONFIRMED`. Failure → retry with back-off (1, 5, 15, 60 min), then `FAILED` with an Ops alert.
- File adapter: J4 groups pending price rows into one extract per scheduled time instead of sending one at a time.

### 4.6 J5 Price cut-off
At cut-off minus 30 min: warn on every held security without an approved price for today (coverage dashboard turns amber). At cut-off: for each held security still missing a price, write `mop_price_approved` with `status = STALE_CARRY_FORWARD` (the last approved value), queue it for SRPM, open or refresh a `PRICE_MISSING` case and alert supervisors. Approvals made after cut-off are released as corrections for the next valuation run.

### 4.7 Volumes and timing
| Item | Estimate (assumption, to be confirmed against PSE files) |
|---|---|
| Securities on AIP for the firm | hundreds to low thousands |
| 061/062/063 per day | tens to low hundreds |
| 060 per day | up to one per security per valuation date (daily NTR/BDC, monthly hedge funds), so roughly 500-3,000 |
| All landed records per day (all types) | ~5k-50k |
| J2 + J3 per file | well under 2 minutes at these volumes |

---

## 5. Database design (Oracle)

### 5.1 Layers
| Layer | Purpose | Tables | Retention (hot) |
|---|---|---|---|
| **L0 Raw file** | Exact bytes received | object storage, indexed by `mop_file_ingest` | file kept per archive policy (spec §16) |
| **L1 Landing (generic)** | One row per AIP record, every type | `mop_aip_record` | 90 days in Oracle, then partition drop (raw file remains the evidence) |
| **L2 Curated (purpose-built)** | Typed, validated business data for in-scope types | `mop_security`, `mop_security_identifier`, `mop_product_version`, `mop_announcement`, `mop_security_contact`, `mop_price_candidate` | per spec §16 (≥ 1 year hot) |
| **L3 Decisioned** | What Ops approved and what was sent to SRPM | `mop_price_approved`, plus shared `mop_case`, `mop_check_result`, `mop_decision`, `mop_release_outbox`, `mop_audit_log` (V1) | per spec §16 |

### 5.2 Curated tables (summary; DDL in `specs/db/migrations/V2__product_pricing.sql`)
| Table | Shape | Key points |
|---|---|---|
| `mop_security` | One row per AIP security (anchor) | Surrogate `security_id`; `security_kind` FUND / SERIES / ESCROW; `parent_security_id` for series and escrow links |
| `mop_security_identifier` | Identifier table (xref) | `id_type` (NSCC_SIN, SERIES_NSCC_SIN, CUSIP, ISIN, SRPM_ID, FUND_SECURITY_ISSUE_ID), `id_value`, `status`, `effective_from/to`, `source`. Unique active (`id_type`, `id_value`). New id types need no DDL. |
| `mop_product_version` | SCD type 2 history from 061 | Typed columns for tracked fields (name, security type, sub-type, currency, share class, minimums, AIP last-updated); `ext_attrs` JSON for the rest; `valid_from/to`, `is_current`; `published_to_srpm_ts` |
| `mop_announcement` | One row per 062 announcement version | `announcement_type` (14 Capital Call, 24 Series Creation, 25 Series Roll-up, subscription, redemption/tender, distribution…), start/end, trade/settle dates, series name, `ext_attrs` |
| `mop_security_contact` | 063 contacts | Contact type and details; reference only |
| `mop_price_candidate` | Every inbound price (time series) | `security_id`, `as_of_date`, `price_type` NAV/GNAV/HNAV, value NUMBER(20,8), currency, basis ACTUAL/ESTIMATED, source, `record_id` back to landing; interval-partitioned by `as_of_date` |
| `mop_price_approved` | Golden price | PK (`security_id`, `as_of_date`, `price_type`); status APPROVED / STALE_CARRY_FORWARD / RESTATED; decision id; SRPM sent/confirmed timestamps; interval-partitioned |
| `mop_price_tolerance` | Bands by product type or security | versioned, maker-checker |

### 5.3 Generic or purpose-built? (assessment)
| Criterion | Generic (one table / EAV or JSON for all) | Purpose-built (typed table per business entity) |
|---|---|---|
| Price maths, uniqueness, constraints | Weak: values in strings/JSON; uniqueness of (security, date, type) hard to enforce | **Strong**: NUMBER(20,8), PK, check constraints |
| Time-series queries (history, day-over-day %, coverage) | Slow, needs JSON functions and full scans | **Fast**: partition by `as_of_date`, local indexes |
| Product diffs and SCD history | Possible but every diff is custom JSON comparison | **Clear**: typed tracked columns, SCD2 |
| Adding a new AIP record type | **No DDL** | New table + migration |
| Re-parse when layouts change | **Raw text is enough** | Needs the raw text from somewhere |
| Evidence / audit of what was received | **Exact record kept** | Interpreted values only |
| Reporting and BI | Hard | **Easy** |

**Conclusion: use both, at different layers.**
- **Landing (L1) is generic**: one `mop_aip_record` table for every AIP record type. This is where the "unknown future types" cost is absorbed.
- **Product and Price (L2/L3) are purpose-built**, because pricing drives valuation and needs strict numeric types, uniqueness and fast time-series access. Product needs reliable diffs and history.
- **Two controlled generic elements inside the purpose-built tables**: the identifier table (new id types without DDL), and an `ext_attrs` JSON column on product and announcement for fields not yet promoted to columns. A field is promoted to a column when a check, a diff or SRPM needs it.
- Gate tables (case, check, decision, outbox, audit) stay generic across all gates. They describe the *workflow*, not the business data.

See **ADR-005** for the rule applied to future record and activity types.

### 5.4 Should the store be split into two steps? (evaluation)
| | Single step (parse straight into curated tables) | **Two steps (land raw, then curate)** |
|---|---|---|
| Bad record handling | One bad line can fail the whole file or be lost | Bad line isolated (`PARSE_FAILED`), rest of file proceeds |
| Layout change by DTCC | Re-fetch the file and re-run | **Re-parse from landing** with the new layout version |
| Future phases (050, 052, 070…) | Must re-fetch history, or parse everything now | **Already landed** as `DEFERRED`; curate when the phase starts |
| Evidence ("what exactly did AIP send?") | Only the file | Record-level raw text, searchable in SQL |
| File-arrival SLA vs parse problems | Coupled | Decoupled: the file is safe and counted even if parsing fails |
| Operational triage | Harder | Ops/support can query landed records by type, cycle, security |
| Cost | Fewer tables, one job | One more table and job; extra storage of ~10-30 MB/day, purged after 90 days |
| Latency | Lowest | Seconds more per file; irrelevant against cycle spacing of 1-2 hours |

**Recommendation: two steps.** The extra cost is small. The benefits are most of what makes the later phases cheap and the price data defensible. Step 1 (J2) must never reject data for business reasons; it only checks file integrity. All business validation happens in step 2 (J3) and the gates.

### 5.5 Partitioning, indexes, retention
- `mop_aip_record`: interval partition by `business_date` (monthly); local index on (`record_type`, `curation_status`); purge by dropping partitions older than 90 days (J8), after confirming the raw file is archived.
- `mop_price_candidate`, `mop_price_approved`: interval partition by `as_of_date` (monthly); local indexes on (`security_id`, `as_of_date`).
- `mop_product_version`: no partitioning needed (slowly changing); index on (`security_id`, `is_current`).
- Optimistic locking (`version`) on `mop_security_identifier`, `mop_price_approved`, `mop_case`.
- The app schema role has INSERT/SELECT only on audit and decision tables.

---

## 6. Storage

### 6.1 Object storage (raw files and extracts)
An S3-compatible store (the firm's standard on-prem object storage or a cloud bucket; to confirm with infrastructure).

| Bucket / prefix | Content | Retention |
|---|---|---|
| `mop-aip-inbound/{env}/{autorouteId}/{businessDate}/{cycle}/{fileName}` | Records Output files, byte-for-byte, plus a `.sha256` file | Hot 1 year; then the archive tier with object lock (spec §16) |
| `mop-srpm-outbound/{env}/{type}/{businessDate}/{extractId}.csv` | File-adapter extracts sent to SRPM, with control trailer | Same as above |
| `mop-archive/…` | Case bundles (spec §16) | 6 years WORM (assumption A9) |

- Server-side encryption with firm-managed keys; no public access; access by service identity only.
- In lower environments, a MinIO container stands in for object storage.

### 6.2 Oracle
Schema `MOP` (app data) and `MOP_BATCH` (Spring Batch metadata). Oracle Free 23ai container for local and CI testing (Testcontainers). Flyway migrations from `specs/db/migrations`.

### 6.3 Sizing (first year, estimate)
| Store | Estimate |
|---|---|
| Raw files | ~5-50 MB/day → ≤ 15 GB/year |
| `mop_aip_record` (90-day window) | ≤ 5 GB |
| Curated product + price (1 year) | < 2 GB |
| Gate tables for G4/G5 | < 1 GB |

---

## 7. Security xref resolution
Order, run in J3 for every in-scope record:
1. Active `mop_security_identifier` row for (`NSCC_SIN` or `SERIES_NSCC_SIN`, value) → firm `security_id`.
2. Not found → `SrpmLookup` by NSCC id ⟦PLACEHOLDER-12⟧. If it returns a CUSIP/ISIN, create identifier rows with `source = SRPM_LOOKUP`, status ACTIVE.
3. Still not found → create `mop_security` with status `UNRESOLVED`, store the NSCC id, open an `XREF_UNRESOLVED` case (G4). The record stays curated, but its cases are blocked by check G4-01 / G5-01.
4. When Ops activates a mapping (maker-checker), J3 **re-runs the checks** for every open case on that security.

The NSCC id is NSCC-assigned (NSCC is the AIP security master), so it is stable. It is sent to SRPM on every message as an informational field (spec §18.3).

---

## 8. SRPM integration

Port:
```java
public interface SrpmPublisher {
    PublishResult publishProduct(ProductRelease release);   // product version or announcement
    PublishResult publishPrice(PriceRelease release);       // approved / stale / restated price
}
public interface SrpmLookup {
    Optional<SrpmSecurityRef> findByNsccSin(String nsccSin);
    Optional<SrpmPrice> currentPrice(String srpmProductId, LocalDate asOf);   // for read-back
}
```
Adapter chosen by configuration: `mop.srpm.product.adapter` and `mop.srpm.price.adapter` = `FILE | API | KAFKA`.

| Adapter | Behaviour |
|---|---|
| FILE | J4 writes a CSV extract to object storage and the SRPM drop location (SFTP/share) at scheduled times and at cut-off. Price extract columns (proposal): `srpm_product_id, cusip, isin, nscc_sin, series_nscc_sin, as_of_date, price_type, price, currency, basis, status, mop_decision_id`. Trailer: row count and price checksum. SRPM ack file or read-back confirms. |
| API | REST per item or batch with `Idempotency-Key = caseId:decisionId`; synchronous ack. |
| KAFKA | `mop.product.released`, `mop.price.released` (see `specs/asyncapi/mop-events.yaml`), key = security id so a security's prices stay in order. |

In every case, J6 read-back compares SRPM with `mop_price_approved` and current `mop_product_version`. Any mismatch opens a case.

---

## 9. Gate behaviour (summary)
Rules are as in `specs/rules/catalogue.yaml` (G4-01…08, G5-01…10) and the acceptance criteria in `specs/features/g4_*.feature`, `g5_*.feature`.

| Case type | Created by | Default policy |
|---|---|---|
| `XREF_UNRESOLVED` | J3 | MANUAL, checker required |
| `PRODUCT_NEW` | J3 (061, no current version) | MANUAL, checker required |
| `PRODUCT_UPDATE` | J3 (061 with tracked-field diff) | MANUAL; changes only in `ext_attrs` are AUTO_IF_CLEAN |
| `ANNOUNCEMENT` | J3 (062) | MANUAL |
| `PRICE` | J3 (060) | Shadow first; then AUTO_IF_CLEAN for ACTUAL, within band, corroborated |
| `PRICE_RESTATEMENT` | J3 (back-dated, or actual replacing estimated) | MANUAL, checker required, impact preview |
| `PRICE_MISSING` / `PRICE_STALE` | J5 / J7 | Alert; resolves when a price is approved |
| `INGEST_EXCEPTION` | J2 / J3 | MANUAL (support) |

---

## 10. API and UI (slice)
API operations used (from `specs/openapi/mop-v1.yaml`): `listCases`, `getCase`, `claimCase`, `decideCase`, `searchSecurityXref`, `proposeSecurityXref`, `listPrices`, `getPriceCoverage`, `getPriceImpact`, `getDashboard`. To add: `GET /securities/{id}` (product versions, announcements, contacts, identifiers) and `GET /aip/files?date=`.

| Screen | Purpose |
|---|---|
| Product queue + product diff | Review PRODUCT_NEW / PRODUCT_UPDATE, field-by-field diff vs current version / SRPM |
| Announcement calendar | Open windows by security and type, with conflicts flagged |
| Security xref | Search by any id, propose and approve mappings |
| Price review grid | Today's candidates: prior price, % change, band, basis, corroboration, held market value; sorted by exposure |
| Price coverage dashboard | % of held securities priced, stale/missing by age, minutes to cut-off |
| AIP file monitor | Files per cycle, counts, control status, parse failures |

---

## 11. Non-functional
| Area | Target |
|---|---|
| File to cases | < 5 min after file arrival |
| Price release | Every approved price at SRPM before cut-off minus 15 min |
| Restartability | Any job restartable from the last committed chunk |
| Observability | Metrics: files received per cycle, records landed / curated / failed per type, xref unresolved count, price coverage %, auto-approve rate, SRPM release lag, read-back mismatches. OpenTelemetry traces J1→J4 |
| Security | Service identities for SFTP, object storage, SRPM; secrets in vault; OIDC for UI; maker ≠ checker |

---

## 12. Testing
- **Parser**: golden-file tests per record type from PSE files ⟦once available⟧; until then, synthetic fixtures generated from the layout YAML.
- **Batch**: `@SpringBatchTest` for J1-J5 with Testcontainers (Oracle Free, MinIO, SFTP).
- **Gates**: Cucumber runs `specs/features/g4_product_announcement.feature` and `g5_pricing.feature`.
- **SRPM**: contract tests per adapter against an SRPM stub (WireMock / embedded Kafka / file drop).
- **Shadow run**: 2 weeks comparing MOP approved prices with what SRPM holds today (spec §13 Phase 2).

---

## 13. Delivery (this slice, about 10-12 weeks)
| Sprint (2 wks) | Deliverable |
|---|---|
| S1 | Repo modules, Oracle + MinIO + SFTP in docker-compose, Flyway V1/V2, J1 Fetch + J2 Land with file control, AIP file monitor screen |
| S2 | Layout registry + generic parser, 061/062/063 mappers, security + identifier tables, SRPM lookup stub, XREF case and screen |
| S3 | G4 checks, product versions and diff, announcement calendar, SRPM product adapter (first chosen path), J4 release |
| S4 | 060 mapper, price candidates, G5 checks, golden-price rules, price review grid |
| S5 | Coverage (J7), cut-off (J5), restatement impact, read-back (J6), shadow run starts |
| S6 | Shadow-run fixes, auto-approve policy, UAT, production readiness |

## 14. Open items
1. AIP layouts for 060-063 (PLACEHOLDER-09): blocks real parsing; synthetic fixtures until then.
2. SRPM path and lookup (PLACEHOLDER-10/11/12).
3. Valuation cut-off time (PLACEHOLDER-13) and how the held-securities list is obtained (Positions API, PLACEHOLDER-04, or SRPM).
4. Object storage platform and the SFTP drop for the SRPM file adapter.
5. Series modelling in SRPM (separate products or children of the parent).
