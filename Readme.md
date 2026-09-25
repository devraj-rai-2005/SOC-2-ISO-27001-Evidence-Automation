
# Autonomous SOC 2 & ISO 27001 Compliance Pipeline (n8n + Supabase + Slack)

An automated, continuous compliance pipeline built on **n8n**, backed by **Supabase (PostgreSQL)**, integrated with **Slack (interactive approvals and real-time alerting)**, and connected to **Google Drive** for secure audit evidence exports.

---

## Architecture Overview

```text
Daily Cron (00:00 UTC)
        │
        ▼
[WF1: Daily Evidence Collector] ────► GitHub API / AWS / IdP
        │
        │ (evidence_collections)
        ▼
[WF2: AI Compliance Assessor] ──────► LLM Engine (CC6.8 / Annex A Checks)
        │
        │ (ai_assessments)
        ▼
[WF3: State Reconciler] ────────────► Status Evaluator
        │                                  │
        ├──────── pass / auto-fail ────────┴──────── manual review ─────────┐
        ▼                                                                  ▼
[control_status updated]                                      [WF4: Human Review Dispatcher]
        │                                                                  │
        ▼                                                                  ▼
                                                          [Slack Interactive Cards]
                                                                            │
                                                        ┌───────────────────┘
                                                        │ User Clicks
                                                        │ Approve / Reject
                                                        ▼
                                              [WF5: Slack Approval Handler]
                                                        │
                                                  (HMAC Verified)
                                                        │
                                  ┌─────────────────────┴─────────────────────┐
                                  ▼                                           ▼
                       Approved ─► [control_status = 'pass']       Rejected ─► [WF6: Gap Ticket Creator]
                                                                                     │
                                                                                     ▼
                                                                            Jira / Linear / DB
                                                                                     │
                                                                                     ▼
                                                                            [control_status = 'fail']

[WF7: Global Error Handler] ◄─── Unhandled exceptions across WF1–WF6 & WF8

[WF8: Audit Export API]
        │
        ▼
     Webhook
        │
        ▼
    CSV Matrix
        │
        ▼
   Google Drive
        │
        ▼
   Slack Notification
```

---

## Workflows Suite

| Workflow       | Name                                | Trigger         | Primary Responsibility                                                                                                                      |
| -------------- | ----------------------------------- | --------------- | ------------------------------------------------------------------------------------------------------------------------------------------- |
| **WF 1** | `SOC2-1-Daily-Evidence-Collector` | Cron (Daily)    | Ingests branch protection, IAM, and audit configurations into`evidence_collections`.                                                      |
| **WF 2** | `SOC2-2-AI-Compliance-Assessor`   | Sub-workflow    | Evaluates raw JSON evidence against SOC 2 criteria (e.g., CC6.8) and logs rationale to`ai_assessments`.                                   |
| **WF 3** | `SOC2-3-State-Reconciler`         | Sub-workflow    | Reconciles AI verdicts and decides whether to pass, fail, or escalate to human review.                                                      |
| **WF 4** | `SOC2-4-Human-Review-Dispatcher`  | Sub-workflow    | Creates rows in`review_queue` and posts Block Kit action buttons to Slack (`#compliance-review`).                                       |
| **WF 5** | `SOC2-5-Slack-Approval-Handler`   | Webhook (Slack) | Validates Slack interaction payloads, updates`review_queue`, updates the Slack card in place, and triggers WF6 if rejected.               |
| **WF 6** | `SOC2-6-Gap-Ticket-Creator`       | Sub-workflow    | Creates remediation tickets and updates`control_status` to `'fail'`.                                                                    |
| **WF 7** | `SOC2-7-Error-Handler`            | Error Trigger   | Catch-all error router; writes stack traces to`execution_log` and sends Slack warning/critical alerts based on hourly error thresholds.   |
| **WF 8** | `SOC2-8-Audit-Export-API`         | Webhook (POST)  | Compiles the full control matrix and evidence assessments into a CSV report, uploads it to Google Drive, and alerts the requester in Slack. |

---

## Tech Stack & External Services

* **Orchestration**: n8n (Self-hosted or Cloud)
* **Primary Database**: Supabase (PostgreSQL with JSONB support)
* **Interface & Escalations**: Slack Bot App (Block Kit, Webhooks, Interactive Components)
* **Artifact Storage**: Google Drive API (Audit packages and evidence sheets)
* **Ingestion Sources**: GitHub REST API, AWS CloudTrail/IAM, Identity Providers
* **LLM Engine**: Used for structured compliance assessment and rationale generation
* **Ticketing**: Jira / Linear / Database-backed remediation tracking

---

## Database Schema Summary

The system operates across **seven core tables** in PostgreSQL:

1. `controls`

   * Framework mappings (SOC 2, ISO 27001)
   * Control identifiers
   * Control descriptions
2. `evidence_collections`

   * Raw captured configuration data
   * Evidence source
   * Collection timestamps
   * JSONB evidence payloads
3. `ai_assessments`

   * LLM analysis
   * Compliance verdicts (`pass`, `fail`, `review`)
   * Confidence scores
   * Assessment rationale
4. `control_status`

   * Daily point-in-time compliance state per control
   * Current status (`pass`, `fail`)
   * Status update timestamps
5. `review_queue`

   * Human review records
   * Reviewer information
   * Decision timestamps
   * Review status (`pending`, `approved`, `rejected`)
6. `execution_log`

   * Workflow execution history
   * Error information
   * Stack traces
   * Pipeline reliability metrics
7. `audit_exports`

   * Historical audit package generations
   * Export metadata
   * Google Drive file references
   * Export timestamps

---

## Compliance Flow

The pipeline follows a continuous evidence-to-decision lifecycle:

```text
Evidence Collection
        │
        ▼
AI Assessment
        │
        ▼
State Reconciliation
        │
        ├──────────────► PASS
        │
        ├──────────────► FAIL
        │
        └──────────────► HUMAN REVIEW
                              │
                       ┌──────┴──────┐
                       ▼             ▼
                    APPROVE        REJECT
                       │             │
                       ▼             ▼
                     PASS       REMEDIATION
                                     │
                                     ▼
                                    FAIL
```

---

## Key Design Principles

### 1. Evidence-Driven Compliance

Compliance decisions are based on captured evidence rather than manually entered status values.

### 2. AI-Assisted Assessment

The LLM evaluates structured evidence against defined control requirements and produces a verdict with supporting rationale.

### 3. Human-in-the-Loop

Cases requiring additional judgment are routed to authorized reviewers through Slack.

### 4. Auditable Decisions

Evidence, AI assessments, control states, human decisions, and workflow executions are persisted in PostgreSQL.

### 5. Secure Slack Interactions

Slack interactive requests are validated before processing approval or rejection actions.

### 6. Automated Remediation Tracking

Rejected controls can automatically generate remediation tickets through Jira, Linear, or another configured ticketing system.

### 7. Continuous Error Monitoring

The global error handler captures workflow failures and provides operational alerts through Slack.

### 8. Audit Export

The system can generate a consolidated CSV control matrix and store the resulting audit artifact in Google Drive.

---

## Project Structure

```text
.
├── README.md
├── workflows/
│   ├── SOC2-1-Daily-Evidence-Collector.json
│   ├── SOC2-2-AI-Compliance-Assessor.json
│   ├── SOC2-3-State-Reconciler.json
│   ├── SOC2-4-Human-Review-Dispatcher.json
│   ├── SOC2-5-Slack-Approval-Handler.json
│   ├── SOC2-6-Gap-Ticket-Creator.json
│   ├── SOC2-7-Error-Handler.json
│   └── SOC2-8-Audit-Export-API.json
│
├── database/
│   └── schema.sql
│
├── docs/
│   └── architecture.md
│
├── .env.example
├── .gitignore
└── requirements.txt
```

---

## Security Considerations

The pipeline should be deployed with appropriate security controls, including:

* Secrets stored through environment variables or n8n credentials.
* No API keys committed to source control.
* Restricted Supabase database access.
* Slack request signature verification.
* Least-privilege API credentials.
* Restricted Google Drive permissions.
* Audit logs for sensitive workflow actions.
* Appropriate retention policies for compliance evidence.
* Access controls for human approval workflows.

---

## Important Note

This project provides an **automation and evidence-management pipeline** for SOC 2 and ISO 27001 compliance workflows.

It does **not** itself certify an organization as SOC 2 or ISO 27001 compliant. Final compliance determinations depend on the applicable framework requirements, organizational controls, evidence quality, reviewer judgment, and — where applicable — an independent auditor or certification body.

---

## Outcome

The goal of this system is to transform compliance operations from a manually coordinated process into a repeatable pipeline:

```text
Collect
   ↓
Assess
   ↓
Reconcile
   ↓
Review
   ↓
Approve / Reject
   ↓
Remediate
   ↓
Track
   ↓
Export
```

This creates a centralized workflow for continuously collecting evidence, assessing controls, routing exceptions for human review, tracking remediation, monitoring workflow failures, and generating audit-ready exports.
