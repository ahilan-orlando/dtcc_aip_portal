# ADR-003: AIP ingestion owned by MOP (Option A)

- Status: Proposed
- Date: 2026-11-27

## Decision
MOP owns AIP SFTP ingestion and parsing and calls the existing completion logic on release. Option B (existing parser writes to a MOP staging feed) is the fallback if reuse is blocked. See spec §9.2.

## Consequences
To be reviewed with Engineering in Phase 0.
