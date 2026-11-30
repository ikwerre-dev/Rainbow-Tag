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

CREATE TABLE IF NOT EXISTS messages (
    group_id    uuid        NOT NULL REFERENCES groups (id) ON DELETE CASCADE,
    msg_id      bytea       NOT NULL,
    data        bytea       NOT NULL,
    created_at  timestamptz NOT NULL DEFAULT clock_timestamp(),
    PRIMARY KEY (group_id, msg_id)
);

CREATE INDEX IF NOT EXISTS messages_group_created ON messages (group_id, created_at);

-- Public-mode direct messages, kept 48 h. msg_id is unique across all of
-- them; recipient is the publicID (8 bytes) they are addressed to.
CREATE TABLE IF NOT EXISTS public_dms (
    msg_id      bytea       PRIMARY KEY,
    recipient   bytea       NOT NULL,
    data        bytea       NOT NULL,
    created_at  timestamptz NOT NULL DEFAULT clock_timestamp()
);

CREATE INDEX IF NOT EXISTS public_dms_recipient_created ON public_dms (recipient, created_at);
