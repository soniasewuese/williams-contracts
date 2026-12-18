# Read-only local validation aggregate for contributors.
#
# Offline checks (no network, no external services):
#   - just check-offline  (runs the aggregate below)
#   - cargo fmt --check
#   - cargo clippy --all-targets --all-features -- -D warnings
#   - cargo test --all-features
#   - issue-template verification (scripts/verify_issue_templates.sh, if present)
#
# Network-dependent checks (require internet access and/or external tools):
#   - cargo audit            (requires `cargo-audit` and the RustSec advisory DB)
#   - cargo deny check       (requires `cargo-deny` and the advisory/license DBs)
#   - integration tests      (scripts/integration_test.sh; requires network + services)
#
# Prerequisites for network-dependent checks:
#   - cargo install cargo-audit cargo-deny
#   - network access to crates.io, the RustSec advisory DB, and any services
#     used by scripts/integration_test.sh
#   - issue-template verification requires the template files under
#     .github/ISSUE_TEMPLATE/ to be present locally (no network needed)

set shell := ["bash", "-euo", "-c"]

# Run all CI checks that can run offline (read-only aggregate).
check-offline: fmt-check clippy test issue-templates

# Formatting check (offline).
fmt-check:
    cargo fmt --all -- --check
    if [ -f fuzz/Cargo.toml ]; then \
        cargo fmt --manifest-path fuzz/Cargo.toml -- --check; \
    fi

# Lint check (offline).
clippy:
    cargo clippy --all-targets --all-features -- -D warnings

# Unit/integration test suite that does not require network (offline).
test:
    cargo test --all-features

# Verify issue templates are present and well-formed (offline).
issue-templates:
    if [ -x scripts/verify_issue_templates.sh ]; then \
        scripts/verify_issue_templates.sh; \
    else \
        echo "issue-template verification script not found; skipping"; \
    fi

# Network-dependent checks (see prerequisites above).
check-network: audit deny integration

audit:
    cargo audit

deny:
    cargo deny check

integration:
    scripts/integration_test.sh
