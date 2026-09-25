CREATE TABLE IF NOT EXISTS review_queue (
    id SERIAL PRIMARY KEY,
    evidence_collection_id INT REFERENCES evidence_collections(id),
    status VARCHAR(32) DEFAULT 'pending',
    decided_by VARCHAR(128),
    decided_at TIMESTAMPTZ,
    created_at TIMESTAMPTZ DEFAULT NOW()
);



INSERT INTO review_queue (id, evidence_collection_id, status)
VALUES (1, 1, 'pending')
ON CONFLICT (id) DO UPDATE SET status = 'pending';



ALTER TABLE review_queue 
ADD COLUMN IF NOT EXISTS decided_by VARCHAR(128),
ADD COLUMN IF NOT EXISTS decided_at TIMESTAMPTZ;