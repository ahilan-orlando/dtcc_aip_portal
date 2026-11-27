# ADR-001: Modular monolith

- Status: Proposed
- Date: 2026-11-27

## Decision
One deployable `mop-service` plus `mop-batch`, with module boundaries enforced (Spring Modulith / ArchUnit). Volume is 1-2k/day; microservices would add cost without benefit. The scale path (spec §17) is horizontal scaling of stateless instances.

## Consequences
To be reviewed with Engineering in Phase 0.
