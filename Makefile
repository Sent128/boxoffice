# Dev tools (golangci-lint, govulncheck, gotestsum) are pinned in tools/go.mod,
# apart from the service's own dependencies. `go tool` builds each one on
# first use and caches it.
TOOL := go tool -modfile=tools/go.mod

.PHONY: up down seed rush test test-race test-watch lint fmt vuln check editor-lint

up: ## Start PostgreSQL, the mock payment provider and the service
	docker compose up --build -d

down: ## Stop everything and delete the data
	docker compose down -v

seed: ## Add a demo concert with 600 seats
	docker compose exec -T postgres psql -U boxoffice -d boxoffice < scripts/seed.sql

rush: ## Simulate an on-sale: 3,000 customers, 600 seats
	go run ./cmd/rush -url http://localhost:8080 -event 1 -customers 3000 -concurrency 300

test: ## Run all tests (starts an embedded PostgreSQL; no Docker needed)
	$(TOOL) gotestsum -- -count=1 ./...

test-race: ## Run all tests with the race detector (needs cgo)
	$(TOOL) gotestsum -- -race -count=1 ./...

test-watch: ## Rerun a package's tests whenever one of its files is saved
	$(TOOL) gotestsum --watch -- -count=1

lint: ## Check formatting, go vet and the linters in .golangci.yml
	$(TOOL) golangci-lint run

fmt: ## Format the code and group imports
	$(TOOL) golangci-lint fmt

vuln: ## Report known vulnerabilities in the code paths the service calls
	$(TOOL) govulncheck ./...

check: lint vuln test ## Run what CI runs, before pushing

# VS Code (.vscode/settings.json) looks for golangci-lint-v2 in GOPATH/bin.
editor-lint: ## Install the pinned golangci-lint for VS Code's lint on save
	go build -modfile=tools/go.mod -o "$$(go env GOPATH)/bin/golangci-lint-v2$$(go env GOEXE)" github.com/golangci/golangci-lint/v2/cmd/golangci-lint
