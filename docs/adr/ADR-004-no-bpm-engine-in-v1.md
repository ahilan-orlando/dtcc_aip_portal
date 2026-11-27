# ADR-004: No BPM engine in v1

- Status: Proposed
- Date: 2026-11-27

## Decision
The case lifecycle is a small state machine in Java with DB-backed transitions and audit. Revisit Camunda/Flowable only if Ops needs configurable routing.

## Consequences
To be reviewed with Engineering in Phase 0.
