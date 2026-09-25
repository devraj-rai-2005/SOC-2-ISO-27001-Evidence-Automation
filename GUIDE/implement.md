
# Implementation & Runbook Guide

This runbook covers prerequisite database setup, Slack app configuration, n8n credentials, critical node parameters, and production deployment procedures for the **Autonomous SOC 2 & ISO 27001 Compliance Pipeline**.

---

## 1. Database Provisioning

Open the **Supabase SQL Editor** and execute the following DDL script.

The script initializes the required tables, constraints, foreign keys, and performance indexes.

```sql
-- ============================================================
-- 1. Master Controls Definition
-- ============================================================

CREATE TABLE IF NOT EXISTS controls (
    control_id VARCHAR(32) PRIMARY KEY,
    framework VARCHAR(64) NOT NULL,
    control_family VARCHAR(128) NOT NULL,
    title VARCHAR(255) NOT NULL,
    description TEXT,
    created_at TIMESTAMPTZ DEFAULT NOW()
);


-- ============================================================
-- 2. Evidence Collections
-- ============================================================

CREATE TABLE IF NOT EXISTS evidence_collections (
    id SERIAL PRIMARY KEY,
    control_id VARCHAR(32)
        REFERENCES controls(control_id),
    source_system VARCHAR(64) NOT NULL,
    evidence_type VARCHAR(64) NOT NULL,
    raw_payload JSONB NOT NULL,
    collected_at TIMESTAMPTZ DEFAULT NOW()
);


-- ============================================================
-- 3. AI Compliance Assessments
-- ============================================================

CREATE TABLE IF NOT EXISTS ai_assessments (
    id SERIAL PRIMARY KEY,
    evidence_collection_id INT
        REFERENCES evidence_collections(id),
    verdict VARCHAR(32) NOT NULL,
    -- Allowed values:
    -- 'pass', 'fail', 'review'

    confidence NUMERIC(3,2),
    rationale TEXT,
    created_at TIMESTAMPTZ DEFAULT NOW()
);


-- ============================================================
-- 4. Point-in-Time Control Status
-- ============================================================

CREATE TABLE IF NOT EXISTS control_status (
    id SERIAL PRIMARY KEY,
    control_id VARCHAR(32)
        REFERENCES controls(control_id),
    period_start DATE NOT NULL,
    period_end DATE NOT NULL,
    status VARCHAR(32) NOT NULL,
    -- Allowed values:
    -- 'pass', 'fail'

    last_evidence_id INT
        REFERENCES evidence_collections(id),

    updated_at TIMESTAMPTZ DEFAULT NOW(),

    CONSTRAINT uq_control_period
        UNIQUE (control_id, period_start, period_end)
);


-- ============================================================
-- 5. Human Review Queue
-- ============================================================

CREATE TABLE IF NOT EXISTS review_queue (
    id SERIAL PRIMARY KEY,
    evidence_collection_id INT
        REFERENCES evidence_collections(id),

    status VARCHAR(32) DEFAULT 'pending',
    -- Allowed values:
    -- 'pending', 'approved', 'rejected'

    decided_by VARCHAR(128),
    decided_at TIMESTAMPTZ,
    created_at TIMESTAMPTZ DEFAULT NOW()
);


-- ============================================================
-- 6. Pipeline Execution & Error Log
-- ============================================================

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


-- ============================================================
-- 7. Audit Package Export Registry
-- ============================================================

CREATE TABLE IF NOT EXISTS audit_exports (
    id SERIAL PRIMARY KEY,
    requested_by VARCHAR(255) NOT NULL,
    framework VARCHAR(64) NOT NULL,
    period_start DATE NOT NULL,
    period_end DATE NOT NULL,

    status VARCHAR(32) DEFAULT 'processing',

    -- Stores the Google Drive webViewLink.
    s3_object_key TEXT,

    created_at TIMESTAMPTZ DEFAULT NOW(),
    updated_at TIMESTAMPTZ DEFAULT NOW()
);


-- ============================================================
-- Performance Indexes
-- ============================================================

CREATE INDEX IF NOT EXISTS idx_exec_log_lookup
ON execution_log(workflow_name, status, created_at);

CREATE INDEX IF NOT EXISTS idx_control_status_period
ON control_status(control_id, period_start, period_end);
```

### Database Verification

After running the SQL, verify that all seven tables exist:

```text
controls
evidence_collections
ai_assessments
control_status
review_queue
execution_log
audit_exports
```

Also verify that the foreign-key relationships and indexes were created successfully.

---

# 2. Slack App Configuration

Create or open the Slack application from:

**Slack API → Your Apps → Scoutline Bot**

Configure the application as follows.

---

## 2.1 Bot Token Scopes

Navigate to:

**OAuth & Permissions → Scopes → Bot Token Scopes**

Add:

```text
chat:write
chat:write.public
```

### `chat:write`

Used for:

* Posting compliance review cards.
* Sending warning alerts.
* Sending critical alerts.
* Sending audit export confirmations.

### `chat:write.public`

Allows the bot to post messages to public channels without requiring a manual channel invitation.

---

## 2.2 Enable Slack Interactivity

Navigate to:

**Interactivity & Shortcuts**

Set:

```text
Interactivity: ON
```

Configure the **Request URL** with the production n8n webhook:

```text
https://<your-ngrok-or-domain>/webhook/slack-interactions
```

Example:

```text
https://automation.example.com/webhook/slack-interactions
```

Save the configuration.

> During development, the URL may temporarily use an n8n `/webhook-test/` endpoint. Production deployments must use the `/webhook/` endpoint.

---

## 2.3 Configure the Slack Channel

Create or select the compliance review channel.

Example:

```text
#compliance-review
```

Or use the channel ID:

```text
C0C2YN77S2X
```

Invite the bot:

```text
/invite @Scoutline Bot
```

The channel is used for:

* Human compliance reviews.
* Warning notifications.
* Critical error alerts.
* Audit export notifications.

---

# 3. n8n Credential Setup

The n8n workspace must contain the following credentials.

---

## 3.1 Supabase PostgreSQL

Create a **Postgres** credential.

Configure it using the Supabase database connection details.

Typical configuration:

```text
Host: <supabase-db-host>
Port: 5432 or 6543
Database: postgres
User: postgres
Password: <database-password>
SSL: Enabled
```

Use the connection settings provided by the Supabase project.

---

## 3.2 Slack Bot Token

Create a Slack credential using the Bot User OAuth Token.

Example token format:

```text
xoxb-...
```

Do not commit the token to Git.

---

## 3.3 Google Drive OAuth2

Create a Google Drive OAuth2 credential.

The connected Google account requires permission to:

* Create files.
* Upload files.
* Write files.
* Access the target audit export folder.

The credential is used by **WF8: Audit Export API**.

---

# 4. Key Node Configuration Details

## Workflow 5 — Slack Approval Verification

Workflow 5 receives interactive Slack requests and must verify that the request originated from Slack before processing the approval/rejection action.

### HMAC Verification

Use the native Crypto functionality to calculate the SHA-256 HMAC using:

```text
v0:${timestamp}:${rawBody}
```

The calculated signature should be compared against the Slack signature received in the request.

The timestamp should also be validated to prevent replay attacks.

---

## Payload Parser — Parse Slack Payload

The payload parser extracts the Slack action, review queue ID, user, message timestamp, and channel.

```javascript
let raw = $('Webhook: Slack Interactions').first().json.body.payload;

if (typeof raw === 'string') {
  raw = JSON.parse(raw);
}

const action = (raw.actions && raw.actions[0]) || {};

return [
  {
    json: {
      action_id: action.action_id || 'approve_evidence',
      review_queue_id: action.value || 1,
      user: raw.user?.username || raw.user?.name || 'devraj',
      message_ts: raw.message?.ts,
      channel: raw.channel?.id || 'C0C2YN77S2X'
    }
  }
];
```

The resulting fields are used by downstream nodes to update the review queue and Slack message.

---

# 5. Workflow 7 — Global Error Catcher

Workflow 7 acts as the centralized error-handling workflow.

It records workflow failures into:

```text
execution_log
```

and determines whether a Slack notification should be sent based on the number of errors generated by a workflow within the previous hour.

---

## Error Rate Query

```sql
SELECT count(*)::int AS c
FROM execution_log
WHERE workflow_name = $1
  AND status = 'error'
  AND created_at > now() - INTERVAL '1 hour';
```

---

## Alert Escalation

The resulting count determines the alert level.

### Critical

```text
c >= 3
```

Send:

```text
:red_circle: Critical Alert
@here
```

### Warning

```text
c < 3
```

Send:

```text
:warning: Warning Alert
```

This prevents isolated workflow failures from immediately generating critical notifications while still maintaining operational visibility.

---

# 6. Workflow 8 — Audit Export API

Workflow 8 exposes an HTTP endpoint for generating audit exports.

### Endpoint

Production endpoint:

```text
https://<domain>/webhook/audit-export
```

The workflow:

1. Receives the export request.
2. Queries the compliance database.
3. Collects control status and evidence assessments.
4. Flattens the compliance data.
5. Generates an RFC-compliant CSV.
6. Uploads the CSV to Google Drive.
7. Stores the generated file reference in `audit_exports`.
8. Returns an HTTP 200 response.
9. Sends an export confirmation through Slack.

---

## CSV Generation

The export workflow converts multidimensional compliance data into a flat CSV structure suitable for:

* Audit review.
* Evidence sharing.
* Compliance reporting.
* Spreadsheet analysis.

The generated CSV should use proper CSV escaping and quoting rules.

---

## Google Drive Storage

The native Google Drive node uploads the generated audit package into the configured audit folder.

The resulting:

```text
webViewLink
```

is stored in:

```text
audit_exports.s3_object_key
```

> The column name `s3_object_key` is retained for compatibility with the existing schema, even though the current implementation stores a Google Drive link.

---

# 7. Deployment & Go-Live Checklist

Complete every item before moving the system into production.

### Database

```text
[ ] Database initialized.
[ ] All 7 tables verified.
[ ] Foreign-key relationships verified.
[ ] Unique constraints verified.
[ ] Performance indexes verified.
```

---

### Error Workflow

Open:

```text
WF1
WF2
WF3
WF4
WF5
WF6
WF8
```

For each workflow:

```text
Settings
   ↓
Error Workflow
   ↓
SOC2-7-Error-Handler
```

Verify that Workflow 7 is configured as the error workflow.

---

### Production Webhooks

Replace development URLs:

```text
/webhook-test/
```

with production URLs:

```text
/webhook/
```

Slack:

```text
https://<domain>/webhook/slack-interactions
```

Audit Export API:

```text
https://<domain>/webhook/audit-export
```

---

### Activate Workflows

Switch all eight workflows to:

```text
Active: ON
```

Required workflows:

```text
WF1  SOC2-1-Daily-Evidence-Collector
WF2  SOC2-2-AI-Compliance-Assessor
WF3  SOC2-3-State-Reconciler
WF4  SOC2-4-Human-Review-Dispatcher
WF5  SOC2-5-Slack-Approval-Handler
WF6  SOC2-6-Gap-Ticket-Creator
WF7  SOC2-7-Error-Handler
WF8  SOC2-8-Audit-Export-API
```

---

# 8. Dry Run

Before relying on the pipeline in production, perform a controlled dry run.

### Step 1 — Trigger WF1

Manually execute:

```text
SOC2-1-Daily-Evidence-Collector
```

Verify that evidence is successfully inserted into:

```text
evidence_collections
```

---

### Step 2 — Verify AI Assessment

Confirm that Workflow 2 processes the collected evidence and creates a record in:

```text
ai_assessments
```

Verify:

```text
verdict
confidence
rationale
```

---

### Step 3 — Verify State Reconciliation

Confirm that Workflow 3 correctly determines whether the control:

```text
PASS
FAIL
REVIEW
```

requires further processing.

---

### Step 4 — Verify Slack Review

For a review case, confirm that Workflow 4:

```text
Creates review_queue record
        ↓
Posts Slack review card
        ↓
Displays Approve / Reject actions
```

---

### Step 5 — Verify Approval

Click:

```text
Approve
```

Verify that:

```text
review_queue.status = approved
```

and the associated control status is updated appropriately.

---

### Step 6 — Verify Rejection

Repeat the test with:

```text
Reject
```

Verify that:

```text
review_queue.status = rejected
```

and Workflow 6 creates the configured remediation record.

---

### Step 7 — Verify Error Handling

Trigger a controlled test failure and verify that:

```text
execution_log
```

receives the error record.

Confirm that Slack receives the appropriate warning or critical alert based on the configured threshold.

---

### Step 8 — Verify Audit Export

Send a POST request to:

```text
https://<domain>/webhook/audit-export
```

Confirm that:

```text
Compliance data
      ↓
CSV generated
      ↓
Google Drive upload
      ↓
audit_exports record
      ↓
Slack confirmation
      ↓
HTTP 200 response
```

---

# 9. Production Readiness

The pipeline can be considered operationally ready when:

```text
Database
   ✓

Credentials
   ✓

Slack Interactivity
   ✓

Production Webhooks
   ✓

Error Workflow
   ✓

All Workflows Active
   ✓

Evidence Collection Tested
   ✓

AI Assessment Tested
   ✓

Human Approval Tested
   ✓

Rejection / Remediation Tested
   ✓

Error Handling Tested
   ✓

Audit Export Tested
   ✓
```

Keep production credentials, API tokens, database passwords, Slack signing secrets, and OAuth secrets outside the repository and manage them through n8n credentials or an appropriate secret-management system.
