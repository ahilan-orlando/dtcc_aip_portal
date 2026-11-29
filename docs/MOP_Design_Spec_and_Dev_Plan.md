# ALT Middle-Office Gating Portal (MOP)
## Design Specification and Spec-Based Development Plan

| | |
|---|---|
| Version | 0.3 (DRAFT for review): v0.2 added product and pricing gates (§18); v0.3 re-sequences the plan to follow AIP record processing order (§13) |
| Date | 24 Nov 2026 (v0.1), 28 Nov 2026 (v0.2, v0.3) |
| Audience | Operations (ALT Ops / Middle Office), Engineering, Architecture, Compliance |
| Companion | `MOP_Component_Diagram.drawio` (same folder) |
| Status of inputs | AIP: based on DTCC AIP Transaction Flow PDFs (aip124, 2026-01-09) and Output Schedule (aip119, 2026-01-19). **CAIS order format, internal Pending Orders API and Positions API are NOT yet supplied** and appear as clearly marked `⟦PLACEHOLDER⟧` sections. |

> Reading convention
> - `⟦PLACEHOLDER-xx⟧` = an input the firm will supply; the design leaves a slot and an assumed minimum.
> - `ASSUMPTION Axx` = a design assumption that must be confirmed (see §15).
> - `[AIP]` = a fact taken from the DTCC AIP documents in the project folder.

---

## 1. Executive summary

Today ALT orders flow straight through: CAIS (the vendor "marketplace") emits order events → we poll them → Kafka → an API layer creates **pending Trade Orders** → CAIS routes the order to the Fund Admin/TA → the Fund Admin/TA reports back through **DTCC AIP** (Activity 050, Position 052, Settlement 070-072) → our batch parses the SFTP files and **completes** the order in Books & Records (B&R), producing trade confirms.

Operations has no point in this chain where they can *see* the whole picture and *stop* it. MOP inserts **three explicit control gates** into the existing flow, backed by a single-pane-of-glass UI and an Oracle-backed state store:

| Gate | Sits between | Ops decision releases… |
|---|---|---|
| **G1 – Order Intake Gate** | CAIS order events (create / cancel / NIGO) and the Trade Order creation API | creation / cancellation / NIGO-handling of the pending Trade Order |
| **G2 – Activity & Settlement Gate** | AIP Activity (050) / Confirmation (007) records and order completion in B&R | completion of the order in B&R (books, confirms) and, where AIP requires it, our AIP response (054 Acknowledge / 055 Reject) |
| **G3 – Position Reconciliation Gate** | AIP Position (052) and internal Positions / B&R | acceptance of the fund-reported position, or a break ticket |
| **G4 – Product & Announcement Gate** (v0.2, §18) | AIP Security General Profile (061), Security Announcement (062), Security Contact (063) and the firm product catalog **SRPM** (S&P) | product create/update and offering-window publication to SRPM |
| **G5 – Pricing Gate** (v0.2, §18) | AIP Valuation (060) and other price evidence, and SRPM pricing | the **approved daily price (NAV)** used for position valuation |

Design principles:

1. **Hold-and-release, not re-platform.** MOP sits *in-line* with existing pipes. Downstream systems keep their payloads; they just consume from a "released" source instead of the raw one.
2. **Headless core, API first.** Every action the React UI can take is a public, versioned API call. The UI has no private back door. That is what lets an **external middle-office vendor** replace the UI later (requirement 13) with no core change.
3. **Every gate has a dial.** Per gate and per transaction type: `MANUAL` → `AUTO_IF_CLEAN` → `BYPASS`. Ops can start at 100 % manual review and loosen as confidence grows.
4. **One golden lifecycle record per order**, stitching CAIS order id ↔ internal Trade Order id ↔ AIP Control Number ↔ AIP activity/settlement records ↔ B&R trade.
5. **Small volume, simple stack.** 1-2k transactions/day is low. A modular Spring Boot monolith + Oracle + Kafka + Spring Batch is sufficient; no microservice sprawl.

---

## 2. Scope

### 2.1 In scope
- Ingestion of: CAIS order events (via the existing poller/Kafka), AIP SFTP output files (Records, Settlement, Reminders), internal Pending ALT Orders API, internal ALT Positions API, Books & Records lookups.
- Canonical data model, matching, automated checks, exception queues, maker-checker approval, release to downstream, audit.
- Ops UI (React recommended, §10), Gate Decision API for UI and future vendor.
- Generation of AIP firm-input responses (054 / 055) **if** the firm is the AIP responder (ASSUMPTION A3).
- SLA timers aligned to AIP cycles and AIP business-day rules.

### 2.2 Out of scope (for v1)
- Replacing CAIS order entry, the Trade Order system, or B&R.
- Money movement / settling-bank instructions (MOP *shows* AIP settlement obligations; it does not instruct the settling bank).
- Tax/distribution processing logic beyond gating the posting of distribution activity.
- Commission (051), E-Doc, Document Transfer flows (can be added as additional gate types later; the framework supports it).

---

## 3. Current state and target state

### 3.1 Current state (as described by Ops/Engineering)

```
FA ─► CAIS portal ─(order events API)─► Poller ─► Kafka(cais.order.events) ─► Trade Order API ─► Internal Trade System (PENDING)
                 └─(order)─► Fund Admin / TA ─► DTCC AIP ─(SFTP files)─► AIP parser batch ─► B&R completion ─► confirms
```

Pain points: no human checkpoint; no unified view across CAIS / Trade System / AIP / B&R; breaks are discovered after books are updated.

### 3.2 Target state

```
CAIS ─► Poller ─► Kafka(cais.order.events) ─► MOP G1 ─(approved)─► Kafka(mop.order.released) ─► Trade Order API
DTCC AIP SFTP ─► MOP AIP Ingest ─► MOP G2 ─(approved)─► B&R completion ; MOP ─► AIP Firm Input (054/055)
DTCC AIP SFTP ─► MOP AIP Ingest ─► MOP G3 ─(accepted/break)─► Recon result / break tickets
Internal Pending Orders API, Positions API, B&R ─► MOP enrichment (read-only)
React Ops Portal  ┐
External MO vendor┘─► MOP Gate Decision API (same contract)
```

See the draw.io diagram for the component view.

---

## 4. Source systems and what MOP takes from each

### 4.1 CAIS (vendor marketplace) — `⟦PLACEHOLDER-01: CAIS order event format⟧`
Today's integration polls CAIS events and publishes to Kafka. MOP consumes the **same Kafka topic** (no change to the poller).

Event types in scope (per Ops): `ORDER_CREATED`, `ORDER_CANCELLED`, `ORDER_NIGO` (failure / not-in-good-order).

Assumed minimum fields until the real format is supplied (to be replaced by the CAIS schema):

| Canonical field | Purpose | Assumed source |
|---|---|---|
| `caisOrderId` | primary vendor key, idempotency | CAIS |
| `eventType`, `eventTs`, `eventId` | lifecycle, de-dup | CAIS |
| `accountNumber` (firm) | link to B&R / positions | CAIS |
| `faId` / rep code | routing, supervision | CAIS |
| `productId`, `cusip` / NSCC Security Issue Number | link to AIP | CAIS |
| `orderType` (subscription, redemption, capital call, commitment, exchange…) | gate rules | CAIS |
| `amount`, `currency`, `shares` (if unitised) | checks | CAIS |
| `tradeDate`, `expectedSettlementDate` / offering close | SLA | CAIS |
| `nigoReasonCodes[]` | NIGO handling | CAIS |
| `aipControlNumber` (if CAIS passes one) | **key join to AIP** | CAIS ⟶ ASSUMPTION A2 |

### 4.2 DTCC AIP (via SFTP) — facts from the supplied PDFs

**Output files the firm receives** `[AIP aip119]`:

| File | Production Autoroute ID | PSE/Test ID | Record types relevant to MOP |
|---|---|---|---|
| Records Output | 02530046 | 02980046 | 050 Activity & Distribution, 052 Position, 005/006 Fund Ack/Reject of Firm Order, 007 Fund Confirmation, 026/027 Registration Ack/Reject, 018 Exchange Confirmation, 042 Contract Note, 060 Valuation, 061 Security General Profile, 062 Security Announcement |
| Settlement Output | 02530076 | 02980076 | 070 Settlement Detail, 071 Settling Trade Trailer, 072 Grand Total Trailer |
| Reminders & Security Broadcast | 02531540 | 02981540 | 082/083 Pending Order Ack, 085 Pending Order Confirmation, 104 Pending Activity Ack, 105 Pending Activity Confirmation, 108 Pending Contract Note |

**Firm input** (if MOP sends responses): Firm Input Datatrak ID 05346 (PSE/Test 45346) `[AIP aip119]`.

**Production output cycles (ET, Mon-Fri)** `[AIP aip119]`: C1 06:10, C2 09:10, C3 11:10, C4 12:10, C5 14:10, C6 16:10, C7 17:10, C98 19:00. Saturday C98 05:10 (all file types). Records output in all cycles; Settlement in C1 and C98 only.

**Activity & Distribution (050)** `[AIP Activity & Distribution Flow]`:
- A daily reconciliation of financial and non-financial activity on an account; includes distributions.
- Has a required **Settlement Indicator** (1 = Settling, 2 = Non-settling) and a **Debit/Credit Indicator** (1 = Debit Firm/Credit Fund).
- **Pass-through** types (no response needed; settling ones settle anyway; non-settling are book entries the firm may ignore). Examples: 02 Direct Redemption, 03 Holdback Payment, 12 Reinvest, 29 Dividend Reinvestment, 49 Dividend, 50 Closing Balance (always non-settling), 55-59 cap-gain/dividend cash/reinvest, 60 Stock Dividend, 64 Escrow Redemption, 66 Escrow Purchase, 67 Final Fund Purchase.
- **Response-required** types *when settling*: 01 Direct Purchase, 13/16 Direct Transfer In/Out, 14 SWP, 19/20 Series Creation/Rollup, 21 Share Adjustment, 22/51 Share Class Exchange In/Out, 24 Purchase Cancellation, 25 Redemption Cancellation, 30/31 Net Profit/Loss, 32 Performance Fee, 41 Assignment, 43 Management Fee, 44 Administration Fee, 52 Return of Capital, 53 Capital Call, 54 Capital Call for Mgmt Fees, 61 Holdback Fee, 62 Redemption Fee, and others listed in the PDF.
- For response-required: the Firm must send **054 Activity Acknowledgement** or **055 Activity Reject** (reject only allowed before an ack). If no ack by the start of the next day's cycle, AIP sends **104 reminders** for 5 AIP business days, then **closes** the activity. After the firm acks, the Fund sends **056 Activity Confirmation**; missing confirmation triggers **105** reminders; unconfirmed by last cycle of SD-1 → closed.
- If Debit/Credit = Debit Firm and settling, the **firm's settling bank account is debited on SD** (pass-through: without any ack; response-required: once acked and confirmed).

> **This is the most important AIP fact for the design:** for response-required settling activity, **the firm's 054 acknowledgement is itself a money-moving control point.** G2 is placed so that an Ops approval *produces* the 054, and an Ops rejection *produces* the 055. For pass-through settling activity (e.g. 02 Direct Redemption) money moves without our response, so G2 is a *books* gate, not a *money* gate, and must be worked before SD.

**Orders (001/002/005/006/007/008/009/010/011)** `[AIP NTR-BDC, HF, Capital Call, Commitment, Delayed NAV flows]`:
- Firm Order 001 (or 011 with Registration 025) → Fund Ack 005 or Fund Reject 006 → Fund Confirmation 007 (may be re-confirmed, indicator C-Z) → settlement.
- Exits 009/010 allowed until C98 on SD-1; unconfirmed by C98 SD-1 → closed.
- Hedge-fund escrow subscriptions finalise via two non-settling 050s: 64 Escrow Redemption + 67 Final Fund Purchase.
- Redemptions require an open redemption window (062 Security Announcement). Capital calls require an active 062 Announcement Type 14 and are preceded by 050 Type 72 "Call Event – Client Debit".

**Position (052)** `[AIP Position Flow]`: sent by the Fund on its schedule (daily/weekly/monthly) with registration name, account number, closing balance and quantity, for reconciliation. No ack required.

**Settlement (070/071/072)** `[AIP Settlement Process Flow]`: gross settlement; records appear from SD-3 in C1 and C98; amounts can change until **C98 on SD-1**, when next-day settlement is finalised. A member cannot partially refuse; refusing reverses the whole day's debit.

### 4.3 Internal Trade System — `⟦PLACEHOLDER-02: Pending ALT Orders API⟧`
"Give me all pending ALT orders." Assumed minimum response per order: `tradeOrderId`, `caisOrderId` (or external ref), `accountNumber`, `cusip/productId`, `side/orderType`, `amount`, `shares`, `status`, `tradeDate`, `settleDate`, `createdTs`, `lastUpdatedTs`. Also needed: the existing **Trade Order create/cancel API** used by today's Kafka consumer (`⟦PLACEHOLDER-03⟧`).

### 4.4 Positions — `⟦PLACEHOLDER-04: ALT Positions API⟧`
"Give me current ALT positions for a given account." Assumed minimum: `accountNumber`, `cusip/productId`, `quantity`, `marketValue`, `navPerUnit`, `asOfDate`, `source`.

### 4.5 Books & Records — `⟦PLACEHOLDER-05: B&R interface⟧`
Needed: account master lookup (status, registration, restrictions), trade lookup by external ref, and the **order-completion entry point** used by today's AIP parser batch.

---

## 5. Functional requirements

IDs are stable and referenced by the API, Gherkin features and tests (§13).

### 5.1 Single pane of glass
- **FR-01** Lifecycle view per order: one timeline joining CAIS events, internal Trade Order status, AIP records (001/005/006/007/050/052/070/reminders), B&R status, MOP checks and decisions.
- **FR-02** Work queues per gate with filters (gate, status, type, product, fund, FA/branch, amount band, SLA risk, age, assigned user).
- **FR-03** Side-by-side compare panel: CAIS vs Trade System vs AIP vs B&R for the key fields, with differences highlighted and tolerance shown.
- **FR-04** Account view: positions from internal API vs latest AIP 052 vs B&R, with pending (not yet released) activity shown as a projected position.
- **FR-05** Daily control dashboard: counts by gate/state, items at SLA risk, unmatched AIP records, file-arrival status per AIP cycle, settlement obligations SD-3…SD (from 070/071).
- **FR-06** Global search by any key: CAIS order id, Trade Order id, AIP Control Number, account, CUSIP / NSCC Security Issue Number, FA.

### 5.2 Gate G1 – Order Intake
- **FR-10** Consume CAIS `ORDER_CREATED`, `ORDER_CANCELLED`, `ORDER_NIGO` from Kafka; persist raw payload; create/advance a G1 case. Idempotent on `eventId`.
- **FR-11** Enrich from B&R account master, Positions API (for redemptions: available quantity), Security reference / AIP 062 announcements (offering or redemption window open).
- **FR-12** Run G1 checks (catalogue §7.1). Result: `CLEAN` or `EXCEPTION` with reasons.
- **FR-13** Ops actions: **Approve** (release), **Reject** (do not create; record reason; optional notify CAIS/FA ⟦PLACEHOLDER-06: CAIS write-back API, if any⟧), **Return/Hold** (pend with note), **Request info**.
- **FR-14** On approve of CREATE → release to Trade Order creation (pending). On approve of CANCEL → release cancel. On NIGO → Ops chooses: cancel pending trade, keep and await corrected order, or escalate.
- **FR-15** Ordering guarantee: a CANCEL or NIGO for an order still awaiting G1 approval **supersedes** the create; MOP must not release a create after a cancel has been received for the same `caisOrderId`.

### 5.3 Gate G2 – Activity & Settlement
- **FR-20** Ingest AIP Records Output files (all cycles) and Settlement Output (C1, C98) from SFTP; validate file control (header/trailer counts, 071/072 totals); store each record raw + parsed.
- **FR-21** Classify each 050 by Activity Transaction Type into **ORDER_COMPLETION** (e.g. 01, 02, 53, 24, 25, 64/67), **DISTRIBUTION** (49, 55-59, 60, 29…), **FEE/ADJUSTMENT** (43, 44, 32, 61, 62, 21, 09…), **CLOSING BALANCE** (50) and **OTHER**; and by flow **PASS_THROUGH** vs **RESPONSE_REQUIRED** (settling only), per the type table in the AIP PDF (held as reference data, §8, not hard-coded).
- **FR-22** Match activity to a pending Trade Order (strategy §7.4). Unmatched activity raises an exception case.
- **FR-23** Run G2 checks (§7.2) and present the AIP Settlement view (070) for the trade where present.
- **FR-24** Ops actions: **Approve** → release order completion to B&R (and, if RESPONSE_REQUIRED and firm is responder, generate 054). **Reject** → no B&R posting; for RESPONSE_REQUIRED generate 055 with reason. **Hold** (no AIP response; SLA clock keeps running and is shown).
- **FR-25** Response-deadline guard: show the AIP consequence clock (next-day cycle → 104 reminders → close after 5 AIP business days; SD-1 C98 cut-off). Escalate at configurable thresholds.
- **FR-26** Pass-through settling debits (e.g. Debit Firm) are flagged **"money moves without response"** and prioritised to be worked before SD.
- **FR-27** 050 Type 50 (Closing Balance) and non-settling book entries default to G3 (position recon) rather than G2, unless configured otherwise.

### 5.4 Gate G3 – Position Reconciliation
- **FR-30** On each 052 file, reconcile per account × security: AIP 052 vs internal Positions API vs B&R, plus projected position including released-but-not-yet-booked activity.
- **FR-31** Tolerance rules for quantity and value; produce `MATCHED`, `BREAK`, `MISSING_INTERNAL`, `MISSING_AIP`.
- **FR-32** Ops actions on a break: **Accept fund position** (release an adjustment request to B&R ⟦PLACEHOLDER-05⟧), **Raise break ticket** (with owner/age), **Explain** (timing difference linked to an open G2 case).

### 5.5 Controls, audit, admin
- **FR-40** Maker-checker: configurable per gate/type/amount band (e.g. > $1M or any manual override requires a second approver who is not the maker).
- **FR-41** Immutable audit of every state change, check result, decision, release and downstream response; who/when/what/why; before/after.
- **FR-42** Gate policy admin: `MANUAL` / `AUTO_IF_CLEAN` / `BYPASS` per gate × transaction type, with effective dates and approval of the change itself (maker-checker on config).
- **FR-43** Kill-switch per gate: stop all releases (queue continues to fill).
- **FR-44** Re-release / retry with idempotency when a downstream call fails; no double booking.
- **FR-45** Reports/extracts: daily gate activity, aged exceptions, decisions by user, SLA breaches (CSV/Excel export).
- **FR-46** Notifications: email / Teams for SLA risk, file not received by expected cycle, kill-switch toggled.

---

## 6. Case model and state machines

A **Case** is the unit of work in a gate. One order lifecycle (`OrderLifecycle`) can have several cases over time (G1 create → G1 cancel, or G2 for 001-confirm then G2 for 050).

### 6.1 Case states (common to all gates)

```
RECEIVED ─► ENRICHING ─► CHECKED ─┬─► (policy AUTO_IF_CLEAN & CLEAN) ─► APPROVED
                                   └─► PENDING_REVIEW ─► (maker) PENDING_CHECKER ─► APPROVED
                                                       ├─► REJECTED
                                                       ├─► ON_HOLD ─► PENDING_REVIEW
                                                       └─► SUPERSEDED (e.g. cancel arrived)
APPROVED ─► RELEASING ─► RELEASED ─► CONFIRMED_DOWNSTREAM
                     └─► RELEASE_FAILED ─► (retry) RELEASING | (manual) PENDING_REVIEW
REJECTED ─► (if AIP response required) RESPONSE_SENT
Any open state ─► EXPIRED (AIP closed the item / deadline passed) 
```

Rules: transitions are enforced server-side in one place (state machine service); every transition writes an audit row in the same Oracle transaction; optimistic locking (`version` column) prevents two users acting on one case.

### 6.2 Order lifecycle (golden record) milestones
`CAIS_RECEIVED → G1_APPROVED → TRADE_PENDING_CREATED → AIP_ORDER_ACKED (005) → AIP_CONFIRMED (007) → AIP_ACTIVITY_RECEIVED (050) → G2_APPROVED → BOOKED_IN_BR → SETTLEMENT_SCHEDULED (070) → SETTLED → POSITION_RECONCILED (052)` with terminal branches `CANCELLED`, `NIGO`, `REJECTED_BY_FUND (006)`, `CLOSED_BY_AIP`, `EXITED (009/010)`.

Note: whether MOP sees 001/005/007 depends on whether the firm receives order records from AIP when CAIS is the originator (ASSUMPTION A1). The model supports both; if not received, those milestones stay empty and 050 is the primary signal.

---

## 7. Checks, matching and rules

Checks are **data-driven** (rule id, gate, applicability, severity `BLOCK` / `WARN` / `INFO`, parameters), versioned in the DB, and executed by a Java rules module (plain Java strategy classes; no BRMS needed at this volume). A case is `CLEAN` only if no `BLOCK` and no unacknowledged `WARN`.

### 7.1 G1 Order Intake checks (initial catalogue)
| ID | Check | Default severity |
|---|---|---|
| G1-01 | Account exists, open, not restricted in B&R | BLOCK |
| G1-02 | Product/CUSIP on approved ALT shelf and set up in security master | BLOCK |
| G1-03 | Duplicate: same account + product + amount within N business days, or same `caisOrderId` already released | BLOCK |
| G1-04 | Amount ≥ fund minimum / increment rules ⟦from CAIS or product master⟧ | WARN |
| G1-05 | Subscription / redemption window open (latest AIP 062 Security Announcement for the security) | WARN |
| G1-06 | Redemption ≤ available position (Positions API) | BLOCK |
| G1-07 | New registration needed (no existing fund account) – flag for 025/026 tracking | INFO |
| G1-08 | Investor eligibility / suitability flags present ⟦PLACEHOLDER-07: source of accreditation/suitability data⟧ | WARN |
| G1-09 | Funding / cash availability ⟦PLACEHOLDER-08⟧ | WARN |
| G1-10 | Cancel/NIGO received for an order already released → requires downstream cancel | BLOCK (route to Ops) |

### 7.2 G2 Activity & Settlement checks
| ID | Check | Default severity |
|---|---|---|
| G2-01 | Matched to exactly one pending Trade Order (§7.4) | BLOCK if 0 or >1 |
| G2-02 | Activity type consistent with order type (e.g. 01 ↔ subscription, 02 ↔ redemption, 53 ↔ capital call) | BLOCK |
| G2-03 | Amount within tolerance of Trade Order amount (configurable abs/bps) | BLOCK/WARN by band |
| G2-04 | Shares × NAV ≈ amount (where unitised) | WARN |
| G2-05 | Settlement Indicator and Debit/Credit direction consistent with order side | BLOCK |
| G2-06 | Settlement date matches expectation / not in the past | WARN |
| G2-07 | Account and fund account number consistent with registration on file | BLOCK |
| G2-08 | AIP 070 settlement amount equals approved amount (when 070 present); change after approval re-opens the case | BLOCK |
| G2-09 | Response deadline risk (next-cycle 104 trigger, 5-business-day close, SD-1 C98) | INFO→escalation |
| G2-10 | Activity already processed (duplicate record / re-send) | BLOCK |
| G2-11 | Re-confirmation (007 indicator C-Z) changed business fields after approval | BLOCK (re-review) |

### 7.3 G3 Position checks
| ID | Check | Default |
|---|---|---|
| G3-01 | Quantity: AIP 052 vs internal position within tolerance | BLOCK on break |
| G3-02 | Value/NAV vs internal | WARN |
| G3-03 | Position present on one side only | BLOCK |
| G3-04 | Break explained by open G2 case (timing) | auto-tag `TIMING` |
| G3-05 | Escrow fund position vs final fund (HF escrow, 64/67 pair) | WARN |

### 7.4 Matching strategy (AIP activity ↔ Trade Order)
Ordered, first hit wins; every match stores `match_method` and `confidence`:
1. **Exact control number**: AIP Control Number = stored `aipControlNumber` on the lifecycle (requires A2). Per the DTCC AIP Best Practice Guide, the Activity (050) Related Control Number should carry the Control Number of the related Order, so 050s can be matched on it where funds follow the practice.
2. **Exact business key**: firm account + NSCC Security Issue Number + order type + amount (to the cent) + trade date window.
3. **Fuzzy**: account + security + type + amount within tolerance + date window ±N days → `confidence < 1`, always routed to manual review.
4. Unmatched → `UNMATCHED_ACTIVITY` exception case (Ops can link manually; manual links are audited and become a learning signal for rule tuning).

---

## 8. Data design (Oracle)

Schema `MOP`. Oracle 19c+ assumed (JSON in `CLOB IS JSON` or native `JSON` on 21c/23ai). Flyway/Liquibase migrations live in the spec repo (§12). Volume: ~2k cases/day ≈ 0.5M/yr; trivial for Oracle. Partition large raw tables by month for retention purge (§16) and growth (§17).

| Table | Purpose | Key columns (abridged) |
|---|---|---|
| `MOP_SOURCE_EVENT` | Raw inbound message/record, immutable | `event_id` PK, `source` (CAIS/AIP/TRADE/POS/BR), `source_key`, `record_type` (e.g. 050), `payload` JSON/CLOB, `received_ts`, `file_id` FK, `hash` (dedup) |
| `MOP_FILE_INGEST` | AIP file control | `file_id`, `autoroute_id`, `env` (PROD/PSE), `cycle` (C1..C98), `business_date`, `record_count`, `trailer_totals`, `status`, `sha256` |
| `MOP_ORDER_LIFECYCLE` | Golden record | `lifecycle_id`, `cais_order_id`, `trade_order_id`, `aip_control_number`, `account_no`, `fund_account_no`, `security_id`, `order_type`, `amount`, `shares`, `status`, `milestones` JSON, `version` |
| `MOP_AIP_ACTIVITY` | Parsed 050 (and 007/005/006) | `activity_id`, `record_type`, `activity_txn_type`, `flow_class` (PASS_THROUGH/RESPONSE_REQ), `settlement_ind`, `debit_credit_ind`, `amount`, `shares`, `nav`, `trade_dt`, `settle_dt`, `control_no`, `lifecycle_id` FK |
| `MOP_AIP_SETTLEMENT` | Parsed 070/071/072 | `settle_id`, `control_no`, `record_type`, `settle_dt`, `amount`, `dr_cr`, `file_id` |
| `MOP_POSITION_SNAPSHOT` | 052 + internal + B&R per account/security/as-of | `snapshot_id`, `source`, `account_no`, `security_id`, `qty`, `mv`, `as_of_dt` |
| `MOP_CASE` | Work item | `case_id`, `gate` (G1/G2/G3), `case_type`, `lifecycle_id`, `state`, `clean_flag`, `priority`, `sla_due_ts`, `assigned_to`, `maker`, `checker`, `version` |
| `MOP_CHECK_RESULT` | Rule results per case run | `case_id`, `rule_id`, `rule_version`, `outcome`, `severity`, `detail` JSON, `run_ts` |
| `MOP_MATCH_LINK` | Links between records | `link_id`, `left_ref`, `right_ref`, `method`, `confidence`, `linked_by` |
| `MOP_DECISION` | Approve/reject/hold, immutable | `decision_id`, `case_id`, `action`, `reason_code`, `comment`, `actor_id`, `actor_type` (INTERNAL_USER / VENDOR / SYSTEM_POLICY), `role` (MAKER/CHECKER), `decided_ts` |
| `MOP_RELEASE_OUTBOX` | Transactional outbox to downstream | `outbox_id`, `case_id`, `target` (TRADE_API / BR / AIP_FIRM_INPUT / KAFKA topic), `payload`, `idempotency_key`, `status`, `attempts`, `last_error` |
| `MOP_AIP_RESPONSE` | Generated 054/055 (and future 003/004/008/009) | `resp_id`, `case_id`, `record_type`, `control_no`, `file_name`, `sent_ts`, `aip_status` |
| `MOP_AUDIT_LOG` | Append-only state/field changes | `audit_id`, `entity`, `entity_id`, `action`, `before` JSON, `after` JSON, `actor`, `ts` |
| `MOP_RULE_DEF` / `MOP_GATE_POLICY` | Rules & gate dials, versioned, effective-dated | `rule_id`, `version`, `params` JSON, `severity`; `gate`, `case_type`, `mode`, `amount_band`, `checker_required` |
| `MOP_REF_AIP_ACTIVITY_TYPE` | Reference: 050 type code → name, flow class, category | loaded from the AIP PDF table |
| `MOP_AIP_CALENDAR` | AIP business days, holidays, cycle times | used by SLA engine |
| `MOP_COMMENT` / `MOP_ATTACHMENT` | Collaboration | |

Audit tables are insert-only (revoke UPDATE/DELETE from the app role); consider Oracle Blockchain/immutable tables (21c+) if Compliance requires tamper evidence. Retention per firm books-and-records policy (e.g. SEC 17a-4), ASSUMPTION A9. Archival and purge design: §16.

---

## 9. Integration design

### 9.1 CAIS → MOP (G1)
- MOP subscribes to the existing `cais.order.events` topic (consumer group `mop-g1`). **The current Trade Order consumer is re-pointed to `mop.order.released`** (same envelope, plus `mopCaseId`, `mopDecisionId` headers). This is the only change to the existing pipeline.
- Cut-over is controlled by the G1 dial: in `BYPASS`, MOP republishes immediately (shadow/parallel run); `MANUAL` holds.
- Idempotency: `eventId` unique constraint; out-of-order events resolved by `eventTs` + supersede rule FR-15.

### 9.2 AIP SFTP → MOP (G2, G3)
Two options; **recommendation: Option A**.
- **Option A (recommended): MOP owns AIP ingestion.** Built in Phase 1 for all record types, because product and price gates come first (§13). Spring Batch job polls SFTP per cycle (schedule from `MOP_AIP_CALENDAR`, ~10 min after each cycle time), fetches 0046 / 0076 / 1540 files, validates control totals, parses fixed-format records ⟦PLACEHOLDER-09: AIP Data Dictionary record layouts — not included in the supplied PDFs⟧, persists, and drives G2/G3. The existing completion logic is invoked by MOP on release (re-used as a library or called as a service).
- **Option B (lower change, interim):** existing parser keeps parsing but writes to a MOP staging feed instead of completing; completion batch only processes records with a MOP `RELEASED` flag. Faster to start, but leaves two parsers' semantics to keep in sync.

### 9.3 MOP → AIP Firm Input (054/055)
Only if the firm is the AIP responder for these activities (ASSUMPTION A3). Responses are accumulated in `MOP_AIP_RESPONSE`, written as a firm input file and transmitted via the existing DTCC connectivity (Datatrak 05346). Transmission windows aligned to cycles so acks land **before the next day's first cycle** to avoid 104 reminders.

### 9.4 Internal APIs (read-only enrichment)
REST clients with timeouts, retries (Resilience4j), circuit breakers and short-TTL caching (positions per account, 5 min). Responses stored as `MOP_SOURCE_EVENT` snapshots at decision time so the audit shows *what Ops saw*.

### 9.5 Release to downstream
Decision → same transaction writes `MOP_DECISION` + `MOP_RELEASE_OUTBOX` → outbox relay publishes to Kafka (`mop.order.released`, `mop.activity.released`, `mop.position.result`) or calls the REST target with `Idempotency-Key = caseId:decisionId`. Downstream acknowledgement (or Trade/B&R status poll) moves the case to `CONFIRMED_DOWNSTREAM`.

### 9.6 Event contracts (AsyncAPI)
Outbound events (also the feed an external vendor or other consumers can subscribe to): `mop.case.created`, `mop.case.state-changed`, `mop.case.sla-risk`, `mop.decision.recorded`, `mop.release.completed|failed`. CloudEvents envelope, schema registry (Avro or JSON Schema).

---

## 10. Application architecture

### 10.1 Runtime
- **Java 25, Spring Boot 3.5+/4.x**, virtual threads for I/O-bound API calls.
- **Modular monolith** (Spring Modulith or package-enforced modules via ArchUnit): `ingest-cais`, `ingest-aip`, `enrichment`, `matching`, `rules`, `case-workflow`, `decision-api`, `release`, `sla`, `audit`, `admin`. One deployable `mop-service` (2+ pods active/active) plus `mop-batch` (Spring Batch jobs, single active via ShedLock/Oracle lock).
- **Kafka** for inbound CAIS and outbound release/events. **Oracle** for state (single source of truth). No separate workflow engine is required; the case state machine is a small, testable module. (Camunda/Flowable is an option only if Ops wants configurable BPMN routing later; ADR-04.)

### 10.2 UI: React (recommended) vs Thymeleaf
Recommend **React (TypeScript)** with a thin BFF-less design calling the public Gate Decision API directly through the API gateway:
- forces the API-first contract that requirement 13 needs (Thymeleaf server-side rendering tends to grow private controller endpoints that a vendor could never use);
- richer grid/compare/timeline UX for a work-queue app (e.g. AG Grid, virtualised lists);
- Thymeleaf remains acceptable for a small internal **admin** console (rule/policy config) if the team prefers.

### 10.3 Gate Decision API (public, versioned: `/mop/v1`)
OpenAPI 3.1 is the contract; UI and vendor are both clients.

| Method & path | Purpose |
|---|---|
| `GET /cases?gate=&state=&type=&slaRisk=&assignee=&page=` | Work queue |
| `GET /cases/{id}` | Case detail incl. evidence (source snapshots, checks, matches, lifecycle) |
| `POST /cases/{id}/claim` / `release-claim` | Assignment |
| `POST /cases/{id}/decisions` `{action: APPROVE|REJECT|HOLD|RETURN, reasonCode, comment}` | Maker / checker decision (server decides whether a checker is still needed) |
| `POST /cases/{id}/links` | Manual match link |
| `POST /cases/{id}/comments` | Notes |
| `GET /lifecycles/{id}` / `GET /lifecycles?search=` | Golden record & timeline |
| `GET /accounts/{acct}/positions/recon` | Account position comparison |
| `GET /dashboard/summary`, `GET /aip/files?date=` | Control dashboard, file arrival |
| `GET/PUT /admin/policies`, `/admin/rules` | Gate dials and rules (maker-checker on change) |
| `POST /webhooks/subscriptions` | (vendor) event push registration |

Conventions: `ETag`/`If-Match` for optimistic concurrency on decisions; `Idempotency-Key` header on POSTs; RFC 9457 problem+json errors; cursor pagination.

### 10.4 Security
- OIDC SSO (firm IdP) for staff; **OAuth2 client-credentials + mTLS** for the vendor.
- Roles: `MO_VIEWER`, `MO_MAKER`, `MO_CHECKER`, `MO_SUPERVISOR` (kill-switch, policy), `MO_ADMIN`, `MO_VENDOR_OPERATOR`. Maker ≠ checker enforced server-side.
- Attribute-based data scope (e.g. vendor sees only gates/types delegated to it; PII fields masked unless needed).
- Secrets in vault; SFTP keys rotated; all actions audited (§8).

### 10.5 Non-functional requirements
| Area | Target |
|---|---|
| Volume | ≤ 2,000 transactions/day; design headroom 10× (20k/day) |
| Burst | Full AIP cycle file parsed & cases created < 5 min after file arrival |
| UI latency | Queue/list < 1 s p95; case detail < 2 s p95 (incl. live enrichment) |
| Availability | 99.5 % during 05:30-20:30 ET Mon-Fri and Sat C98 window |
| Data | RPO 0 (Oracle Data Guard), RTO ≤ 1 h |
| Audit | 100 % of decisions/state changes; retention per policy (A9) |
| Observability | OpenTelemetry traces across ingest→case→release; metrics: queue depth, age, SLA breaches, match rate, auto-approve rate, release failures |

### 10.6 SLA engine
Calendar-aware (AIP business days, holidays, cycle times in ET). Computes per case `sla_due_ts` from the governing AIP rule (e.g. 054 before next-day first cycle; pass-through debit before SD; SD-1 C98 exit cut-off) and internal SLAs (e.g. G1 within 2 business hours of receipt). Escalation tiers: amber at 50 % of window, red at 80 %, supervisor page at breach.

---

## 11. Future state: external middle-office vendor (requirement 13)

Built-in from day one, not bolted on:
1. **Same API, different client.** The vendor uses `/mop/v1` exactly as the React UI does. CI enforces this: the UI may only call operations tagged `public` in the OpenAPI spec.
2. **Delegation model.** `MOP_GATE_POLICY` gains `decision_owner = INTERNAL | VENDOR | VENDOR_WITH_INTERNAL_CHECKER`. Firm keeps supervision: kill-switch, override, and sampling-based QA of vendor decisions.
3. **Event push.** Vendor subscribes to `mop.case.created` / `sla-risk` via webhook or a dedicated Kafka topic; no polling needed.
4. **Evidence completeness.** Case detail API returns all evidence (snapshots) so the vendor never needs direct access to firm systems.
5. **Sandbox & certification.** PSE/test environment fed with AIP PSE files (Autoroute 0298xxxx) and synthetic CAIS events; contract tests published to the vendor.
6. **Commercial/regulatory hooks.** Actor type `VENDOR` on every decision, vendor SLAs measured from the same SLA engine, data-sharing scope reviewed by Compliance/InfoSec.

---

## 12. Spec-based development approach

"Spec-based" here means **the specification artefacts are the source of truth and are executable**; code is generated from or verified against them in CI.

### 12.1 Spec repository layout (`mop-specs`)
```
mop-specs/
  openapi/mop-v1.yaml                 # Gate Decision API (public contract)
  asyncapi/mop-events.yaml            # inbound CAIS (⟦PLACEHOLDER-01⟧) + outbound MOP events
  schemas/canonical/*.json            # canonical Order, Activity, Position, Case, Decision
  schemas/aip/*.yaml                  # AIP record layouts (from DTCC data dictionary ⟦PLACEHOLDER-09⟧)
  db/migrations/V*.sql                # Oracle DDL (Flyway)
  rules/catalogue.yaml                # G1/G2/G3 checks with ids, severity, params
  reference/aip-activity-types.csv    # 050 type → flow class/category (from AIP PDF)
  features/*.feature                  # Gherkin acceptance criteria per FR
  fixtures/aip/*.txt, fixtures/cais/*.json   # golden files
  adr/ADR-*.md                        # decisions
```

### 12.2 Pipeline
1. **Spec PR first.** Every story starts with a spec change (OpenAPI/AsyncAPI/schema/rule/feature) reviewed by Ops (features, rules) and Engineering (contracts).
2. **Lint & diff**: Spectral (OpenAPI/AsyncAPI), breaking-change detection (oasdiff) — breaking changes to `/v1` blocked.
3. **Generate**: Java interfaces/DTOs (openapi-generator, spring), TypeScript client for React, JSON-schema validators.
4. **Verify**: Cucumber runs `features/*.feature` against the service (Testcontainers: Oracle Free, Kafka, SFTP); contract tests (Spring Cloud Contract or Pact) for Trade API, Positions API, B&R and CAIS stubs; AIP parser golden-file tests.
5. **Trace**: each feature tagged `@FR-xx`; CI publishes a traceability report (FR → feature → test result).

### 12.3 Example acceptance spec (G2)
```gherkin
@FR-24 @FR-21
Feature: Approving a response-required capital call activity
  Scenario: Clean match is approved and acknowledged
    Given a released Trade Order for account "A123" security "NSCC0001" type CAPITAL_CALL amount 250000.00
    And AIP file "02530046" cycle "C3" contains a 050 with type 53, settlement indicator 1, debit firm, amount 250000.00
    When the G2 case is created
    Then check "G2-01" is "PASS" and the case is "PENDING_REVIEW"
    When user "maker1" approves and user "checker1" approves
    Then an outbox entry to "BR_COMPLETION" is created with idempotency key "<caseId>:<decisionId>"
    And a 054 Activity Acknowledgement is queued for the next firm input transmission
    And the case SLA shows "ack due before next AIP business day C1"
```

---

## 13. Development plan

Assumed team: 1 tech lead/architect, 3 Java engineers, 1-2 React engineers, 1 QA automation, 1 BA/Ops SME (part-time Ops lead for UAT), 0.5 DevOps. Two-week sprints. Durations are estimates to be re-baselined after Phase 0 when the placeholders are filled.

**v0.3 sequencing: reference data first (product → price → position/activity → orders).** This follows the order in which AIP itself processes record groups (DTCC AIP Implementation Guide, "Processing Orders of Records"): **Group 1** Security General Profile (061) → **Group 2** Security Announcement (062) and Security Contact (063) → **Group 3** Position (052), Valuation (060) and Activity (050) → **Group 4** Orders (001/002). Each group must finish processing before the next starts. AIP also rejects later records for a fund with no active Security Contact (reject 0542) and validates orders against the 061/062 repositories. So a security that is not set up and priced correctly will break every gate after it. The portal is built in the same order.

| Phase | Weeks | AIP group | Spec deliverables (done first) | Build deliverables | Exit criteria |
|---|---|---|---|---|---|
| **0. Discovery & spec baseline** | 1-2 | n/a | Fill ⟦PLACEHOLDER-01…13⟧ (priority: 09 AIP layouts, 10-12 SRPM and xref, 13 cut-off); canonical schemas v0; ADR-01…04; rule catalogue v0 with Ops; confirm assumptions A1-A15 | Repo, CI pipeline, Oracle schema v0 + V2, environments (DEV/SIT/UAT) | Signed-off scope; specs reviewed by Ops & Eng |
| **1. Foundation + security xref + G4 Product & Announcement** | 3-7 | 1-2 | AIP record schemas 061/062/063 (+ 050/052/060/070 for parsing); xref rules; G4 rules; SRPM product interface (PLACEHOLDER-10) | Platform skeleton (case/workflow, decision API, audit, outbox, maker-checker); **AIP SFTP ingest + parser + file control for all record types**; security xref with SRPM lookup and manual mapping; G4 diffs and SRPM product publish; React shell (queues, case detail, xref screen); **read-only view of all other AIP records from day one** | ≥ 99 % of AIP ids in PSE files translate; new and changed products and windows reach SRPM only through G4 |
| **2. G5 Pricing gate** | 8-12 | 3 (060) | 060 layout; G5 rules; tolerance bands; golden-price rules; SRPM pricing interface (PLACEHOLDER-11); cut-off (PLACEHOLDER-13) | Price candidates, checks, review grid, coverage dashboard, restatement impact; **2 weeks shadow** vs prices SRPM holds today; then the SRPM pricing adapter, read-back recon, cut-off/stale policy; auto-approve for clean actual NAVs | Approved prices drive daily valuation; price coverage and staleness KPIs live |
| **3. G3 Position Recon gate** | 13-15 | 3 (052) | G3 rules, features FR-30…32 | 052 vs internal vs B&R recon, **valued with G5 approved prices**, break workflow, projected position | Daily recon live; breaks aged & owned |
| **4. G2 Activity & Settlement gate** | 16-21 | 3 (050) + settlement | G2 rules, 054/055 layouts, SLA rules from AIP calendar, features FR-20…27 | Activity classification, settlement 070 view, B&R completion release, AIP firm-input writer, SLA engine & escalations | Parallel run vs existing parser; first live 054/055 in PSE then prod |
| **5. G1 Order Intake gate** | 22-25 | 4 (orders) | G1 rules, CAIS AsyncAPI (PLACEHOLDER-01), `mop.order.released`, features FR-10…15 | CAIS consumer, checks (incl. G1-05 against G4-approved windows), outbox release, re-point Trade Order consumer behind dial; kill-switch | Parallel run 2 weeks in `BYPASS` with 0 diffs, then `MANUAL` in prod |
| **6. Hardening & policy tuning** | 26-28 | n/a | NFR specs, reports FR-45, notifications FR-46, archival & retention (§16) | Performance, DR test, observability, `AUTO_IF_CLEAN` for agreed low-risk types | Go-live readiness; audit/compliance sign-off |
| **7. Vendor-readiness** | 27-30 (overlaps) | n/a | Partner API profile (scopes, webhooks), sandbox data spec | mTLS/OAuth client-credentials, delegation model, webhook dispatcher, sandbox env | External contract tests pass against sandbox |

Why this order also helps delivery:
- The CAIS order format (PLACEHOLDER-01) is still outstanding. Putting G1 last takes it off the critical path.
- Every later gate keys on the translated security and the approved price, so building those first removes the most common cause of breaks in G2 and G3.
- The AIP parser is built in Phase 1 for all record types, so Ops can see activity, positions and settlement read-only long before those gates go live.
- The DTCC AIP Best Practice Guide says the Activity record's Related Control Number should carry the Control Number of the related Order. This helps the matching in §7.4 (assumption A2).

Critical path: Phase 0 placeholders (AIP layouts, SRPM interfaces, xref source, cut-off) → Phase 1 parser + xref → Phase 2 pricing. Total about 28-30 weeks; first business value (controlled products and prices) at about week 12.

### 13.1 Key risks
| Risk | Mitigation |
|---|---|
| Gate delays cause AIP closures (104 → closed after 5 days; SD-1 C98) or missed pass-through debits | SLA engine with AIP deadlines, escalation, `AUTO_IF_CLEAN` for low-risk types, kill-switch only stops release (not visibility) |
| No reliable join key CAIS ↔ AIP (A2) | Matching ladder §7.4, manual link UI, feedback to CAIS to carry control number |
| Double booking on retry | Outbox + idempotency keys; downstream idempotency verified by contract tests |
| Ops capacity: 2k items/day manual review | Clean-item batch approve (with checker), auto-approve by policy, prioritised queues |
| Placeholder specs change late | Canonical model isolates source formats; adapters per source |
| Vendor replacement scope creep | API-only rule enforced in CI from Phase 1 |

---

## 14. Requirement traceability (to the original brief)

| Brief item | Where addressed |
|---|---|
| 1-2 CAIS marketplace order entry | §4.1, G1 |
| 3 Polled events → Kafka → pending Trade Orders; create/cancel/NIGO | §9.1, FR-10…15 |
| 4-5 CAIS → Fund Admin/TA; AIP Activity back | §4.2, G2 |
| 6 SFTP parse → complete order, confirms | §9.2 (Option A/B), FR-24 release to B&R |
| 7 Ops needs a gate before ingestion/processing | Gates G1/G2/G3, §6, FR-40…44 |
| 8 Single pane of glass across CAIS, AIP activity & position, Trade, B&R | §5.1, FR-01…06 |
| 9 Oracle for state | §8 |
| 10 React/Thymeleaf, Java 25/Spring Boot, Batch | §10.1-10.2 |
| 11 Pending ALT orders API, Positions API | §4.3-4.4, §9.4 |
| 12 1-2k/day | §10.5 |
| 13 UI replaceable by external MO vendor | §10.3, §11 |
| 14 Spec-based dev plan; CAIS/internal specs to follow; AIP PDFs | §12-13, placeholders, §4.2 |
| 15 Draw.io component diagram | `MOP_Component_Diagram.drawio` |
| Follow-up: archival / retention | §16 |
| Follow-up: scale to 20k-50k/day | §17 |
| Follow-up: product announcements and pricing (SRPM), AIP-ID translation | §18 |

---

## 15. Assumptions and open questions

| ID | Assumption / question | Impact if wrong |
|---|---|---|
| A1 | Does the firm receive AIP order records (005/006/007) for CAIS-originated orders, or only 050/052/070? | Lifecycle milestones; G2 may also gate 007 confirmations |
| A2 | Does CAIS pass a stable **AIP Control Number** (or its order id) that appears on 050/070? | Matching accuracy; manual effort |
| A3 | Is the firm (not CAIS) the AIP party that must send 054/055 for response-required activity? | Whether MOP writes firm input files |
| A4 | Which AIP output cycles the firm actually pulls today (all, or C1/C98 only)? | SLA timing |
| A5 | Is there a CAIS write-back API to reject/notify on NIGO or Ops rejection? | FR-13 notify |
| A6 | Existing Trade Order consumer can be re-pointed to a new topic with the same payload | G1 cut-over approach |
| A7 | Existing AIP parser/completion logic can be reused as a library/service (Option A) | Effort in Phase 3 |
| A8 | Tolerances, maker-checker thresholds and auto-approve candidates to be set by Ops | Rules config |
| A9 | Retention period, immutability and on-line window for MOP decisions/audit/snapshots (working assumption: 90 days to 1 year on-line in Oracle; 6 years WORM, first 2 easily accessible, per SEC 17a-4). **To be confirmed with Compliance.** | Archive design (§16), storage sizing, legal-hold process |
| A10 | Positions API returns real-time intraday positions including pending trades, or settled only | G1-06 and G3 projection logic |
| A11 | Volume could grow to 20k-50k transactions/day | Scale path (§17) must stay open in Phase 0-5 design choices |
| A12 | SRPM can take product and price updates by **one of**: a file extract, an API call or a Kafka event (path not yet agreed). MOP supports all three behind one outbound port. | SRPM adapter choice (§18.6) |
| A13 | AIP's 16-byte NSCC Security Issue Number does not carry the firm CUSIP/ISIN; a translation (xref) is needed, seeded from SRPM/security master and maintained by Ops | Every gate that keys on security (G1-G5) |
| A14 | AIP 060 Valuation is the primary NAV source for AIP-serviced ALT products; other vendors (if any) are secondary | Golden-price rules (§18.5) |
| A15 | Daily valuation in B&R reads the price SRPM holds at cut-off; if no new approved price, prior price carries forward with a stale flag | G5 cut-off policy |

### Placeholders to be supplied
| ID | Item |
|---|---|
| PLACEHOLDER-01 | CAIS order event format (create, cancel, NIGO) |
| PLACEHOLDER-02 | Internal Pending ALT Orders API |
| PLACEHOLDER-03 | Trade Order create/cancel API (current consumer contract) |
| PLACEHOLDER-04 | Internal ALT Positions API |
| PLACEHOLDER-05 | Books & Records interfaces (account master, trade lookup, completion, adjustment) |
| PLACEHOLDER-06 | CAIS write-back / notification API (if any) |
| PLACEHOLDER-07 | Investor eligibility / suitability data source |
| PLACEHOLDER-08 | Cash / funding availability source |
| PLACEHOLDER-09 | DTCC AIP Data Dictionary record layouts (field positions for 050, 052, 007, 070-072, 054, 055; also 060, 061, 062, 063, 064) |
| PLACEHOLDER-10 | SRPM product interface (file extract / API / Kafka): product create/update, offering windows, acknowledgement |
| PLACEHOLDER-11 | SRPM pricing interface (file extract / API / Kafka): price load, price status, acknowledgement |
| PLACEHOLDER-12 | Identifier translation source: SRPM or security-master lookup from NSCC Security Issue Number to firm CUSIP / ISIN |
| PLACEHOLDER-13 | Daily valuation batch schedule and price cut-off time |

---

## 16. Data archival and retention

### 16.1 Principles
- **MOP is not the system of record for trades or positions.** Books & Records and the internal Trade System remain the systems of record. MOP is the system of record only for **the gate decision**: what Ops saw (evidence snapshots), what checks ran, who decided what and when, and what was released.
- What MOP must keep long-term is therefore the **control evidence**, not a second copy of the books.
- Retention periods below are **working assumptions pending Compliance sign-off (ASSUMPTION A9)**.

### 16.2 Data tiers
| Tier | Where | What | Window (assumed) | Access |
|---|---|---|---|---|
| **Hot / on-line** | Oracle `MOP` schema | Open cases, plus closed cases and their lifecycle, checks, decisions, snapshots | Active + **90 days to 1 year** after case closure (configurable per table) | Full UI and API |
| **Archive / WORM** | Immutable (WORM) object storage or the firm's 17a-4-compliant archive (e.g. S3 Object Lock in compliance mode, or the firm's existing records vault) | Decisions, audit trail, check results, raw source payloads and evidence snapshots, AIP files as received, released payloads | **6 years total**, first **2 years easily accessible** (SEC 17a-4 pattern) | Read-only retrieval via an archive search API / Ops "retrieve case" screen |
| **Purged** | n/a | Data past retention with no legal hold | After the retention period | Deletion logged and certified |

### 16.3 What is archived, per table
| Table(s) | Archive? | Notes |
|---|---|---|
| `MOP_DECISION`, `MOP_AUDIT_LOG`, `MOP_CHECK_RESULT`, `MOP_MATCH_LINK` | Yes | Core control evidence |
| `MOP_SOURCE_EVENT` (raw CAIS / AIP / API snapshots) | Yes | Proves what was shown to the decision-maker |
| `MOP_FILE_INGEST` + original AIP files | Yes | Files stored byte-for-byte with SHA-256 |
| `MOP_AIP_RESPONSE` (054/055 sent) | Yes | Outbound regulatory-relevant messages |
| `MOP_CASE`, `MOP_ORDER_LIFECYCLE`, `MOP_AIP_ACTIVITY`, `MOP_AIP_SETTLEMENT`, `MOP_POSITION_SNAPSHOT` | Yes (as a case bundle) | Archived as part of the case package so a case can be fully re-assembled |
| `MOP_RELEASE_OUTBOX` | Summary only | Delivery status and idempotency key kept, payload already in the bundle |
| `MOP_RULE_DEF`, `MOP_GATE_POLICY` (all versions) | Yes, on every change | Needed to prove which rule/policy version applied to a decision |
| `MOP_COMMENT`, `MOP_ATTACHMENT` | Yes | Part of the case record |

### 16.4 Archive package format
- One **case bundle** per closed case: a JSON (or Parquet for bulk tables) document containing the case, lifecycle, checks, decisions, audit rows, evidence snapshots, and references to archived source files; plus a manifest with SHA-256 of every element.
- Bundles grouped into daily archive batches with a signed manifest (hash chain across batches) for tamper evidence.
- Bundle schema versioned in the spec repo (`schemas/archive/case-bundle-v1.json`) so old bundles remain readable after code changes.

### 16.5 Archive and purge process
1. **Eligibility**: nightly `mop-batch` job selects cases closed more than N days ago (N per policy, default 365) with no open legal hold and all downstream releases confirmed.
2. **Package and write** case bundles to WORM storage; verify by reading back and comparing hashes.
3. **Record** the archive pointer in a small permanent index table `MOP_ARCHIVE_INDEX` (case id, keys such as CAIS order id / AIP control number / account / dates, archive location, hash, retention-until date). The index stays in Oracle so old cases remain searchable.
4. **Purge** the archived rows from live tables. Because the large tables are date-partitioned (§17), purge is done by **dropping or exchanging whole partitions** once every case in that partition is archived, not by row deletes.
5. **Report**: daily archive/purge control report (counts in = counts archived = counts purged), exceptions alerted.
6. **Expiry**: at the end of retention, WORM objects expire (or are deleted by the records system), and the index row is marked `EXPIRED` with a deletion certificate reference.

### 16.6 Legal hold and retrieval
- `MOP_LEGAL_HOLD` (hold id, scope by account / order / date range, requested by, approved by). Held cases are never purged; WORM objects get a legal-hold flag.
- Retrieval: Ops or Compliance search `MOP_ARCHIVE_INDEX` in the UI; the archive API re-hydrates the bundle into a read-only case view. SLA assumption: minutes for years 1-2, hours acceptable for years 3-6.

### 16.7 Other considerations
- **PII minimisation**: archive bundles inherit the same masking/entitlements as live data; encryption at rest with firm-managed keys; key rotation must not make old bundles unreadable.
- **Oracle backups are not the archive**: RMAN/Data Guard serve DR only and follow their own shorter retention.
- **Lower environments**: no production data is copied without masking; archives are not restored to lower environments.
- **Vendor future state (§11)**: decisions made by an external MO vendor are archived by the firm in the same way; vendor copies are governed by contract.
- **Open items**: confirm retention periods, on-line window, WORM platform (existing firm archive vs new bucket), and whether MOP evidence is classed as a required record or supporting record (ASSUMPTION A9).

---

## 17. Scale-path considerations (20k-50k transactions/day)

The v1 design targets 1-2k/day with 10x headroom. If volumes grow to **20k-50k/day**, the architecture stays the same; these are the changes to plan for, and v1 design choices should not close them off.

| Area | v1 (1-2k/day) | Scale path (20k-50k/day) |
|---|---|---|
| **Intake** | Consume the existing CAIS Kafka topic; single consumer group | Kafka-direct intake end to end, topic **partitioned by account or CAIS order id** (preserves per-order ordering for FR-15), consumer concurrency per partition, **backpressure** (pause/resume consumers when DB or downstream lags), dead-letter topics |
| **Ops workload** | Manual review of most items, `AUTO_IF_CLEAN` for a few types | **Rules-based auto-approval is the default**: Ops works only exceptions, NIGO, unmatched activity, threshold breaches and sampled QA. Without this, manual review cannot keep up at 50k/day. Auto-approve rate becomes a key metric. |
| **AIP parsing** | Sequential Spring Batch step per file | **Parallel, chunked parsing** (Spring Batch partitioned steps / multi-threaded chunks), file split by record ranges, idempotent chunk commits, restartable jobs |
| **Database** | Monthly partitioning of raw tables | **Date-range partitioning** (interval partitions by business date) of the four large tables: `MOP_SOURCE_EVENT`, `MOP_AUDIT_LOG`, `MOP_CHECK_RESULT`, `MOP_CASE`/lifecycle. Expected size **about 100-250 GB/year** at 20k-50k/day. Local indexes; partition drop for purge (§16); JSON payloads compressed (Advanced Compression / SecureFiles) |
| **Concurrency & delivery** | Optimistic locking + outbox | Same pattern, it already scales: **optimistic locking** (`version` / ETag) on cases, **transactional outbox** with multiple relay workers using `SKIP LOCKED`, idempotency keys downstream |
| **UI & dashboards** | Direct queries | **Server-side paging, filtering and sorting** only (no client-side full loads); **summary/aggregate tables** (or materialised views) refreshed incrementally for dashboards and counts; async export for large reports |
| **Services** | 2 pods active/active + 1 batch | **Stateless services scaled horizontally** (HPA on CPU and Kafka lag); batch workers scaled per partition; ShedLock for singleton jobs; read replica (Active Data Guard) for reporting/search if needed |
| **Enrichment** | Live API call per case with short cache | Bulk / batched lookups (positions per account set), larger cache, rate limits agreed with internal API owners; pre-fetch per AIP file |

Suggested trigger points: start the scale-path work when sustained volume exceeds ~5k/day, or when manual queue age exceeds the SLA for more than 5 business days in a month. Load test at 3x the forecast peak (whole AIP cycle file + CAIS burst at once) before each step up.

---

## 18. Product announcements and pricing (v0.2 extension)

### 18.1 Why
AIP carries more than orders. Funds also use it to publish **what the product is** (061 Security General Profile), **when it can be traded** (062 Security Announcement: subscription, redemption/tender, distribution, capital call, series creation/roll-up windows) and **what it is worth** (060 Valuation: NAV, GNAV and/or HNAV, flagged actual or estimated). The firm manages products and prices in its product catalog, **SRPM** (S&P). Today there is no agreed path from AIP into SRPM.

**Pricing is the key control.** The price SRPM holds drives the daily valuation of every ALT position. A wrong, stale or mis-mapped NAV mis-states client positions and statements across every account in that product. So pricing gets its own gate (G5), the same as orders.

### 18.2 What AIP provides (from the supplied PDFs)
| Record | What it carries `[AIP]` | MOP use |
|---|---|---|
| **061 Security General Profile** | Security-level information. NSCC acts as the security master and assigns a **16-byte NSCC Security Issue Number** that all later AIP records must use. Has a "Last Updated" field. Hedge-fund parent/escrow links (Sub-Type Eligible Indicator, Fund Sub-Type Indicator, Related Parent NSCC Security Issue Number). Security Types include 01 Hedge Fund, 02 Fund of Funds, 12 Registered Hedge Fund. | Create/update product in SRPM (G4); xref seed |
| **062 Security Announcement** | Start/end of an open period by announcement type (subscription, redemption/tender offer, distribution, 14 = Capital Call, 24 = Series Creation, 25 = Series Roll-up). Orders are validated against it by AIP. | Offering windows to SRPM (G4); feeds G1-05 check |
| **063 Security Contact** | Fund contact details by contact type (administrator, settlement, etc.) | Reference only (shown in UI, optional to SRPM) |
| **060 Valuation** | NAV, GNAV and/or HNAV for a security, on the fund's schedule (daily, weekly, monthly), marked **actual or estimated**. Expected after redemptions/tenders when the value is not known at trade time. | Price candidate (G5) |
| **064 Security Request** (firm → fund) | Firm asks for a refreshed 061 / 062 / 063 (Request Type 01 / 02 / 03); 106 reminders; fund answers 065 or rejects 066 | Ops can request missing or stale reference data from the portal |
| Other price evidence | 050 Type 74 Delayed NAV Purchase (final NAV, shares, money), 050 Type 09 Fund Price Adjustment, 052 Position (closing balance and quantity give an implied price) | Corroboration checks in G5 |

### 18.3 Identifier translation (security xref)
AIP identifies an ALT product by the 16-byte **NSCC Security Issue Number** (and a Series NSCC Security Issue Number for series funds). The firm keys products by **internal CUSIP** and/or **ISIN** and the **SRPM product id**. MOP owns a translation table, and every gate goes through it.

`MOP_SECURITY_XREF`: `xref_id`, `nscc_security_issue_no` (16), `series_nscc_security_issue_no`, `parent_nscc_security_issue_no`, `cusip`, `isin`, `srpm_product_id`, `fund_name`, `security_type`, `status` (PROPOSED / ACTIVE / RETIRED), `source` (SRPM_LOOKUP / MANUAL / AIP_061), `effective_from`, `effective_to`, `version`.

Rules:
- **Resolution order**: active xref row → SRPM / security-master lookup ⟦PLACEHOLDER-12⟧ → **unresolved**.
- Unresolved ids raise an **XREF case** (handled with G4). New mappings are entered by Ops with maker-checker, then the case is released. Records already held for that security (G1 to G5) are re-run when the mapping becomes ACTIVE.
- One NSCC id maps to one CUSIP/ISIN at a time (effective-dated). Series ids map to the parent product unless SRPM models series separately (open question, A13).
- Escrow → final-fund links (061 parent/child; 050 Types 64/67) are kept so positions and prices roll up correctly.
- Matching in §7.4 and G3 recon use the translated firm id. The AIP id is stored alongside for audit.
- **Ownership (v0.3 decision):** MOP owns the xref for now. The NSCC id is NSCC-assigned (NSCC acts as security master for AIP), so it is a stable industry key, not a fund-specific code. Every outbound product and price message to SRPM therefore **carries the NSCC Security Issue Number, Series NSCC Security Issue Number and Parent NSCC Security Issue Number** as informational fields. SRPM can adopt them as extended attributes when it chooses. If it does, the xref can switch to reading from SRPM (SRPM_LOOKUP) with no change to the gates.

### 18.4 Gate G4: Product & Announcement
Flow: AIP 061/062/063 ingested (Records Output 0046) → xref resolve → diff against the current SRPM product → checks → Ops review → release to SRPM.

| Case type | Trigger |
|---|---|
| `PRODUCT_NEW` | 061 for an NSCC id not yet in SRPM |
| `PRODUCT_UPDATE` | 061 with a newer "Last Updated" and a change in a tracked field |
| `ANNOUNCEMENT` | 062 new, updated or deleted (incl. series creation 24, roll-up 25, capital call 14) |
| `XREF_UNRESOLVED` | Any AIP record whose NSCC id cannot be translated |

| ID | Check | Default |
|---|---|---|
| G4-01 | NSCC id translates to an active CUSIP/ISIN/SRPM id | BLOCK (opens XREF case) |
| G4-02 | Field-level diff vs SRPM shown; changes to tracked fields (name, security type, currency, share class, parent/escrow link, minimums) need review | WARN |
| G4-03 | Security type / sub-type consistent with SRPM product classification | WARN |
| G4-04 | Escrow child has a valid, translated parent (061 Related Parent) | BLOCK |
| G4-05 | Announcement dates valid: start ≤ end, settlement/trade dates inside the window, not in the past on receipt | BLOCK |
| G4-06 | Announcement overlaps or conflicts with an existing active window of the same type | WARN |
| G4-07 | Series creation / roll-up references an existing product and a unique series name | BLOCK |
| G4-08 | Product is on the approved ALT shelf (new products may need a product-approval reference) ⟦PLACEHOLDER: product approval source⟧ | WARN |

On approval: publish the product or announcement to SRPM (§18.6). Approved announcement windows also feed G1 check G1-05 (window open), so a CAIS order outside an approved window shows up at intake.

### 18.5 Gate G5: Pricing (key control)
Flow: AIP 060 (each Records Output cycle) and other evidence → xref resolve → build the **price candidate** per security and as-of date → checks → Ops review (or policy auto-approve) → release the **approved price** to SRPM before the valuation cut-off ⟦PLACEHOLDER-13⟧ → SRPM/B&R value positions.

**Golden-price rules** (configurable per product):
1. One approved price per security per as-of date per price type (NAV; GNAV/HNAV stored as supporting data unless the product values on them).
2. Source priority: AIP 060 *actual* → AIP 060 *estimated* (flagged) → other configured vendor (if any, A14) → carry-forward of the last approved price (flagged STALE).
3. A later **actual** replaces an earlier **estimated** for the same as-of date. This is a restatement and goes to review.
4. A price for a past as-of date (back-dated correction) is a restatement: it needs checker approval and shows its valuation impact first.

| ID | Check | Default |
|---|---|---|
| G5-01 | NSCC id translates to active CUSIP/ISIN/SRPM id | BLOCK |
| G5-02 | Day-over-day (or period-over-period) move within tolerance band for the product type (e.g. ±3 % daily-priced NTR/BDC, ±10 % monthly hedge fund, configurable) | BLOCK above band |
| G5-03 | Price is positive, currency matches product, precision within limits | BLOCK |
| G5-04 | Staleness: no new price within the product's expected frequency (daily / weekly / monthly from 060 schedule or SRPM) | Opens `PRICE_STALE` case |
| G5-05 | Estimated price flagged; policy decides whether estimated prices can be released | WARN |
| G5-06 | Corroboration: implied price from latest 052 (value ÷ quantity) and any 050 Type 74 / 09 NAV for the same date agree within tolerance | WARN |
| G5-07 | Restatement / back-dated price: compute impact (accounts × Δ market value) before approval | BLOCK until checker |
| G5-08 | Held but unpriced: securities with open positions (Positions API) and no approved price for today | Opens `PRICE_MISSING` case, dashboard KPI |
| G5-09 | Duplicate price (same security, date, type, value) | Auto-close, INFO |
| G5-10 | Price moves the product's total firm-wide market value by more than a set amount (e.g. $X m) | Checker required |

Ops screens for pricing:
- **Price review grid**: today's candidates with prior price, % change, source, actual/estimated flag, corroboration result and held market value (from positions) so the biggest exposures are worked first.
- **Price history chart** per security (approved vs candidates, restatements marked).
- **Coverage dashboard**: % of held ALT securities with an approved price for today, stale count by age, minutes to cut-off.
- **Impact preview** for restatements: affected accounts and the change in market value.

Cut-off policy (A15): at the valuation cut-off, any security without an approved price for today keeps its last approved price in SRPM with a **STALE** flag, and a supervisor alert is sent. Ops can still approve after cut-off; this is released as a correction for the next valuation run.

G5 is the strongest candidate for `AUTO_IF_CLEAN`: a daily NAV from AIP that is *actual*, translated, within band and corroborated can be released automatically, so Ops only works the exceptions.

### 18.6 SRPM integration (outbound port, three adapters)
The SRPM path is not decided (A12). MOP publishes product and price **once, in one canonical form**, through an outbound port `SrpmPublisher` with three interchangeable adapters, selected by configuration per message type:

| Adapter | How | Acknowledgement |
|---|---|---|
| **File extract** | Batch writes a delimited or fixed-format extract (products; prices) to an SFTP/shared drop at scheduled times and before the valuation cut-off; control trailer with counts and totals | SRPM ack/reject file, or MOP reconciles by reading back from SRPM |
| **API call** | REST call per item or batch, with `Idempotency-Key` | Synchronous response; retries via the outbox |
| **Kafka event** | `mop.product.released`, `mop.price.released` (CloudEvents, schema registry) | SRPM ack topic, or read-back reconcile |

All three are driven from `MOP_RELEASE_OUTBOX` (§9.5), so release is idempotent and auditable whichever adapter is used. A daily **SRPM read-back reconciliation** confirms that SRPM holds the approved price and product values, and opens a case on mismatch. Every payload includes the NSCC ids (§18.3) alongside CUSIP/ISIN/SRPM id. Canonical payloads: `schemas/canonical/product.json`, `price.json` ⟦to be mapped to SRPM fields once PLACEHOLDER-10/11 arrive⟧.

### 18.7 Data additions (Oracle)

> Superseded in detail by **TDD-001** (generic store), **TDD-002** §7 (curated product and price) and **ADR-005**: AIP records are landed in one generic table, then curated into purpose-built tables. The xref is held as an identifier table (`mop_security_identifier`) rather than the column-per-id layout below. The table below is kept as the logical view.

| Table | Purpose |
|---|---|
| `MOP_SECURITY_XREF` | Identifier translation (§18.3) |
| `MOP_PRODUCT_SNAPSHOT` | Parsed 061/063 and the SRPM view at decision time (for diffs) |
| `MOP_ANNOUNCEMENT` | Parsed 062: type, start/end, trade/settle dates, restrictions, series name, status |
| `MOP_PRICE_CANDIDATE` | Every inbound price: security, as-of date, price type (NAV/GNAV/HNAV), value, currency, actual/estimated, source, file id |
| `MOP_PRICE_APPROVED` | One row per security × as-of date × price type, with status (APPROVED / STALE_CARRY_FORWARD / RESTATED), decision id, released-to-SRPM timestamp. Interval-partitioned by as-of date. |
| `MOP_PRICE_TOLERANCE` | Bands by product type / security, versioned with maker-checker |

New case types in `MOP_CASE`: `PRODUCT_NEW`, `PRODUCT_UPDATE`, `ANNOUNCEMENT`, `XREF_UNRESOLVED`, `PRICE`, `PRICE_STALE`, `PRICE_MISSING`, `PRICE_RESTATEMENT`. Archival (§16) applies the same way; approved prices are kept as evidence for statement values.

### 18.8 Plan impact
From v0.3, product and price come first in the plan (§13): security xref and G4 in Phase 1, G5 pricing in Phase 2. That puts them ahead of positions, activity and orders, matching the AIP processing groups.

### 18.9 Open questions for product and pricing
1. Which SRPM path (file, API, Kafka) and who owns the SRPM side? (A12, PLACEHOLDER-10/11)
2. Where does the NSCC id → CUSIP/ISIN translation live today, if anywhere? (A13, PLACEHOLDER-12)
3. Are any ALT products priced from a source other than AIP 060? (A14)
4. What is the daily valuation cut-off, and does SRPM or B&R apply the price to positions? (A15, PLACEHOLDER-13)
5. Do series funds exist as separate SRPM products or roll up to the parent?
6. Which tracked 061 fields should SRPM accept from AIP, and which stay owned by the product team?

### Sources for v0.3 sequencing
- DTCC, *AIP Implementation Guide v1*, "Processing Orders of Records" and "Input": https://www.dtcc.com/-/media/Files/Downloads/Investment-Product-Services/Wealth-Management-Services/AIP/AIP-Implementation-Guide-v1.pdf
- DTCC, *AIP Best Practice Guide* (09/2024): https://www.dtcc.com/-/media/Files/Downloads/Investment-Product-Services/Wealth-Management-Services/AIP/AIP-Best-Practice-Guide-092024.pdf
- DTCC AIP Transaction Flows supplied in the project (Security General Profile, Security Contact (reject 0542), Security Announcement)
