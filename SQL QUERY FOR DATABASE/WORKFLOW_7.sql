CREATE TABLE IF NOT EXISTS execution_log (
    id SERIAL PRIMARY KEY,
    workflow_name VARCHAR(255),
    execution_id VARCHAR(128),
    node_name VARCHAR(255),
    status VARCHAR(32) DEFAULT 'error',
    message TEXT,
    payload JSONB,
    created_at TIMESTAMPTZ DEFAULT NOW()
);



ALTER TABLE execution_log 
ADD COLUMN IF NOT EXISTS execution_id VARCHAR(128);



ALTER TABLE execution_log 
ADD COLUMN IF NOT EXISTS node_name VARCHAR(255),
ADD COLUMN IF NOT EXISTS payload JSONB;



