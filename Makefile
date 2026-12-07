.PHONY: help tools audit generate generate-go generate-ts generate-ts-barrel generate-py check-py build-py build-ts validate validate-frames validate-methods validate-events validate-files clean check-tools publish-npm publish-py

SCHEMAS_DIR := schemas
EXAMPLES_DIR := examples
GO_OUT      := go/protocol
TS_OUT      := ts/src
TS_METHODS_OUT := $(TS_OUT)/methods
TS_EVENTS_OUT  := $(TS_OUT)/events
PY_OUT      := py/src/keyforge_protocol

# The package targets 3.15: py_postprocess.py moves TypedDict to `typing`, which
# has PEP 728 `closed=` only since 3.15. datamodel-codegen emits 3.14 syntax
# (it takes no 3.15 target), which is the same for TypedDicts.
PY_GEN_TARGET := 3.14
PY_PYTHON     := 3.15
PY_VERSION    := $(shell sed -n 's/^version = "\(.*\)"$$/\1/p' py/pyproject.toml)

# Go-installed binaries (go-jsonschema) live in $GOPATH/bin which is not always
# on the user's PATH. Prepend it so make recipes always find them.
GOBIN := $(shell go env GOPATH)/bin
export PATH := $(GOBIN):$(PATH)

# The codegen toolchain is pinned so the generated output and the CI drift
# check do not change under us, and so `make audit` covers it: json2ts and ajv
# are exact devDependencies of ts/ (ts/package-lock.json), datamodel-codegen,
# mypy and pip-audit live in py/'s dev group (py/uv.lock), and go-jsonschema
# is pinned here (bumped by hand: Dependabot does not read Makefiles). It is
# not a `tool` directive in go/go.mod because that would add a requirement to
# the module consumers import. GOTOOLCHAIN=auto lets it build with the newer
# Go it requires.
GO_JSONSCHEMA_VERSION := v0.24.1
TS_BIN := ts/node_modules/.bin

# All schema files, used as deps for generation.
COMMON_SCHEMA   := $(SCHEMAS_DIR)/common.schema.json
ENVELOPE_SCHEMA := $(SCHEMAS_DIR)/envelope.schema.json
METHOD_SCHEMAS  := $(wildcard $(SCHEMAS_DIR)/methods/*.schema.json)
EVENT_SCHEMAS   := $(wildcard $(SCHEMAS_DIR)/events/*.schema.json)
# Methods and events go before common on purpose: when common is processed
# first, go-jsonschema declares an integer-enum $def (e.g. DeviceRotation) a
# second time ("DeviceRotation_1") for each $ref to it from another file.
# String enums and objects are unaffected, and the output is the same otherwise.
ALL_SCHEMAS     := $(METHOD_SCHEMAS) $(EVENT_SCHEMAS) $(COMMON_SCHEMA) $(ENVELOPE_SCHEMA)

help: ## Show this help
	@grep -E '^[a-zA-Z_-]+:.*?## .*$$' $(MAKEFILE_LIST) | awk 'BEGIN {FS = ":.*?## "}; {printf "  %-20s %s\n", $$1, $$2}'

tools: ## Install the pinned codegen toolchain (go-jsonschema, ts/ and py/ dev dependencies)
	GOTOOLCHAIN=auto go install github.com/atombender/go-jsonschema@$(GO_JSONSCHEMA_VERSION)
	cd ts && npm ci --no-audit --no-fund
	cd py && uv sync --locked --python $(PY_PYTHON)

check-tools: ## Verify the pinned generators are installed
	@go version -m $(GOBIN)/go-jsonschema 2>/dev/null | grep -qE '^[[:space:]]+mod[[:space:]]+github\.com/atombender/go-jsonschema[[:space:]]+$(subst .,\.,$(GO_JSONSCHEMA_VERSION))[[:space:]]' || { echo "ERROR: go-jsonschema $(GO_JSONSCHEMA_VERSION) not installed. Run: make tools"; exit 1; }
	@test -x $(TS_BIN)/json2ts && test -x $(TS_BIN)/ajv || { echo "ERROR: ts/ dev dependencies missing. Run: make tools (also after a pull that bumps them)"; exit 1; }
	@command -v uv >/dev/null 2>&1 || { echo "ERROR: uv not found. See https://docs.astral.sh/uv/getting-started/installation/"; exit 1; }

# Dev dependencies included. npm audit fails on high/critical; pip-audit on any
# advisory (and, with --strict, on a package it cannot audit); govulncheck on
# any vulnerability the code reaches. govulncheck is
# always the latest release; GOTOOLCHAIN=auto builds only the tool with the Go
# it needs, the scan itself uses the toolchain in use.
audit: ## Audit dependencies and the Go stdlib for known vulnerabilities
	GOTOOLCHAIN=auto go install golang.org/x/vuln/cmd/govulncheck@latest
	cd go && $(GOBIN)/govulncheck ./...
	cd ts && npm audit --audit-level=high
	@req=$$(mktemp); trap 'rm -f "$$req"' EXIT; \
	cd py && uv export --frozen --all-groups --no-emit-project --no-emit-local -o "$$req" >/dev/null && \
	uv run --locked --python $(PY_PYTHON) pip-audit -r "$$req" --disable-pip --require-hashes --strict

generate: check-tools generate-go generate-ts generate-py ## Generate Go, TS and Python types from schemas

generate-go: ## Generate Go types into the go/ submodule
	@mkdir -p $(GO_OUT)
	$(GOBIN)/go-jsonschema -p protocol -o $(GO_OUT)/types.go $(ALL_SCHEMAS)
	@echo "✓ Generated Go types in $(GO_OUT)/"

generate-ts: ## Generate TypeScript types into the ts/ package
	@rm -rf $(TS_OUT)
	@mkdir -p $(TS_METHODS_OUT) $(TS_EVENTS_OUT)
	@$(TS_BIN)/json2ts -i $(COMMON_SCHEMA) -o $(TS_OUT)/common.ts --cwd=$(SCHEMAS_DIR) --unreachableDefinitions >/dev/null
	@$(TS_BIN)/json2ts -i $(ENVELOPE_SCHEMA) -o $(TS_OUT)/envelope.ts --cwd=$(SCHEMAS_DIR) --unreachableDefinitions >/dev/null
	@for schema in $(METHOD_SCHEMAS); do \
		base=$$(basename $$schema .schema.json); \
		$(TS_BIN)/json2ts -i $$schema -o $(TS_METHODS_OUT)/$$base.ts --cwd=$(SCHEMAS_DIR)/methods --unreachableDefinitions >/dev/null; \
	done
	@for schema in $(EVENT_SCHEMAS); do \
		base=$$(basename $$schema .schema.json); \
		$(TS_BIN)/json2ts -i $$schema -o $(TS_EVENTS_OUT)/$$base.ts --cwd=$(SCHEMAS_DIR)/events --unreachableDefinitions >/dev/null; \
	done
	@$(MAKE) --no-print-directory generate-ts-barrel
	@echo "✓ Generated TS types in $(TS_OUT)/"

# Auto-generates ts/src/index.ts. Re-exports `common` and `envelope` in full
# (their named exports are unique) and the top-level Method*/Event* type from
# each method/event file (the rest are duplicated shared types we ignore here).
generate-ts-barrel:
	@{ \
		echo "// AUTO-GENERATED by 'make generate-ts'. DO NOT EDIT BY HAND."; \
		echo ""; \
		echo "export * from './common.js';"; \
		echo "export * from './envelope.js';"; \
		echo ""; \
		for schema in $(METHOD_SCHEMAS); do \
			base=$$(basename $$schema .schema.json); \
			pascal=$$(echo $$base | awk 'BEGIN{FS="_";OFS=""} { for(i=1;i<=NF;i++) $$i = toupper(substr($$i,1,1)) substr($$i,2) }1'); \
			echo "export type { Method$$pascal } from './methods/$$base.js';"; \
		done; \
		echo ""; \
		for schema in $(EVENT_SCHEMAS); do \
			base=$$(basename $$schema .schema.json); \
			pascal=$$(echo $$base | awk 'BEGIN{FS="_";OFS=""} { for(i=1;i<=NF;i++) $$i = toupper(substr($$i,1,1)) substr($$i,2) }1'); \
			echo "export type { Event$$pascal } from './events/$$base.js';"; \
		done; \
	} > $(TS_OUT)/index.ts

generate-py: ## Generate Python types into the py/ package
	@rm -rf $(PY_OUT)
	@uv run --project py --locked --python $(PY_PYTHON) datamodel-codegen \
		--input $(SCHEMAS_DIR) --input-file-type jsonschema --output $(PY_OUT) \
		--output-model-type typing.TypedDict --enum-field-as-literal all \
		--target-python-version $(PY_GEN_TARGET) --formatters builtin \
		--use-schema-description --use-field-description --disable-timestamp
	@uv run --no-project --python $(PY_PYTHON) python scripts/py_postprocess.py $(PY_OUT) $(SCHEMAS_DIR)
	@echo "✓ Generated Python types in $(PY_OUT)/"

check-py: ## Type-check the Python package with mypy --strict and run its contract tests
	cd py && uv run --locked --python $(PY_PYTHON) mypy
	cd py && uv run --locked --python $(PY_PYTHON) python -m unittest discover -s tests

# dist/ is emptied first so a later `uv publish` never picks up an older build.
build-py: ## Build the Python sdist + wheel into py/dist/
	rm -rf py/dist
	cd py && uv build

build-ts: ## Install + build the TS package (emits .d.ts and .js into ts/dist/)
	cd ts && npm ci --no-audit --no-fund && npm run build

validate: check-tools validate-frames validate-methods validate-events validate-files ## Validate every example against its schema
	@echo "✓ All examples valid"

validate-frames: ## Validate envelope frames in examples/frames/
	@for ex in $(EXAMPLES_DIR)/frames/*.json; do \
		$(TS_BIN)/ajv validate -s $(ENVELOPE_SCHEMA) -d $$ex --spec=draft2020 -r $(COMMON_SCHEMA) || exit 1; \
	done

validate-methods: ## Validate method content examples in examples/methods/
	@for ex in $(EXAMPLES_DIR)/methods/*.json; do \
		base=$$(basename $$ex .json); \
		$(TS_BIN)/ajv validate -s $(SCHEMAS_DIR)/methods/$$base.schema.json -d $$ex --spec=draft2020 -r $(COMMON_SCHEMA) || exit 1; \
	done

validate-events: ## Validate event content examples in examples/events/
	@for ex in $(EXAMPLES_DIR)/events/*.json; do \
		base=$$(basename $$ex .json); \
		$(TS_BIN)/ajv validate -s $(SCHEMAS_DIR)/events/$$base.schema.json -d $$ex --spec=draft2020 -r $(COMMON_SCHEMA) || exit 1; \
	done

# On-disk file formats (e.g. a plugin's manifest.json) are $defs in common, not
# standalone schemas. ajv-cli can't take a $def as the root schema, so each
# example is validated through a one-line wrapper that $refs the def whose
# PascalCase name matches the example's snake_case file name.
validate-files: ## Validate on-disk file examples in examples/files/ against their common $def
	@tmp=$$(mktemp -d); trap 'rm -rf "$$tmp"' EXIT; \
	for ex in $(EXAMPLES_DIR)/files/*.json; do \
		base=$$(basename $$ex .json); \
		def=$$(echo $$base | awk 'BEGIN{FS="_";OFS=""} { for(i=1;i<=NF;i++) $$i = toupper(substr($$i,1,1)) substr($$i,2) }1'); \
		printf '{"$$ref":"https://keyforge.dev/schemas/v1/common.schema.json#/$$defs/%s"}' $$def > $$tmp/$$def.json; \
		$(TS_BIN)/ajv validate -s $$tmp/$$def.json -d $$ex --spec=draft2020 -r $(COMMON_SCHEMA) || exit 1; \
	done

publish-npm: ## Publish the npm package (only from a clean, tagged main)
	bash scripts/publish_check.sh npm
	cd ts && npm ci && npm publish

publish-py: ## Publish the PyPI package (only from a clean, tagged main)
	bash scripts/publish_check.sh py
	$(MAKE) build-py
	cd py && uv publish dist/jdg_keyforge_protocol-$(PY_VERSION).tar.gz dist/jdg_keyforge_protocol-$(PY_VERSION)-py3-none-any.whl

clean: ## Remove TS and Python package build output
	rm -rf ts/dist py/dist
	@echo "✓ Cleaned ts/dist/ and py/dist/"
