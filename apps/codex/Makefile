.PHONY: build clean test install fmt vet release snapshot

BINARY := cyfr
MODULE := github.com/cyfr/codex
VERSION ?= dev
LDFLAGS := -s -w -X github.com/cyfr/codex/internal/version.Version=$(VERSION)

build:
	go build -ldflags "$(LDFLAGS)" -o $(BINARY) .

clean:
	rm -f $(BINARY)

test:
	go test ./... -race

install:
	go install -ldflags "$(LDFLAGS)" .

fmt:
	gofmt -w .

vet:
	go vet ./...

release:
	goreleaser release --clean

snapshot:
	goreleaser release --snapshot --clean
