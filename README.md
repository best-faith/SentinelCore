# SentinelCore

A Clarity smart contract deployed on the Stacks blockchain that serves as an effectiveness scoring engine for protocol emergency response teams. SentinelCore measures and persists three core dimensions of team performance: reaction time to incident acknowledgment, resolution quality as rated by reviewers, and cumulative incident history. The result is a transparent, on-chain effectiveness score that enables objective comparison across response teams.

---

## Table of Contents

- [Overview](#overview)
- [Features](#features)
- [Scoring Model](#scoring-model)
- [Contract Architecture](#contract-architecture)
  - [Constants](#constants)
  - [Data Structures](#data-structures)
- [Contract Functions](#contract-functions)
  - [Admin Management](#admin-management)
  - [Team Management](#team-management)
  - [Member Management](#member-management)
  - [Incident Lifecycle](#incident-lifecycle)
  - [Read-Only Queries](#read-only-queries)
- [Error Codes](#error-codes)
- [Installation](#installation)
- [Testing](#testing)
- [Deployment](#deployment)
- [Access Control](#access-control)
- [License](#license)

---

## Overview

Protocol emergency response teams operate under pressure where every block matters. SentinelCore provides an immutable, auditable record of how a team performs across every incident it handles. Each closed incident produces a single effectiveness score (0-100) derived from how quickly the team acknowledged the incident relative to its severity, and how well the reviewer rated the resolution quality. These scores accumulate into a rolling team average that serves as a persistent on-chain reputation.

---

## Features

- **Severity-aware reaction scoring** — Reaction time windows scale with incident severity. A critical incident has a 3-hour window; a low-severity incident has a 2-day window. Scoring decays linearly beyond the window.
- **Quality scoring** — Admins assign a quality score (0-100) when closing a resolved incident, capturing resolution depth beyond pure speed.
- **Weighted effectiveness formula** — Reaction time and quality each contribute 40% to the final effectiveness score, leaving a 20% buffer reserved for future history-based metrics.
- **Rolling team average** — Every closed and scored incident updates the team's cumulative average effectiveness, providing a live reputation score.
- **Full incident lifecycle** — Incidents transition through four states: Open, In Progress, Resolved, and Closed. Each transition is permissioned and timestamped at the Stacks block height.
- **Team and member registry** — Teams are identified by principal, carry a named lead, and maintain a roster of active members.
- **Live effectiveness estimates** — A read-only function provides real-time best-case and worst-case effectiveness projections for any open incident.
- **Team comparison** — A dedicated read-only function compares two teams and returns the higher-scoring team.
- **Resolution rate tracking** — Per-team resolution rate is queryable as an integer percentage.
- **Force-close support** — Admins can close any non-closed incident without scoring, covering false alarms or withdrawn incidents.

---

## Scoring Model

### Reaction Score (0-100)

The reaction score measures how quickly a team acknowledged an incident relative to the expected window for that severity level.

| Severity | Label    | Window (blocks) | Approximate Wall Time |
|----------|----------|----------------|-----------------------|
| 1        | Low      | 288            | ~2 days               |
| 2        | Medium   | 144            | ~1 day                |
| 3        | High     | 72             | ~12 hours             |
| 4        | Critical | 18             | ~3 hours              |

- If `reaction_blocks <= window`: reaction score = 100
- If `reaction_blocks >= 2 * window`: reaction score = 0
- Otherwise: `reaction_score = 100 * (2*window - reaction_blocks) / window` (linear decay)

### Effectiveness Score (0-100)

```
effectiveness = (reaction_score * 400 + quality_score * 400) / 800
```

The weights are scaled by 10 for integer precision. The active denominator is 800 (400 + 400), preserving a 20% allocation for future history-based metrics.

### Team Average Score

After each incident is closed and scored, the team's cumulative `total-score` and `score-count` are updated, and `avg-score` is recomputed:

```
avg_score = total_score / score_count
```

---

## Contract Architecture

### Constants

| Constant | Value | Description |
|---|---|---|
| `SEVERITY-LOW` | 1 | Low severity level |
| `SEVERITY-MEDIUM` | 2 | Medium severity level |
| `SEVERITY-HIGH` | 3 | High severity level |
| `SEVERITY-CRITICAL` | 4 | Critical severity level |
| `STATUS-OPEN` | 1 | Incident is newly created |
| `STATUS-IN-PROGRESS` | 2 | Incident has been acknowledged |
| `STATUS-RESOLVED` | 3 | Team has resolved the incident, pending review |
| `STATUS-CLOSED` | 4 | Incident is reviewed and scored |
| `WEIGHT-REACTION` | 400 | Reaction time weight (scaled x10) |
| `WEIGHT-QUALITY` | 400 | Quality weight (scaled x10) |
| `WEIGHT-TOTAL` | 1000 | Total weight budget (scaled x10) |
| `MAX-QUALITY-SCORE` | 100 | Maximum allowable quality score |

### Data Structures

**teams** map — Keyed by `team-id` (principal)

| Field | Type | Description |
|---|---|---|
| `name` | string-ascii 64 | Human-readable team name |
| `lead` | principal | Current team lead address |
| `active` | bool | Whether the team is currently active |
| `registered-at` | uint | Block height at registration |
| `total-incidents` | uint | All incidents ever assigned |
| `resolved-count` | uint | Incidents closed with a quality score |
| `total-score` | uint | Cumulative sum of effectiveness scores |
| `score-count` | uint | Number of scored incidents |
| `avg-score` | uint | Rolling average effectiveness (0-100) |

**team-members** map — Keyed by `{ team-id, member }` (both principals)

| Field | Type | Description |
|---|---|---|
| `joined-at` | uint | Block height when the member was added |
| `incidents-worked` | uint | Number of incidents acknowledged by this member |
| `active` | bool | Whether the member is currently active |

**incidents** map — Keyed by `incident-id` (uint)

| Field | Type | Description |
|---|---|---|
| `team-id` | principal | Assigned team |
| `title` | string-ascii 128 | Incident title |
| `description` | string-ascii 256 | Incident description |
| `severity` | uint | Severity level (1-4) |
| `status` | uint | Current lifecycle status (1-4) |
| `opened-at` | uint | Block height when opened |
| `responded-at` | uint | Block height of first acknowledgment |
| `resolved-at` | uint | Block height when resolved |
| `closed-at` | uint | Block height when closed |
| `reaction-blocks` | uint | Blocks elapsed from open to acknowledgment |
| `quality-score` | uint | Reviewer-assigned quality score (0-100) |
| `effectiveness` | uint | Computed final effectiveness score (0-100) |
| `reviewed-by` | principal | Admin who closed the incident |
| `notes` | string-ascii 256 | Resolution or review notes |

**admins** map — Keyed by `{ admin }` (principal)

| Field | Type | Description |
|---|---|---|
| `active` | bool | Whether the address holds admin privileges |

---

## Contract Functions

### Admin Management

#### `initialize`

```
(initialize) -> (ok true)
```

Bootstraps the contract by registering the deploying principal (`CONTRACT-OWNER`) as the first active admin. Must be called once immediately after deployment by the contract owner.

---

#### `add-admin`

```
(add-admin (new-admin principal)) -> (ok true)
```

Grants admin privileges to the specified principal. Only the contract owner can call this function.

| Parameter | Type | Description |
|---|---|---|
| `new-admin` | principal | Address to be granted admin status |

---

#### `remove-admin`

```
(remove-admin (target-admin principal)) -> (ok true)
```

Revokes admin privileges from the specified principal. Only the contract owner can call this function. The contract owner cannot remove themselves.

| Parameter | Type | Description |
|---|---|---|
| `target-admin` | principal | Address to have admin status revoked |

---

### Team Management

#### `register-team`

```
(register-team (team-id principal) (name (string-ascii 64)) (lead principal)) -> (ok true)
```

Registers a new response team. The team lead is automatically enrolled as an active member. Requires admin privileges.

| Parameter | Type | Description |
|---|---|---|
| `team-id` | principal | Unique identifier for the team (a principal address) |
| `name` | string-ascii 64 | Human-readable team name (must be non-empty) |
| `lead` | principal | Address of the team lead |

---

#### `deactivate-team`

```
(deactivate-team (team-id principal)) -> (ok true)
```

Marks a team as inactive, preventing new incidents from being assigned to it. Requires admin privileges.

| Parameter | Type | Description |
|---|---|---|
| `team-id` | principal | The team to deactivate |

---

#### `reactivate-team`

```
(reactivate-team (team-id principal)) -> (ok true)
```

Restores an inactive team to active status. Requires admin privileges.

| Parameter | Type | Description |
|---|---|---|
| `team-id` | principal | The team to reactivate |

---

#### `change-team-lead`

```
(change-team-lead (team-id principal) (new-lead principal)) -> (ok true)
```

Transfers the team lead role to a new principal. If the new lead is not already a member, they are automatically added as an active member. Callable by an admin or the current team lead.

| Parameter | Type | Description |
|---|---|---|
| `team-id` | principal | The team to update |
| `new-lead` | principal | Address of the incoming team lead |

---

### Member Management

#### `add-member`

```
(add-member (team-id principal) (member principal)) -> (ok true)
```

Adds a new active member to a team. The member must not already exist in the team roster. Callable by an admin or the team lead.

| Parameter | Type | Description |
|---|---|---|
| `team-id` | principal | The target team |
| `member` | principal | Address of the new member |

---

#### `remove-member`

```
(remove-member (team-id principal) (member principal)) -> (ok true)
```

Deactivates an existing team member. The member record is retained for historical purposes but marked inactive. Callable by an admin or the team lead.

| Parameter | Type | Description |
|---|---|---|
| `team-id` | principal | The target team |
| `member` | principal | Address of the member to deactivate |

---

### Incident Lifecycle

#### `open-incident`

```
(open-incident
  (team-id principal)
  (title (string-ascii 128))
  (description (string-ascii 256))
  (severity uint)
) -> (ok uint)
```

Creates a new incident in STATUS-OPEN state and assigns it to the specified team. Returns the globally unique `incident-id`. The assigned team must be active. Requires admin privileges.

| Parameter | Type | Description |
|---|---|---|
| `team-id` | principal | Team responsible for the incident |
| `title` | string-ascii 128 | Brief incident title (must be non-empty) |
| `description` | string-ascii 256 | Detailed incident description |
| `severity` | uint | Severity level: 1 (low), 2 (medium), 3 (high), 4 (critical) |

---

#### `acknowledge-incident`

```
(acknowledge-incident (incident-id uint)) -> (ok uint)
```

Records the first response to an open incident. Transitions the incident from STATUS-OPEN to STATUS-IN-PROGRESS. Captures `reaction-blocks` as the difference between the current block height and `opened-at`. Returns the `reaction-blocks` value. Increments the caller's `incidents-worked` counter. Callable only by the assigned team's lead or an active member.

| Parameter | Type | Description |
|---|---|---|
| `incident-id` | uint | The incident to acknowledge |

---

#### `resolve-incident`

```
(resolve-incident (incident-id uint) (notes (string-ascii 256))) -> (ok true)
```

Marks an in-progress incident as resolved. Transitions the incident from STATUS-IN-PROGRESS to STATUS-RESOLVED. Records `resolved-at` block height and attaches resolution notes. The incident awaits admin review before being closed and scored. Callable only by the assigned team's lead or an active member.

| Parameter | Type | Description |
|---|---|---|
| `incident-id` | uint | The incident to resolve |
| `notes` | string-ascii 256 | Resolution summary notes |

---

#### `close-incident`

```
(close-incident
  (incident-id uint)
  (quality-score uint)
  (review-notes (string-ascii 256))
) -> (ok uint)
```

Closes a resolved incident and computes the final effectiveness score. Requires admin privileges. The incident must be in STATUS-RESOLVED. Returns the computed effectiveness score (0-100). Also updates the team's rolling average score and increments `resolved-count`.

| Parameter | Type | Description |
|---|---|---|
| `incident-id` | uint | The incident to close |
| `quality-score` | uint | Reviewer-assigned quality score (0-100) |
| `review-notes` | string-ascii 256 | Reviewer notes |

---

#### `force-close-incident`

```
(force-close-incident (incident-id uint) (notes (string-ascii 256))) -> (ok true)
```

Closes any non-closed incident without computing or recording an effectiveness score. Intended for false alarms, cancelled incidents, or administrative corrections. Requires admin privileges. Does not affect team scoring metrics.

| Parameter | Type | Description |
|---|---|---|
| `incident-id` | uint | The incident to force close |
| `notes` | string-ascii 256 | Reason for force closure |

---

### Read-Only Queries

#### `get-team`

```
(get-team (team-id principal)) -> (optional { ... })
```

Returns the full team record for the specified team, or `none` if no team is registered under that principal.

---

#### `get-team-member`

```
(get-team-member (team-id principal) (member principal)) -> (optional { ... })
```

Returns the member record for a specific address within a specific team, or `none` if not found.

---

#### `get-incident`

```
(get-incident (incident-id uint)) -> (optional { ... })
```

Returns the full incident record for the specified incident ID, or `none` if it does not exist.

---

#### `get-team-incident-by-seq`

```
(get-team-incident-by-seq (team-id principal) (seq uint)) -> (optional { incident-id: uint })
```

Returns the global incident ID corresponding to a team-scoped sequential index. Useful for iterating a team's incident history in order.

---

#### `get-next-incident-id`

```
(get-next-incident-id) -> uint
```

Returns the next incident ID that will be assigned. Equals the total number of incidents ever created plus one.

---

#### `get-total-teams`

```
(get-total-teams) -> uint
```

Returns the total number of teams ever registered.

---

#### `get-team-incident-count`

```
(get-team-incident-count (team-id principal)) -> { count: uint }
```

Returns the number of incidents ever assigned to the specified team.

---

#### `check-admin`

```
(check-admin (addr principal)) -> bool
```

Returns `true` if the specified address holds active admin privileges, `false` otherwise.

---

#### `get-team-avg-score`

```
(get-team-avg-score (team-id principal)) -> (response uint uint)
```

Returns the team's current rolling average effectiveness score as an integer from 0 to 100, or `ERR-TEAM-NOT-FOUND` if the team does not exist.

---

#### `estimate-effectiveness`

```
(estimate-effectiveness (incident-id uint)) -> (response { ... } uint)
```

Provides a live effectiveness estimate for any incident that has not yet been closed. If the incident has already been acknowledged, uses the recorded `reaction-blocks`. Otherwise, computes elapsed blocks from the current block height. Returns a map containing:

| Key | Type | Description |
|---|---|---|
| `reaction-score` | uint | Current reaction score (0-100) |
| `best-case-effectiveness` | uint | Effectiveness assuming quality-score = 100 |
| `worst-case-effectiveness` | uint | Effectiveness assuming quality-score = 0 |
| `blocks-elapsed` | uint | Blocks counted toward reaction time |

---

#### `get-team-resolution-rate`

```
(get-team-resolution-rate (team-id principal)) -> (response uint uint)
```

Returns the team's resolution rate as an integer percentage (0-100), computed as `resolved-count * 100 / total-incidents`. Returns `0` if no incidents have been assigned.

---

#### `compare-teams`

```
(compare-teams (team-a principal) (team-b principal)) -> (response { leader: principal, score: uint } uint)
```

Compares the rolling average effectiveness scores of two teams. Returns a map identifying the team with the higher score. In the event of a tie, `team-a` is returned as the leader.

| Parameter | Type | Description |
|---|---|---|
| `team-a` | principal | First team to compare |
| `team-b` | principal | Second team to compare |

---

## Error Codes

| Code | Constant | Description |
|---|---|---|
| u100 | `ERR-NOT-AUTHORIZED` | Caller lacks required permissions |
| u101 | `ERR-TEAM-NOT-FOUND` | No team registered at the given principal |
| u102 | `ERR-TEAM-ALREADY-EXISTS` | A team is already registered at that principal |
| u103 | `ERR-INCIDENT-NOT-FOUND` | No incident with the given ID exists |
| u104 | `ERR-INCIDENT-ALREADY-EXISTS` | Incident ID collision (should not occur under normal operation) |
| u105 | `ERR-INVALID-STATUS` | Status value is not within the valid range |
| u106 | `ERR-INVALID-SCORE` | Quality score exceeds the maximum of 100 |
| u107 | `ERR-INCIDENT-CLOSED` | Operation is not permitted on a closed incident |
| u108 | `ERR-INCIDENT-NOT-OPEN` | Incident is not in the expected state for the operation |
| u109 | `ERR-INVALID-SEVERITY` | Severity value is not 1, 2, 3, or 4 |
| u110 | `ERR-MEMBER-NOT-FOUND` | No member record found for the given address |
| u111 | `ERR-MEMBER-ALREADY-EXISTS` | Member is already registered on the team |
| u112 | `ERR-TEAM-INACTIVE` | Operation requires the team to be active |
| u113 | `ERR-INVALID-PARAM` | A required parameter is empty or malformed |

---

## Installation

### Prerequisites

- [Node.js](https://nodejs.org/) v18 or later
- [Clarinet](https://github.com/hirosystems/clarinet) v2 or later

### Install Clarinet

```bash
# macOS via Homebrew
brew install clarinet

# Or via cargo
cargo install clarinet
```

Verify the installation:

```bash
clarinet --version
```

### Clone and Initialize

```bash
git clone <your-repo-url>
cd sentinel-core

clarinet check
```

`clarinet check` parses all Clarity files and validates syntax. All checks should pass with no errors before proceeding.

---

## Testing

Clarinet ships with a built-in test runner that executes TypeScript or JavaScript test files against a simulated Stacks chain.

### Run All Tests

```bash
clarinet test
```

### Run a Specific Test File

```bash
clarinet test tests/sentinel-core_test.ts
```

### Open the Clarinet Console

The console gives you an interactive REPL with the contract deployed:

```bash
clarinet console
```

Example console session:

```clarity
;; Initialize the contract
(contract-call? .sentinel-core initialize)

;; Register a team
(contract-call? .sentinel-core register-team
  'ST1PQHQKV0RJXZFY1DGX8MNSNYVE3VGZJSRTPGZGM
  "Alpha Team"
  'ST2CY5V39NHDPWSXMW9QDT3HC3GD6Q6XX4CFRK9AG
)

;; Open an incident at severity 4 (critical)
(contract-call? .sentinel-core open-incident
  'ST1PQHQKV0RJXZFY1DGX8MNSNYVE3VGZJSRTPGZGM
  "Bridge exploit detected"
  "Unauthorized withdrawals observed on the main bridge contract."
  u4
)
```

---

## Deployment

### Local Devnet

Start a local Stacks devnet with the contract pre-deployed:

```bash
clarinet integrate
```

This launches a local Bitcoin node, a Stacks node, and the Stacks API in Docker. The contract is deployed automatically based on your `Clarinet.toml` configuration.

### Testnet Deployment

1. Ensure your `Clarinet.toml` lists `sentinel-core` under `[contracts]`.

2. Fund your deployer wallet with testnet STX from the [Stacks testnet faucet](https://explorer.hiro.so/sandbox/faucet?chain=testnet).

3. Deploy using the Stacks CLI:

```bash
stx deploy_contract \
  ./contracts/sentinel-core.clar \
  sentinel-core \
  --testnet \
  --fee 2000 \
  --nonce <your-nonce> \
  --privateKey <your-private-key>
```

4. Verify the deployment on the [Stacks Testnet Explorer](https://explorer.hiro.so/?chain=testnet) by searching for your deployer address.

### Mainnet Deployment

1. Audit the contract thoroughly. Confirm all error paths, access control rules, and scoring logic match your operational requirements.

2. Deploy using the same CLI command with `--mainnet` instead of `--testnet`:

```bash
stx deploy_contract \
  ./contracts/sentinel-core.clar \
  sentinel-core \
  --mainnet \
  --fee 5000 \
  --nonce <your-nonce> \
  --privateKey <your-private-key>
```

3. Immediately after deployment, call `initialize` from the deployer address to register the contract owner as the first admin:

```bash
stx call_contract_func \
  <deployer-address> sentinel-core initialize \
  --mainnet \
  --privateKey <your-private-key>
```

4. Add additional admins as needed using `add-admin` before registering teams.

---

## Access Control

| Action | Contract Owner | Admin | Team Lead | Active Member |
|---|:---:|:---:|:---:|:---:|
| `initialize` | Yes | | | |
| `add-admin` | Yes | | | |
| `remove-admin` | Yes | | | |
| `register-team` | | Yes | | |
| `deactivate-team` | | Yes | | |
| `reactivate-team` | | Yes | | |
| `change-team-lead` | | Yes | Yes | |
| `add-member` | | Yes | Yes | |
| `remove-member` | | Yes | Yes | |
| `open-incident` | | Yes | | |
| `acknowledge-incident` | | | Yes | Yes |
| `resolve-incident` | | | Yes | Yes |
| `close-incident` | | Yes | | |
| `force-close-incident` | | Yes | | |
| All read-only functions | Yes | Yes | Yes | Yes |

The contract owner is fixed at deploy time as the value of `tx-sender` at contract initialization and cannot be changed. Admin privileges are managed separately and can be granted to any number of additional principals.

---

## License

This project is released under the MIT License. See the `LICENSE` file for full terms.