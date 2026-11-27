-- MOP baseline schema v0 (Oracle 19c+). Spec §8. Draft for review: column lists are minimal.
-- Large tables are interval-partitioned by date for purge (§16) and growth (§17).

CREATE TABLE mop_file_ingest (
  file_id        VARCHAR2(36)  PRIMARY KEY,
  autoroute_id   VARCHAR2(8)   NOT NULL,           -- e.g. 02530046 (Records), 02530076 (Settlement), 02531540 (Reminders)
  env            VARCHAR2(4)   NOT NULL CHECK (env IN ('PROD','PSE')),
  cycle          VARCHAR2(3)   NOT NULL,           -- C1..C7, C98
  business_date  DATE          NOT NULL,
  record_count   NUMBER(10),
  trailer_totals CLOB          CHECK (trailer_totals IS JSON),
  sha256         VARCHAR2(64)  NOT NULL,
  status         VARCHAR2(20)  NOT NULL,
  received_ts    TIMESTAMP     DEFAULT SYSTIMESTAMP NOT NULL,
  CONSTRAINT uq_file_sha UNIQUE (sha256)
);

CREATE TABLE mop_source_event (
  event_id      VARCHAR2(64)  NOT NULL,
  source        VARCHAR2(10)  NOT NULL CHECK (source IN ('CAIS','AIP','TRADE','POS','BR')),
  source_key    VARCHAR2(100),
  record_type   VARCHAR2(10),
  payload       CLOB          CHECK (payload IS JSON),
  payload_hash  VARCHAR2(64)  NOT NULL,
  file_id       VARCHAR2(36)  REFERENCES mop_file_ingest(file_id),
  received_ts   TIMESTAMP     DEFAULT SYSTIMESTAMP NOT NULL,
  received_date DATE          DEFAULT TRUNC(SYSDATE) NOT NULL,
  CONSTRAINT pk_source_event PRIMARY KEY (event_id, received_date)
) PARTITION BY RANGE (received_date) INTERVAL (NUMTOYMINTERVAL(1,'MONTH'))
  (PARTITION p0 VALUES LESS THAN (DATE '2027-01-01'));

CREATE TABLE mop_order_lifecycle (
  lifecycle_id       VARCHAR2(36) PRIMARY KEY,
  cais_order_id      VARCHAR2(64),
  trade_order_id     VARCHAR2(64),
  aip_control_number VARCHAR2(30),
  account_no         VARCHAR2(30),
  fund_account_no    VARCHAR2(30),
  security_id        VARCHAR2(20),
  order_type         VARCHAR2(30),
  amount             NUMBER(18,2),
  shares             NUMBER(20,6),
  status             VARCHAR2(30) NOT NULL,
  milestones         CLOB CHECK (milestones IS JSON),
  version            NUMBER(10) DEFAULT 0 NOT NULL,
  created_ts         TIMESTAMP DEFAULT SYSTIMESTAMP NOT NULL
);
CREATE UNIQUE INDEX ix_lc_cais ON mop_order_lifecycle (cais_order_id);
CREATE INDEX ix_lc_ctrl ON mop_order_lifecycle (aip_control_number);
CREATE INDEX ix_lc_acct ON mop_order_lifecycle (account_no, security_id);

CREATE TABLE mop_case (
  case_id      VARCHAR2(36) PRIMARY KEY,
  gate         VARCHAR2(2)  NOT NULL CHECK (gate IN ('G1','G2','G3')),
  case_type    VARCHAR2(30) NOT NULL,
  lifecycle_id VARCHAR2(36) REFERENCES mop_order_lifecycle(lifecycle_id),
  state        VARCHAR2(25) NOT NULL,
  clean_flag   CHAR(1)      CHECK (clean_flag IN ('Y','N')),
  priority     NUMBER(3),
  sla_due_ts   TIMESTAMP,
  assigned_to  VARCHAR2(64),
  version      NUMBER(10) DEFAULT 0 NOT NULL,
  created_ts   TIMESTAMP DEFAULT SYSTIMESTAMP NOT NULL,
  closed_ts    TIMESTAMP
);
CREATE INDEX ix_case_queue ON mop_case (gate, state, sla_due_ts);

CREATE TABLE mop_check_result (
  case_id      VARCHAR2(36) NOT NULL REFERENCES mop_case(case_id),
  rule_id      VARCHAR2(10) NOT NULL,
  rule_version NUMBER(5)    NOT NULL,
  outcome      VARCHAR2(15) NOT NULL,
  severity     VARCHAR2(5)  NOT NULL,
  detail       CLOB CHECK (detail IS JSON),
  run_ts       TIMESTAMP DEFAULT SYSTIMESTAMP NOT NULL
);

CREATE TABLE mop_decision (
  decision_id VARCHAR2(36) PRIMARY KEY,
  case_id     VARCHAR2(36) NOT NULL REFERENCES mop_case(case_id),
  action      VARCHAR2(10) NOT NULL CHECK (action IN ('APPROVE','REJECT','HOLD','RETURN')),
  role        VARCHAR2(15) NOT NULL CHECK (role IN ('MAKER','CHECKER','SYSTEM_POLICY')),
  actor_id    VARCHAR2(64) NOT NULL,
  actor_type  VARCHAR2(15) NOT NULL CHECK (actor_type IN ('INTERNAL_USER','VENDOR','SYSTEM_POLICY')),
  reason_code VARCHAR2(30),
  comment_txt VARCHAR2(4000),
  decided_ts  TIMESTAMP DEFAULT SYSTIMESTAMP NOT NULL
);

CREATE TABLE mop_release_outbox (
  outbox_id       VARCHAR2(36) PRIMARY KEY,
  case_id         VARCHAR2(36) NOT NULL REFERENCES mop_case(case_id),
  target          VARCHAR2(30) NOT NULL,   -- TRADE_API | BR_COMPLETION | AIP_FIRM_INPUT | KAFKA:<topic>
  payload         CLOB CHECK (payload IS JSON),
  idempotency_key VARCHAR2(80) NOT NULL UNIQUE,
  status          VARCHAR2(15) NOT NULL,
  attempts        NUMBER(5) DEFAULT 0 NOT NULL,
  last_error      VARCHAR2(4000),
  created_ts      TIMESTAMP DEFAULT SYSTIMESTAMP NOT NULL
);
CREATE INDEX ix_outbox_pending ON mop_release_outbox (status, created_ts);

CREATE TABLE mop_audit_log (
  audit_id   VARCHAR2(36) NOT NULL,
  entity     VARCHAR2(30) NOT NULL,
  entity_id  VARCHAR2(64) NOT NULL,
  action     VARCHAR2(30) NOT NULL,
  before_val CLOB CHECK (before_val IS JSON),
  after_val  CLOB CHECK (after_val IS JSON),
  actor      VARCHAR2(64) NOT NULL,
  ts         TIMESTAMP DEFAULT SYSTIMESTAMP NOT NULL,
  audit_date DATE DEFAULT TRUNC(SYSDATE) NOT NULL,
  CONSTRAINT pk_audit PRIMARY KEY (audit_id, audit_date)
) PARTITION BY RANGE (audit_date) INTERVAL (NUMTOYMINTERVAL(1,'MONTH'))
  (PARTITION p0 VALUES LESS THAN (DATE '2027-01-01'));

CREATE TABLE mop_ref_aip_activity_type (
  code         VARCHAR2(2) PRIMARY KEY,
  name         VARCHAR2(100) NOT NULL,
  flow_class   VARCHAR2(40)  NOT NULL,   -- PASS_THROUGH | RESPONSE_REQUIRED_WHEN_SETTLING | TBD
  mop_category VARCHAR2(30)  NOT NULL
);   -- loaded from specs/reference/aip-activity-types.csv

CREATE TABLE mop_gate_policy (
  gate             VARCHAR2(2)  NOT NULL,
  case_type        VARCHAR2(30) NOT NULL,
  mode_cd          VARCHAR2(15) NOT NULL CHECK (mode_cd IN ('MANUAL','AUTO_IF_CLEAN','BYPASS')),
  checker_above    NUMBER(18,2),
  decision_owner   VARCHAR2(30) DEFAULT 'INTERNAL' NOT NULL,
  effective_from   TIMESTAMP NOT NULL,
  version          NUMBER(5) NOT NULL,
  CONSTRAINT pk_gate_policy PRIMARY KEY (gate, case_type, version)
);

CREATE TABLE mop_archive_index (
  case_id            VARCHAR2(36) PRIMARY KEY,
  cais_order_id      VARCHAR2(64),
  aip_control_number VARCHAR2(30),
  account_no         VARCHAR2(30),
  closed_date        DATE NOT NULL,
  archive_uri        VARCHAR2(1000) NOT NULL,
  sha256             VARCHAR2(64) NOT NULL,
  retain_until       DATE NOT NULL,
  status             VARCHAR2(15) DEFAULT 'ARCHIVED' NOT NULL
);

-- App role should be granted INSERT/SELECT only on mop_decision and mop_audit_log (insert-only audit).
