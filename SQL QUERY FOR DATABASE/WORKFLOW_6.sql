CREATE TABLE IF NOT EXISTS gap_tickets (
    id SERIAL PRIMARY KEY,
    control_id VARCHAR(64) NOT NULL,
    evidence_collection_id INT,
    ticket_key VARCHAR(64) NOT NULL,
    ticket_url TEXT,
    status VARCHAR(32) DEFAULT 'open',
    created_at TIMESTAMPTZ DEFAULT NOW(),
    updated_at TIMESTAMPTZ DEFAULT NOW()
);