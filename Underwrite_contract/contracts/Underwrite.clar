;; Underwrite - Insurance Claim Settlement Escrow
;; Adjuster-approved payouts, multi-party beneficiary splits, and fraud-flag holds

;; ============================================================
;; CONSTANTS
;; ============================================================

(define-constant CONTRACT-OWNER tx-sender)

;; Error codes
(define-constant ERR-NOT-AUTHORIZED         (err u100))
(define-constant ERR-POLICY-NOT-FOUND       (err u101))
(define-constant ERR-CLAIM-NOT-FOUND        (err u102))
(define-constant ERR-POLICY-INACTIVE        (err u103))
(define-constant ERR-CLAIM-ALREADY-EXISTS   (err u104))
(define-constant ERR-INVALID-AMOUNT         (err u105))
(define-constant ERR-CLAIM-NOT-PENDING      (err u106))
(define-constant ERR-CLAIM-FLAGGED          (err u107))
(define-constant ERR-CLAIM-NOT-APPROVED     (err u108))
(define-constant ERR-ALREADY-PAID           (err u109))
(define-constant ERR-INSUFFICIENT-ESCROW    (err u110))
(define-constant ERR-INVALID-SPLIT          (err u111))
(define-constant ERR-TOO-MANY-BENEFICIARIES (err u112))
(define-constant ERR-ADJUSTER-EXISTS        (err u113))
(define-constant ERR-ADJUSTER-NOT-FOUND     (err u114))
(define-constant ERR-POLICY-EXISTS          (err u115))
(define-constant ERR-HOLD-ACTIVE            (err u116))
(define-constant ERR-HOLD-NOT-ACTIVE        (err u117))
(define-constant ERR-ZERO-ADDRESS           (err u118))
(define-constant ERR-CLAIM-CLOSED           (err u119))
(define-constant ERR-TRANSFER-FAILED        (err u120))

;; Claim status values
(define-constant STATUS-PENDING   u0)
(define-constant STATUS-APPROVED  u1)
(define-constant STATUS-REJECTED  u2)
(define-constant STATUS-PAID      u3)
(define-constant STATUS-FLAGGED   u4)  ;; fraud-flag hold
(define-constant STATUS-CLOSED    u5)

;; Maximum beneficiaries per claim
(define-constant MAX-BENEFICIARIES u5)

;; Basis points denominator (10000 = 100%)
(define-constant BASIS-POINTS u10000)

;; ============================================================
;; DATA VARS
;; ============================================================

(define-data-var next-policy-id uint u1)
(define-data-var next-claim-id  uint u1)
(define-data-var total-escrowed uint u0)

;; ============================================================
;; DATA MAPS
;; ============================================================

;; Approved adjusters (only they can approve/reject/flag claims)
(define-map adjusters
  { adjuster: principal }
  { active: bool, approved-at: uint, approved-by: principal }
)

;; Insurance policies
(define-map policies
  { policy-id: uint }
  {
    policyholder:   principal,
    coverage-limit: uint,          ;; maximum payout in uSTX
    premium-paid:   uint,          ;; total premiums collected (informational)
    active:         bool,
    created-at:     uint,
    expires-at:     uint           ;; block height expiry (u0 = no expiry)
  }
)

;; Map policyholder -> their policy ids (latest policy)
(define-map holder-policy
  { holder: principal }
  { policy-id: uint }
)

;; Claims
(define-map claims
  { claim-id: uint }
  {
    policy-id:         uint,
    claimant:          principal,
    amount-requested:  uint,
    amount-approved:   uint,
    status:            uint,
    adjuster:          principal,   ;; adjuster who last acted (CONTRACT-OWNER if none yet)
    filed-at:          uint,
    resolved-at:       uint,        ;; block height when approved/rejected/paid
    fraud-flag-reason: (string-ascii 256),
    flagged-by:        principal,
    flag-held-until:   uint         ;; block height until hold can be released
  }
)

;; Beneficiary splits for a claim (up to MAX-BENEFICIARIES)
(define-map claim-beneficiaries
  { claim-id: uint, index: uint }
  { beneficiary: principal, share-bps: uint, paid: bool }
)

(define-map claim-beneficiary-count
  { claim-id: uint }
  { count: uint }
)

;; Escrow balances held per claim
(define-map claim-escrow
  { claim-id: uint }
  { amount: uint }
)

;; Policy -> list of claim ids (tracked via count)
(define-map policy-claim-count
  { policy-id: uint }
  { count: uint }
)

(define-map policy-claims
  { policy-id: uint, index: uint }
  { claim-id: uint }
)

;; ============================================================
;; PRIVATE HELPERS
;; ============================================================

(define-private (is-owner)
  (is-eq tx-sender CONTRACT-OWNER)
)

(define-private (is-active-adjuster (addr principal))
  (match (map-get? adjusters { adjuster: addr })
    entry (get active entry)
    false
  )
)

(define-private (get-policy-or-err (policy-id uint))
  (match (map-get? policies { policy-id: policy-id })
    p (ok p)
    ERR-POLICY-NOT-FOUND
  )
)

(define-private (get-claim-or-err (claim-id uint))
  (match (map-get? claims { claim-id: claim-id })
    c (ok c)
    ERR-CLAIM-NOT-FOUND
  )
)

(define-private (claim-is-open (status uint))
  (or (is-eq status STATUS-PENDING)
      (is-eq status STATUS-APPROVED)
      (is-eq status STATUS-FLAGGED))
)

;; Sum share-bps for all beneficiaries of a claim
(define-private (sum-shares-iter (index uint) (acc uint) (claim-id uint))
  (match (map-get? claim-beneficiaries { claim-id: claim-id, index: index })
    entry (+ acc (get share-bps entry))
    acc
  )
)

(define-private (validate-shares (claim-id uint) (count uint))
  (let (
    (s0  (sum-shares-iter u0 u0    claim-id))
    (s1  (sum-shares-iter u1 s0    claim-id))
    (s2  (sum-shares-iter u2 s1    claim-id))
    (s3  (sum-shares-iter u3 s2    claim-id))
    (s4  (sum-shares-iter u4 s3    claim-id))
  )
  (is-eq s4 BASIS-POINTS))
)

;; Transfer payout for a single beneficiary slot
(define-private (pay-beneficiary (claim-id uint) (index uint) (total-amount uint))
  (match (map-get? claim-beneficiaries { claim-id: claim-id, index: index })
    entry
      (if (get paid entry)
        (ok true)
        (let ((payout (/ (* total-amount (get share-bps entry)) BASIS-POINTS)))
          (if (> payout u0)
            (match (as-contract (stx-transfer? payout tx-sender (get beneficiary entry)))
              success
                (begin
                  (map-set claim-beneficiaries
                    { claim-id: claim-id, index: index }
                    (merge entry { paid: true }))
                  (ok true))
              e ERR-TRANSFER-FAILED)
            (ok true))))
    (ok true)
  )
)

;; Execute payouts for all beneficiary slots (unrolled up to MAX-BENEFICIARIES)
(define-private (execute-payouts (claim-id uint) (amount uint))
  (begin
    (try! (pay-beneficiary claim-id u0 amount))
    (try! (pay-beneficiary claim-id u1 amount))
    (try! (pay-beneficiary claim-id u2 amount))
    (try! (pay-beneficiary claim-id u3 amount))
    (try! (pay-beneficiary claim-id u4 amount))
    (ok true)
  )
)

;; ============================================================
;; ADJUSTER MANAGEMENT (owner only)
;; ============================================================

(define-public (add-adjuster (adjuster principal))
  (begin
    (asserts! (is-owner) ERR-NOT-AUTHORIZED)
    (asserts! (is-none (map-get? adjusters { adjuster: adjuster })) ERR-ADJUSTER-EXISTS)
    (map-set adjusters
      { adjuster: adjuster }
      { active: true, approved-at: stacks-block-height, approved-by: tx-sender })
    (ok true)
  )
)

(define-public (deactivate-adjuster (adjuster principal))
  (begin
    (asserts! (is-owner) ERR-NOT-AUTHORIZED)
    (match (map-get? adjusters { adjuster: adjuster })
      entry
        (begin
          (map-set adjusters
            { adjuster: adjuster }
            (merge entry { active: false }))
          (ok true))
      ERR-ADJUSTER-NOT-FOUND)
  )
)

(define-public (reactivate-adjuster (adjuster principal))
  (begin
    (asserts! (is-owner) ERR-NOT-AUTHORIZED)
    (match (map-get? adjusters { adjuster: adjuster })
      entry
        (begin
          (map-set adjusters
            { adjuster: adjuster }
            (merge entry { active: true }))
          (ok true))
      ERR-ADJUSTER-NOT-FOUND)
  )
)

;; ============================================================
;; POLICY MANAGEMENT
;; ============================================================

;; Create a new policy for a policyholder (owner only)
(define-public (create-policy
    (policyholder   principal)
    (coverage-limit uint)
    (expires-at     uint))
  (let ((policy-id (var-get next-policy-id)))
    (asserts! (is-owner) ERR-NOT-AUTHORIZED)
    (asserts! (> coverage-limit u0) ERR-INVALID-AMOUNT)
    (asserts! (is-none (map-get? holder-policy { holder: policyholder })) ERR-POLICY-EXISTS)
    (map-set policies
      { policy-id: policy-id }
      {
        policyholder:   policyholder,
        coverage-limit: coverage-limit,
        premium-paid:   u0,
        active:         true,
        created-at:     stacks-block-height,
        expires-at:     expires-at
      })
    (map-set holder-policy { holder: policyholder } { policy-id: policy-id })
    (map-set policy-claim-count { policy-id: policy-id } { count: u0 })
    (var-set next-policy-id (+ policy-id u1))
    (ok policy-id)
  )
)

;; Record premium payment (informational; actual STX not held here)
(define-public (record-premium (policy-id uint) (amount uint))
  (begin
    (asserts! (is-owner) ERR-NOT-AUTHORIZED)
    (asserts! (> amount u0) ERR-INVALID-AMOUNT)
    (match (map-get? policies { policy-id: policy-id })
      p
        (begin
          (map-set policies
            { policy-id: policy-id }
            (merge p { premium-paid: (+ (get premium-paid p) amount) }))
          (ok true))
      ERR-POLICY-NOT-FOUND)
  )
)

;; Deactivate a policy (owner only)
(define-public (deactivate-policy (policy-id uint))
  (begin
    (asserts! (is-owner) ERR-NOT-AUTHORIZED)
    (match (map-get? policies { policy-id: policy-id })
      p
        (begin
          (map-set policies { policy-id: policy-id } (merge p { active: false }))
          (ok true))
      ERR-POLICY-NOT-FOUND)
  )
)

;; ============================================================
;; CLAIM FILING
;; ============================================================

;; Policyholder files a claim; they specify up to 5 beneficiaries and splits.
;; beneficiaries: list of principals (1-5)
;; shares-bps: list of basis-point shares that must sum to 10000
(define-public (file-claim
    (policy-id         uint)
    (amount-requested  uint)
    (beneficiaries     (list 5 principal))
    (shares-bps        (list 5 uint)))
  (let (
    (claim-id   (var-get next-claim-id))
    (num-benes  (len beneficiaries))
    (num-shares (len shares-bps))
  )
    ;; Validations
    (asserts! (> amount-requested u0) ERR-INVALID-AMOUNT)
    (asserts! (>= num-benes u1)       ERR-INVALID-SPLIT)
    (asserts! (<= num-benes MAX-BENEFICIARIES) ERR-TOO-MANY-BENEFICIARIES)
    (asserts! (is-eq num-benes num-shares) ERR-INVALID-SPLIT)

    ;; Verify policy
    (let ((p (try! (get-policy-or-err policy-id))))
      (asserts! (is-eq (get policyholder p) tx-sender) ERR-NOT-AUTHORIZED)
      (asserts! (get active p) ERR-POLICY-INACTIVE)
      (asserts! (or (is-eq (get expires-at p) u0)
                    (<= stacks-block-height (get expires-at p)))
                ERR-POLICY-INACTIVE)
      (asserts! (<= amount-requested (get coverage-limit p)) ERR-INVALID-AMOUNT)

      ;; Register claim
      (map-set claims
        { claim-id: claim-id }
        {
          policy-id:         policy-id,
          claimant:          tx-sender,
          amount-requested:  amount-requested,
          amount-approved:   u0,
          status:            STATUS-PENDING,
          adjuster:          CONTRACT-OWNER,
          filed-at:          stacks-block-height,
          resolved-at:       u0,
          fraud-flag-reason: "",
          flagged-by:        CONTRACT-OWNER,
          flag-held-until:   u0
        })

      ;; Store beneficiaries
      (map-set claim-beneficiary-count { claim-id: claim-id } { count: num-benes })
      (store-beneficiaries claim-id beneficiaries shares-bps)

      ;; Link claim to policy
      (let ((pcc (default-to { count: u0 } (map-get? policy-claim-count { policy-id: policy-id }))))
        (map-set policy-claims
          { policy-id: policy-id, index: (get count pcc) }
          { claim-id: claim-id })
        (map-set policy-claim-count { policy-id: policy-id } { count: (+ (get count pcc) u1) }))

      ;; Initialize escrow slot
      (map-set claim-escrow { claim-id: claim-id } { amount: u0 })

      (var-set next-claim-id (+ claim-id u1))
      (ok claim-id)
    )
  )
)

;; Helper: store all beneficiaries (unrolled up to 5)
(define-private (store-beneficiaries
    (claim-id uint)
    (benes    (list 5 principal))
    (shares   (list 5 uint)))
  (begin
    (match (element-at benes u0) bene0
      (match (element-at shares u0) share0
        (map-set claim-beneficiaries
          { claim-id: claim-id, index: u0 }
          { beneficiary: bene0, share-bps: share0, paid: false })
        false)
      false)
    (match (element-at benes u1) bene1
      (match (element-at shares u1) share1
        (map-set claim-beneficiaries
          { claim-id: claim-id, index: u1 }
          { beneficiary: bene1, share-bps: share1, paid: false })
        false)
      false)
    (match (element-at benes u2) bene2
      (match (element-at shares u2) share2
        (map-set claim-beneficiaries
          { claim-id: claim-id, index: u2 }
          { beneficiary: bene2, share-bps: share2, paid: false })
        false)
      false)
    (match (element-at benes u3) bene3
      (match (element-at shares u3) share3
        (map-set claim-beneficiaries
          { claim-id: claim-id, index: u3 }
          { beneficiary: bene3, share-bps: share3, paid: false })
        false)
      false)
    (match (element-at benes u4) bene4
      (match (element-at shares u4) share4
        (map-set claim-beneficiaries
          { claim-id: claim-id, index: u4 }
          { beneficiary: bene4, share-bps: share4, paid: false })
        false)
      false)
  )
)

;; ============================================================
;; ADJUSTER ACTIONS
;; ============================================================

;; Approve a claim and set approved payout amount.
;; The adjuster deposits the approved amount into escrow in the same tx.
(define-public (approve-claim (claim-id uint) (amount-approved uint))
  (let ((c (try! (get-claim-or-err claim-id))))
    (asserts! (is-active-adjuster tx-sender) ERR-NOT-AUTHORIZED)
    (asserts! (is-eq (get status c) STATUS-PENDING) ERR-CLAIM-NOT-PENDING)
    (asserts! (> amount-approved u0) ERR-INVALID-AMOUNT)

    ;; Verify approved amount does not exceed coverage limit
    (let ((p (try! (get-policy-or-err (get policy-id c)))))
      (asserts! (<= amount-approved (get coverage-limit p)) ERR-INVALID-AMOUNT)

      ;; Validate beneficiary shares sum to 100%
      (let ((bcount (default-to { count: u0 }
                      (map-get? claim-beneficiary-count { claim-id: claim-id }))))
        (asserts! (validate-shares claim-id (get count bcount)) ERR-INVALID-SPLIT)

        ;; Deposit funds into escrow
        (try! (stx-transfer? amount-approved tx-sender (as-contract tx-sender)))
        (map-set claim-escrow { claim-id: claim-id } { amount: amount-approved })
        (var-set total-escrowed (+ (var-get total-escrowed) amount-approved))

        ;; Update claim
        (map-set claims
          { claim-id: claim-id }
          (merge c {
            amount-approved: amount-approved,
            status:          STATUS-APPROVED,
            adjuster:        tx-sender,
            resolved-at:     stacks-block-height
          }))
        (ok true)
      )
    )
  )
)

;; Reject a claim
(define-public (reject-claim (claim-id uint))
  (let ((c (try! (get-claim-or-err claim-id))))
    (asserts! (is-active-adjuster tx-sender) ERR-NOT-AUTHORIZED)
    (asserts! (is-eq (get status c) STATUS-PENDING) ERR-CLAIM-NOT-PENDING)
    (map-set claims
      { claim-id: claim-id }
      (merge c {
        status:      STATUS-REJECTED,
        adjuster:    tx-sender,
        resolved-at: stacks-block-height
      }))
    (ok true)
  )
)

;; Flag a claim for fraud review -- places a timed hold.
;; hold-duration: number of blocks the hold lasts before it can be cleared.
(define-public (flag-claim (claim-id uint) (reason (string-ascii 256)) (hold-duration uint))
  (let ((c (try! (get-claim-or-err claim-id))))
    (asserts! (is-active-adjuster tx-sender) ERR-NOT-AUTHORIZED)
    (asserts! (claim-is-open (get status c)) ERR-CLAIM-CLOSED)
    (asserts! (> hold-duration u0) ERR-INVALID-AMOUNT)
    (map-set claims
      { claim-id: claim-id }
      (merge c {
        status:            STATUS-FLAGGED,
        adjuster:          tx-sender,
        fraud-flag-reason: reason,
        flagged-by:        tx-sender,
        flag-held-until:   (+ stacks-block-height hold-duration)
      }))
    (ok true)
  )
)

;; Clear a fraud flag -- returns claim to PENDING for re-review.
;; Can only be done by the owner or an active adjuster, after the hold expires.
(define-public (clear-flag (claim-id uint))
  (let ((c (try! (get-claim-or-err claim-id))))
    (asserts! (or (is-owner) (is-active-adjuster tx-sender)) ERR-NOT-AUTHORIZED)
    (asserts! (is-eq (get status c) STATUS-FLAGGED) ERR-HOLD-NOT-ACTIVE)
    (asserts! (>= stacks-block-height (get flag-held-until c)) ERR-HOLD-ACTIVE)
    (map-set claims
      { claim-id: claim-id }
      (merge c {
        status:            STATUS-PENDING,
        fraud-flag-reason: "",
        flagged-by:        CONTRACT-OWNER,
        flag-held-until:   u0
      }))
    (ok true)
  )
)

;; Owner can permanently close a flagged claim (confirmed fraud).
;; Any escrowed funds are returned to the contract owner.
(define-public (close-flagged-claim (claim-id uint))
  (let ((c (try! (get-claim-or-err claim-id))))
    (asserts! (is-owner) ERR-NOT-AUTHORIZED)
    (asserts! (is-eq (get status c) STATUS-FLAGGED) ERR-HOLD-NOT-ACTIVE)
    (let ((escrow (default-to { amount: u0 } (map-get? claim-escrow { claim-id: claim-id }))))
      (if (> (get amount escrow) u0)
        (begin
          (try! (as-contract (stx-transfer? (get amount escrow) tx-sender CONTRACT-OWNER)))
          (var-set total-escrowed (- (var-get total-escrowed) (get amount escrow)))
          (map-set claim-escrow { claim-id: claim-id } { amount: u0 }))
        true)
      (map-set claims
        { claim-id: claim-id }
        (merge c { status: STATUS-CLOSED, resolved-at: stacks-block-height }))
      (ok true)
    )
  )
)

;; ============================================================
;; PAYOUT EXECUTION
;; ============================================================

;; Execute payout for an approved claim.
;; Can be called by the claimant, the owner, or any active adjuster.
(define-public (execute-payout (claim-id uint))
  (let ((c (try! (get-claim-or-err claim-id))))
    (asserts! (is-eq (get status c) STATUS-APPROVED) ERR-CLAIM-NOT-APPROVED)

    ;; Verify caller is authorized
    (asserts!
      (or (is-owner)
          (is-active-adjuster tx-sender)
          (is-eq tx-sender (get claimant c)))
      ERR-NOT-AUTHORIZED)

    (let ((escrow (default-to { amount: u0 } (map-get? claim-escrow { claim-id: claim-id }))))
      (asserts! (> (get amount escrow) u0) ERR-INSUFFICIENT-ESCROW)

      (let ((payout-amount (get amount escrow)))
        ;; Clear escrow before transfers (re-entrancy guard)
        (map-set claim-escrow { claim-id: claim-id } { amount: u0 })
        (var-set total-escrowed (- (var-get total-escrowed) payout-amount))

        ;; Execute beneficiary payouts
        (try! (execute-payouts claim-id payout-amount))

        ;; Mark claim as paid
        (map-set claims
          { claim-id: claim-id }
          (merge c { status: STATUS-PAID, resolved-at: stacks-block-height }))
        (ok payout-amount)
      )
    )
  )
)

;; ============================================================
;; BENEFICIARY MANAGEMENT
;; ============================================================

;; Update beneficiary splits for a PENDING claim (claimant only).
(define-public (update-beneficiaries
    (claim-id      uint)
    (beneficiaries (list 5 principal))
    (shares-bps    (list 5 uint)))
  (let ((c (try! (get-claim-or-err claim-id))))
    (asserts! (is-eq tx-sender (get claimant c)) ERR-NOT-AUTHORIZED)
    (asserts! (is-eq (get status c) STATUS-PENDING) ERR-CLAIM-NOT-PENDING)

    (let (
      (num-benes  (len beneficiaries))
      (num-shares (len shares-bps))
    )
      (asserts! (>= num-benes u1) ERR-INVALID-SPLIT)
      (asserts! (<= num-benes MAX-BENEFICIARIES) ERR-TOO-MANY-BENEFICIARIES)
      (asserts! (is-eq num-benes num-shares) ERR-INVALID-SPLIT)

      ;; Clear old beneficiary entries
      (map-delete claim-beneficiaries { claim-id: claim-id, index: u0 })
      (map-delete claim-beneficiaries { claim-id: claim-id, index: u1 })
      (map-delete claim-beneficiaries { claim-id: claim-id, index: u2 })
      (map-delete claim-beneficiaries { claim-id: claim-id, index: u3 })
      (map-delete claim-beneficiaries { claim-id: claim-id, index: u4 })

      (map-set claim-beneficiary-count { claim-id: claim-id } { count: num-benes })
      (store-beneficiaries claim-id beneficiaries shares-bps)
      (ok true)
    )
  )
)

;; ============================================================
;; READ-ONLY FUNCTIONS
;; ============================================================

(define-read-only (get-policy (policy-id uint))
  (map-get? policies { policy-id: policy-id })
)

(define-read-only (get-holder-policy (holder principal))
  (map-get? holder-policy { holder: holder })
)

(define-read-only (get-claim (claim-id uint))
  (map-get? claims { claim-id: claim-id })
)

(define-read-only (get-claim-escrow (claim-id uint))
  (default-to { amount: u0 } (map-get? claim-escrow { claim-id: claim-id }))
)

(define-read-only (get-claim-beneficiary (claim-id uint) (index uint))
  (map-get? claim-beneficiaries { claim-id: claim-id, index: index })
)

(define-read-only (get-claim-beneficiary-count (claim-id uint))
  (default-to { count: u0 } (map-get? claim-beneficiary-count { claim-id: claim-id }))
)

(define-read-only (get-adjuster-info (adjuster principal))
  (map-get? adjusters { adjuster: adjuster })
)

(define-read-only (is-adjuster-active (adjuster principal))
  (is-active-adjuster adjuster)
)

(define-read-only (get-total-escrowed)
  (var-get total-escrowed)
)

(define-read-only (get-next-policy-id)
  (var-get next-policy-id)
)

(define-read-only (get-next-claim-id)
  (var-get next-claim-id)
)

(define-read-only (get-policy-claim-count (policy-id uint))
  (default-to { count: u0 } (map-get? policy-claim-count { policy-id: policy-id }))
)

(define-read-only (get-policy-claim-at (policy-id uint) (index uint))
  (map-get? policy-claims { policy-id: policy-id, index: index })
)

;; Returns a summary of a claim's current state
(define-read-only (get-claim-summary (claim-id uint))
  (match (map-get? claims { claim-id: claim-id })
    c (some {
        claim-id:          claim-id,
        policy-id:         (get policy-id c),
        claimant:          (get claimant c),
        amount-requested:  (get amount-requested c),
        amount-approved:   (get amount-approved c),
        escrow-balance:    (get amount (get-claim-escrow claim-id)),
        status:            (get status c),
        filed-at:          (get filed-at c),
        resolved-at:       (get resolved-at c),
        is-flagged:        (is-eq (get status c) STATUS-FLAGGED),
        flag-held-until:   (get flag-held-until c),
        fraud-flag-reason: (get fraud-flag-reason c)
      })
    none
  )
)

;; Check whether a fraud hold is still active for a claim
(define-read-only (is-hold-active (claim-id uint))
  (match (map-get? claims { claim-id: claim-id })
    c (and (is-eq (get status c) STATUS-FLAGGED)
           (< stacks-block-height (get flag-held-until c)))
    false
  )
)
