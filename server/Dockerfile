FROM golang:1.26-alpine AS build
WORKDIR /src
COPY go.mod go.sum ./
RUN go mod download
COPY . .
RUN CGO_ENABLED=0 go build -trimpath -ldflags="-s -w" -o /rainbowtag-server ./cmd/rainbowtag-server

FROM gcr.io/distroless/static-debian12:nonroot
COPY --from=build /rainbowtag-server /rainbowtag-server
EXPOSE 8080
ENTRYPOINT ["/rainbowtag-server"]
