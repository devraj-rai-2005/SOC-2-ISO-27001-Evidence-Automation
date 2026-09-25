-- 1. Master controls catalog
CREATE TABLE IF NOT EXISTS controls (
    control_id VARCHAR(50) PRIMARY KEY,
    framework VARCHAR(50) NOT NULL,
    control_family VARCHAR(50),
    title TEXT NOT NULL,
    requirement_text TEXT NOT NULL,
    created_at TIMESTAMP WITH TIME ZONE DEFAULT NOW()
);

-- 2. Evidence collections captured from collectors (AWS, GitHub, etc.)
CREATE TABLE IF NOT EXISTS evidence_collections (
    id SERIAL PRIMARY KEY,
    control_id VARCHAR(50) REFERENCES controls(control_id),
    evidence_type VARCHAR(100) NOT NULL,
    source_system VARCHAR(50) NOT NULL,
    raw_data JSONB NOT NULL,
    collected_at TIMESTAMP WITH TIME ZONE DEFAULT NOW(),
    collection_run_id VARCHAR(100)
);

-- 3. AI Assessment results
CREATE TABLE IF NOT EXISTS ai_assessments (
    id SERIAL PRIMARY KEY,
    evidence_collection_id INT REFERENCES evidence_collections(id),
    model VARCHAR(50) NOT NULL,
    verdict VARCHAR(20) NOT NULL CHECK (verdict IN ('pass', 'fail', 'partial')),
    confidence NUMERIC(3, 2) NOT NULL,
    rationale TEXT,
    flagged_issues JSONB,
    recommended_remediation TEXT,
    raw_llm_response JSONB,
    created_at TIMESTAMP WITH TIME ZONE DEFAULT NOW()
);

-- 4. Overall control status tracking
CREATE TABLE IF NOT EXISTS control_status (
    control_id VARCHAR(50) NOT NULL,
    period_start DATE NOT NULL,
    period_end DATE NOT NULL,
    status VARCHAR(20) NOT NULL,
    last_evidence_id INT REFERENCES evidence_collections(id),
    updated_at TIMESTAMP WITH TIME ZONE DEFAULT NOW(),
    PRIMARY KEY (control_id, period_start, period_end)
);

-- 5. Human review queue for low-confidence or partial verdicts
CREATE TABLE IF NOT EXISTS review_queue (
    id SERIAL PRIMARY KEY,
    evidence_collection_id INT REFERENCES evidence_collections(id),
    ai_assessment_id INT,
    reason VARCHAR(100),
    status VARCHAR(20) DEFAULT 'pending',
    slack_channel VARCHAR(50),
    slack_message_ts VARCHAR(50),
    created_at TIMESTAMP WITH TIME ZONE DEFAULT NOW()
);

-- 6. Workflow execution log
CREATE TABLE IF NOT EXISTS execution_log (
    id SERIAL PRIMARY KEY,
    workflow_name VARCHAR(100),
    node_name VARCHAR(100),
    status VARCHAR(20),
    message TEXT,
    payload JSONB,
    created_at TIMESTAMP WITH TIME ZONE DEFAULT NOW()
);







-- 1. Insert or update control CC6.8 with owner_email included
INSERT INTO controls (
    control_id, 
    framework, 
    control_family, 
    title, 
    requirement_text, 
    source_system, 
    evidence_type, 
    collection_params, 
    frequency, 
    owner_email,
    sla_days, 
    active
)
VALUES (
    'CC6.8',
    'SOC2',
    'Logical Access',
    'Branch Protection and Code Review Enforcement',
    'The entity requires code review and status checks prior to merging code into production branches.',
    'github',
    'branch_protection',
    '{"owner": "devraj-rai-2005", "repo": "test-target-repo", "branch": "main"}'::jsonb,
    'daily',
    'security@client.com',
    7,
    true
)
ON CONFLICT (control_id) DO UPDATE SET 
    source_system = EXCLUDED.source_system,
    evidence_type = EXCLUDED.evidence_type,
    collection_params = EXCLUDED.collection_params,
    owner_email = EXCLUDED.owner_email;

-- 2. Insert sample evidence collection record (id = 1)
INSERT INTO evidence_collections (
    id, 
    control_id, 
    evidence_type, 
    source_system, 
    raw_data, 
    collected_at, 
    collection_run_id
)
VALUES (
    1,
    'CC6.8',
    'branch_protection',
    'github',
    '{"protected": true, "requiredReviews": 0, "dismissStaleReviews": false, "requiresStatusChecks": false, "enforceAdmins": false}'::jsonb,
    NOW(),
    'run-test-101'
) 
ON CONFLICT (id) DO NOTHING;

-- 3. Reset the sequence
SELECT setval(pg_get_serial_sequence('evidence_collections', 'id'), (SELECT COALESCE(MAX(id), 1) FROM evidence_collections));




INSERT INTO ai_assessments
  (evidence_collection_id, model, verdict, confidence, rationale, flagged_issues, recommended_remediation, raw_llm_response)
VALUES (
  {{ $json.evidence_collection_id }},
  'gemini-3.1-flash-lite-preview',
  '{{ $json.verdict }}',
  {{ $json.confidence }},
  '{{ $json.rationale.replace(/'/g, "''") }}',
  '{{ JSON.stringify($json.flagged_issues).replace(/'/g, "''") }}'::jsonb,
  {{ $json.recommended_remediation ? `'${$json.recommended_remediation.replace(/'/g, "''")}'` : 'NULL' }},
  '{{ JSON.stringify($json.raw_llm_response).replace(/'/g, "''") }}'::jsonb
)
RETURNING id;