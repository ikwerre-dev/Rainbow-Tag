package store

import (
	"bytes"
	"context"
	"sync"
	"time"
)

// Memory is an in-memory Store for tests and local experiments.
type Memory struct {
	mu      sync.Mutex
	groups  map[string]*Group // by ID
	records map[string]map[string]Record
	msgs    map[string][]Message // by group, oldest first
	msgIDs  map[string]map[string]bool
	pubDMs  []PublicDM // oldest first
	pubIDs  map[string]bool
	Now     func() time.Time
}

func NewMemory() *Memory {
	return &Memory{
		groups:  map[string]*Group{},
		records: map[string]map[string]Record{},
		msgs:    map[string][]Message{},
		msgIDs:  map[string]map[string]bool{},
		pubIDs:  map[string]bool{},
		Now:     time.Now,
	}
}

func (m *Memory) expireLocked() int64 {
	var n int64
	now := m.Now()
	for id, g := range m.groups {
		if g.ExpiresAt.Before(now) {
			delete(m.groups, id)
			delete(m.records, id)
			delete(m.msgs, id)
			delete(m.msgIDs, id)
			n++
		}
	}
	// Messages are appended in time order, so old ones are at the front.
	cutoff := now.Add(-MessageTTL)
	for id, list := range m.msgs {
		i := 0
		for i < len(list) && !list[i].Created.After(cutoff) {
			delete(m.msgIDs[id], string(list[i].ID))
			i++
		}
		m.msgs[id] = list[i:]
	}
	pubCutoff := now.Add(-PublicDMTTL)
	i := 0
	for i < len(m.pubDMs) && !m.pubDMs[i].Created.After(pubCutoff) {
		delete(m.pubIDs, string(m.pubDMs[i].ID))
		i++
	}
	m.pubDMs = m.pubDMs[i:]
	return n
}

func (m *Memory) codeTakenLocked(code string) bool {
	for _, g := range m.groups {
		if g.Code == code {
			return true
		}
	}
	return false
}

func (m *Memory) CreateGroup(_ context.Context, g Group) (Group, error) {
	m.mu.Lock()
	defer m.mu.Unlock()
	m.expireLocked()

	if existing, ok := m.groups[g.ID]; ok {
		if !bytes.Equal(existing.Key, g.Key) {
			return Group{}, ErrConflict
		}
		return *existing, nil
	}
	code := g.Code
	for i := 0; !ValidCode(code) || m.codeTakenLocked(code); i++ {
		code = RandomCode()
		if i > 1000 {
			return Group{}, ErrConflict
		}
	}
	ng := Group{ID: g.ID, Code: code, Key: append([]byte(nil), g.Key...), ExpiresAt: m.Now().Add(GroupTTL)}
	m.groups[g.ID] = &ng
	m.records[g.ID] = map[string]Record{}
	m.msgIDs[g.ID] = map[string]bool{}
	return ng, nil
}

func (m *Memory) GroupByCode(_ context.Context, code string) (Group, error) {
	m.mu.Lock()
	defer m.mu.Unlock()
	m.expireLocked()
	for _, g := range m.groups {
		if g.Code == code {
			return *g, nil
		}
	}
	return Group{}, ErrNotFound
}

func (m *Memory) GroupByID(_ context.Context, id string) (Group, error) {
	m.mu.Lock()
	defer m.mu.Unlock()
	m.expireLocked()
	if g, ok := m.groups[id]; ok {
		return *g, nil
	}
	return Group{}, ErrNotFound
}

func (m *Memory) PutRecords(_ context.Context, groupID string, recs []Record) ([]Record, error) {
	m.mu.Lock()
	defer m.mu.Unlock()
	g, ok := m.groups[groupID]
	if !ok {
		return nil, ErrNotFound
	}
	table := m.records[groupID]
	var accepted []Record
	for _, r := range recs {
		key := string(r.Member)
		old, exists := table[key]
		if exists && old.Seq >= r.Seq {
			continue
		}
		if !exists && len(table) >= MaxMembers {
			continue
		}
		table[key] = r
		accepted = append(accepted, r)
	}
	if len(accepted) > 0 {
		if min := m.Now().Add(ActivityTTL); g.ExpiresAt.Before(min) {
			g.ExpiresAt = min
		}
	}
	return accepted, nil
}

func (m *Memory) Records(_ context.Context, groupID string) ([]Record, error) {
	m.mu.Lock()
	defer m.mu.Unlock()
	if _, ok := m.groups[groupID]; !ok {
		return nil, ErrNotFound
	}
	out := make([]Record, 0, len(m.records[groupID]))
	for _, r := range m.records[groupID] {
		out = append(out, r)
	}
	return out, nil
}

func (m *Memory) DeleteExpired(context.Context) (int64, error) {
	m.mu.Lock()
	defer m.mu.Unlock()
	return m.expireLocked(), nil
}

func (m *Memory) AddMessages(_ context.Context, groupID string, msgs []Message) ([]Message, error) {
	m.mu.Lock()
	defer m.mu.Unlock()
	g, ok := m.groups[groupID]
	if !ok {
		return nil, ErrNotFound
	}
	seen := m.msgIDs[groupID]
	var accepted []Message
	for _, msg := range msgs {
		if seen[string(msg.ID)] {
			continue
		}
		seen[string(msg.ID)] = true
		msg.Created = m.Now()
		m.msgs[groupID] = append(m.msgs[groupID], msg)
		accepted = append(accepted, msg)
	}
	if len(accepted) > 0 {
		if min := m.Now().Add(ActivityTTL); g.ExpiresAt.Before(min) {
			g.ExpiresAt = min
		}
	}
	return accepted, nil
}

func (m *Memory) RecentMessages(_ context.Context, groupID string) ([]Message, error) {
	m.mu.Lock()
	defer m.mu.Unlock()
	if _, ok := m.groups[groupID]; !ok {
		return nil, ErrNotFound
	}
	cutoff := m.Now().Add(-MessageTTL)
	var out []Message
	for _, msg := range m.msgs[groupID] {
		if msg.Created.After(cutoff) {
			out = append(out, msg)
		}
	}
	if len(out) > RecentLimit {
		out = out[len(out)-RecentLimit:]
	}
	return out, nil
}

func (m *Memory) AddPublicDMs(_ context.Context, dms []PublicDM) ([]PublicDM, error) {
	m.mu.Lock()
	defer m.mu.Unlock()
	var accepted []PublicDM
	for _, dm := range dms {
		if m.pubIDs[string(dm.ID)] {
			continue
		}
		m.pubIDs[string(dm.ID)] = true
		dm.Created = m.Now()
		m.pubDMs = append(m.pubDMs, dm)
		accepted = append(accepted, dm)
	}
	return accepted, nil
}

func (m *Memory) PublicInbox(_ context.Context, to []byte) ([]PublicDM, error) {
	m.mu.Lock()
	defer m.mu.Unlock()
	cutoff := m.Now().Add(-PublicDMTTL)
	var out []PublicDM
	for _, dm := range m.pubDMs {
		if bytes.Equal(dm.To, to) && dm.Created.After(cutoff) {
			out = append(out, dm)
		}
	}
	if len(out) > RecentLimit {
		out = out[len(out)-RecentLimit:]
	}
	return out, nil
}
