CREATE TABLE IF NOT EXISTS groups (
    id          uuid        PRIMARY KEY,
    code        text        NOT NULL UNIQUE,
    key         bytea       NOT NULL,
    created_at  timestamptz NOT NULL DEFAULT now(),
    expires_at  timestamptz NOT NULL
);

CREATE TABLE IF NOT EXISTS records (
    group_id    uuid        NOT NULL REFERENCES groups (id) ON DELETE CASCADE,
    member_id   bytea       NOT NULL,
    seq         bigint      NOT NULL,
    data        bytea       NOT NULL,
    updated_at  timestamptz NOT NULL DEFAULT now(),
    PRIMARY KEY (group_id, member_id)
);

CREATE INDEX IF NOT EXISTS groups_expires_at ON groups (expires_at);
