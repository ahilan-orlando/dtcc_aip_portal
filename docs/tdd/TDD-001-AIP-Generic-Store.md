# TDD-001: Feature 1, AIP Generic Store (fetch and land)

| | |
|---|---|
| Status | Draft for review |
| Date | 28 Nov 2026 |
| Parent spec | `docs/MOP_Design_Spec_and_Dev_Plan.md` v0.3, §9.2 Option A, §13 Phase 1 |
| Decision | ADR-005 (two-step store: generic landing first, purpose-built curation second) |
| Next feature | TDD-002, Feature 2: Product & Pricing curation and gates (builds on this store) |
| Scope | Fetch every AIP Records Output file, keep the raw file, and land **every record of every type** in one generic table, with file control, timing alerts and a file monitor. **No business parsing or gating** in this feature. |

> `⟦PLACEHOLDER-xx⟧` markers refer to the spec's placeholder list. Field positions come from the DTCC AIP data dictionary (PLACEHOLDER-09), which is not in the supplied PDFs.

---

## 1. Why this is Feature 1
- Every later gate (product, price, position, activity, orders) reads from this store, so it is built once and first.
- It can go live **without the field layouts, SRPM or any internal API**. It only needs SFTP access and the record-type code position, which de-risks the start.
- From day one it builds a searchable history of everything AIP sends. When Feature 2 and the later phases start, their data is already there (ADR-005).
- Ops gets an AIP **file monitor** straight away: which files arrived, in which cycle, how many records of each type, and whether control totals matched.

## 2. Goals and non-goals
**Goals**
1. Pick up every Records Output file in every AIP cycle, in production (02530046) and in PSE/test (02980046).
2. Keep the file byte-for-byte in object storage, with a SHA-256 hash, before anything else happens.
3. Check file integrity (header, trailer, record counts) and land each record with its record type, line number, cycle and business date.
4. Detect re-delivered files, missing files and late files, and alert.
5. Give Ops and support a file monitor and record-level search.

**Non-goals**
- Parsing fields, translating identifiers or creating cases. That is Feature 2.
- Settlement (02530076) and Reminders (02531540) files. The design supports them as more file products; they are switched on in the phase that needs them.
- Sending anything to AIP.

---

## 3. AIP sequencing and file timing

### 3.1 When files arrive (production, ET) `[AIP aip119]`
| Cycle | Time (Mon-Fri) | Records Output 0046 | Settlement 0076 | Reminders & Broadcast 1540 |
|---|---|---|---|---|
| C1 | 06:10 | ✓ | ✓ | |
| C2 | 09:10 | ✓ | | |
| C3 | 11:10 | ✓ | | |
| C4 | 12:10 | ✓ | | |
| C5 | 14:10 | ✓ | | |
| C6 | 16:10 | ✓ | | |
| C7 | 17:10 | ✓ | | |
| C98 (end of day) | 19:00 | ✓ | ✓ | ✓ |
| Saturday C98 | 05:10 | ✓ (all file types) | ✓ | ✓ |

PSE/test runs **every 30 minutes from 09:00 to 19:00 ET (21 cycles)**, with Records in every cycle, Settlement in the first and last cycles and Reminders/Broadcast in the last cycle `[AIP aip119]`. Lower environments must use this schedule, not the production one.

```mermaid
gantt
    title AIP production output day (ET) and MOP Feature 1 jobs
    dateFormat HH:mm
    axisFormat %H:%M
    section AIP Records Output 0046
    C1  :milestone, c1, 06:10, 0m
    C2  :milestone, c2, 09:10, 0m
    C3  :milestone, c3, 11:10, 0m
    C4  :milestone, c4, 12:10, 0m
    C5  :milestone, c5, 14:10, 0m
    C6  :milestone, c6, 16:10, 0m
    C7  :milestone, c7, 17:10, 0m
    C98 :milestone, c98, 19:00, 0m
    section AIP Settlement 0076 and Reminders 1540
    Settlement C1             :milestone, s1, 06:10, 0m
    Settlement + Reminders C98 :milestone, s98, 19:00, 0m
    section MOP J1 fetch + J2 land (cycle +10, retries to +60 min)
    C1 fetch  :f1, 06:20, 50m
    C2 fetch  :f2, 09:20, 50m
    C3 fetch  :f3, 11:20, 50m
    C4 fetch  :f4, 12:20, 50m
    C5 fetch  :f5, 14:20, 50m
    C6 fetch  :f6, 16:20, 50m
    C7 fetch  :f7, 17:20, 50m
    C98 fetch :f98, 19:10, 50m
```

The 10-minute offset after each cycle time is a starting assumption. It is tuned in PSE to the actual time files reach the firm's SFTP (they may pass through the firm's managed file transfer first) and kept in configuration per environment.

### 3.2 How AIP sequences records, and what the store must preserve
DTCC's AIP Implementation Guide ("Processing Orders of Records") says AIP processes record groups **in order**, and each group finishes before the next starts:

| AIP group | Record types | Consequence for MOP |
|---|---|---|
| 1 | 061 Security General Profile | A new security and its NSCC Security Issue Number exist first |
| 2 | 062 Security Announcement, 063 Security Contact | Windows and contacts refer to a known security |
| 3 | 052 Position, 060 Valuation, 050 Activity | Positions, prices and activity refer to known securities |
| 4 | 001/002 Orders (and their lifecycle records) | Orders are checked against 061/062 |

Two more timing rules from the guide and the flow PDFs:
- Updates to Security General Profile, Contact or Announcement need an AIP cache refresh: an update processed in cycle 1 is only validated against from cycle 2 onward.
- AIP rejects later records for a fund with no active Security Contact (reject 0542). So in normal operation a 060 price for a brand-new fund should not arrive before its 061 and 063, though it can arrive in a **later file** than you might expect.

What the generic store does about it:
- Each landed record carries `cycle`, `business_date`, `file_id`, `line_no` and the **AIP processing group** (looked up from the layout registry by record type).
- Feature 2 reads landed records in **(business date, cycle, group, line number)** order, which reproduces AIP's own order across files and within a file.
- Feature 1 never reorders, drops or edits records. It records what arrived, when.

---

## 4. Component view

```mermaid
flowchart LR
  subgraph DTCC
    AIPOUT[AIP output cycles<br/>Records 0046 PROD / 0298 PSE]
  end
  subgraph FIRMNET [Firm network]
    SFTP[(SFTP / managed file transfer<br/>inbox)]
  end
  subgraph mopbatch [mop-batch: Spring Boot + Spring Batch]
    SCHED[Cycle scheduler<br/>ShedLock]
    J1[J1 aipFetch]
    J2[J2 aipLand]
    J8[J8 housekeeping]
    REG[Layout registry<br/>record type → group, curate flag]
  end
  subgraph mopservice [mop-service: Spring Boot]
    MONAPI[File monitor API<br/>GET /aip/files, /aip/records]
    ALERT[Alerting<br/>missing / late / control failed]
  end
  UI[React Ops Portal<br/>AIP file monitor]
  OBJ[(Object storage<br/>mop-aip-inbound)]
  ORA[(Oracle MOP<br/>mop_file_ingest<br/>mop_aip_record<br/>mop_aip_layout<br/>mop_aip_cycle_schedule)]
  BATCHDB[(Oracle MOP_BATCH<br/>Spring Batch repository)]
  OBS[Metrics / logs / traces]

  AIPOUT --> SFTP
  SCHED --> J1
  J1 -- list / get --> SFTP
  J1 -- put raw + sha256 --> OBJ
  J1 -- register file --> ORA
  J1 -- launch per file --> J2
  J2 -- read raw --> OBJ
  J2 -- record type → group --> REG
  J2 -- land records --> ORA
  J8 -- drop old partitions --> ORA
  J1 & J2 & J8 -. job state .-> BATCHDB
  UI --> MONAPI --> ORA
  ORA --> ALERT
  J1 & J2 -.-> OBS
```

---

## 5. Sequence diagrams

### 5.1 Normal cycle: fetch and land
```mermaid
sequenceDiagram
    autonumber
    participant SCH as Cycle scheduler
    participant J1 as J1 aipFetch
    participant SFTP as SFTP inbox
    participant OBJ as Object storage
    participant DB as Oracle MOP
    participant J2 as J2 aipLand
    participant REG as Layout registry
    SCH->>J1: start (cycle C3, 11:20 ET, env PROD)
    J1->>SFTP: list files for product 02530046
    SFTP-->>J1: new file(s)
    J1->>SFTP: download to temp
    J1->>J1: compute SHA-256
    J1->>DB: find mop_file_ingest by sha256
    DB-->>J1: not found
    J1->>OBJ: put raw file + .sha256 (inbound/PROD/02530046/date/C3/)
    J1->>DB: insert mop_file_ingest (RECEIVED, storage_uri, cycle C3)
    J1->>J2: launch(fileId)
    J2->>OBJ: stream file
    J2->>J2: check header / trailer / counts
    loop every chunk of 1,000 lines
        J2->>REG: group and curate flag for record type
        J2->>DB: insert mop_aip_record rows (status DEFERRED, group n)
    end
    J2->>DB: update mop_file_ingest (LANDED, counts by type)
    J2-->>SCH: completed (metrics: records by type, duration)
```

### 5.2 Exceptions: duplicate, missing or late, control failure
```mermaid
sequenceDiagram
    autonumber
    participant SCH as Cycle scheduler
    participant J1 as J1 aipFetch
    participant SFTP as SFTP inbox
    participant DB as Oracle MOP
    participant J2 as J2 aipLand
    participant AL as Alerting
    alt Re-delivered file (same SHA-256)
        J1->>DB: find by sha256
        DB-->>J1: already RECEIVED or LANDED
        J1->>DB: log DUPLICATE_SKIPPED against original file
    else No file yet at cycle + 10 min
        SCH->>J1: retry every 10 min
        J1->>SFTP: list
        SFTP-->>J1: nothing new
        J1->>DB: check mop_aip_cycle_schedule (expected for C3?)
        alt still missing at cycle + 60 min
            J1->>AL: FILE_LATE (cycle C3, product 0046)
        end
    else File control fails (counts do not match trailer)
        J2->>DB: mark file CONTROL_FAILED, rows stay but flagged
        J2->>AL: FILE_CONTROL_FAILED (expected vs actual)
        Note over J2,DB: Feature 2 never curates records of a CONTROL_FAILED file<br/>until support re-lands or releases it
    end
```

### 5.3 Housekeeping and re-landing
```mermaid
sequenceDiagram
    autonumber
    participant J8 as J8 housekeeping (nightly)
    participant DB as Oracle MOP
    participant OBJ as Object storage
    J8->>DB: partitions of mop_aip_record older than 90 days
    J8->>OBJ: confirm raw file exists for every file in those partitions
    alt all raw files present
        J8->>DB: drop partition
    else any raw file missing
        J8->>DB: keep partition, raise HOUSEKEEPING_BLOCKED
    end
    Note over J8,OBJ: Re-landing: support can re-run J2 for a fileId from the raw file.<br/>Unique (file_id, line_no) makes it idempotent.
```

---

## 6. Batch design

| Job | Trigger | Steps | Restart |
|---|---|---|---|
| **J1 `aipFetch`** | Cron per environment from `mop_aip_cycle_schedule` (production: cycle + 10 min, retry every 10 min to + 60 min; PSE: every 30 min 09:10-19:10) | list → download → hash → dedupe → put to object storage → register → launch J2 | Idempotent by SHA-256; a half-finished fetch is retried |
| **J2 `aipLand`** | Launched by J1 with `fileId`; also on demand (re-land) | (1) file control (2) chunked landing, 1,000 lines per chunk (3) counts by record type | Restarts from the last committed chunk; unique (`file_id`, `line_no`) |
| **J8 `housekeeping`** | Nightly 02:00 ET | Add next month's partitions, drop landing partitions > 90 days after confirming raw files | Safe to re-run |

- Spring Batch `JobRepository` in schema `MOP_BATCH`; ShedLock on Oracle so only one instance runs each job.
- Record type is read from its fixed position in each line ⟦position per PLACEHOLDER-09⟧. That is the **only** field Feature 1 interprets.
- Unknown record types (not in the registry) are still landed, with group `0` and a `UNKNOWN_RECORD_TYPE` warning, so nothing is lost if DTCC adds a type.

## 7. Database (Oracle) — `specs/db/migrations/V2__aip_generic_store.sql`

| Table | Purpose | Key columns |
|---|---|---|
| `mop_file_ingest` (V1, extended) | One row per file | `file_id`, `file_product` (RECORDS / SETTLEMENT / REMINDERS), `autoroute_id`, `env`, `cycle`, `business_date`, `file_name`, `storage_uri`, `sha256` (unique), `record_count`, `counts_by_type` JSON, `status` RECEIVED / LANDED / CONTROL_FAILED / DUPLICATE_SKIPPED |
| `mop_aip_record` | One row per record, every type (generic) | `record_id`, `file_id`, `line_no`, `record_type`, `processing_group`, `raw_text`, `business_date`, `cycle`, `curation_status` (DEFERRED in Feature 1), `layout_version`, `parse_error`; interval-partitioned by `business_date` |
| `mop_aip_layout` | Layout registry | `record_type`, `layout_version`, `processing_group`, `curate_enabled` (all `N` in Feature 1), `layout_ref` |
| `mop_aip_cycle_schedule` | Expected files per environment, product, weekday and cycle | `env`, `file_product`, `day_type` (WEEKDAY / SATURDAY), `cycle`, `cycle_time_et`, `fetch_offset_min`, `late_after_min` |

## 8. Storage
| Prefix | Content | Retention |
|---|---|---|
| `mop-aip-inbound/{env}/{autorouteId}/{businessDate}/{cycle}/{fileName}` | Raw file, byte-for-byte, plus `{fileName}.sha256` | Hot 1 year, then archive tier with object lock (spec §16) |

- S3-compatible object storage (the firm's standard; MinIO in lower environments). Server-side encryption, no public access, service identity only.
- Sizing: ~5-50 MB/day of raw files (≤ 15 GB/year); landing ≤ 5 GB for the 90-day window.

## 9. File monitor (API and screen)
- `GET /mop/v1/aip/files?date=&env=` → files per cycle, status, record counts by type, control result, arrival time vs expected.
- `GET /mop/v1/aip/records?fileId=&recordType=&q=` → landed records (raw text) for support and triage.
- Screen: a grid of today's cycles (rows) by file product (columns), coloured received / late / missing / control failed; click into counts by record type and the raw records.

## 10. Non-functional and observability
| Area | Target |
|---|---|
| File landed | < 2 min after download for files up to ~50k records |
| Alerts | FILE_LATE at cycle + 60 min; FILE_CONTROL_FAILED immediately; UNKNOWN_RECORD_TYPE daily summary |
| Metrics | files per cycle, landing duration, records by type per cycle, duplicates skipped, late files |
| Security | SFTP key in vault; object storage and Oracle by service identity; raw text treated as confidential (account data) |

## 11. Testing
- Testcontainers: Oracle Free, MinIO, an SFTP server.
- Synthetic Records Output files with a valid header/trailer and mixed record types, including an unknown type, a duplicate file and a broken trailer.
- Once PSE access is live: 2 weeks of PSE files landed, with 100 % control-total match and every file accounted for against the PSE schedule.

## 12. Delivery (about 4 weeks)
| Sprint | Deliverable |
|---|---|
| F1-S1 | Repo modules, docker-compose (Oracle, MinIO, SFTP), Flyway V1 + V2, J1 fetch with dedupe and object storage, cycle schedule config |
| F1-S2 | J2 landing with file control, J8 housekeeping, file monitor API and screen, alerts, PSE connection |

**Exit criteria**: every PSE file in 2 weeks landed and reconciled; Ops using the file monitor; Feature 2 can read landed records by type in AIP group order.

## 13. Open items
1. Record-type field position and header/trailer layout (PLACEHOLDER-09).
2. SFTP / managed file transfer details and the real arrival lag after each cycle.
3. Object storage platform.
4. Whether Settlement and Reminders files should land from day one (cheap to switch on; recommended once access exists).
