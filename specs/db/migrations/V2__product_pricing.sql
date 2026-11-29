-- V2: AIP landing (generic) + product, announcement, pricing and security identifiers (purpose-built).
-- Design: docs/tdd/TDD-001-Product-Announcement-and-Pricing.md §5, decision ADR-005. Draft for review.

-- ---------- L1 Landing: every AIP record of every type (ADR-005 step 1) ----------
CREATE TABLE mop_aip_record (
  record_id       VARCHAR2(36)  NOT NULL,
  file_id         VARCHAR2(36)  NOT NULL REFERENCES mop_file_ingest(file_id),
  line_no         NUMBER(9)     NOT NULL,
  record_type     CHAR(3)       NOT NULL,            -- AIP record code, e.g. 060, 061, 050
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
CREATE INDEX ix_aip_record_work ON mop_aip_record (record_type, curation_status) LOCAL;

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

-- ---------- L2 Curated: securities and identifiers ----------
CREATE TABLE mop_security (
  security_id        VARCHAR2(36) PRIMARY KEY,
  security_kind      VARCHAR2(8)  NOT NULL CHECK (security_kind IN ('FUND','SERIES','ESCROW')),
  parent_security_id VARCHAR2(36) REFERENCES mop_security(security_id),
  status             VARCHAR2(10) NOT NULL CHECK (status IN ('UNRESOLVED','ACTIVE','RETIRED')),
  created_ts         TIMESTAMP DEFAULT SYSTIMESTAMP NOT NULL,
  version            NUMBER(10) DEFAULT 0 NOT NULL
);

CREATE TABLE mop_security_identifier (
  identifier_id  VARCHAR2(36) PRIMARY KEY,
  security_id    VARCHAR2(36) NOT NULL REFERENCES mop_security(security_id),
  id_type        VARCHAR2(24) NOT NULL,   -- NSCC_SIN | SERIES_NSCC_SIN | CUSIP | ISIN | SRPM_ID | FUND_SECURITY_ISSUE_ID | ...
  id_value       VARCHAR2(40) NOT NULL,
  status         VARCHAR2(10) NOT NULL CHECK (status IN ('PROPOSED','ACTIVE','RETIRED')),
  source         VARCHAR2(12) NOT NULL CHECK (source IN ('AIP_061','SRPM_LOOKUP','MANUAL')),
  effective_from DATE NOT NULL,
  effective_to   DATE,
  decision_id    VARCHAR2(36) REFERENCES mop_decision(decision_id),
  version        NUMBER(10) DEFAULT 0 NOT NULL
);
-- One ACTIVE owner per identifier value (function-based unique index ignores non-active rows).
CREATE UNIQUE INDEX ux_sec_ident_active ON mop_security_identifier (
  CASE WHEN status = 'ACTIVE' THEN id_type END,
  CASE WHEN status = 'ACTIVE' THEN id_value END);
CREATE INDEX ix_sec_ident_lookup ON mop_security_identifier (id_type, id_value, status);

-- ---------- L2 Curated: product (061) as SCD type 2 ----------
CREATE TABLE mop_product_version (
  product_version_id   VARCHAR2(36) PRIMARY KEY,
  security_id          VARCHAR2(36) NOT NULL REFERENCES mop_security(security_id),
  fund_name            VARCHAR2(200),
  security_type        VARCHAR2(4),            -- e.g. 01 Hedge Fund, 02 Fund of Funds, 12 Registered Hedge Fund
  fund_sub_type        VARCHAR2(4),
  sub_type_eligible    CHAR(1),
  currency             CHAR(3),
  share_class          VARCHAR2(40),
  minimum_investment   NUMBER(18,2),
  aip_last_updated     TIMESTAMP,
  ext_attrs            CLOB CHECK (ext_attrs IS JSON),   -- fields not yet promoted (ADR-005 rule 4)
  layout_version       VARCHAR2(10) NOT NULL,
  record_id            VARCHAR2(36) NOT NULL,            -- landing row it came from
  valid_from           TIMESTAMP NOT NULL,
  valid_to             TIMESTAMP,
  is_current           CHAR(1) DEFAULT 'N' NOT NULL CHECK (is_current IN ('Y','N')),
  case_id              VARCHAR2(36) REFERENCES mop_case(case_id),
  published_to_srpm_ts TIMESTAMP
);
CREATE UNIQUE INDEX ux_product_current ON mop_product_version (CASE WHEN is_current = 'Y' THEN security_id END);

-- ---------- L2 Curated: announcement (062) and contact (063) ----------
CREATE TABLE mop_announcement (
  announcement_id   VARCHAR2(36) PRIMARY KEY,
  security_id       VARCHAR2(36) NOT NULL REFERENCES mop_security(security_id),
  announcement_type VARCHAR2(2)  NOT NULL,   -- e.g. 14 Capital Call, 24 Series Creation, 25 Series Roll-up
  requested_action  VARCHAR2(1),
  start_date        DATE,
  end_date          DATE,
  trade_date        DATE,
  settlement_date   DATE,
  series_name       VARCHAR2(100),
  ext_attrs         CLOB CHECK (ext_attrs IS JSON),
  layout_version    VARCHAR2(10) NOT NULL,
  record_id         VARCHAR2(36) NOT NULL,
  status            VARCHAR2(12) NOT NULL CHECK (status IN ('RECEIVED','APPROVED','RELEASED','SUPERSEDED','DELETED','REJECTED')),
  case_id           VARCHAR2(36) REFERENCES mop_case(case_id)
);
CREATE INDEX ix_ann_window ON mop_announcement (security_id, announcement_type, start_date, end_date);

CREATE TABLE mop_security_contact (
  contact_id     VARCHAR2(36) PRIMARY KEY,
  security_id    VARCHAR2(36) NOT NULL REFERENCES mop_security(security_id),
  contact_type   VARCHAR2(4),
  details        CLOB CHECK (details IS JSON),
  layout_version VARCHAR2(10) NOT NULL,
  record_id      VARCHAR2(36) NOT NULL,
  received_ts    TIMESTAMP DEFAULT SYSTIMESTAMP NOT NULL
);

-- ---------- L2/L3 Pricing (060) ----------
CREATE TABLE mop_price_candidate (
  candidate_id   VARCHAR2(36) NOT NULL,
  security_id    VARCHAR2(36) NOT NULL REFERENCES mop_security(security_id),
  as_of_date     DATE         NOT NULL,
  price_type     VARCHAR2(4)  NOT NULL CHECK (price_type IN ('NAV','GNAV','HNAV')),
  price_value    NUMBER(20,8) NOT NULL CHECK (price_value > 0),
  currency       CHAR(3)      NOT NULL,
  basis          VARCHAR2(9)  NOT NULL CHECK (basis IN ('ACTUAL','ESTIMATED')),
  source         VARCHAR2(20) NOT NULL,   -- AIP_060 | AIP_050_74 | AIP_050_09 | AIP_052_IMPLIED | VENDOR_x
  record_id      VARCHAR2(36),
  layout_version VARCHAR2(10),
  case_id        VARCHAR2(36) REFERENCES mop_case(case_id),
  received_ts    TIMESTAMP DEFAULT SYSTIMESTAMP NOT NULL,
  CONSTRAINT pk_price_candidate PRIMARY KEY (candidate_id, as_of_date)
) PARTITION BY RANGE (as_of_date) INTERVAL (NUMTOYMINTERVAL(1,'MONTH'))
  (PARTITION p0 VALUES LESS THAN (DATE '2027-01-01'));
CREATE INDEX ix_price_cand_sec ON mop_price_candidate (security_id, as_of_date) LOCAL;

CREATE TABLE mop_price_approved (
  security_id         VARCHAR2(36) NOT NULL REFERENCES mop_security(security_id),
  as_of_date          DATE         NOT NULL,
  price_type          VARCHAR2(4)  NOT NULL CHECK (price_type IN ('NAV','GNAV','HNAV')),
  price_value         NUMBER(20,8) NOT NULL CHECK (price_value > 0),
  currency            CHAR(3)      NOT NULL,
  basis               VARCHAR2(9)  NOT NULL CHECK (basis IN ('ACTUAL','ESTIMATED')),
  status              VARCHAR2(20) NOT NULL CHECK (status IN ('APPROVED','STALE_CARRY_FORWARD','RESTATED')),
  candidate_id        VARCHAR2(36),
  decision_id         VARCHAR2(36) REFERENCES mop_decision(decision_id),
  released_to_srpm_ts TIMESTAMP,
  srpm_confirmed_ts   TIMESTAMP,
  version             NUMBER(10) DEFAULT 0 NOT NULL,
  CONSTRAINT pk_price_approved PRIMARY KEY (security_id, as_of_date, price_type)
) PARTITION BY RANGE (as_of_date) INTERVAL (NUMTOYMINTERVAL(1,'MONTH'))
  (PARTITION p0 VALUES LESS THAN (DATE '2027-01-01'));

CREATE TABLE mop_price_tolerance (
  scope_type     VARCHAR2(12) NOT NULL CHECK (scope_type IN ('PRODUCT_TYPE','SECURITY')),
  scope_value    VARCHAR2(40) NOT NULL,
  frequency      VARCHAR2(9)  NOT NULL CHECK (frequency IN ('DAILY','WEEKLY','MONTHLY','QUARTERLY')),
  band_pct       NUMBER(7,4)  NOT NULL,
  stale_after_business_days NUMBER(3) NOT NULL,
  version        NUMBER(5)    NOT NULL,
  effective_from TIMESTAMP    NOT NULL,
  decision_id    VARCHAR2(36) REFERENCES mop_decision(decision_id),
  CONSTRAINT pk_price_tol PRIMARY KEY (scope_type, scope_value, version)
);
