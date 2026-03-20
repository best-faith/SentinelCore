;; SentinelCore
;; Effectiveness scoring engine for protocol emergency response teams.
;; Measures reaction time, resolution quality, and incident history.

;; ============================================================
;; Constants
;; ============================================================

(define-constant CONTRACT-OWNER tx-sender)

;; Error codes
(define-constant ERR-NOT-AUTHORIZED          (err u100))
(define-constant ERR-TEAM-NOT-FOUND          (err u101))
(define-constant ERR-TEAM-ALREADY-EXISTS     (err u102))
(define-constant ERR-INCIDENT-NOT-FOUND      (err u103))
(define-constant ERR-INCIDENT-ALREADY-EXISTS (err u104))
(define-constant ERR-INVALID-STATUS          (err u105))
(define-constant ERR-INVALID-SCORE           (err u106))
(define-constant ERR-INCIDENT-CLOSED         (err u107))
(define-constant ERR-INCIDENT-NOT-OPEN       (err u108))
(define-constant ERR-INVALID-SEVERITY        (err u109))
(define-constant ERR-MEMBER-NOT-FOUND        (err u110))
(define-constant ERR-MEMBER-ALREADY-EXISTS   (err u111))
(define-constant ERR-TEAM-INACTIVE           (err u112))
(define-constant ERR-INVALID-PARAM           (err u113))

;; Incident severity levels (1=low, 2=medium, 3=high, 4=critical)
(define-constant SEVERITY-LOW      u1)
(define-constant SEVERITY-MEDIUM   u2)
(define-constant SEVERITY-HIGH     u3)
(define-constant SEVERITY-CRITICAL u4)

;; Incident status codes
(define-constant STATUS-OPEN        u1)
(define-constant STATUS-IN-PROGRESS u2)
(define-constant STATUS-RESOLVED    u3)
(define-constant STATUS-CLOSED      u4)

;; Score weights scaled x10 for integer precision (total = 1000)
;; reaction-time : 40%  quality : 40%  (history reserved at 20%)
(define-constant WEIGHT-REACTION u400)
(define-constant WEIGHT-QUALITY  u400)
(define-constant WEIGHT-TOTAL    u1000)

;; Reaction-time windows per severity (in Stacks blocks, ~10 min each)
(define-constant REACTION-WINDOW-LOW      u288)  ;; ~2 days
(define-constant REACTION-WINDOW-MEDIUM   u144)  ;; ~1 day
(define-constant REACTION-WINDOW-HIGH     u72)   ;; ~12 hours
(define-constant REACTION-WINDOW-CRITICAL u18)   ;; ~3 hours

;; Quality score ceiling
(define-constant MAX-QUALITY-SCORE u100)

;; ============================================================
;; Data variables
;; ============================================================

(define-data-var next-incident-id uint u1)
(define-data-var total-teams      uint u0)

;; ============================================================
;; Data maps
;; ============================================================

;; Response teams
(define-map teams
  { team-id: principal }
  {
    name:            (string-ascii 64),
    lead:            principal,
    active:          bool,
    registered-at:   uint,
    total-incidents: uint,
    resolved-count:  uint,
    total-score:     uint,   ;; cumulative sum of effectiveness scores
    score-count:     uint,   ;; number of closed+scored incidents
    avg-score:       uint    ;; rolling average effectiveness (0-100)
  }
)

;; Team members
(define-map team-members
  { team-id: principal, member: principal }
  {
    joined-at:        uint,
    incidents-worked: uint,
    active:           bool
  }
)

;; Authorized admins
(define-map admins
  { admin: principal }
  { active: bool }
)

;; Incidents
(define-map incidents
  { incident-id: uint }
  {
    team-id:         principal,
    title:           (string-ascii 128),
    description:     (string-ascii 256),
    severity:        uint,
    status:          uint,
    opened-at:       uint,   ;; stacks-block-height when opened
    responded-at:    uint,   ;; stacks-block-height of first ack
    resolved-at:     uint,   ;; stacks-block-height when resolved
    closed-at:       uint,   ;; stacks-block-height when closed
    reaction-blocks: uint,   ;; blocks from open to ack
    quality-score:   uint,   ;; 0-100, set by reviewer
    effectiveness:   uint,   ;; 0-100, computed final score
    reviewed-by:     principal,
    notes:           (string-ascii 256)
  }
)

;; Per-team sequential incident index
(define-map team-incident-index
  { team-id: principal, seq: uint }
  { incident-id: uint }
)

;; Per-team incident sequence counter
(define-map team-incident-count
  { team-id: principal }
  { count: uint }
)

;; ============================================================
;; Private helpers
;; ============================================================

(define-private (is-admin (caller principal))
  (default-to false (get active (map-get? admins { admin: caller })))
)

(define-private (is-team-lead (team-id principal) (caller principal))
  (match (map-get? teams { team-id: team-id })
    team (is-eq (get lead team) caller)
    false
  )
)

(define-private (is-team-member (team-id principal) (caller principal))
  (match (map-get? team-members { team-id: team-id, member: caller })
    m (get active m)
    false
  )
)

(define-private (is-valid-severity (s uint))
  (and (>= s u1) (<= s u4))
)

;; Return the reaction window (blocks) for a given severity level
(define-private (reaction-window-for-severity (severity uint))
  (if (is-eq severity SEVERITY-CRITICAL)
    REACTION-WINDOW-CRITICAL
    (if (is-eq severity SEVERITY-HIGH)
      REACTION-WINDOW-HIGH
      (if (is-eq severity SEVERITY-MEDIUM)
        REACTION-WINDOW-MEDIUM
        REACTION-WINDOW-LOW
      )
    )
  )
)

;; Compute reaction score (0-100).
;; Full score (100) if reaction-blocks <= window.
;; Linearly decays to 0 at 2x the window.
;; Zero if reaction-blocks >= 2x window.
(define-private (compute-reaction-score (reaction-blocks uint) (severity uint))
  (let
    (
      (window        (reaction-window-for-severity severity))
      (double-window (* window u2))
    )
    (if (<= reaction-blocks window)
      u100
      (if (>= reaction-blocks double-window)
        u0
        ;; Linear decay: score = 100 * (double-window - blocks) / window
        (/ (* u100 (- double-window reaction-blocks)) window)
      )
    )
  )
)

;; Compute final effectiveness from reaction score and quality score.
;; effectiveness = (reaction * WEIGHT-REACTION + quality * WEIGHT-QUALITY)
;;                 / (WEIGHT-REACTION + WEIGHT-QUALITY)
(define-private (compute-effectiveness (reaction-score uint) (quality-score uint))
  (let
    (
      (weighted-sum  (+ (* reaction-score WEIGHT-REACTION) (* quality-score WEIGHT-QUALITY)))
      (active-weight (+ WEIGHT-REACTION WEIGHT-QUALITY))
    )
    (/ weighted-sum active-weight)
  )
)

;; Update team rolling average score after a new scored incident
(define-private (update-team-avg-score (team-id principal) (new-effectiveness uint))
  (match (map-get? teams { team-id: team-id })
    team
      (let
        (
          (new-total (+ (get total-score team) new-effectiveness))
          (new-count (+ (get score-count team) u1))
          (new-avg   (/ new-total new-count))
        )
        (map-set teams { team-id: team-id }
          (merge team {
            total-score: new-total,
            score-count: new-count,
            avg-score:   new-avg
          })
        )
        true
      )
    false
  )
)

;; Increment and return the next sequence number for a team's incidents
(define-private (increment-team-incident-count (team-id principal))
  (let
    (
      (current   (default-to { count: u0 } (map-get? team-incident-count { team-id: team-id })))
      (new-count (+ (get count current) u1))
    )
    (map-set team-incident-count { team-id: team-id } { count: new-count })
    new-count
  )
)

;; ============================================================
;; Admin management
;; ============================================================

;; Bootstrap: contract owner registers as first admin
(define-public (initialize)
  (begin
    (asserts! (is-eq tx-sender CONTRACT-OWNER) ERR-NOT-AUTHORIZED)
    (map-set admins { admin: CONTRACT-OWNER } { active: true })
    (ok true)
  )
)

;; Add a new admin (owner only)
(define-public (add-admin (new-admin principal))
  (begin
    (asserts! (is-eq tx-sender CONTRACT-OWNER) ERR-NOT-AUTHORIZED)
    (map-set admins { admin: new-admin } { active: true })
    (ok true)
  )
)

;; Remove an admin (owner only, cannot remove self)
(define-public (remove-admin (target-admin principal))
  (begin
    (asserts! (is-eq tx-sender CONTRACT-OWNER) ERR-NOT-AUTHORIZED)
    (asserts! (not (is-eq target-admin CONTRACT-OWNER)) ERR-NOT-AUTHORIZED)
    (map-set admins { admin: target-admin } { active: false })
    (ok true)
  )
)

;; ============================================================
;; Team management
;; ============================================================

;; Register a new response team (admin only)
(define-public (register-team
  (team-id principal)
  (name    (string-ascii 64))
  (lead    principal)
)
  (begin
    (asserts! (is-admin tx-sender) ERR-NOT-AUTHORIZED)
    (asserts! (is-none (map-get? teams { team-id: team-id })) ERR-TEAM-ALREADY-EXISTS)
    (asserts! (> (len name) u0) ERR-INVALID-PARAM)
    (map-set teams { team-id: team-id }
      {
        name:            name,
        lead:            lead,
        active:          true,
        registered-at:   stacks-block-height,
        total-incidents: u0,
        resolved-count:  u0,
        total-score:     u0,
        score-count:     u0,
        avg-score:       u0
      }
    )
    ;; Automatically enroll the lead as an active member
    (map-set team-members { team-id: team-id, member: lead }
      {
        joined-at:        stacks-block-height,
        incidents-worked: u0,
        active:           true
      }
    )
    (var-set total-teams (+ (var-get total-teams) u1))
    (ok true)
  )
)

;; Deactivate a team (admin only)
(define-public (deactivate-team (team-id principal))
  (let
    ((team (unwrap! (map-get? teams { team-id: team-id }) ERR-TEAM-NOT-FOUND)))
    (asserts! (is-admin tx-sender) ERR-NOT-AUTHORIZED)
    (map-set teams { team-id: team-id } (merge team { active: false }))
    (ok true)
  )
)

;; Reactivate a team (admin only)
(define-public (reactivate-team (team-id principal))
  (let
    ((team (unwrap! (map-get? teams { team-id: team-id }) ERR-TEAM-NOT-FOUND)))
    (asserts! (is-admin tx-sender) ERR-NOT-AUTHORIZED)
    (map-set teams { team-id: team-id } (merge team { active: true }))
    (ok true)
  )
)

;; Transfer team lead role (admin or current lead)
(define-public (change-team-lead (team-id principal) (new-lead principal))
  (let
    ((team (unwrap! (map-get? teams { team-id: team-id }) ERR-TEAM-NOT-FOUND)))
    (asserts!
      (or (is-admin tx-sender) (is-team-lead team-id tx-sender))
      ERR-NOT-AUTHORIZED
    )
    (map-set teams { team-id: team-id } (merge team { lead: new-lead }))
    ;; Ensure new lead is an active member
    (map-set team-members { team-id: team-id, member: new-lead }
      (merge
        (default-to
          { joined-at: stacks-block-height, incidents-worked: u0, active: true }
          (map-get? team-members { team-id: team-id, member: new-lead })
        )
        { active: true }
      )
    )
    (ok true)
  )
)

;; ============================================================
;; Member management
;; ============================================================

;; Add a member to a team (admin or team lead)
(define-public (add-member (team-id principal) (member principal))
  (begin
    (asserts! (is-some (map-get? teams { team-id: team-id })) ERR-TEAM-NOT-FOUND)
    (asserts!
      (or (is-admin tx-sender) (is-team-lead team-id tx-sender))
      ERR-NOT-AUTHORIZED
    )
    (asserts!
      (is-none (map-get? team-members { team-id: team-id, member: member }))
      ERR-MEMBER-ALREADY-EXISTS
    )
    (map-set team-members { team-id: team-id, member: member }
      {
        joined-at:        stacks-block-height,
        incidents-worked: u0,
        active:           true
      }
    )
    (ok true)
  )
)

;; Deactivate a team member (admin or team lead)
(define-public (remove-member (team-id principal) (member principal))
  (let
    ((m (unwrap! (map-get? team-members { team-id: team-id, member: member }) ERR-MEMBER-NOT-FOUND)))
    (asserts!
      (or (is-admin tx-sender) (is-team-lead team-id tx-sender))
      ERR-NOT-AUTHORIZED
    )
    (map-set team-members { team-id: team-id, member: member } (merge m { active: false }))
    (ok true)
  )
)

;; ============================================================
;; Incident lifecycle
;; ============================================================

;; Open a new incident and assign it to a team (admin only)
(define-public (open-incident
  (team-id     principal)
  (title       (string-ascii 128))
  (description (string-ascii 256))
  (severity    uint)
)
  (let
    (
      (team        (unwrap! (map-get? teams { team-id: team-id }) ERR-TEAM-NOT-FOUND))
      (incident-id (var-get next-incident-id))
      (seq         (increment-team-incident-count team-id))
    )
    (asserts! (is-admin tx-sender) ERR-NOT-AUTHORIZED)
    (asserts! (get active team) ERR-TEAM-INACTIVE)
    (asserts! (is-valid-severity severity) ERR-INVALID-SEVERITY)
    (asserts! (> (len title) u0) ERR-INVALID-PARAM)
    (map-set incidents { incident-id: incident-id }
      {
        team-id:         team-id,
        title:           title,
        description:     description,
        severity:        severity,
        status:          STATUS-OPEN,
        opened-at:       stacks-block-height,
        responded-at:    u0,
        resolved-at:     u0,
        closed-at:       u0,
        reaction-blocks: u0,
        quality-score:   u0,
        effectiveness:   u0,
        reviewed-by:     tx-sender,
        notes:           ""
      }
    )
    ;; Index under the team
    (map-set team-incident-index { team-id: team-id, seq: seq } { incident-id: incident-id })
    ;; Increment team total-incidents
    (map-set teams { team-id: team-id }
      (merge team { total-incidents: (+ (get total-incidents team) u1) })
    )
    (var-set next-incident-id (+ incident-id u1))
    (ok incident-id)
  )
)

;; Acknowledge an incident -- records first response time (team lead or member)
(define-public (acknowledge-incident (incident-id uint))
  (let
    (
      (incident (unwrap! (map-get? incidents { incident-id: incident-id }) ERR-INCIDENT-NOT-FOUND))
      (team-id  (get team-id incident))
    )
    (asserts!
      (or (is-team-lead team-id tx-sender) (is-team-member team-id tx-sender))
      ERR-NOT-AUTHORIZED
    )
    (asserts! (is-eq (get status incident) STATUS-OPEN) ERR-INCIDENT-NOT-OPEN)
    (let
      ((reaction-blocks (- stacks-block-height (get opened-at incident))))
      (map-set incidents { incident-id: incident-id }
        (merge incident {
          status:          STATUS-IN-PROGRESS,
          responded-at:    stacks-block-height,
          reaction-blocks: reaction-blocks
        })
      )
      ;; Increment acknowledging member's incidents-worked counter
      (match (map-get? team-members { team-id: team-id, member: tx-sender })
        m (map-set team-members { team-id: team-id, member: tx-sender }
            (merge m { incidents-worked: (+ (get incidents-worked m) u1) }))
        true
      )
      (ok reaction-blocks)
    )
  )
)

;; Resolve an incident (team lead or member) -- moves to RESOLVED pending review
(define-public (resolve-incident (incident-id uint) (notes (string-ascii 256)))
  (let
    (
      (incident (unwrap! (map-get? incidents { incident-id: incident-id }) ERR-INCIDENT-NOT-FOUND))
      (team-id  (get team-id incident))
    )
    (asserts!
      (or (is-team-lead team-id tx-sender) (is-team-member team-id tx-sender))
      ERR-NOT-AUTHORIZED
    )
    (asserts! (is-eq (get status incident) STATUS-IN-PROGRESS) ERR-INCIDENT-NOT-OPEN)
    (map-set incidents { incident-id: incident-id }
      (merge incident {
        status:      STATUS-RESOLVED,
        resolved-at: stacks-block-height,
        notes:       notes
      })
    )
    (ok true)
  )
)

;; Close a resolved incident with a quality score (admin / reviewer)
;; Computes and persists the final effectiveness score.
(define-public (close-incident
  (incident-id   uint)
  (quality-score uint)
  (review-notes  (string-ascii 256))
)
  (let
    (
      (incident (unwrap! (map-get? incidents { incident-id: incident-id }) ERR-INCIDENT-NOT-FOUND))
      (team-id  (get team-id incident))
      (team     (unwrap! (map-get? teams { team-id: team-id }) ERR-TEAM-NOT-FOUND))
    )
    (asserts! (is-admin tx-sender) ERR-NOT-AUTHORIZED)
    (asserts! (is-eq (get status incident) STATUS-RESOLVED) ERR-INCIDENT-NOT-OPEN)
    (asserts! (<= quality-score MAX-QUALITY-SCORE) ERR-INVALID-SCORE)
    (let
      (
        (reaction-score (compute-reaction-score (get reaction-blocks incident) (get severity incident)))
        (effectiveness  (compute-effectiveness reaction-score quality-score))
      )
      (map-set incidents { incident-id: incident-id }
        (merge incident {
          status:        STATUS-CLOSED,
          closed-at:     stacks-block-height,
          quality-score: quality-score,
          effectiveness: effectiveness,
          reviewed-by:   tx-sender,
          notes:         review-notes
        })
      )
      ;; Update team resolved count and rolling average
      (map-set teams { team-id: team-id }
        (merge team { resolved-count: (+ (get resolved-count team) u1) })
      )
      (update-team-avg-score team-id effectiveness)
      (ok effectiveness)
    )
  )
)

;; Force-close an incident without scoring (e.g. false alarm) -- admin only
(define-public (force-close-incident (incident-id uint) (notes (string-ascii 256)))
  (let
    ((incident (unwrap! (map-get? incidents { incident-id: incident-id }) ERR-INCIDENT-NOT-FOUND)))
    (asserts! (is-admin tx-sender) ERR-NOT-AUTHORIZED)
    (asserts! (not (is-eq (get status incident) STATUS-CLOSED)) ERR-INCIDENT-CLOSED)
    (map-set incidents { incident-id: incident-id }
      (merge incident {
        status:    STATUS-CLOSED,
        closed-at: stacks-block-height,
        notes:     notes
      })
    )
    (ok true)
  )
)

;; ============================================================
;; Read-only queries
;; ============================================================

;; Get full team profile
(define-read-only (get-team (team-id principal))
  (map-get? teams { team-id: team-id })
)

;; Get team member record
(define-read-only (get-team-member (team-id principal) (member principal))
  (map-get? team-members { team-id: team-id, member: member })
)

;; Get full incident record
(define-read-only (get-incident (incident-id uint))
  (map-get? incidents { incident-id: incident-id })
)

;; Retrieve incident-id by team-scoped sequence number
(define-read-only (get-team-incident-by-seq (team-id principal) (seq uint))
  (map-get? team-incident-index { team-id: team-id, seq: seq })
)

;; Get the next incident id (= total incidents ever created + 1)
(define-read-only (get-next-incident-id)
  (var-get next-incident-id)
)

;; Get total number of registered teams
(define-read-only (get-total-teams)
  (var-get total-teams)
)

;; Get incident count for a team
(define-read-only (get-team-incident-count (team-id principal))
  (default-to { count: u0 } (map-get? team-incident-count { team-id: team-id }))
)

;; Check whether an address holds admin privileges
(define-read-only (check-admin (addr principal))
  (is-admin addr)
)

;; Get a team's current rolling average effectiveness score (0-100)
(define-read-only (get-team-avg-score (team-id principal))
  (match (map-get? teams { team-id: team-id })
    team (ok (get avg-score team))
    ERR-TEAM-NOT-FOUND
  )
)

;; Live estimate of effectiveness for any open incident.
;; Returns reaction-score, best-case (quality=100) and worst-case (quality=0)
;; effectiveness, and how many blocks have elapsed.
(define-read-only (estimate-effectiveness (incident-id uint))
  (match (map-get? incidents { incident-id: incident-id })
    incident
      (let
        (
          ;; Use recorded reaction-blocks if already acknowledged, else measure now
          (blocks-so-far
            (if (> (get responded-at incident) u0)
              (get reaction-blocks incident)
              (- stacks-block-height (get opened-at incident))
            )
          )
          (reaction-score (compute-reaction-score blocks-so-far (get severity incident)))
          (best-case      (compute-effectiveness reaction-score u100))
          (worst-case     (compute-effectiveness reaction-score u0))
        )
        (ok {
          reaction-score:           reaction-score,
          best-case-effectiveness:  best-case,
          worst-case-effectiveness: worst-case,
          blocks-elapsed:           blocks-so-far
        })
      )
    ERR-INCIDENT-NOT-FOUND
  )
)

;; Resolution rate for a team as an integer percentage (0-100)
(define-read-only (get-team-resolution-rate (team-id principal))
  (match (map-get? teams { team-id: team-id })
    team
      (if (is-eq (get total-incidents team) u0)
        (ok u0)
        (ok (/ (* (get resolved-count team) u100) (get total-incidents team)))
      )
    ERR-TEAM-NOT-FOUND
  )
)

;; Compare two teams -- returns the id of the higher-scoring team
(define-read-only (compare-teams (team-a principal) (team-b principal))
  (let
    (
      (a (unwrap! (map-get? teams { team-id: team-a }) ERR-TEAM-NOT-FOUND))
      (b (unwrap! (map-get? teams { team-id: team-b }) ERR-TEAM-NOT-FOUND))
    )
    (if (>= (get avg-score a) (get avg-score b))
      (ok { leader: team-a, score: (get avg-score a) })
      (ok { leader: team-b, score: (get avg-score b) })
    )
  )
)
