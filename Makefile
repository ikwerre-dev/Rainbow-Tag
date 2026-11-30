DATABASE_URL ?= postgres://rainbowtag:rainbowtag@127.0.0.1:5434/rainbowtag?sslmode=disable

.PHONY: db-up db-down server test test-db ios-project ios-build

db-up:
	docker compose up -d --wait db

db-down:
	docker compose down

server:
	cd server && DATABASE_URL="$(DATABASE_URL)" go run ./cmd/rainbowtag-server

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
