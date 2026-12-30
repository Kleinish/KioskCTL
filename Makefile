.PHONY: test check build release
test:
	cargo test --all-targets
	bash tests/test_install_harness.sh
	bash tests/test_maintenance_harness.sh
	bash tests/test_tls_migration_harness.sh
check:
	cargo fmt --check
	cargo clippy --all-targets -- -D warnings
	for f in install.sh uninstall.sh scripts/uninstall.sh scripts/rollback-0.6.sh tests/test_install_harness.sh tests/test_maintenance_harness.sh tests/test_tls_migration_harness.sh tests/install-harness/stub.sh tests/tls-migration-fixtures/install-0.6.20.sh tests/tls-migration-fixtures/kioskctl-0.6.20-http; do bash -n "$$f" || exit 1; done
	for f in scripts/kioskctl-session tests/input-fixtures/bin/*; do sh -n "$$f" || exit 1; done
build:
	cargo build
release:
	cargo build --release
