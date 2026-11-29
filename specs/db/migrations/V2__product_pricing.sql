-- V2: product, announcement, pricing and security xref (spec §18.7). Draft for review.

CREATE TABLE mop_security_xref (
  xref_id                       VARCHAR2(36) PRIMARY KEY,
  nscc_security_issue_no        CHAR(16)     NOT NULL,
  series_nscc_security_issue_no CHAR(16),
  parent_nscc_security_issue_no CHAR(16),
  cusip                         VARCHAR2(9),
  isin                          VARCHAR2(12),
  srpm_product_id               VARCHAR2(40),
  fund_name                     VARCHAR2(200),
  security_type                 VARCHAR2(4),
  status                        VARCHAR2(10) NOT NULL CHECK (status IN ('PROPOSED','ACTIVE','RETIRED')),
  source                        VARCHAR2(12) NOT NULL CHECK (source IN ('SRPM_LOOKUP','MANUAL','AIP_061')),
  effective_from                DATE NOT NULL,
  effective_to                  DATE,
  version                       NUMBER(10) DEFAULT 0 NOT NULL,
  CONSTRAINT ck_xref_id CHECK (cusip IS NOT NULL OR isin IS NOT NULL)
);
CREATE INDEX ix_xref_nscc  ON mop_security_xref (nscc_security_issue_no, series_nscc_security_issue_no, status);
CREATE INDEX ix_xref_cusip ON mop_security_xref (cusip);
CREATE INDEX ix_xref_isin  ON mop_security_xref (isin);

CREATE TABLE mop_product_snapshot (
  snapshot_id            VARCHAR2(36) PRIMARY KEY,
  nscc_security_issue_no CHAR(16) NOT NULL,
  source                 VARCHAR2(10) NOT NULL CHECK (source IN ('AIP_061','AIP_063','SRPM')),
  aip_last_updated       TIMESTAMP,
  attributes             CLOB CHECK (attributes IS JSON),
  event_id               VARCHAR2(64),
  captured_ts            TIMESTAMP DEFAULT SYSTIMESTAMP NOT NULL
);

CREATE TABLE mop_announcement (
  announcement_id        VARCHAR2(36) PRIMARY KEY,
  nscc_security_issue_no CHAR(16) NOT NULL,
  announcement_type      VARCHAR2(2) NOT NULL,   -- e.g. 14 Capital Call, 24 Series Creation, 25 Series Roll-up
  start_date             DATE,
  end_date               DATE,
  trade_date             DATE,
  settlement_date        DATE,
  series_name            VARCHAR2(100),
  details                CLOB CHECK (details IS JSON),
  status                 VARCHAR2(12) NOT NULL,   -- RECEIVED | APPROVED | RELEASED | SUPERSEDED | DELETED
  case_id                VARCHAR2(36) REFERENCES mop_case(case_id)
);
CREATE INDEX ix_ann_sec ON mop_announcement (nscc_security_issue_no, announcement_type, start_date);

CREATE TABLE mop_price_candidate (
  candidate_id           VARCHAR2(36) NOT NULL,
  nscc_security_issue_no CHAR(16) NOT NULL,
  security_id            VARCHAR2(12),            -- firm CUSIP/ISIN after translation; NULL while unresolved
  as_of_date             DATE NOT NULL,
  price_type             VARCHAR2(4)  NOT NULL CHECK (price_type IN ('NAV','GNAV','HNAV')),
  price_value            NUMBER(20,8) NOT NULL,
  currency               CHAR(3)      NOT NULL,
  basis                  VARCHAR2(9)  NOT NULL CHECK (basis IN ('ACTUAL','ESTIMATED')),
  source                 VARCHAR2(20) NOT NULL,   -- AIP_060 | AIP_050_74 | AIP_050_09 | AIP_052_IMPLIED | VENDOR_x
  file_id                VARCHAR2(36) REFERENCES mop_file_ingest(file_id),
  case_id                VARCHAR2(36) REFERENCES mop_case(case_id),
  received_ts            TIMESTAMP DEFAULT SYSTIMESTAMP NOT NULL,
  CONSTRAINT pk_price_candidate PRIMARY KEY (candidate_id, as_of_date)
) PARTITION BY RANGE (as_of_date) INTERVAL (NUMTOYMINTERVAL(1,'MONTH'))
  (PARTITION p0 VALUES LESS THAN (DATE '2027-01-01'));

CREATE TABLE mop_price_approved (
  security_id         VARCHAR2(12) NOT NULL,
  as_of_date          DATE         NOT NULL,
  price_type          VARCHAR2(4)  NOT NULL,
  price_value         NUMBER(20,8) NOT NULL,
  currency            CHAR(3)      NOT NULL,
  basis               VARCHAR2(9)  NOT NULL,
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
  scope_type   VARCHAR2(12) NOT NULL CHECK (scope_type IN ('PRODUCT_TYPE','SECURITY')),
  scope_value  VARCHAR2(40) NOT NULL,
  frequency    VARCHAR2(8)  NOT NULL CHECK (frequency IN ('DAILY','WEEKLY','MONTHLY','QUARTERLY')),
  band_pct     NUMBER(7,4)  NOT NULL,
  stale_after_business_days NUMBER(3) NOT NULL,
  version      NUMBER(5)    NOT NULL,
  effective_from TIMESTAMP  NOT NULL,
  CONSTRAINT pk_price_tol PRIMARY KEY (scope_type, scope_value, version)
);
