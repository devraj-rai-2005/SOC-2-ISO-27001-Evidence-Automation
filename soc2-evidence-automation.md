# WORKFLOW

## System Summary

Eight interconnected n8n workflows form a continuous compliance evidence engine: they pull live configuration state from AWS and GitHub on a schedule, normalize it, have Claude assess each piece of evidence against the exact control requirement text, auto-pass/auto-fail high-confidence results, route ambiguous results to a human via Slack, open remediation tickets in Jira for real gaps, persist everything (hashed, deduplicated, immutable-append) in Postgres, store raw evidence artifacts in an encrypted S3 evidence locker, and expose an on-demand webhook that assembles an auditor-ready evidence package. A dedicated error workflow and execution log cover every failure mode.

Business outcome: a security/compliance team stops manually screenshotting AWS consoles and GitHub settings every quarter. Evidence is collected continuously, AI-triaged, human-approved only where it matters, and exportable in minutes when an auditor asks.

---

## 1. Database Layer — PostgreSQL

Deploy as its own database (`compliance_evidence`), separate from n8n's internal DB, on a dedicated RDS instance or schema.

```sql
-- =========================================================
-- SOC2 / ISO27001 Evidence Automation — Schema
-- =========================================================

CREATE TABLE controls (
    control_id          TEXT PRIMARY KEY,              -- e.g. 'CC6.1', 'A.9.2.1'
    framework           TEXT NOT NULL,                  -- 'SOC2' | 'ISO27001'
    control_family      TEXT NOT NULL,                  -- 'Access Control','Change Mgmt', etc.
    title                TEXT NOT NULL,
    requirement_text    TEXT NOT NULL,                  -- exact requirement language, fed to the LLM
    source_system       TEXT NOT NULL,                  -- 'aws' | 'github' | 'manual'
    evidence_type        TEXT NOT NULL,                  -- e.g. 'iam_password_policy'
    collection_params   JSONB NOT NULL DEFAULT '{}',     -- {"region":"us-east-1","bucket":"prod-data"}
    frequency            TEXT NOT NULL DEFAULT 'daily',  -- 'daily'|'weekly'|'monthly'|'quarterly'
    owner_email          TEXT NOT NULL,
    slack_user_id        TEXT,
    sla_days             INT NOT NULL DEFAULT 7,
    active                BOOLEAN NOT NULL DEFAULT TRUE,
    last_collected_at    TIMESTAMPTZ,
    created_at            TIMESTAMPTZ NOT NULL DEFAULT now()
);

CREATE TABLE evidence_collections (
    id                    BIGSERIAL PRIMARY KEY,
    control_id            TEXT NOT NULL REFERENCES controls(control_id),
    collection_run_id     UUID NOT NULL,
    source_system         TEXT NOT NULL,
    evidence_type         TEXT NOT NULL,
    raw_data               JSONB NOT NULL,
    evidence_hash          TEXT NOT NULL,                -- sha256(raw_data) for idempotency
    s3_object_key          TEXT,
    period_start           DATE NOT NULL,
    period_end             DATE NOT NULL,
    status                  TEXT NOT NULL DEFAULT 'collected', -- collected|validated|error
    collected_at            TIMESTAMPTZ NOT NULL DEFAULT now(),
    UNIQUE (control_id, period_start, period_end, evidence_hash)
);
CREATE INDEX idx_evidence_control_period ON evidence_collections(control_id, period_start, period_end);

CREATE TABLE ai_assessments (
    id                       BIGSERIAL PRIMARY KEY,
    evidence_collection_id  BIGINT NOT NULL REFERENCES evidence_collections(id),
    model                    TEXT NOT NULL,
    verdict                  TEXT NOT NULL,                -- pass|fail|partial
    confidence               NUMERIC(4,3) NOT NULL,
    rationale                 TEXT NOT NULL,
    flagged_issues            JSONB NOT NULL DEFAULT '[]',
    recommended_remediation  TEXT,
    raw_llm_response          JSONB NOT NULL,
    created_at                 TIMESTAMPTZ NOT NULL DEFAULT now()
);

CREATE TABLE control_status (
    control_id      TEXT NOT NULL REFERENCES controls(control_id),
    period_start    DATE NOT NULL,
    period_end      DATE NOT NULL,
    status           TEXT NOT NULL,                       -- pass|fail|partial|pending_review
    last_evidence_id BIGINT REFERENCES evidence_collections(id),
    updated_at        TIMESTAMPTZ NOT NULL DEFAULT now(),
    PRIMARY KEY (control_id, period_start, period_end)
);

CREATE TABLE review_queue (
    id                       BIGSERIAL PRIMARY KEY,
    evidence_collection_id  BIGINT NOT NULL REFERENCES evidence_collections(id),
    ai_assessment_id          BIGINT NOT NULL REFERENCES ai_assessments(id),
    reason                     TEXT NOT NULL,                -- 'low_confidence'|'partial_verdict'
    status                     TEXT NOT NULL DEFAULT 'pending', -- pending|approved|rejected
    slack_channel              TEXT,
    slack_message_ts           TEXT,
    decided_by                  TEXT,
    decision_notes              TEXT,
    created_at                   TIMESTAMPTZ NOT NULL DEFAULT now(),
    decided_at                   TIMESTAMPTZ
);

CREATE TABLE gap_tickets (
    id                       BIGSERIAL PRIMARY KEY,
    control_id                TEXT NOT NULL REFERENCES controls(control_id),
    evidence_collection_id   BIGINT REFERENCES evidence_collections(id),
    ticket_system              TEXT NOT NULL DEFAULT 'jira',
    ticket_key                  TEXT NOT NULL,
    ticket_url                  TEXT NOT NULL,
    status                       TEXT NOT NULL DEFAULT 'open',  -- open|resolved
    created_at                    TIMESTAMPTZ NOT NULL DEFAULT now(),
    resolved_at                   TIMESTAMPTZ,
    UNIQUE (control_id, status) DEFERRABLE INITIALLY DEFERRED
);
-- Note: the unique constraint above is enforced procedurally (see WF-6) since Postgres
-- can't partial-unique on status='open' without a partial index — use this instead:
DROP INDEX IF EXISTS gap_tickets_control_id_status_key;
CREATE UNIQUE INDEX gap_tickets_open_unique ON gap_tickets(control_id) WHERE status = 'open';

CREATE TABLE execution_log (
    id             BIGSERIAL PRIMARY KEY,
    workflow_name  TEXT NOT NULL,
    execution_id    TEXT,
    node_name       TEXT,
    status           TEXT NOT NULL,                       -- success|error|warning
    message          TEXT,
    payload          JSONB,
    created_at         TIMESTAMPTZ NOT NULL DEFAULT now()
);
CREATE INDEX idx_exec_log_created ON execution_log(created_at DESC);

CREATE TABLE audit_exports (
    id             BIGSERIAL PRIMARY KEY,
    requested_by   TEXT NOT NULL,
    framework       TEXT NOT NULL,
    period_start    DATE NOT NULL,
    period_end      DATE NOT NULL,
    s3_object_key    TEXT,
    status            TEXT NOT NULL DEFAULT 'processing',
    created_at          TIMESTAMPTZ NOT NULL DEFAULT now()
);

-- Seed examples (client's real control library is loaded here during onboarding)
INSERT INTO controls (control_id, framework, control_family, title, requirement_text, source_system, evidence_type, collection_params, frequency, owner_email, sla_days) VALUES
('CC6.1','SOC2','Logical Access','IAM Password Policy Enforced',
 'The entity implements a password policy requiring minimum length, complexity, and periodic rotation for all IAM user accounts.',
 'aws','iam_password_policy','{"region":"us-east-1"}','daily','ciso@client.com',7),
('CC6.1-MFA','SOC2','Logical Access','MFA Enforced for Privileged Users',
 'All IAM users with console access must have multi-factor authentication enabled.',
 'aws','iam_mfa_status','{"region":"us-east-1"}','daily','ciso@client.com',3),
('CC6.6','SOC2','Encryption','S3 Buckets Encrypted at Rest',
 'All S3 buckets storing customer data must have server-side encryption enabled by default.',
 'aws','s3_encryption','{"region":"us-east-1","buckets":["prod-customer-data","prod-backups"]}','daily','security@client.com',3),
('CC7.2','SOC2','Monitoring','CloudTrail Logging Enabled and Active',
 'The entity maintains continuous, tamper-evident audit logging of all API activity across all regions.',
 'aws','cloudtrail_status','{"region":"us-east-1"}','daily','security@client.com',1),
('CC7.1','SOC2','Vulnerability Mgmt','GuardDuty Threat Detection Active',
 'The entity monitors for malicious or unauthorized behavior using automated threat detection.',
 'aws','guardduty_findings','{"region":"us-east-1"}','daily','security@client.com',1),
('A.9.4.1','ISO27001','Access Control','Repository Branch Protection Enforced',
 'Access to program source code shall be restricted; changes to protected branches require review before merge.',
 'github','branch_protection','{"owner":"client-org","repo":"main-app","branch":"main"}','daily','eng-lead@client.com',3),
('A.12.6.1','ISO27001','Vulnerability Mgmt','Dependency Vulnerabilities Tracked and Remediated',
 'Technical vulnerabilities in dependencies shall be identified and remediated within defined timeframes.',
 'github','dependabot_alerts','{"owner":"client-org","repo":"main-app"}','daily','eng-lead@client.com',14);
```

---

## 2. Workflow Inventory

| #    | Workflow name                   | Trigger                       | Purpose                                     |
| ---- | ------------------------------- | ----------------------------- | ------------------------------------------- |
| WF-1 | `SOC2-Orchestrator-Master`    | Schedule (cron)               | Fans out to collectors, drives the pipeline |
| WF-2 | `SOC2-Collector-AWS`          | Execute Workflow (sub)        | Pulls real AWS config/security state        |
| WF-3 | `SOC2-Collector-GitHub`       | Execute Workflow (sub)        | Pulls real GitHub security settings         |
| WF-4 | `SOC2-AI-Validator`           | Execute Workflow (sub)        | Claude assesses evidence vs. requirement    |
| WF-5 | `SOC2-Slack-Approval-Handler` | Webhook (Slack interactivity) | Human decision on ambiguous evidence        |
| WF-6 | `SOC2-Gap-Ticket-Creator`     | Execute Workflow (sub)        | Opens Jira ticket for real failures         |
| WF-7 | `SOC2-Error-Handler`          | Error Trigger                 | Central failure capture + alerting          |
| WF-8 | `SOC2-Audit-Export-API`       | Webhook (secured)             | On-demand evidence package for auditors     |

---

## 3. WF-1 — `SOC2-Orchestrator-Master`

**Node 1 — Schedule Trigger**
`n8n-nodes-base.scheduleTrigger`

```json
{ "rule": { "interval": [ { "field": "cronExpression", "expression": "0 2 * * *" } ] } }
```

Runs daily 02:00 UTC. Controls with `frequency` other than daily are filtered by the query below.

**Node 2 — Postgres: Get Controls Due**
`n8n-nodes-base.postgres`, operation `executeQuery`

```sql
SELECT * FROM controls
WHERE active = TRUE
AND (
  (frequency = 'daily') OR
  (frequency = 'weekly' AND EXTRACT(DOW FROM now()) = 1) OR
  (frequency = 'monthly' AND EXTRACT(DAY FROM now()) = 1) OR
  (frequency = 'quarterly' AND EXTRACT(DAY FROM now()) = 1 AND EXTRACT(MONTH FROM now()) IN (1,4,7,10))
)
AND (last_collected_at IS NULL OR last_collected_at < now() - INTERVAL '20 hours');
```

**Node 3 — Code: Assign Collection Run ID**
`n8n-nodes-base.code` (Run Once for All Items)

```javascript
const runId = crypto.randomUUID();
const today = new Date();
const periodStart = new Date(today.getFullYear(), today.getMonth(), today.getDate()).toISOString().slice(0,10);
return items.map(item => {
  item.json.collection_run_id = runId;
  item.json.period_start = periodStart;
  item.json.period_end = periodStart;
  return item;
});
```

**Node 4 — Split In Batches** (`n8n-nodes-base.splitInBatches`, batchSize: 5) — avoids hammering AWS/GitHub rate limits.

**Node 5 — Switch: Route by source_system**
`n8n-nodes-base.switch` on `{{$json.source_system}}` → outputs `aws`, `github`, `manual` (fallback → execution_log warning + skip).

**Node 6a — Execute Workflow: AWS Collector**
`n8n-nodes-base.executeWorkflow`, `workflowId: SOC2-Collector-AWS`, mode `each`, inputs:

```json
{ "control_id": "={{$json.control_id}}", "evidence_type": "={{$json.evidence_type}}", "params": "={{$json.collection_params}}", "collection_run_id": "={{$json.collection_run_id}}" }
```

**Node 6b — Execute Workflow: GitHub Collector** (same pattern, `workflowId: SOC2-Collector-GitHub`)

**Node 7 — Merge** (`n8n-nodes-base.merge`, mode: Append) — recombines both branches.

**Node 8 — Code: Normalize + Hash Evidence**

```javascript
const crypto = require('crypto');
return items.map(item => {
  const raw = JSON.stringify(item.json.raw_data ?? {});
  item.json.evidence_hash = crypto.createHash('sha256').update(raw).digest('hex');
  return item;
});
```

**Node 9 — Postgres: Insert Evidence (idempotent)**

```sql
INSERT INTO evidence_collections
  (control_id, collection_run_id, source_system, evidence_type, raw_data, evidence_hash, period_start, period_end)
VALUES
  ($1,$2,$3,$4,$5,$6,$7,$8)
ON CONFLICT (control_id, period_start, period_end, evidence_hash) DO NOTHING
RETURNING id;
```

Parameters bound positionally from `control_id`, `collection_run_id`, `source_system`, `evidence_type`, `raw_data`, `evidence_hash`, `period_start`, `period_end`.

**Node 10 — IF: New Row Inserted?**
Condition: `{{$json.id}} != undefined` (empty result set = duplicate, already processed today → skip).

**Node 11 — Execute Workflow: AI Validator** (true branch) → `workflowId: SOC2-AI-Validator`, input `{ "evidence_collection_id": "={{$json.id}}" }`

**Node 12 — Postgres: Update last_collected_at**

```sql
UPDATE controls SET last_collected_at = now() WHERE control_id = $1;
```

**Loop back** into Split In Batches until exhausted.

**Node 13 — Postgres: Run Summary** (after loop closes)

```sql
SELECT status, count(*) FROM execution_log
WHERE workflow_name = 'SOC2-Orchestrator-Master' AND created_at::date = current_date
GROUP BY status;
```

**Node 14 — Slack: Daily Summary**
`n8n-nodes-base.slack`, channel `#compliance-automation`, message:

```
:shield: Daily evidence run complete — {{$json.collected}} controls collected, {{$json.gaps}} gaps flagged, {{$json.pending_review}} awaiting human review.
```

---

## 4. WF-2 — `SOC2-Collector-AWS`

**Node 1 — Execute Workflow Trigger** (`n8n-nodes-base.executeWorkflowTrigger`)

**Node 2 — Switch on `evidence_type`**: `iam_password_policy`, `iam_mfa_status`, `s3_encryption`, `cloudtrail_status`, `guardduty_findings`, `security_groups_open_ports`.

All HTTP Request nodes below use **Authentication → Predefined Credential Type → AWS**, credential `AWS Compliance Reader` (a read-only IAM role: `SecurityAudit` managed policy, scoped via cross-account role assumption — see §7).

### Branch: `iam_password_policy`

`n8n-nodes-base.httpRequest`

- URL: `https://iam.amazonaws.com/?Action=GetAccountPasswordPolicy&Version=2010-05-08`
- Method: GET · Service: `iam` · Region: `us-east-1`
  → **XML node** (`n8n-nodes-base.xml`, mode: XML to JSON)
  → **Code**:

```javascript
const p = items[0].json.GetAccountPasswordPolicyResponse.GetAccountPasswordPolicyResult.PasswordPolicy;
return [{ json: { raw_data: {
  minimumLength: Number(p.MinimumPasswordLength),
  requireSymbols: p.RequireSymbols === 'true',
  requireNumbers: p.RequireNumbers === 'true',
  maxPasswordAgeDays: Number(p.MaxPasswordAge ?? 0),
  reusePrevention: Number(p.PasswordReusePrevention ?? 0)
}}}];
```

### Branch: `iam_mfa_status`

1. HTTP Request — `?Action=GenerateCredentialReport&Version=2010-05-08` (kick off report generation, idempotent — AWS caches for 4h)
2. Wait node — 5 seconds (report generation lag)
3. HTTP Request — `?Action=GetCredentialReport&Version=2010-05-08`
4. Code — decode base64 CSV, count users with console access and `mfa_active=false`:

```javascript
const xml = items[0].json.GetCredentialReportResponse.GetCredentialReportResult;
const csv = Buffer.from(xml.Content, 'base64').toString('utf-8');
const rows = csv.split('\n').slice(1).filter(Boolean).map(r => r.split(','));
const header = csv.split('\n')[0].split(',');
const uIdx = header.indexOf('user'), caIdx = header.indexOf('password_enabled'), mfaIdx = header.indexOf('mfa_active');
const noMfa = rows.filter(r => r[caIdx] === 'true' && r[mfaIdx] === 'false').map(r => r[uIdx]);
return [{ json: { raw_data: { totalUsers: rows.length, consoleUsersWithoutMfa: noMfa, nonCompliantCount: noMfa.length } } }];
```

### Branch: `s3_encryption`

Loops `params.buckets` (Split In Batches) then per bucket:

- HTTP Request: `GET https://{{$json.bucket}}.s3.amazonaws.com/?encryption` (Service `s3`, Region from params)
- On 404/`ServerSideEncryptionConfigurationNotFoundError` → `continueOnFail: true`, treated as **not encrypted** (fail-safe).
- HTTP Request: `GET https://{{$json.bucket}}.s3.amazonaws.com/?publicAccessBlock`
- Code — merge both into `{ bucket, encrypted: bool, algorithm, publicAccessBlocked: bool }`

### Branch: `cloudtrail_status`

1. HTTP Request — `POST https://cloudtrail.{{region}}.amazonaws.com/`, headers `Content-Type: application/x-amz-json-1.1`, `X-Amz-Target: com.amazonaws.cloudtrail.v20131101.CloudTrail_20131101.DescribeTrails`, body `{"includeShadowTrails": true}`
2. Code — pick the org trail, extract its ARN
3. HTTP Request — same host, `X-Amz-Target: ...GetTrailStatus`, body `{"Name": "={{$json.trailArn}}"}`
4. Code:

```javascript
const t = items[0].json;
return [{ json: { raw_data: {
  isLogging: t.IsLogging, isMultiRegionTrail: items[0].json._trail.IsMultiRegionTrail,
  logFileValidationEnabled: items[0].json._trail.LogFileValidationEnabled,
  latestDeliveryTime: t.LatestDeliveryTime
}}}];
```

### Branch: `guardduty_findings`

1. HTTP Request — `GET https://guardduty.{{region}}.amazonaws.com/detector` → list detector IDs
2. HTTP Request — `POST https://guardduty.{{region}}.amazonaws.com/detector/{{$json.detectorId}}/findings`, body:

```json
{ "findingCriteria": { "criterion": { "severity": { "Gte": 7 } } }, "maxResults": 50 }
```

3. Code — count high-severity unresolved findings, summarize types.

### Branch: `security_groups_open_ports`

1. HTTP Request — `GET https://ec2.{{region}}.amazonaws.com/?Action=DescribeSecurityGroups&Version=2016-11-15` → XML node → JSON
2. Code:

```javascript
const groups = items[0].json.DescribeSecurityGroupsResponse.securityGroupInfo.item;
const risky = [];
for (const g of Array.isArray(groups) ? groups : [groups]) {
  const perms = [].concat(g.ipPermissions?.item ?? []);
  for (const p of perms) {
    const ranges = [].concat(p.ipRanges?.item ?? []);
    if (ranges.some(r => r.cidrIp === '0.0.0.0/0') && ['22','3389'].includes(String(p.fromPort))) {
      risky.push({ groupId: g.groupId, port: p.fromPort });
    }
  }
}
return [{ json: { raw_data: { totalGroups: (Array.isArray(groups)?groups:[groups]).length, riskyGroups: risky } } }];
```

**Final node (all branches converge) — Set**: maps `raw_data`, `control_id`, `evidence_type`, `source_system: "aws"` back to the shape WF-1 expects, returned as sub-workflow output.

---

## 5. WF-3 — `SOC2-Collector-GitHub`

**Node 1 — Execute Workflow Trigger**

**Node 2 — Switch on `evidence_type`**: `branch_protection`, `secret_scanning_alerts`, `dependabot_alerts`, `repo_collaborator_access`, `commit_signing_required`.

All HTTP Request nodes: Authentication → **Header Auth**, credential `GitHub Compliance Token` — header `Authorization: Bearer {{$credentials.token}}`, `Accept: application/vnd.github+json`, `X-GitHub-Api-Version: 2022-11-28`. Token is a fine-grained PAT, read-only, scoped to the client's org (`Administration: read`, `Contents: read`, `Secret scanning alerts: read`, `Dependabot alerts: read`).

### Branch: `branch_protection`

- GET `https://api.github.com/repos/{{params.owner}}/{{params.repo}}/branches/{{params.branch}}/protection`
- `continueOnFail: true` (404 = unprotected = a real fail, not an error)
- Code:

```javascript
const r = items[0].json;
const unprotected = r.message === 'Branch not protected';
return [{ json: { raw_data: {
  protected: !unprotected,
  requiredReviews: r.required_pull_request_reviews?.required_approving_review_count ?? 0,
  dismissStaleReviews: r.required_pull_request_reviews?.dismiss_stale_reviews ?? false,
  requiresStatusChecks: !!r.required_status_checks,
  enforceAdmins: r.enforce_admins?.enabled ?? false
}}}];
```

### Branch: `secret_scanning_alerts`

- GET `https://api.github.com/repos/{{params.owner}}/{{params.repo}}/secret-scanning/alerts?state=open&per_page=100`
- Code: `{ raw_data: { openAlertCount: items.length, alerts: items.map(i => ({ type: i.json.secret_type, created: i.json.created_at })) } }`

### Branch: `dependabot_alerts`

- GET `https://api.github.com/repos/{{params.owner}}/{{params.repo}}/dependabot/alerts?state=open&per_page=100`
- Code: bucket by `security_advisory.severity`, flag any `critical`/`high` older than the control's SLA.

### Branch: `repo_collaborator_access`

- GET `https://api.github.com/repos/{{params.owner}}/{{params.repo}}/collaborators?affiliation=direct&per_page=100`
- Code: list users with `permissions.admin === true`, compare count against an expected admin roster stored in `params.expected_admins`.

### Branch: `commit_signing_required`

- GET `https://api.github.com/repos/{{params.owner}}/{{params.repo}}/branches/{{params.branch}}/protection/required_signatures`
- Code: `{ raw_data: { signingRequired: items[0].json.enabled === true } }`

**Final Set node** — same normalization pattern as WF-2, `source_system: "github"`.

---

## 6. WF-4 — `SOC2-AI-Validator`

**Node 1 — Execute Workflow Trigger** — input `evidence_collection_id`

**Node 2 — Postgres: Fetch Evidence + Control**

```sql
SELECT ec.id, ec.control_id, ec.evidence_type, ec.source_system, ec.raw_data, ec.collected_at,
       c.framework, c.title, c.requirement_text
FROM evidence_collections ec
JOIN controls c ON c.control_id = ec.control_id
WHERE ec.id = $1;
```

**Node 3 — Code: Build Prompt**

```javascript
const d = items[0].json;
const userPrompt = `CONTROL: ${d.control_id} - ${d.title}
FRAMEWORK: ${d.framework}
REQUIREMENT: ${d.requirement_text}
EVIDENCE TYPE: ${d.evidence_type}
SOURCE SYSTEM: ${d.source_system}
COLLECTED AT: ${d.collected_at}

EVIDENCE DATA (JSON):
${JSON.stringify(d.raw_data, null, 2)}

Evaluate strictly whether this evidence satisfies the control requirement above. Consider completeness, staleness, and whether the configuration is objectively compliant — do not assume intent.`;
return [{ json: { ...d, userPrompt } }];
```

**Node 4 — HTTP Request: Anthropic API**

- URL: `https://api.anthropic.com/v1/messages`
- Method: POST
- Auth: Header Auth credential `Anthropic API` → header `x-api-key: {{$credentials.apiKey}}`
- Headers: `anthropic-version: 2023-06-01`, `content-type: application/json`
- Retry on Fail: **On**, Max Tries: **3**, Wait Between Tries: **2000ms**
- Body (JSON):

```json
{
  "model": "claude-sonnet-5",
  "max_tokens": 1024,
  "system": "You are a SOC 2 / ISO 27001 compliance evidence auditor. You evaluate technical evidence collected from cloud and code infrastructure against a specific control requirement. Be conservative: mark a control PASS only when the evidence unambiguously satisfies the requirement. If evidence is incomplete, stale (collected_at more than 48 hours old relative to a daily control), or ambiguous, use 'partial' and lower your confidence. Respond with ONLY valid JSON, no markdown fences, no prose before or after, matching exactly this schema: {\"verdict\": \"pass|fail|partial\", \"confidence\": 0.0-1.0, \"rationale\": \"2-4 factual sentences citing specific evidence fields\", \"flagged_issues\": [\"string\"], \"recommended_remediation\": \"string or null\"}",
  "messages": [ { "role": "user", "content": "={{$json.userPrompt}}" } ]
}
```

**Node 5 — Code: Parse + Validate LLM Response** (with self-heal retry)

```javascript
function extractJson(text) {
  const cleaned = text.replace(/```json|```/g, '').trim();
  return JSON.parse(cleaned);
}
const raw = items[0].json;
const text = raw.content?.[0]?.text ?? '';
let parsed;
try {
  parsed = extractJson(text);
  const required = ['verdict','confidence','rationale','flagged_issues'];
  for (const k of required) if (!(k in parsed)) throw new Error(`Missing field ${k}`);
  if (!['pass','fail','partial'].includes(parsed.verdict)) throw new Error('Invalid verdict');
  if (typeof parsed.confidence !== 'number' || parsed.confidence < 0 || parsed.confidence > 1) throw new Error('Invalid confidence');
} catch (e) {
  return [{ json: { parseError: true, errorMessage: e.message, rawText: text } }];
}
return [{ json: { ...parsed, raw_llm_response: raw } }];
```

**Node 6 — IF: Parse Error?**
True → **Code node** rebuilds a stricter retry prompt ("Your previous response was not valid JSON. Return ONLY the JSON object, nothing else.") → loops back to Node 4 once (max 1 retry via a counter field); if it fails twice, route to WF-7 error path with `execution_log` insert and force verdict → `review_queue` (never silently drop evidence).

**Node 7 — Postgres: Insert AI Assessment**

```sql
INSERT INTO ai_assessments
 (evidence_collection_id, model, verdict, confidence, rationale, flagged_issues, recommended_remediation, raw_llm_response)
VALUES ($1,'claude-sonnet-5',$2,$3,$4,$5,$6,$7)
RETURNING id;
```

**Node 8 — IF: High-Confidence Auto-Decision**
Condition: `{{$json.confidence}} >= 0.85 AND {{$json.verdict}} != "partial"`

### True branch (auto-decision)

**Node 9a — Switch on verdict**

- `pass` → **Postgres**: `INSERT INTO control_status (control_id,period_start,period_end,status,last_evidence_id) VALUES ($1,$2,$3,'pass',$4) ON CONFLICT (control_id,period_start,period_end) DO UPDATE SET status='pass', last_evidence_id=$4, updated_at=now();`
- `fail` → **Postgres** same upsert with `status='fail'` → **Execute Workflow**: `SOC2-Gap-Ticket-Creator`

### False branch (needs human)

**Node 9b — Postgres: Insert Review Queue Row**

```sql
INSERT INTO review_queue (evidence_collection_id, ai_assessment_id, reason, status)
VALUES ($1,$2,$3,'pending') RETURNING id;
```

`reason` = `'low_confidence'` if confidence < 0.85, else `'partial_verdict'`.

**Node 10 — Slack: Post Interactive Approval Message**
`n8n-nodes-base.slack`, operation: Post Message, channel `#compliance-review`, `Block Kit`:

```json
{
  "blocks": [
    { "type": "section", "text": { "type": "mrkdwn", "text": "*Evidence Review Needed*\n*Control:* {{$json.control_id}} — {{$json.title}}\n*AI Verdict:* {{$json.verdict}} (confidence {{$json.confidence}})\n*Rationale:* {{$json.rationale}}" } },
    { "type": "actions", "elements": [
      { "type": "button", "text": { "type": "plain_text", "text": "Approve" }, "style": "primary", "action_id": "approve_evidence", "value": "={{$json.review_queue_id}}" },
      { "type": "button", "text": { "type": "plain_text", "text": "Reject" }, "style": "danger", "action_id": "reject_evidence", "value": "={{$json.review_queue_id}}" }
    ]}
  ]
}
```

**Node 11 — Postgres: Store `slack_message_ts`** on the `review_queue` row from the Slack node's response (`ts`, `channel`).

---

## 7. WF-5 — `SOC2-Slack-Approval-Handler`

**Node 1 — Webhook** — `POST /webhook/slack-interactions`, Response Mode: "Using Respond to Webhook Node", **Authentication: None** (Slack signs requests instead — verified in code).

**Node 2 — Code: Verify Slack Signature** (mandatory — this is the webhook security boundary)

```javascript
const crypto = require('crypto');
const signingSecret = $env.SLACK_SIGNING_SECRET;
const timestamp = $input.item.json.headers['x-slack-request-timestamp'];
const sig = $input.item.json.headers['x-slack-signature'];
const rawBody = $input.item.json.rawBody; // requires "Raw Body" enabled on the Webhook node

if (Math.abs(Date.now()/1000 - timestamp) > 300) {
  throw new Error('Stale Slack request — possible replay attack');
}
const baseString = `v0:${timestamp}:${rawBody}`;
const computed = 'v0=' + crypto.createHmac('sha256', signingSecret).update(baseString).digest('hex');
const validSig = crypto.timingSafeEqual(Buffer.from(computed), Buffer.from(sig));
if (!validSig) throw new Error('Invalid Slack signature');

const payload = JSON.parse($input.item.json.body.payload);
return [{ json: { action_id: payload.actions[0].action_id, review_queue_id: payload.actions[0].value, user: payload.user.username, message_ts: payload.message.ts, channel: payload.channel.id } }];
```

Throwing here fails the node → n8n's error output routes to WF-7 automatically, and the invalid request is rejected (no silent acceptance).

**Node 3 — Switch on `action_id`**: `approve_evidence` / `reject_evidence`

**Node 4a (approve) — Postgres**

```sql
UPDATE review_queue SET status='approved', decided_by=$1, decided_at=now() WHERE id=$2 RETURNING evidence_collection_id;
```

Then **Postgres upsert `control_status`** → `status='pass'`.

**Node 4b (reject) — Postgres**

```sql
UPDATE review_queue SET status='rejected', decided_by=$1, decided_at=now() WHERE id=$2 RETURNING evidence_collection_id, control_id;
```

Then **Postgres upsert `control_status`** → `status='fail'` → **Execute Workflow**: `SOC2-Gap-Ticket-Creator`.

**Node 5 — Slack: chat.update** — rewrites the original message replacing the button block with `"Decision: {{approved|rejected}} by @{{user}} at {{timestamp}}"`.

**Node 6 — Respond to Webhook** — `200 OK`, body `{"ok":true}` (Slack requires a fast ack).

---

## 8. WF-6 — `SOC2-Gap-Ticket-Creator`

**Node 1 — Execute Workflow Trigger** — input `control_id`, `evidence_collection_id`

**Node 2 — Postgres: Check Existing Open Ticket** (idempotency guard, backed by the partial unique index in §1)

```sql
SELECT * FROM gap_tickets WHERE control_id = $1 AND status = 'open';
```

**Node 3 — IF: No Open Ticket Exists** → proceed; else → skip straight to Slack "already tracked" notice.

**Node 4 — Postgres: Fetch Control Detail** (title, owner_email, sla_days, framework)

**Node 5 — HTTP Request: Create Jira Issue**

- URL: `https://{{$env.JIRA_DOMAIN}}.atlassian.net/rest/api/3/issue`
- Method: POST · Auth: Header Auth `Basic {{base64(email:api_token)}}` (credential `Jira Cloud API`)
- Body:

```json
{
  "fields": {
    "project": { "key": "COMP" },
    "summary": "Compliance Gap: {{$json.control_id}} — {{$json.title}}",
    "description": {
      "type": "doc", "version": 1,
      "content": [{ "type": "paragraph", "content": [{ "type": "text", "text": "Automated compliance monitoring detected a control failure. Framework: {{$json.framework}}. Remediate within {{$json.sla_days}} days. Evidence collection ID: {{$json.evidence_collection_id}}." }]}]
    },
    "issuetype": { "name": "Task" },
    "priority": { "name": "High" },
    "duedate": "={{$now.plus({days: $json.sla_days}).toFormat('yyyy-MM-dd')}}",
    "labels": ["compliance-gap", "automated", "={{$json.framework.toLowerCase()}}"]
  }
}
```

- Retry on Fail: On, 3 tries, 3000ms backoff.

**Node 6 — Postgres: Insert Gap Ticket**

```sql
INSERT INTO gap_tickets (control_id, evidence_collection_id, ticket_key, ticket_url)
VALUES ($1,$2,$3,$4);
```

On unique-violation (race condition — two concurrent gap detections) → `continueOnFail: true`, treated as success (another run already opened it).

**Node 7 — Slack: Notify Control Owner**
Look up `users.lookupByEmail` with `owner_email` → DM or `#compliance-review` mention:

```
:rotating_light: New compliance gap ticket for *{{control_id}}*: <{{ticket_url}}|{{ticket_key}}> — due in {{sla_days}} days. Owner: <@{{slack_user_id}}>
```

---

## 9. WF-7 — `SOC2-Error-Handler`

**Node 1 — Error Trigger** (`n8n-nodes-base.errorTrigger`) — set as the **Error Workflow** on every workflow above (Workflow Settings → Error Workflow → `SOC2-Error-Handler`), so any unhandled node failure anywhere in the system lands here automatically.

**Node 2 — Code: Extract Error Context**

```javascript
const e = $json;
return [{ json: {
  workflow_name: e.workflow?.name,
  execution_id: e.execution?.id,
  node_name: e.execution?.lastNodeExecuted,
  message: e.execution?.error?.message ?? 'Unknown error',
  payload: e.execution?.error ?? {}
}}];
```

**Node 3 — Postgres: Insert execution_log** (`status='error'`)

**Node 4 — Postgres: Count Recent Failures**

```sql
SELECT count(*) AS c FROM execution_log
WHERE workflow_name = $1 AND status = 'error' AND created_at > now() - INTERVAL '1 hour';
```

**Node 5 — IF: Count >= 3** (repeated failure = systemic issue, not a blip)

- True → **Slack** `#compliance-automation-alerts`, `@here`, severity **critical** — "{{workflow_name}} has failed {{count}} times in the last hour. Latest error: {{message}}. Evidence collection may be stalled — investigate immediately."
- False → **Slack** same channel, no mention, severity **warning**.

Rate limits/API failures (AWS throttling, GitHub 403 rate-limit, Anthropic 529 overloaded) are additionally caught inline in WF-2/WF-3/WF-4 via each HTTP Request node's built-in **Retry on Fail** (exponential backoff, 3 attempts) before ever reaching this workflow — this handler is the last line of defense, not the primary retry mechanism.

---

## 10. WF-8 — `SOC2-Audit-Export-API`

**Node 1 — Webhook** — `POST /webhook/audit-export`, Authentication: **Header Auth** (`X-API-Key`), plus body HMAC check for defense in depth.

**Node 2 — Code: Validate Request**

```javascript
const crypto = require('crypto');
const apiKey = $input.item.json.headers['x-api-key'];
if (apiKey !== $env.AUDIT_EXPORT_API_KEY) throw new Error('Unauthorized');

const sig = $input.item.json.headers['x-signature'];
const expected = crypto.createHmac('sha256', $env.AUDIT_EXPORT_HMAC_SECRET).update($input.item.json.rawBody).digest('hex');
if (!crypto.timingSafeEqual(Buffer.from(sig,'hex'), Buffer.from(expected,'hex'))) throw new Error('Bad signature');

const b = $input.item.json.body;
if (!b.framework || !b.period_start || !b.period_end || !b.requested_by) throw new Error('Missing required fields');
if (!['SOC2','ISO27001'].includes(b.framework)) throw new Error('Invalid framework');
return [{ json: b }];
```

**Node 3 — Postgres: Insert audit_exports row** (`status='processing'`) → returns `id`

**Node 4 — Postgres: Pull Evidence Matrix**

```sql
SELECT c.control_id, c.framework, c.control_family, c.title, cs.status, cs.updated_at,
       ec.evidence_type, ec.source_system, ec.collected_at, aa.verdict, aa.confidence, aa.rationale
FROM controls c
JOIN control_status cs ON cs.control_id = c.control_id
JOIN evidence_collections ec ON ec.id = cs.last_evidence_id
LEFT JOIN ai_assessments aa ON aa.evidence_collection_id = ec.id
WHERE c.framework = $1 AND cs.period_start >= $2 AND cs.period_end <= $3
ORDER BY c.control_family, c.control_id;
```

**Node 5 — Code: Generate CSV**

```javascript
const rows = items.map(i => i.json);
const headers = Object.keys(rows[0]);
const csv = [headers.join(','), ...rows.map(r => headers.map(h => `"${String(r[h] ?? '').replace(/"/g,'""')}"`).join(','))].join('\n');
return [{ json: { csv, filename: `audit-export-${Date.now()}.csv` } }];
```

**Node 6 — AWS S3: Upload** (`n8n-nodes-base.awsS3`, operation: Upload)

- Bucket: `client-compliance-evidence-locker`
- Key: `audit-exports/{{$json.filename}}`
- Server-Side Encryption: `aws:kms`, using the bucket's default CMK
- Body: `={{$json.csv}}`

**Node 7 — AWS S3: Generate Presigned URL** via Code node (aws4 signing, 24h expiry) or S3 node's "Share" operation if available in the installed version.

**Node 8 — Postgres: Update audit_exports** — `status='complete'`, `s3_object_key`.

**Node 9 — Respond to Webhook** — `200`, `{ "download_url": "...", "expires_in": 86400 }`

**Node 10 — Slack: Notify requester** that the package is ready.

---

## 11. Credentials & Environment Variables

| Name                        | Type                 | Used by        | Notes                                                                                                                                                    |
| --------------------------- | -------------------- | -------------- | -------------------------------------------------------------------------------------------------------------------------------------------------------- |
| `AWS Compliance Reader`   | AWS (n8n predefined) | WF-2           | Cross-account role,`SecurityAudit` managed policy + explicit read-only allow for GuardDuty/Config/CloudTrail. **No write permissions anywhere.** |
| `GitHub Compliance Token` | Header Auth          | WF-3           | Fine-grained PAT, read-only scopes, org-restricted                                                                                                       |
| `Anthropic API`           | Header Auth          | WF-4           | `x-api-key`, key restricted to this workspace                                                                                                          |
| `Postgres Compliance DB`  | Postgres             | WF-1,4,5,6,7,8 | Dedicated DB user,`SELECT/INSERT/UPDATE` only, no `DELETE`/`DROP` grants                                                                           |
| `Jira Cloud API`          | Header Auth (Basic)  | WF-6           | Service account, project-scoped                                                                                                                          |
| `Slack Bot Token`         | Slack                | WF-1,4,5,6,7   | Scopes:`chat:write`, `users:read.email`                                                                                                              |

Environment variables (n8n instance, injected via secrets manager, never hardcoded):

```
SLACK_SIGNING_SECRET
AUDIT_EXPORT_API_KEY
AUDIT_EXPORT_HMAC_SECRET
JIRA_DOMAIN
POSTGRES_HOST / POSTGRES_DB / POSTGRES_USER / POSTGRES_PASSWORD
N8N_ENCRYPTION_KEY
AWS_COMPLIANCE_ROLE_ARN
```

## 12. Idempotency Summary

- Evidence: `UNIQUE(control_id, period_start, period_end, evidence_hash)` — reruns/retries never duplicate rows.
- Control status: `PRIMARY KEY(control_id, period_start, period_end)` with `ON CONFLICT DO UPDATE`.
- Gap tickets: partial unique index on `(control_id) WHERE status='open'` — never opens two tickets for the same unresolved gap.
- Slack webhook: timestamp freshness check (5 min) blocks replay.
- Audit export: each request produces a new row; safe to call repeatedly (no dedup needed — it's a pull, not a mutation).

---

# PRODUCTION DEPLOYMENT

**n8n hosting:** Self-hosted, Docker on AWS ECS Fargate (2 tasks behind an ALB for HA), `queue` execution mode with Redis (ElastiCache) once daily control volume exceeds ~200 (keeps webhook responses fast while collectors run in background workers). Below that volume, `main` mode on a single Fargate task with `n8n:1.6x` image is sufficient.

**Database:** Amazon RDS PostgreSQL 15, Multi-AZ, `db.t4g.medium` to start. Automated daily snapshots, 14-day retention, point-in-time recovery enabled. n8n's own workflow-state DB stays on a separate RDS instance (or separate schema with separate credentials) from `compliance_evidence` — operational isolation from the compliance data itself.

**Evidence storage:** S3 bucket `client-compliance-evidence-locker`, versioning **on**, default encryption **SSE-KMS** (customer-managed key), bucket policy blocks all public access, lifecycle rule moves objects >1 year to Glacier (audit retention, not deletion — SOC2 evidence typically needs 12-month minimum retention).

**Secrets:** AWS Secrets Manager holds all credentials referenced in §11; n8n pulls them via the External Secrets integration (or injected as ECS task-definition secrets) — nothing is stored in workflow JSON or plaintext env files. `N8N_ENCRYPTION_KEY` is a 32-byte random value stored in Secrets Manager and never rotated without a documented credential re-encryption pass.

**Webhooks/domain:** `automation.clientdomain.com` → ALB → n8n, TLS via ACM, Cloudflare in front for DDoS protection and WAF rules limiting `/webhook/*` to expected source IP ranges (Slack's published IP ranges for the interactivity webhook; open for the audit-export endpoint but rate-limited to 10 req/min per API key).

**Monitoring:** n8n's built-in execution list plus a Grafana dashboard reading directly from `execution_log` (error rate, runs/day, mean AI-validator latency). CloudWatch alarms on ECS task health and RDS CPU/connections. PagerDuty integration on the WF-7 critical-alert branch (in addition to Slack) for after-hours failures affecting evidence collection.

**Backup/recovery:** RDS automated snapshots (14-day) + weekly manual snapshot exported to a separate AWS account for ransomware isolation. S3 evidence bucket cross-region replicated to a secondary region. n8n workflow definitions exported to Git (`n8n export:workflow --all`) on a nightly cron, committed to a private repo — full IaC-style recovery of the automation layer itself.

**Deployment:** Workflows and their JSON exports live in a Git repo; CI pipeline (GitHub Actions) runs `n8n import:workflow` against a staging n8n instance on PR, then promotes to production on merge to `main`. Database migrations (the DDL in §1 plus future `ALTER`s) run through a simple migration runner (e.g., `node-pg-migrate`), never applied by hand against production.

**Scaling:** Current design comfortably handles 500+ controls/day on a single worker. Beyond that, add Fargate worker tasks (queue mode scales horizontally by task count) and move the AI-validator branch to its own higher-concurrency worker pool since it's the highest-latency step (LLM round-trip).

---

# SELL

**Who buys this:** SaaS/cloud companies actively pursuing or maintaining SOC 2 Type II or ISO 27001 certification — typically 50–500 employees, Series A through pre-IPO, where a CTO or Head of Security owns compliance but has no dedicated GRC platform budget (or has one and still does evidence collection manually because the GRC tool doesn't reach into AWS/GitHub config state). Also sold through compliance consultancies and vCISO firms as a white-labeled deliverable for their retainer clients.

**What it replaces:** The quarterly scramble where an engineer spends 2–3 days screenshotting IAM policies, S3 bucket settings, and GitHub branch protection rules into a spreadsheet or Vanta/Drata manual-upload queue, followed by a compliance lead chasing owners for sign-off over Slack and email threads that leave no audit trail.

**What it connects:** AWS (IAM, S3, CloudTrail, GuardDuty, EC2, Config, KMS), GitHub (branch protection, secret scanning, Dependabot, collaborator access), Anthropic Claude (evidence assessment), Slack (human review + alerts), Jira (gap remediation tracking), PostgreSQL (system of record), S3 (evidence locker).

**What the client receives:** A continuously updated, queryable evidence repository with a full audit trail (who/what/when for every pass/fail decision, human or AI); automatic Jira tickets the moment a control drifts out of compliance, instead of discovering it during the audit window; a one-click evidence package export when the auditor requests it, cutting audit-prep time from roughly two weeks to under a day.

**What I deliver:** All 8 n8n workflows configured and deployed, the Postgres schema and RDS instance, the S3 evidence locker with correct encryption/retention policy, IAM cross-account role setup, GitHub App/PAT provisioning, Slack app + interactivity endpoint, Jira project and ticket template, monitoring dashboard, and a runbook document for their team.

**What's customized per client:** The control library (mapped to their actual SOC2 Trust Services Criteria or ISO 27001 Annex A scope — this is the bulk of onboarding effort), which AWS/GitHub resources map to which controls, SLA days per control family, Slack channel/routing, and — if they're on Azure or GCP instead of/in addition to AWS — an additional collector sub-workflow built on the same pattern as WF-2.

**Pricing (realistic US market range):**

- Setup/implementation: **$12,000–$28,000** one-time, scaled by number of controls in scope (typically 25–60 for a first SOC2 Type II) and number of cloud accounts/repos.
- Ongoing service (hosting, monitoring, control-library maintenance, quarterly framework updates, support): **$1,800–$4,500/month**, scaled by control count and whether it's self-serve-with-support vs. fully managed.
- Multi-cloud or multi-framework (SOC2 + ISO27001 simultaneously) additions: **+$4,000–$9,000** setup, **+$500–$1,200/month**.
