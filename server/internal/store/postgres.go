package store

import (
	"bytes"
	"context"
	_ "embed"
	"errors"
	"fmt"

	"github.com/jackc/pgx/v5"
	"github.com/jackc/pgx/v5/pgxpool"
)

//go:embed schema.sql
var schema string

// Postgres is the production Store.
type Postgres struct {
	pool *pgxpool.Pool
}

func NewPostgres(ctx context.Context, url string) (*Postgres, error) {
	pool, err := pgxpool.New(ctx, url)
	if err != nil {
		return nil, err
	}
	if err := pool.Ping(ctx); err != nil {
		pool.Close()
		return nil, fmt.Errorf("connect to postgres: %w", err)
	}
	if _, err := pool.Exec(ctx, schema); err != nil {
		pool.Close()
		return nil, fmt.Errorf("apply schema: %w", err)
	}
	return &Postgres{pool: pool}, nil
}

func (p *Postgres) Close() { p.pool.Close() }

func (p *Postgres) CreateGroup(ctx context.Context, g Group) (Group, error) {
	if _, err := p.DeleteExpired(ctx); err != nil {
		return Group{}, err
	}

	existing, err := p.GroupByID(ctx, g.ID)
	switch {
	case err == nil:
		if !bytes.Equal(existing.Key, g.Key) {
			return Group{}, ErrConflict
		}
		return existing, nil
	case !errors.Is(err, ErrNotFound):
		return Group{}, err
	}

	code := g.Code
	if !ValidCode(code) {
		code = RandomCode()
	}
	for attempt := 0; attempt < 50; attempt++ {
		var out Group
		err := p.pool.QueryRow(ctx, `
			INSERT INTO groups (id, code, key, expires_at)
			VALUES ($1, $2, $3, now() + make_interval(secs => $4))
			ON CONFLICT DO NOTHING
			RETURNING id::text, code, key, expires_at`,
			g.ID, code, g.Key, GroupTTL.Seconds(),
		).Scan(&out.ID, &out.Code, &out.Key, &out.ExpiresAt)
		if err == nil {
			return out, nil
		}
		if !errors.Is(err, pgx.ErrNoRows) {
			return Group{}, err
		}
		// Either the code is taken, or the same ID was inserted meanwhile.
		if existing, err := p.GroupByID(ctx, g.ID); err == nil {
			if !bytes.Equal(existing.Key, g.Key) {
				return Group{}, ErrConflict
			}
			return existing, nil
		}
		code = RandomCode()
	}
	return Group{}, errors.New("no free join code")
}

func (p *Postgres) group(ctx context.Context, where string, arg any) (Group, error) {
	var g Group
	err := p.pool.QueryRow(ctx, `
		SELECT id::text, code, key, expires_at FROM groups
		WHERE `+where+` AND expires_at > now()`, arg,
	).Scan(&g.ID, &g.Code, &g.Key, &g.ExpiresAt)
	if errors.Is(err, pgx.ErrNoRows) {
		return Group{}, ErrNotFound
	}
	return g, err
}

func (p *Postgres) GroupByCode(ctx context.Context, code string) (Group, error) {
	return p.group(ctx, "code = $1", code)
}

func (p *Postgres) GroupByID(ctx context.Context, id string) (Group, error) {
	return p.group(ctx, "id = $1::uuid", id)
}

func (p *Postgres) PutRecords(ctx context.Context, groupID string, recs []Record) ([]Record, error) {
	tx, err := p.pool.Begin(ctx)
	if err != nil {
		return nil, err
	}
	defer tx.Rollback(ctx)

	// Lock the group row so concurrent writers count members consistently.
	var members int
	err = tx.QueryRow(ctx, `
		SELECT (SELECT count(*) FROM records WHERE group_id = g.id)
		FROM groups g WHERE g.id = $1::uuid AND g.expires_at > now()
		FOR UPDATE`, groupID).Scan(&members)
	if errors.Is(err, pgx.ErrNoRows) {
		return nil, ErrNotFound
	}
	if err != nil {
		return nil, err
	}

	var accepted []Record
	for _, r := range recs {
		var inserted bool
		err := tx.QueryRow(ctx, `
			INSERT INTO records (group_id, member_id, seq, data)
			SELECT $1::uuid, $2, $3, $4
			WHERE EXISTS (SELECT 1 FROM records WHERE group_id = $1::uuid AND member_id = $2)
			   OR $5
			ON CONFLICT (group_id, member_id) DO UPDATE
			SET seq = EXCLUDED.seq, data = EXCLUDED.data, updated_at = now()
			WHERE records.seq < EXCLUDED.seq
			RETURNING (xmax = 0)`,
			groupID, r.Member, r.Seq, r.Data, members < MaxMembers,
		).Scan(&inserted)
		if errors.Is(err, pgx.ErrNoRows) {
			continue
		}
		if err != nil {
			return nil, err
		}
		if inserted {
			members++
		}
		accepted = append(accepted, r)
	}

	if len(accepted) > 0 {
		if _, err := tx.Exec(ctx, `
			UPDATE groups SET expires_at = greatest(expires_at, now() + make_interval(secs => $2))
			WHERE id = $1::uuid`, groupID, ActivityTTL.Seconds()); err != nil {
			return nil, err
		}
	}
	return accepted, tx.Commit(ctx)
}

func (p *Postgres) Records(ctx context.Context, groupID string) ([]Record, error) {
	if _, err := p.GroupByID(ctx, groupID); err != nil {
		return nil, err
	}
	rows, err := p.pool.Query(ctx, `
		SELECT member_id, seq, data FROM records WHERE group_id = $1::uuid`, groupID)
	if err != nil {
		return nil, err
	}
	return pgx.CollectRows(rows, func(row pgx.CollectableRow) (Record, error) {
		var r Record
		err := row.Scan(&r.Member, &r.Seq, &r.Data)
		return r, err
	})
}

// AddMessages takes clock_timestamp() rather than now() so messages added in
// one transaction still get distinct, ordered times.
func (p *Postgres) AddMessages(ctx context.Context, groupID string, msgs []Message) ([]Message, error) {
	tx, err := p.pool.Begin(ctx)
	if err != nil {
		return nil, err
	}
	defer tx.Rollback(ctx)

	var ok bool
	err = tx.QueryRow(ctx, `
		SELECT true FROM groups WHERE id = $1::uuid AND expires_at > now()`, groupID).Scan(&ok)
	if errors.Is(err, pgx.ErrNoRows) {
		return nil, ErrNotFound
	}
	if err != nil {
		return nil, err
	}

	var accepted []Message
	for _, m := range msgs {
		err := tx.QueryRow(ctx, `
			INSERT INTO messages (group_id, msg_id, data, created_at)
			VALUES ($1::uuid, $2, $3, clock_timestamp())
			ON CONFLICT DO NOTHING
			RETURNING created_at`,
			groupID, m.ID, m.Data,
		).Scan(&m.Created)
		if errors.Is(err, pgx.ErrNoRows) {
			continue // duplicate
		}
		if err != nil {
			return nil, err
		}
		accepted = append(accepted, m)
	}

	if len(accepted) > 0 {
		if _, err := tx.Exec(ctx, `
			UPDATE groups SET expires_at = greatest(expires_at, now() + make_interval(secs => $2))
			WHERE id = $1::uuid`, groupID, ActivityTTL.Seconds()); err != nil {
			return nil, err
		}
	}
	return accepted, tx.Commit(ctx)
}

func (p *Postgres) RecentMessages(ctx context.Context, groupID string) ([]Message, error) {
	if _, err := p.GroupByID(ctx, groupID); err != nil {
		return nil, err
	}
	rows, err := p.pool.Query(ctx, `
		SELECT msg_id, data, created_at FROM (
			SELECT msg_id, data, created_at FROM messages
			WHERE group_id = $1::uuid AND created_at > now() - make_interval(secs => $2)
			ORDER BY created_at DESC LIMIT $3
		) recent ORDER BY created_at`,
		groupID, MessageTTL.Seconds(), RecentLimit)
	if err != nil {
		return nil, err
	}
	return pgx.CollectRows(rows, func(row pgx.CollectableRow) (Message, error) {
		var m Message
		err := row.Scan(&m.ID, &m.Data, &m.Created)
		return m, err
	})
}

func (p *Postgres) DeleteExpired(ctx context.Context) (int64, error) {
	tag, err := p.pool.Exec(ctx, `DELETE FROM groups WHERE expires_at <= now()`)
	if err != nil {
		return 0, err
	}
	if _, err := p.pool.Exec(ctx, `
		DELETE FROM messages WHERE created_at <= now() - make_interval(secs => $1)`,
		MessageTTL.Seconds()); err != nil {
		return 0, err
	}
	if _, err := p.pool.Exec(ctx, `
		DELETE FROM public_dms WHERE created_at <= now() - make_interval(secs => $1)`,
		PublicDMTTL.Seconds()); err != nil {
		return 0, err
	}
	return tag.RowsAffected(), nil
}

// AddPublicDMs takes clock_timestamp() for the same reason AddMessages does.
func (p *Postgres) AddPublicDMs(ctx context.Context, dms []PublicDM) ([]PublicDM, error) {
	tx, err := p.pool.Begin(ctx)
	if err != nil {
		return nil, err
	}
	defer tx.Rollback(ctx)

	var accepted []PublicDM
	for _, dm := range dms {
		err := tx.QueryRow(ctx, `
			INSERT INTO public_dms (msg_id, recipient, data, created_at)
			VALUES ($1, $2, $3, clock_timestamp())
			ON CONFLICT DO NOTHING
			RETURNING created_at`,
			dm.ID, dm.To, dm.Data,
		).Scan(&dm.Created)
		if errors.Is(err, pgx.ErrNoRows) {
			continue // duplicate
		}
		if err != nil {
			return nil, err
		}
		accepted = append(accepted, dm)
	}
	return accepted, tx.Commit(ctx)
}

func (p *Postgres) PublicInbox(ctx context.Context, to []byte) ([]PublicDM, error) {
	rows, err := p.pool.Query(ctx, `
		SELECT msg_id, recipient, data, created_at FROM (
			SELECT msg_id, recipient, data, created_at FROM public_dms
			WHERE recipient = $1 AND created_at > now() - make_interval(secs => $2)
			ORDER BY created_at DESC LIMIT $3
		) recent ORDER BY created_at`,
		to, PublicDMTTL.Seconds(), RecentLimit)
	if err != nil {
		return nil, err
	}
	return pgx.CollectRows(rows, func(row pgx.CollectableRow) (PublicDM, error) {
		var dm PublicDM
		err := row.Scan(&dm.ID, &dm.To, &dm.Data, &dm.Created)
		return dm, err
	})
}
