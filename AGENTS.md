# Working on telemetry

- Keep Telemetry independent of its consumers. Use generic examples, fixtures and test data. Keep application-specific logic and integration tests in the consuming repository.
- At the end of every prompt, commit and push the changes made for that prompt to the current branch. Verify the push before replying. Leave unrelated changes untouched.
- If SSH authentication to GitHub fails, retry over HTTPS using the signed-in GitHub CLI account via `gh auth git-credential`. Use command-scoped Git settings so the saved remote URL and credential configuration stay unchanged.
- Run `make help` at the root. Use native development with `make dev`. Docker is optional deployment tooling. Do not publish, change the active Kubernetes cluster or modify shared stores during tests.
- The backend lives in Unison source under `backend/`. The build compiles all files in one scratch file against a fresh copy of pinned dependencies. Edit the tracked sources, never the private UCM codebase or generated output.
- Keep the UDP path one-way and bounded. Never persist raw timing events, index exception text as metric labels or wrap a sender SDK into this project. Sample text must be redacted at the source.
- Keep the contract in `proto/telemetry.proto` (Edition 2026). Preserve field numbers and explicit scalar presence. Update the small Unison codec, protoc fixtures and PureScript tests together. `web/src/Wire.purs` is generated.
- Use the Hive-style Bun, Spago and protoc build, React and CSS Modules. Keep browser logic in PureScript. Limit FFI to direct API calls or static imports, consult API specifications for purity and use Effect for effects. Avoid unsafe operations and JavaScript semicolons.
- The 10-second right-edge timestamp in VictoriaMetrics represents a half-open interval. Merge equal bins across collectors before nearest-rank p99. Keep zero separate. Test all three windows against the same cutoff and preserve the ±5% bound over received data.
- Replays must preserve the run identity and timestamp. Keep 1 ms deduplication on every relevant storage and query node. Separate idle intervals from missing ones. A graceful stop closes the current interval. Collector health and traffic routing are independent.
- Keep VictoriaMetrics retention at one year (`-retentionPeriod=1y`) for all metrics and VictoriaLogs retention at 25 hours (`-retentionPeriod=25h`) in every deployment. Read error totals and first and last seen from VictoriaMetrics for the full year through the snapshot cutoff. Keep errors on `Snapshot` and latency windows at 5 minutes, 1 hour and 24 hours.
- Keep local URLs configurable including their full paths. Preserve private-network defaults and mark partial and stale data.
- Run `make test` for source changes, `make integration` for collection/storage changes and `make check-deploy` for deployment changes. Check the real dashboard after UI or wire changes. Keep README and the deployment guide aligned with commands and behavior.
- When changing the design, include screenshots of the updated interface in the final answer.
