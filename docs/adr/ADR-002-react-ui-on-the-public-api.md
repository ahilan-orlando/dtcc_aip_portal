# ADR-002: React UI on the public API

- Status: Proposed
- Date: 2026-11-27

## Decision
The UI is React + TypeScript and calls only operations tagged `public` in `specs/openapi/mop-v1.yaml`. This keeps the UI replaceable by an external middle-office vendor (spec §11). An internal admin console may use Thymeleaf.

## Consequences
To be reviewed with Engineering in Phase 0.
