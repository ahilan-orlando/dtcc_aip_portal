-- V2: Feature 1, AIP generic store (fetch and land). Design: docs/tdd/TDD-001-AIP-Generic-Store.md §7, ADR-005.
-- Draft for review.

-- File register (V1 table) extended for object storage and file products.
ALTER TABLE mop_file_ingest ADD (
  file_product   VARCHAR2(12)  DEFAULT 'RECORDS' NOT NULL CHECK (file_product IN ('RECORDS','SETTLEMENT','REMINDERS','EDOC','DOCXFER')),
  file_name      VARCHAR2(255),
  storage_uri    VARCHAR2(1000),
  counts_by_type CLOB CHECK (counts_by_type IS JSON),
  landed_ts      TIMESTAMP
);
-- status values used: RECEIVED | LANDED | CONTROL_FAILED | DUPLICATE_SKIPPED

-- ---------- L1 Landing: every AIP record of every type (ADR-005 step 1) ----------
CREATE TABLE mop_aip_record (
  record_id       VARCHAR2(36)  NOT NULL,
  file_id         VARCHAR2(36)  NOT NULL REFERENCES mop_file_ingest(file_id),
  line_no         NUMBER(9)     NOT NULL,
  record_type     CHAR(3)       NOT NULL,            -- AIP record code, e.g. 060, 061, 050
  processing_group NUMBER(1)    NOT NULL,            -- AIP group from mop_aip_layout; 0 = unknown type
  raw_text        VARCHAR2(4000) NOT NULL,           -- record as received
  business_date   DATE          NOT NULL,
  cycle           VARCHAR2(3)   NOT NULL,
  curation_status VARCHAR2(12)  NOT NULL
                  CHECK (curation_status IN ('PENDING','DEFERRED','CURATED','PARSE_FAILED','IGNORED')),
  layout_version  VARCHAR2(10),
  parse_error     VARCHAR2(4000),
  landed_ts       TIMESTAMP DEFAULT SYSTIMESTAMP NOT NULL,
  curated_ts      TIMESTAMP,
  CONSTRAINT pk_aip_record PRIMARY KEY (record_id, business_date),
  CONSTRAINT uq_aip_record_line UNIQUE (file_id, line_no, business_date)
) PARTITION BY RANGE (business_date) INTERVAL (NUMTOYMINTERVAL(1,'MONTH'))
  (PARTITION p0 VALUES LESS THAN (DATE '2027-01-01'));
CREATE INDEX ix_aip_record_work  ON mop_aip_record (record_type, curation_status) LOCAL;
-- Curation reads in AIP order: business date, cycle, group, line.
CREATE INDEX ix_aip_record_order ON mop_aip_record (curation_status, business_date, cycle, processing_group, line_no) LOCAL;

-- Layout registry: which record types are curated, and with which layout version.
CREATE TABLE mop_aip_layout (
  record_type     CHAR(3)      NOT NULL,
  layout_version  VARCHAR2(10) NOT NULL,
  processing_group NUMBER(1)   NOT NULL,             -- AIP group: 1=061, 2=062/063, 3=052/060/050, 4=orders
  curate_enabled  CHAR(1)      DEFAULT 'N' NOT NULL CHECK (curate_enabled IN ('Y','N')),
  layout_ref      VARCHAR2(200) NOT NULL,            -- specs/schemas/aip/<type>.yaml
  effective_from  DATE         NOT NULL,
  CONSTRAINT pk_aip_layout PRIMARY KEY (record_type, layout_version)
);

-- Expected files per environment / product / day type / cycle (drives J1 schedule and late-file alerts).
CREATE TABLE mop_aip_cycle_schedule (
  env              VARCHAR2(4)  NOT NULL CHECK (env IN ('PROD','PSE')),
  file_product     VARCHAR2(12) NOT NULL,
  day_type         VARCHAR2(8)  NOT NULL CHECK (day_type IN ('WEEKDAY','SATURDAY')),
  cycle            VARCHAR2(3)  NOT NULL,
  cycle_time_et    VARCHAR2(5)  NOT NULL,      -- HH:MM
  fetch_offset_min NUMBER(3)    DEFAULT 10 NOT NULL,
  late_after_min   NUMBER(3)    DEFAULT 60 NOT NULL,
  CONSTRAINT pk_aip_cycle PRIMARY KEY (env, file_product, day_type, cycle)
);

-- Production schedule from DTCC AIP Output Schedule (aip119). PSE runs every 30 min 09:00-19:00 and is seeded by the app config.
INSERT INTO mop_aip_cycle_schedule (env, file_product, day_type, cycle, cycle_time_et) VALUES ('PROD','RECORDS','WEEKDAY','C1','06:10');
INSERT INTO mop_aip_cycle_schedule (env, file_product, day_type, cycle, cycle_time_et) VALUES ('PROD','RECORDS','WEEKDAY','C2','09:10');
INSERT INTO mop_aip_cycle_schedule (env, file_product, day_type, cycle, cycle_time_et) VALUES ('PROD','RECORDS','WEEKDAY','C3','11:10');
INSERT INTO mop_aip_cycle_schedule (env, file_product, day_type, cycle, cycle_time_et) VALUES ('PROD','RECORDS','WEEKDAY','C4','12:10');
INSERT INTO mop_aip_cycle_schedule (env, file_product, day_type, cycle, cycle_time_et) VALUES ('PROD','RECORDS','WEEKDAY','C5','14:10');
INSERT INTO mop_aip_cycle_schedule (env, file_product, day_type, cycle, cycle_time_et) VALUES ('PROD','RECORDS','WEEKDAY','C6','16:10');
INSERT INTO mop_aip_cycle_schedule (env, file_product, day_type, cycle, cycle_time_et) VALUES ('PROD','RECORDS','WEEKDAY','C7','17:10');
INSERT INTO mop_aip_cycle_schedule (env, file_product, day_type, cycle, cycle_time_et) VALUES ('PROD','RECORDS','WEEKDAY','C98','19:00');
INSERT INTO mop_aip_cycle_schedule (env, file_product, day_type, cycle, cycle_time_et) VALUES ('PROD','RECORDS','SATURDAY','C98','05:10');

-- Layout registry seed: AIP processing groups (DTCC AIP Implementation Guide). All curate_enabled = N in Feature 1.
INSERT INTO mop_aip_layout (record_type, layout_version, processing_group, curate_enabled, layout_ref, effective_from) VALUES ('061','v1',1,'N','specs/schemas/aip/061.yaml',DATE '2026-12-01');
INSERT INTO mop_aip_layout (record_type, layout_version, processing_group, curate_enabled, layout_ref, effective_from) VALUES ('062','v1',2,'N','specs/schemas/aip/062.yaml',DATE '2026-12-01');
INSERT INTO mop_aip_layout (record_type, layout_version, processing_group, curate_enabled, layout_ref, effective_from) VALUES ('063','v1',2,'N','specs/schemas/aip/063.yaml',DATE '2026-12-01');
INSERT INTO mop_aip_layout (record_type, layout_version, processing_group, curate_enabled, layout_ref, effective_from) VALUES ('052','v1',3,'N','specs/schemas/aip/052.yaml',DATE '2026-12-01');
INSERT INTO mop_aip_layout (record_type, layout_version, processing_group, curate_enabled, layout_ref, effective_from) VALUES ('060','v1',3,'N','specs/schemas/aip/060.yaml',DATE '2026-12-01');
INSERT INTO mop_aip_layout (record_type, layout_version, processing_group, curate_enabled, layout_ref, effective_from) VALUES ('050','v1',3,'N','specs/schemas/aip/050.yaml',DATE '2026-12-01');
INSERT INTO mop_aip_layout (record_type, layout_version, processing_group, curate_enabled, layout_ref, effective_from) VALUES ('001','v1',4,'N','specs/schemas/aip/001.yaml',DATE '2026-12-01');
INSERT INTO mop_aip_layout (record_type, layout_version, processing_group, curate_enabled, layout_ref, effective_from) VALUES ('002','v1',4,'N','specs/schemas/aip/002.yaml',DATE '2026-12-01');
-- Other record types (005-011, 025-027, 070-072, reminders, ...) are added as their groups are confirmed from the data dictionary (PLACEHOLDER-09).
-- Until then they land with processing_group 0 (UNKNOWN_RECORD_TYPE warning), nothing is lost.
