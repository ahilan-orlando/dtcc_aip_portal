# TDD-002: Feature 2, Product & Pricing curation and gates

| | |
|---|---|
| Status | Draft for review |
| Date | 28 Nov 2026 |
| Parent spec | `docs/MOP_Design_Spec_and_Dev_Plan.md` v0.3, §13 Phases 1-2 and §18 |
| Depends on | **TDD-001 Feature 1: AIP Generic Store** (fetch, raw files, generic landing) |
| Decisions | ADR-005 (two-step store, generic landing + purpose-built curated tables) |
| Scope | Curate AIP 061 Security General Profile, 062 Security Announcement, 063 Security Contact and 060 Valuation from the generic store into purpose-built tables; security xref; gates G4 and G5; publishing to SRPM |

> `⟦PLACEHOLDER-xx⟧` markers refer to the spec's placeholder list. Field-level AIP layouts (PLACEHOLDER-09) are not in the supplied PDFs, so parsers are **layout-driven** (§6.2) and the layout files are filled in when the DTCC data dictionary arrives.

---

## 1. Goals and non-goals

**Goals**
1. Product and price data from AIP reaches SRPM only after it passes a gate: G4 for products and announcements, G5 for prices.
2. Every AIP security is translated from the 16-byte NSCC Security Issue Number to the firm CUSIP / ISIN / SRPM id.
3. Ops has one place to review product changes, offering windows and daily prices, with a price coverage view before the valuation cut-off.

**Non-goals**
- Fetching and landing files (Feature 1, TDD-001).
- Orders (G1), activity and settlement (G2), position recon (G3). Their records stay `DEFERRED` in the generic store.
- Choosing the SRPM path. All three adapters are designed; one is built once SRPM decides (§9).

---

## 2. AIP sequencing and timing for product and price

### 2.1 Order of processing
AIP processes record groups in order (DTCC AIP Implementation Guide, "Processing Orders of Records"): **Group 1** 061 → **Group 2** 062, 063 → **Group 3** 060 (with 052, 050) → **Group 4** orders. J3 curates in the same order: by business date, then cycle, then group, then line. Within a file, a new fund's 061 is always handled before its 062/063, and those before its 060.

AIP needs a cache refresh after a 061/062/063 update, so a change processed in one cycle is only validated against from the next cycle. MOP follows the same principle: an approved product or window change applies to records curated after the approval, not to records already checked.

If a 060 arrives for a security MOP does not yet know (for example, the 061 came before Feature 2 went live and was not back-filled), the price is held under an `XREF_UNRESOLVED` case and re-checked automatically once the security is mapped (§8).

### 2.2 Pricing day (production, ET)
```mermaid
gantt
    title Pricing day: AIP cycles, MOP jobs and SRPM cut-off (ET, illustrative)
    dateFormat HH:mm
    axisFormat %H:%M
    section AIP Records Output (060, 061-063 can arrive in any cycle)
    C1  :milestone, 06:10, 0m
    C2  :milestone, 09:10, 0m
    C3  :milestone, 11:10, 0m
    C4  :milestone, 12:10, 0m
    C5  :milestone, 14:10, 0m
    C6  :milestone, 16:10, 0m
    C7  :milestone, 17:10, 0m
    C98 :milestone, 19:00, 0m
    section MOP Feature 1 (fetch + land)
    after each cycle, +10 to +60 min :active, 06:20, 820m
    section MOP Feature 2
    J3 curate + G4/G5 checks after each landing :06:25, 815m
    J7 coverage (7 AM then hourly)           :07:00, 660m
    Ops price review                             :crit, 07:00, 630m
    J5 cut-off warning (cut-off minus 30 min)    :milestone, 17:30, 0m
    J5 valuation cut-off (TBD, PLACEHOLDER-13)   :milestone, 18:00, 0m
    J4 releases to SRPM (continuous, file extract at set times) :06:30, 690m
    J6 SRPM read-back                            :milestone, 20:00, 0m
```
The cut-off time is a placeholder (shown at 18:00 only for illustration). If the valuation cut-off falls **before C98 (19:00)**, prices that arrive in C98 are applied in the next valuation run; G5 treats them as next-day candidates or restatements. This needs confirming with whoever runs the valuation (open item 3).

---

## 3. Component view

```mermaid
flowchart LR
  subgraph F1 [Feature 1: generic store]
    LANDTBL[(mop_aip_record<br/>DEFERRED / PENDING)]
    REG[Layout registry<br/>060-063 curate = Y]
  end
  subgraph mopbatch [mop-batch]
    J3[J3 aipCurate<br/>layout-driven parser + mappers]
    J5[J5 priceCutoff]
    J6[J6 srpmReadback]
    J7[J7 priceCoverage]
    J4[J4 srpmRelease<br/>outbox relay]
  end
  subgraph mopservice [mop-service]
    XREF[Security xref service]
    REF[Refdata module<br/>product SCD2, announcements, G4 checks]
    PRC[Pricing module<br/>candidates, golden price, G5 checks]
    GATE[Gate core<br/>cases, maker-checker, policy, audit]
    API[Gate Decision API /mop/v1]
  end
  UI[React Ops Portal<br/>product diff, calendar, xref,<br/>price grid, coverage]
  CUR[(Oracle curated + decisioned<br/>mop_security, mop_security_identifier,<br/>mop_product_version, mop_announcement,<br/>mop_price_candidate, mop_price_approved)]
  OUTBOX[(mop_release_outbox)]
  SRPM[(SRPM product catalog<br/>file / API / Kafka)]
  POSAPI[Internal Positions API<br/>held securities]

  LANDTBL --> J3
  REG --> J3
  J3 --> XREF
  XREF -. lookup by NSCC id .-> SRPM
  J3 --> REF
  J3 --> PRC
  REF --> GATE
  PRC --> GATE
  REF --> CUR
  PRC --> CUR
  XREF --> CUR
  UI --> API --> GATE
  GATE -- approved --> OUTBOX
  OUTBOX --> J4 --> SRPM
  J7 --> POSAPI
  J7 --> PRC
  J5 --> PRC
  J6 --> SRPM
  J6 --> CUR
```

---

## 4. Sequence diagrams

### 4.1 Curation in AIP group order, with xref
```mermaid
sequenceDiagram
    autonumber
    participant J3 as J3 aipCurate
    participant L as mop_aip_record (landing)
    participant P as Layout parser
    participant X as Xref service
    participant S as SRPM lookup
    participant R as Refdata / Pricing
    participant G as Gate core
    J3->>L: read PENDING ordered by date, cycle, group, line
    L-->>J3: 061 (group 1), 063 + 062 (group 2), 060 (group 3)
    loop each record, in that order
        J3->>P: parse(raw_text, layout v)
        alt parse error
            P-->>J3: error
            J3->>L: PARSE_FAILED + INGEST_EXCEPTION case
        else parsed
            P-->>J3: typed fields
            J3->>X: resolve(NSCC SIN / series SIN)
            alt known
                X-->>J3: security_id
            else unknown
                X->>S: findByNsccSin
                alt SRPM knows it
                    S-->>X: CUSIP / ISIN / SRPM id
                    X-->>J3: security_id (identifiers ACTIVE, source SRPM_LOOKUP)
                else not found
                    X-->>J3: security_id (UNRESOLVED) + XREF_UNRESOLVED case
                end
            end
            J3->>R: write curated row (product version / announcement / contact / price candidate)
            R->>G: open case + run G4 or G5 checks
            J3->>L: CURATED
        end
    end
```

### 4.2 Product change through G4 to SRPM
```mermaid
sequenceDiagram
    autonumber
    participant R as Refdata module
    participant G as Gate core
    participant OPS as Ops maker / checker
    participant O as Outbox
    participant J4 as J4 srpmRelease
    participant SR as SRPM
    R->>R: diff new 061 vs current product version
    R->>G: PRODUCT_UPDATE case, checks G4-01..08
    OPS->>G: maker approves (sees field diff)
    OPS->>G: checker approves (different user)
    G->>R: make new version current (SCD2)
    G->>O: insert SRPM_PRODUCT release (idempotency key caseId:decisionId)
    J4->>O: claim pending (SKIP LOCKED)
    J4->>SR: publish product (incl. NSCC ids as information)
    SR-->>J4: ack
    J4->>O: CONFIRMED
```

### 4.3 Daily price through G5 to SRPM before cut-off
```mermaid
sequenceDiagram
    autonumber
    participant J3 as J3 aipCurate
    participant PR as Pricing module
    participant G as Gate core
    participant OPS as Ops
    participant O as Outbox
    participant J4 as J4 srpmRelease
    participant SR as SRPM
    participant J5 as J5 priceCutoff
    J3->>PR: 060 candidate (security, as-of, NAV, ACTUAL)
    PR->>PR: G5-01..10: xref, band vs last approved, stale, basis, corroboration (052 / 050-74)
    alt clean and policy AUTO_IF_CLEAN
        PR->>G: auto-approve (actor SYSTEM_POLICY)
    else exception (out of band, estimated, restatement...)
        PR->>G: PRICE case PENDING_REVIEW (sorted by held market value)
        OPS->>G: approve / reject (checker if restatement or large impact)
    end
    G->>PR: write mop_price_approved (APPROVED)
    G->>O: SRPM_PRICE release
    J4->>SR: publish price
    SR-->>J4: ack
    Note over J5: cut-off minus 30 min: warn on held securities with no price
    J5->>PR: at cut-off, missing prices
    PR->>PR: STALE_CARRY_FORWARD = last approved value
    PR->>O: SRPM_PRICE release (stale flagged)
    PR->>G: PRICE_MISSING case + supervisor alert
```

### 4.4 Restatement (back-dated or actual replacing estimated)
```mermaid
sequenceDiagram
    autonumber
    participant PR as Pricing module
    participant POS as Positions API
    participant G as Gate core
    participant OPS as Maker / checker
    participant O as Outbox
    PR->>PR: candidate for a past as-of date or ACTUAL over ESTIMATED
    PR->>POS: holdings for the security on that date
    PR->>G: PRICE_RESTATEMENT case + impact (accounts x change in market value)
    OPS->>G: maker approves
    OPS->>G: checker approves
    G->>PR: approved row -> RESTATED, new row APPROVED
    G->>O: SRPM_PRICE release (correction)
```

---

## 5. Components and code layout

One Maven multi-module repo, two deployables (`mop-service`, `mop-batch`) sharing modules. Java 25, Spring Boot, Spring Batch 5, Spring Modulith (or ArchUnit) to enforce module boundaries.

| Module | Contents | Deployed in |
|---|---|---|
| `mop-common` | Canonical model (Product, Announcement, Price, SecurityXref), ids, clock/calendar, problem types | both |
| `mop-aip-ingest` | From Feature 1 (fetch, land). Feature 2 adds the layout-driven record parser | batch |
| `mop-refdata` | Security xref, product versioning (SCD2), announcement, contact, G4 checks | both |
| `mop-pricing` | Price candidates, golden-price selection, G5 checks, tolerance bands, cut-off, coverage | both |
| `mop-gate-core` | Case, check result, decision, maker-checker, gate policy, audit, outbox (shared with later gates) | both |
| `mop-srpm-adapter` | `SrpmPublisher` port + `FileSrpmPublisher`, `RestSrpmPublisher`, `KafkaSrpmPublisher`, `SrpmLookup` | both |
| `mop-api` | Gate Decision API controllers (`/mop/v1`), generated from `specs/openapi/mop-v1.yaml` | service |
| `mop-ui` | React + TypeScript; client generated from the same OpenAPI file | static, behind gateway |

---

---

## 6. Batch design

Feature 2 adds jobs J3-J7 to `mop-batch`. J1 Fetch, J2 Land and J8 Housekeeping come from Feature 1 (TDD-001).

### 6.1 Jobs
| Job | Trigger | Purpose |
|---|---|---|
| **J3 `aipCurate`** | Chained after each J2 landing; also on demand (re-parse, back-fill) | Parse 060-063, curate, xref, create cases, run checks |
| **J4 `srpmRelease`** | Every 1 min (outbox relay); file adapter also at set extract times | Publish approved products / prices to SRPM |
| **J5 `priceCutoff`** | Valuation cut-off ⟦PLACEHOLDER-13⟧ minus 30 min (warning) and at cut-off | Stale carry-forward, missing-price cases, final extract |
| **J6 `srpmReadback`** | Daily after SRPM load ⟦time TBD⟧ | Confirm SRPM holds approved values; open mismatch cases |
| **J7 `priceCoverage`** | 07:00 ET and hourly to cut-off | Held-but-unpriced list from the Positions API (PLACEHOLDER-04) |

### 6.2 J3 Curate (store step 2)
- When this feature goes live, the layout registry sets `curate_enabled = 'Y'` for 060-063. Landed rows of those types move from `DEFERRED` to `PENDING` (including the history Feature 1 has already landed, which can be back-filled on request).
- Reads `PENDING` rows in **(business date, cycle, processing group, line number)** order, i.e. **061 → 062/063 → 060**. This mirrors AIP's own group order, so a new product exists before its announcement or price is processed. Rows from a `CONTROL_FAILED` file are skipped.
- **Layout-driven parser**: each record type has a layout file `specs/schemas/aip/<type>.yaml` (field name, start, length, type, required, code list). One generic `FixedWidthRecordParser` turns raw text into a typed map; a small per-type mapper turns that into the canonical object. A new record type needs a layout file plus a mapper, not a new parser.
- `layout_version` is stored on each curated row. When DTCC changes a layout, a new version is added and J3 can **re-parse** landed records from the raw text.
- Parse error on one record → that record goes `PARSE_FAILED` with the error, an `INGEST_EXCEPTION` case opens, and the rest of the file carries on.
- After parsing: xref resolution (§7) → curated write (§5.2) → case creation and G4/G5 checks → `curation_status = CURATED`.
- Chunk size 500, `faultTolerant()` with skip on `RecordParseException` (skips are logged as cases, never silently dropped).

### 6.3 J4 SRPM release
- Reads `mop_release_outbox` rows with target `SRPM_PRODUCT` / `SRPM_PRICE` and status `PENDING`, using `SELECT … FOR UPDATE SKIP LOCKED`.
- Calls the configured adapter (§8). Success → `SENT`; adapter ack → `CONFIRMED`. Failure → retry with back-off (1, 5, 15, 60 min), then `FAILED` with an Ops alert.
- File adapter: J4 groups pending price rows into one extract per scheduled time instead of sending one at a time.

### 6.4 J5 Price cut-off
At cut-off minus 30 min: warn on every held security without an approved price for today (coverage dashboard turns amber). At cut-off: for each held security still missing a price, write `mop_price_approved` with `status = STALE_CARRY_FORWARD` (the last approved value), queue it for SRPM, open or refresh a `PRICE_MISSING` case and alert supervisors. Approvals made after cut-off are released as corrections for the next valuation run.

### 6.5 Volumes
| Item | Estimate (assumption, to be confirmed against PSE files) |
|---|---|
| Securities on AIP for the firm | hundreds to low thousands |
| 061/062/063 per day | tens to low hundreds |
| 060 per day | up to one per security per valuation date (daily NTR/BDC, monthly hedge funds), so roughly 500-3,000 |
| All landed records per day (all types) | ~5k-50k |
| J2 + J3 per file | well under 2 minutes at these volumes |

---

## 7. Database design (Oracle)

### 7.1 Layers
| Layer | Purpose | Tables | Retention (hot) |
|---|---|---|---|
| **L0 Raw file** (Feature 1) | Exact bytes received | object storage, indexed by `mop_file_ingest` | per archive policy (spec §16) |
| **L1 Landing, generic** (Feature 1) | One row per AIP record, every type | `mop_aip_record` | 90 days, then partition drop |
| **L2 Curated (purpose-built)** | Typed, validated business data for in-scope types | `mop_security`, `mop_security_identifier`, `mop_product_version`, `mop_announcement`, `mop_security_contact`, `mop_price_candidate` | per spec §16 (≥ 1 year hot) |
| **L3 Decisioned** | What Ops approved and what was sent to SRPM | `mop_price_approved`, plus shared `mop_case`, `mop_check_result`, `mop_decision`, `mop_release_outbox`, `mop_audit_log` (V1) | per spec §16 |

### 7.2 Curated tables (summary; DDL in `specs/db/migrations/V3__product_pricing.sql`)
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

### 7.3 Generic or purpose-built? (assessment)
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

### 7.4 Should the store be split into two steps? (evaluation)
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

**Recommendation: two steps.** The extra cost is small. The benefits are most of what makes the later phases cheap and the price data defensible. Step 1 (J2, Feature 1) must never reject data for business reasons; it only checks file integrity. All business validation happens in step 2 (J3, this feature) and the gates.

### 7.5 Partitioning, indexes, retention
- `mop_price_candidate`, `mop_price_approved`: interval partition by `as_of_date` (monthly); local indexes on (`security_id`, `as_of_date`).
- `mop_product_version`: no partitioning needed (slowly changing); index on (`security_id`, `is_current`).
- Optimistic locking (`version`) on `mop_security_identifier`, `mop_price_approved`, `mop_case`.
- The app schema role has INSERT/SELECT only on audit and decision tables.

---

### 7.6 Storage (additions to Feature 1)
| Prefix | Content | Retention |
|---|---|---|
| `mop-srpm-outbound/{env}/{type}/{businessDate}/{extractId}.csv` | File-adapter extracts sent to SRPM, with control trailer | Hot 1 year, then archive tier (spec §16) |

Curated and decisioned data for product and price is under 3 GB in the first year.

## 8. Security xref resolution
Order, run in J3 for every in-scope record:
1. Active `mop_security_identifier` row for (`NSCC_SIN` or `SERIES_NSCC_SIN`, value) → firm `security_id`.
2. Not found → `SrpmLookup` by NSCC id ⟦PLACEHOLDER-12⟧. If it returns a CUSIP/ISIN, create identifier rows with `source = SRPM_LOOKUP`, status ACTIVE.
3. Still not found → create `mop_security` with status `UNRESOLVED`, store the NSCC id, open an `XREF_UNRESOLVED` case (G4). The record stays curated, but its cases are blocked by check G4-01 / G5-01.
4. When Ops activates a mapping (maker-checker), J3 **re-runs the checks** for every open case on that security.

The NSCC id is NSCC-assigned (NSCC is the AIP security master), so it is stable. It is sent to SRPM on every message as an informational field (spec §18.3).

---

## 9. SRPM integration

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

## 10. Gate behaviour (summary)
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

## 11. API and UI (slice)
API operations used (from `specs/openapi/mop-v1.yaml`): `listCases`, `getCase`, `claimCase`, `decideCase`, `searchSecurityXref`, `proposeSecurityXref`, `listPrices`, `getPriceCoverage`, `getPriceImpact`, `getDashboard`. To add: `GET /securities/{id}` (product versions, announcements, contacts, identifiers).

| Screen | Purpose |
|---|---|
| Product queue + product diff | Review PRODUCT_NEW / PRODUCT_UPDATE, field-by-field diff vs current version / SRPM |
| Announcement calendar | Open windows by security and type, with conflicts flagged |
| Security xref | Search by any id, propose and approve mappings |
| Price review grid | Today's candidates: prior price, % change, band, basis, corroboration, held market value; sorted by exposure |
| Price coverage dashboard | % of held securities priced, stale/missing by age, minutes to cut-off |
| AIP file monitor (from Feature 1) | Adds parse-failure counts per file |

---

## 12. Non-functional
| Area | Target |
|---|---|
| File to cases | < 5 min after file arrival |
| Price release | Every approved price at SRPM before cut-off minus 15 min |
| Restartability | Any job restartable from the last committed chunk |
| Observability | Metrics: files received per cycle, records landed / curated / failed per type, xref unresolved count, price coverage %, auto-approve rate, SRPM release lag, read-back mismatches. OpenTelemetry traces J3→J4 |
| Security | Service identities for SFTP, object storage, SRPM; secrets in vault; OIDC for UI; maker ≠ checker |

---

## 13. Testing
- **Parser**: golden-file tests per record type from PSE files ⟦once available⟧; until then, synthetic fixtures generated from the layout YAML.
- **Batch**: `@SpringBatchTest` for J3-J7 with Testcontainers (Oracle Free), reading landed fixtures produced by Feature 1.
- **Gates**: Cucumber runs `specs/features/g4_product_announcement.feature` and `g5_pricing.feature`.
- **SRPM**: contract tests per adapter against an SRPM stub (WireMock / embedded Kafka / file drop).
- **Shadow run**: 2 weeks comparing MOP approved prices with what SRPM holds today (spec §13 Phase 2).

---

## 14. Delivery (about 8 weeks after Feature 1)
| Sprint (2 wks) | Deliverable |
|---|---|
| F2-S1 | Layout registry entries and parser for 061/062/063, security + identifier tables, SRPM lookup stub, XREF case and screen; Flyway V3 |
| F2-S2 | G4 checks, product versions and diff, announcement calendar, SRPM product adapter (first chosen path), J4 release |
| F2-S3 | 060 parser, price candidates, G5 checks, golden-price rules, price review grid, J7 coverage, J5 cut-off |
| F2-S4 | Restatement impact, J6 read-back, **2-week shadow run** vs SRPM, auto-approve policy, UAT |

## 15. Open items
1. AIP layouts for 060-063 (PLACEHOLDER-09): blocks real parsing; synthetic fixtures until then.
2. SRPM path and lookup (PLACEHOLDER-10/11/12).
3. Valuation cut-off time (PLACEHOLDER-13), and whether it falls before or after C98.
4. How the held-securities list is obtained (Positions API, PLACEHOLDER-04, or SRPM).
5. Series modelling in SRPM (separate products or children of the parent).
6. Whether to back-fill history landed by Feature 1 before Feature 2 goes live.
