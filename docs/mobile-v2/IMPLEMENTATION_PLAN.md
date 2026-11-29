# Autonomous execution plan
1. Inspect repository, branch, existing tests/UI/config/installer/workflows and local tools; baseline and parity checklist.
2. Design persisted migration and shared domain operations; implement automation registry, permissions, Digest and Legacy options/audit; tests and React integration.
3. Implement signed admin API, native key strategy and recovery CLI; security tests and contract.
4. Build safe SSH enrollment/installation and independent updater, migration/rollback tests; document trust provisioning.
5. Implement Flutter multi-server app, all screens and real API integration, native security, UX and accessibility. No mock-only release.
6. Run end-to-end regression, builds, security review, docs/README updates, manual checklist. Commit coherent stages to develop; push only develop if permitted by local workflow. No main merge, tags, public releases or production deployment.
Keep PROGRESS.md updated at each stage with commits, actual commands/results, decisions, blockers and next action. Continue through all feasible stages without waiting for routine approval. If a requirement conflicts with safe operation, record it, implement safe independent parts and request decision only for blocked part. Deliver final report with exact branch/commit, implemented scope, tests, artifacts, limitations and user test steps. First release means robust integrated release candidate, not an automatically published production release.

Include manual administrator IP grants in shared domain/API, React and Flutter implementation and acceptance tests; mandatory first release.
