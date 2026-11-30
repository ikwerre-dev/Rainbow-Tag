DATABASE_URL ?= postgres://rainbowtag:rainbowtag@127.0.0.1:5434/rainbowtag?sslmode=disable

.PHONY: db-up db-down server fake test test-db ios-project ios-build

db-up:
	docker compose up -d --wait db

db-down:
	docker compose down

server:
	cd server && DATABASE_URL="$(DATABASE_URL)" go run ./cmd/rainbowtag-server

# A fake friend you steer from the terminal: make fake CODE=04821 NAME=Ada
SERVER_URL ?= http://localhost:8080
NAME ?= Ada
fake:
	@test -n "$(CODE)" || (echo "usage: make fake CODE=04821 [NAME=Ada]"; exit 2)
	cd server && go run ./cmd/rainbowtag-fake -server "$(SERVER_URL)" -code "$(CODE)" -name "$(NAME)"

# Unit tests (in-memory store).
test:
	cd server && go vet ./... && go test ./...

# Also runs the Postgres store tests against the database from `make db-up`.
test-db:
	cd server && RAINBOWTAG_TEST_DATABASE_URL="$(DATABASE_URL)" go test -count=1 ./...

ios-project:
	cd ios && xcodegen generate

ios-build: ios-project
	cd ios && xcodebuild -project RainbowTag.xcodeproj -scheme RainbowTag \
		-destination 'generic/platform=iOS Simulator' build
