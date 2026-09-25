CREATE TABLE IF NOT EXISTS audit_exports (
    id SERIAL PRIMARY KEY,
    requested_by VARCHAR(255) NOT NULL,
    framework VARCHAR(64) NOT NULL,
    period_start DATE NOT NULL,
    period_end DATE NOT NULL,
    status VARCHAR(32) DEFAULT 'processing',
    s3_object_key TEXT,
    created_at TIMESTAMPTZ DEFAULT NOW(),
    updated_at TIMESTAMPTZ DEFAULT NOW()
);