;; OrdinalBridge - Cross-chain AMM bridging Bitcoin Ordinals to Stacks NFT derivatives
;; Enables trustless swaps between inscription-backed assets and on-chain synthetics

;; ============================================================
;; CONSTANTS
;; ============================================================

(define-constant CONTRACT-OWNER tx-sender)
(define-constant ERR-NOT-AUTHORIZED (err u100))
(define-constant ERR-ALREADY-INITIALIZED (err u101))
(define-constant ERR-NOT-INITIALIZED (err u102))
(define-constant ERR-INVALID-INSCRIPTION (err u103))
(define-constant ERR-INSCRIPTION-EXISTS (err u104))
(define-constant ERR-INSCRIPTION-NOT-FOUND (err u105))
(define-constant ERR-INSUFFICIENT-LIQUIDITY (err u106))
(define-constant ERR-INSUFFICIENT-BALANCE (err u107))
(define-constant ERR-SLIPPAGE-EXCEEDED (err u108))
(define-constant ERR-POOL-NOT-FOUND (err u109))
(define-constant ERR-POOL-EXISTS (err u110))
(define-constant ERR-ZERO-AMOUNT (err u111))
(define-constant ERR-INVALID-ORACLE (err u112))
(define-constant ERR-BRIDGE-PAUSED (err u113))
(define-constant ERR-INVALID-PROOF (err u114))
(define-constant ERR-WITHDRAWAL-PENDING (err u115))
(define-constant ERR-COOLDOWN-ACTIVE (err u116))
(define-constant ERR-MAX-SUPPLY-REACHED (err u117))
(define-constant ERR-NOT-NFT-OWNER (err u118))
(define-constant ERR-INVALID-PRICE (err u119))
(define-constant ERR-RELAYER-NOT-FOUND (err u120))

;; Protocol parameters
(define-constant SCALE-FACTOR u1000000)          ;; 6 decimal precision
(define-constant FEE-DENOMINATOR u10000)         ;; basis points denominator
(define-constant DEFAULT-SWAP-FEE u30)           ;; 0.30% swap fee
(define-constant BRIDGE-FEE u50)                 ;; 0.50% bridge fee
(define-constant MIN-LIQUIDITY u1000)            ;; minimum LP tokens
(define-constant WITHDRAWAL-COOLDOWN u144)       ;; ~1 day in blocks
(define-constant MAX-SYNTHETIC-SUPPLY u1000000)  ;; max synthetic NFTs per pool
(define-constant ORACLE-STALENESS-LIMIT u20)     ;; max blocks before oracle is stale

;; ============================================================
;; DATA VARS
;; ============================================================

(define-data-var bridge-paused bool false)
(define-data-var initialized bool false)
(define-data-var total-pools uint u0)
(define-data-var total-inscriptions-bridged uint u0)
(define-data-var treasury-address principal CONTRACT-OWNER)
(define-data-var protocol-fee-rate uint u10)     ;; 0.10% of swap fees go to protocol
(define-data-var next-synthetic-id uint u1)

;; ============================================================
;; DATA MAPS
;; ============================================================

;; Registered Bitcoin inscription records
(define-map inscriptions
  { inscription-id: (string-ascii 80) }
  {
    owner: principal,
    sat-ordinal: uint,
    content-type: (string-ascii 64),
    synthetic-token-id: (optional uint),
    bridged-at-block: uint,
    is-active: bool,
    relayer: principal
  }
)

;; Synthetic NFT derivatives backed by inscriptions
(define-map synthetic-nfts
  { token-id: uint }
  {
    inscription-id: (string-ascii 80),
    owner: principal,
    pool-id: uint,
    minted-at-block: uint,
    face-value: uint,       ;; in microSTX
    is-redeemable: bool
  }
)

;; AMM liquidity pools: each pool pairs a synthetic NFT collection with STX
(define-map liquidity-pools
  { pool-id: uint }
  {
    inscription-type: (string-ascii 64),   ;; e.g. "brc-20", "ordinal-punk"
    stx-reserve: uint,
    synthetic-reserve: uint,
    total-lp-tokens: uint,
    swap-fee: uint,                        ;; in basis points
    is-active: bool,
    created-at-block: uint,
    cumulative-volume: uint
  }
)

;; LP token balances per provider per pool
(define-map lp-balances
  { pool-id: uint, provider: principal }
  { lp-tokens: uint }
)

;; Oracle price feeds for inscription collections
(define-map oracle-prices
  { inscription-type: (string-ascii 64) }
  {
    price-in-ustx: uint,
    last-updated-block: uint,
    oracle-address: principal,
    is-valid: bool
  }
)

;; Registered bridge relayers (trusted off-chain watchers)
(define-map relayers
  { relayer: principal }
  {
    is-active: bool,
    total-bridged: uint,
    registered-at-block: uint
  }
)

;; Pending withdrawal requests
(define-map withdrawal-requests
  { inscription-id: (string-ascii 80), requester: principal }
  {
    requested-at-block: uint,
    synthetic-token-id: uint,
    is-processed: bool
  }
)

;; Protocol fee accumulator per pool
(define-map protocol-fees
  { pool-id: uint }
  { accumulated-stx: uint }
)

;; User STX-denominated synthetic exposure balances
(define-map user-stx-balances
  { user: principal }
  { balance: uint }
)

;; ============================================================
;; PRIVATE HELPERS
;; ============================================================

(define-private (is-owner)
  (is-eq tx-sender CONTRACT-OWNER)
)

(define-private (get-pool (pool-id uint))
  (map-get? liquidity-pools { pool-id: pool-id })
)

;; Integer square root via Newton's method (5 iterations)
(define-private (sqrt-approx (n uint))
  (if (is-eq n u0)
    u0
    (let
      (
        (x0 n)
        (x1 (/ (+ x0 (/ n x0)) u2))
        (x2 (/ (+ x1 (/ n x1)) u2))
        (x3 (/ (+ x2 (/ n x2)) u2))
        (x4 (/ (+ x3 (/ n x3)) u2))
        (x5 (/ (+ x4 (/ n x4)) u2))
      )
      (if (<= x5 x4) x5 x4)
    )
  )
)

(define-private (min-uint (a uint) (b uint))
  (if (<= a b) a b)
)

;; Constant product AMM output formula with fee
;; dy = (dx * (FEE_DENOM - fee) * y) / (x * FEE_DENOM + dx * (FEE_DENOM - fee))
(define-private (get-output-amount
    (amount-in uint)
    (reserve-in uint)
    (reserve-out uint)
    (fee-bps uint))
  (let
    (
      (fee-adjusted-in (* amount-in (- FEE-DENOMINATOR fee-bps)))
      (numerator (* fee-adjusted-in reserve-out))
      (denominator (+ (* reserve-in FEE-DENOMINATOR) fee-adjusted-in))
    )
    (if (or (is-eq denominator u0) (is-eq reserve-out u0))
      u0
      (/ numerator denominator)
    )
  )
)

;; Calculate LP tokens to mint for a given STX deposit
(define-private (calc-lp-tokens
    (stx-amount uint)
    (stx-reserve uint)
    (total-lp uint))
  (if (is-eq total-lp u0)
    ;; Initial liquidity - use geometric mean
    (sqrt-approx (* stx-amount stx-amount))
    ;; Proportional share
    (/ (* stx-amount total-lp) stx-reserve)
  )
)

(define-private (transfer-stx-to-contract (amount uint) (sender principal))
  (stx-transfer? amount sender (as-contract tx-sender))
)

(define-private (send-stx-from-contract (amount uint) (recipient principal))
  (as-contract (stx-transfer? amount tx-sender recipient))
)

;; ============================================================
;; ORACLE MANAGEMENT
;; ============================================================

;; Register a new price oracle for an inscription type
(define-public (register-oracle (inscription-type (string-ascii 64)) (oracle-address principal))
  (begin
    (asserts! (is-owner) ERR-NOT-AUTHORIZED)
    (map-set oracle-prices
      { inscription-type: inscription-type }
      {
        price-in-ustx: u0,
        last-updated-block: stacks-block-height,
        oracle-address: oracle-address,
        is-valid: false
      }
    )
    (ok true)
  )
)

;; Oracle submits a fresh price for its inscription type
(define-public (update-oracle-price
    (inscription-type (string-ascii 64))
    (price-in-ustx uint))
  (let
    (
      (oracle-data (unwrap! (map-get? oracle-prices { inscription-type: inscription-type }) ERR-INVALID-ORACLE))
    )
    (asserts! (is-eq tx-sender (get oracle-address oracle-data)) ERR-NOT-AUTHORIZED)
    (asserts! (> price-in-ustx u0) ERR-INVALID-PRICE)
    (map-set oracle-prices
      { inscription-type: inscription-type }
      (merge oracle-data {
        price-in-ustx: price-in-ustx,
        last-updated-block: stacks-block-height,
        is-valid: true
      })
    )
    (ok price-in-ustx)
  )
)

;; Read current oracle price, failing if stale or invalid
(define-read-only (get-oracle-price (inscription-type (string-ascii 64)))
  (let
    (
      (oracle-data (map-get? oracle-prices { inscription-type: inscription-type }))
    )
    (match oracle-data
      data (if (and
                  (get is-valid data)
                  (<= (- stacks-block-height (get last-updated-block data)) ORACLE-STALENESS-LIMIT))
              (ok (get price-in-ustx data))
              ERR-INVALID-ORACLE)
      ERR-INVALID-ORACLE
    )
  )
)

;; ============================================================
;; RELAYER MANAGEMENT
;; ============================================================

;; Add a trusted Bitcoin watcher relayer
(define-public (register-relayer (relayer principal))
  (begin
    (asserts! (is-owner) ERR-NOT-AUTHORIZED)
    (map-set relayers
      { relayer: relayer }
      {
        is-active: true,
        total-bridged: u0,
        registered-at-block: stacks-block-height
      }
    )
    (ok true)
  )
)

;; Revoke a relayer's bridging permissions
(define-public (deactivate-relayer (relayer principal))
  (begin
    (asserts! (is-owner) ERR-NOT-AUTHORIZED)
    (let ((entry (unwrap! (map-get? relayers { relayer: relayer }) ERR-RELAYER-NOT-FOUND)))
      (map-set relayers { relayer: relayer } (merge entry { is-active: false }))
      (ok true)
    )
  )
)

;; ============================================================
;; POOL MANAGEMENT
;; ============================================================

;; Create a new AMM pool for an inscription type
(define-public (create-pool
    (inscription-type (string-ascii 64))
    (swap-fee uint)
    (initial-stx uint))
  (let
    (
      (pool-id (+ (var-get total-pools) u1))
      (lp-amount (sqrt-approx (* initial-stx initial-stx)))
    )
    (asserts! (is-owner) ERR-NOT-AUTHORIZED)
    (asserts! (not (var-get bridge-paused)) ERR-BRIDGE-PAUSED)
    (asserts! (> initial-stx u0) ERR-ZERO-AMOUNT)
    (asserts! (<= swap-fee u200) ERR-NOT-AUTHORIZED)  ;; max 2% swap fee
    (try! (transfer-stx-to-contract initial-stx tx-sender))
    (map-set liquidity-pools
      { pool-id: pool-id }
      {
        inscription-type: inscription-type,
        stx-reserve: initial-stx,
        synthetic-reserve: u0,
        total-lp-tokens: lp-amount,
        swap-fee: swap-fee,
        is-active: true,
        created-at-block: stacks-block-height,
        cumulative-volume: u0
      }
    )
    (map-set lp-balances
      { pool-id: pool-id, provider: tx-sender }
      { lp-tokens: lp-amount }
    )
    (map-set protocol-fees { pool-id: pool-id } { accumulated-stx: u0 })
    (var-set total-pools pool-id)
    (ok pool-id)
  )
)

;; Deposit STX to earn LP tokens proportional to pool share
(define-public (add-liquidity
    (pool-id uint)
    (stx-amount uint)
    (min-lp-out uint))
  (let
    (
      (pool (unwrap! (get-pool pool-id) ERR-POOL-NOT-FOUND))
      (lp-amount (calc-lp-tokens stx-amount (get stx-reserve pool) (get total-lp-tokens pool)))
      (existing-lp (default-to { lp-tokens: u0 }
                      (map-get? lp-balances { pool-id: pool-id, provider: tx-sender })))
    )
    (asserts! (not (var-get bridge-paused)) ERR-BRIDGE-PAUSED)
    (asserts! (get is-active pool) ERR-POOL-NOT-FOUND)
    (asserts! (> stx-amount u0) ERR-ZERO-AMOUNT)
    (asserts! (>= lp-amount min-lp-out) ERR-SLIPPAGE-EXCEEDED)
    (try! (transfer-stx-to-contract stx-amount tx-sender))
    (map-set liquidity-pools
      { pool-id: pool-id }
      (merge pool {
        stx-reserve: (+ (get stx-reserve pool) stx-amount),
        total-lp-tokens: (+ (get total-lp-tokens pool) lp-amount)
      })
    )
    (map-set lp-balances
      { pool-id: pool-id, provider: tx-sender }
      { lp-tokens: (+ (get lp-tokens existing-lp) lp-amount) }
    )
    (ok lp-amount)
  )
)

;; Burn LP tokens and withdraw proportional STX
(define-public (remove-liquidity
    (pool-id uint)
    (lp-amount uint)
    (min-stx-out uint))
  (let
    (
      (pool (unwrap! (get-pool pool-id) ERR-POOL-NOT-FOUND))
      (lp-entry (unwrap! (map-get? lp-balances { pool-id: pool-id, provider: tx-sender })
                   ERR-INSUFFICIENT-BALANCE))
      (user-lp (get lp-tokens lp-entry))
      (total-lp (get total-lp-tokens pool))
      (stx-out (/ (* lp-amount (get stx-reserve pool)) total-lp))
    )
    (asserts! (not (var-get bridge-paused)) ERR-BRIDGE-PAUSED)
    (asserts! (>= user-lp lp-amount) ERR-INSUFFICIENT-BALANCE)
    (asserts! (> lp-amount u0) ERR-ZERO-AMOUNT)
    (asserts! (>= stx-out min-stx-out) ERR-SLIPPAGE-EXCEEDED)
    (try! (send-stx-from-contract stx-out tx-sender))
    (map-set liquidity-pools
      { pool-id: pool-id }
      (merge pool {
        stx-reserve: (- (get stx-reserve pool) stx-out),
        total-lp-tokens: (- total-lp lp-amount)
      })
    )
    (map-set lp-balances
      { pool-id: pool-id, provider: tx-sender }
      { lp-tokens: (- user-lp lp-amount) }
    )
    (ok stx-out)
  )
)

;; ============================================================
;; INSCRIPTION BRIDGING
;; ============================================================

;; Called by a registered relayer to attest that an inscription
;; has been locked in a Bitcoin escrow and mint its synthetic derivative
(define-public (bridge-inscription
    (inscription-id (string-ascii 80))
    (sat-ordinal uint)
    (content-type (string-ascii 64))
    (owner principal)
    (pool-id uint))
  (let
    (
      (pool (unwrap! (get-pool pool-id) ERR-POOL-NOT-FOUND))
      (synth-id (var-get next-synthetic-id))
      (oracle-price (try! (get-oracle-price (get inscription-type pool))))
      (relayer-entry (unwrap! (map-get? relayers { relayer: tx-sender }) ERR-NOT-AUTHORIZED))
    )
    (asserts! (get is-active relayer-entry) ERR-NOT-AUTHORIZED)
    (asserts! (not (var-get bridge-paused)) ERR-BRIDGE-PAUSED)
    (asserts! (get is-active pool) ERR-POOL-NOT-FOUND)
    (asserts! (is-none (map-get? inscriptions { inscription-id: inscription-id })) ERR-INSCRIPTION-EXISTS)
    (asserts! (> (len inscription-id) u0) ERR-INVALID-INSCRIPTION)
    (asserts! (< synth-id MAX-SYNTHETIC-SUPPLY) ERR-MAX-SUPPLY-REACHED)
    ;; Register the inscription
    (map-set inscriptions
      { inscription-id: inscription-id }
      {
        owner: owner,
        sat-ordinal: sat-ordinal,
        content-type: content-type,
        synthetic-token-id: (some synth-id),
        bridged-at-block: stacks-block-height,
        is-active: true,
        relayer: tx-sender
      }
    )
    ;; Mint the synthetic NFT derivative
    (map-set synthetic-nfts
      { token-id: synth-id }
      {
        inscription-id: inscription-id,
        owner: owner,
        pool-id: pool-id,
        minted-at-block: stacks-block-height,
        face-value: oracle-price,
        is-redeemable: true
      }
    )
    ;; Update pool synthetic reserve count
    (map-set liquidity-pools
      { pool-id: pool-id }
      (merge pool {
        synthetic-reserve: (+ (get synthetic-reserve pool) u1)
      })
    )
    ;; Update relayer lifetime stats
    (map-set relayers
      { relayer: tx-sender }
      (merge relayer-entry { total-bridged: (+ (get total-bridged relayer-entry) u1) })
    )
    (var-set next-synthetic-id (+ synth-id u1))
    (var-set total-inscriptions-bridged (+ (var-get total-inscriptions-bridged) u1))
    (ok synth-id)
  )
)

;; ============================================================
;; SYNTHETIC NFT TRANSFERS
;; ============================================================

;; Transfer ownership of a synthetic NFT derivative to another principal
(define-public (transfer-synthetic
    (token-id uint)
    (recipient principal))
  (let
    (
      (nft-data (unwrap! (map-get? synthetic-nfts { token-id: token-id }) ERR-INSCRIPTION-NOT-FOUND))
    )
    (asserts! (is-eq tx-sender (get owner nft-data)) ERR-NOT-NFT-OWNER)
    (asserts! (not (is-eq tx-sender recipient)) ERR-NOT-AUTHORIZED)
    (map-set synthetic-nfts
      { token-id: token-id }
      (merge nft-data { owner: recipient })
    )
    ;; Keep inscription ownership in sync
    (match (map-get? inscriptions { inscription-id: (get inscription-id nft-data) })
      insc (map-set inscriptions
              { inscription-id: (get inscription-id nft-data) }
              (merge insc { owner: recipient }))
      false
    )
    (ok true)
  )
)

;; ============================================================
;; AMM SWAPS
;; ============================================================

;; Deposit STX and receive synthetic exposure value based on AMM price
(define-public (swap-stx-for-synthetic
    (pool-id uint)
    (stx-in uint)
    (min-out uint))
  (let
    (
      (pool (unwrap! (get-pool pool-id) ERR-POOL-NOT-FOUND))
      (stx-reserve (get stx-reserve pool))
      (synth-reserve-value
        (* (get synthetic-reserve pool)
           (try! (get-oracle-price (get inscription-type pool)))))
      (amount-out (get-output-amount stx-in stx-reserve synth-reserve-value (get swap-fee pool)))
      (protocol-cut (/ (* amount-out (var-get protocol-fee-rate)) FEE-DENOMINATOR))
      (net-out (- amount-out protocol-cut))
      (existing-fees (default-to { accumulated-stx: u0 } (map-get? protocol-fees { pool-id: pool-id })))
    )
    (asserts! (not (var-get bridge-paused)) ERR-BRIDGE-PAUSED)
    (asserts! (get is-active pool) ERR-POOL-NOT-FOUND)
    (asserts! (> stx-in u0) ERR-ZERO-AMOUNT)
    (asserts! (>= net-out min-out) ERR-SLIPPAGE-EXCEEDED)
    (asserts! (> synth-reserve-value u0) ERR-INSUFFICIENT-LIQUIDITY)
    (try! (transfer-stx-to-contract stx-in tx-sender))
    ;; Credit user with synthetic exposure in microSTX terms
    (let ((cur-bal (default-to { balance: u0 } (map-get? user-stx-balances { user: tx-sender }))))
      (map-set user-stx-balances { user: tx-sender } { balance: (+ (get balance cur-bal) net-out) })
    )
    (map-set liquidity-pools
      { pool-id: pool-id }
      (merge pool {
        stx-reserve: (+ stx-reserve stx-in),
        cumulative-volume: (+ (get cumulative-volume pool) stx-in)
      })
    )
    (map-set protocol-fees
      { pool-id: pool-id }
      { accumulated-stx: (+ (get accumulated-stx existing-fees) protocol-cut) }
    )
    (ok net-out)
  )
)

;; Redeem synthetic exposure for STX via the AMM
(define-public (swap-synthetic-for-stx
    (pool-id uint)
    (synthetic-value-in uint)
    (min-stx-out uint))
  (let
    (
      (pool (unwrap! (get-pool pool-id) ERR-POOL-NOT-FOUND))
      (user-bal (unwrap! (map-get? user-stx-balances { user: tx-sender }) ERR-INSUFFICIENT-BALANCE))
      (stx-reserve (get stx-reserve pool))
      (synth-reserve-value
        (* (get synthetic-reserve pool)
           (try! (get-oracle-price (get inscription-type pool)))))
      (stx-out (get-output-amount synthetic-value-in synth-reserve-value stx-reserve (get swap-fee pool)))
      (protocol-cut (/ (* stx-out (var-get protocol-fee-rate)) FEE-DENOMINATOR))
      (net-stx-out (- stx-out protocol-cut))
      (existing-fees (default-to { accumulated-stx: u0 } (map-get? protocol-fees { pool-id: pool-id })))
    )
    (asserts! (not (var-get bridge-paused)) ERR-BRIDGE-PAUSED)
    (asserts! (get is-active pool) ERR-POOL-NOT-FOUND)
    (asserts! (> synthetic-value-in u0) ERR-ZERO-AMOUNT)
    (asserts! (>= (get balance user-bal) synthetic-value-in) ERR-INSUFFICIENT-BALANCE)
    (asserts! (>= net-stx-out min-stx-out) ERR-SLIPPAGE-EXCEEDED)
    (asserts! (>= stx-reserve net-stx-out) ERR-INSUFFICIENT-LIQUIDITY)
    ;; Burn synthetic exposure balance
    (map-set user-stx-balances
      { user: tx-sender }
      { balance: (- (get balance user-bal) synthetic-value-in) }
    )
    (try! (send-stx-from-contract net-stx-out tx-sender))
    (map-set liquidity-pools
      { pool-id: pool-id }
      (merge pool {
        stx-reserve: (- stx-reserve net-stx-out),
        cumulative-volume: (+ (get cumulative-volume pool) net-stx-out)
      })
    )
    (map-set protocol-fees
      { pool-id: pool-id }
      { accumulated-stx: (+ (get accumulated-stx existing-fees) protocol-cut) }
    )
    (ok net-stx-out)
  )
)

;; ============================================================
;; INSCRIPTION WITHDRAWAL (UNBRIDGE)
;; ============================================================

;; NFT holder initiates withdrawal of their inscription back to Bitcoin
(define-public (request-withdrawal
    (inscription-id (string-ascii 80))
    (token-id uint))
  (let
    (
      (insc (unwrap! (map-get? inscriptions { inscription-id: inscription-id }) ERR-INSCRIPTION-NOT-FOUND))
      (nft (unwrap! (map-get? synthetic-nfts { token-id: token-id }) ERR-INSCRIPTION-NOT-FOUND))
    )
    (asserts! (not (var-get bridge-paused)) ERR-BRIDGE-PAUSED)
    (asserts! (is-eq tx-sender (get owner insc)) ERR-NOT-NFT-OWNER)
    (asserts! (is-eq tx-sender (get owner nft)) ERR-NOT-NFT-OWNER)
    (asserts! (is-eq (get inscription-id nft) inscription-id) ERR-INVALID-INSCRIPTION)
    (asserts! (get is-active insc) ERR-INSCRIPTION-NOT-FOUND)
    (asserts! (get is-redeemable nft) ERR-INSCRIPTION-NOT-FOUND)
    (asserts! (is-none (map-get? withdrawal-requests { inscription-id: inscription-id, requester: tx-sender }))
              ERR-WITHDRAWAL-PENDING)
    (map-set withdrawal-requests
      { inscription-id: inscription-id, requester: tx-sender }
      {
        requested-at-block: stacks-block-height,
        synthetic-token-id: token-id,
        is-processed: false
      }
    )
    ;; Deactivate inscription during cooldown period
    (map-set inscriptions
      { inscription-id: inscription-id }
      (merge insc { is-active: false })
    )
    (ok true)
  )
)

;; Relayer confirms Bitcoin delivery and completes the withdrawal
(define-public (finalize-withdrawal
    (inscription-id (string-ascii 80))
    (requester principal))
  (let
    (
      (req (unwrap! (map-get? withdrawal-requests
                      { inscription-id: inscription-id, requester: requester })
                    ERR-WITHDRAWAL-PENDING))
      (nft (unwrap! (map-get? synthetic-nfts { token-id: (get synthetic-token-id req) })
                    ERR-INSCRIPTION-NOT-FOUND))
      (pool (unwrap! (get-pool (get pool-id nft)) ERR-POOL-NOT-FOUND))
      (relayer-entry (unwrap! (map-get? relayers { relayer: tx-sender }) ERR-NOT-AUTHORIZED))
    )
    (asserts! (get is-active relayer-entry) ERR-NOT-AUTHORIZED)
    (asserts! (not (get is-processed req)) ERR-WITHDRAWAL-PENDING)
    (asserts! (>= stacks-block-height (+ (get requested-at-block req) WITHDRAWAL-COOLDOWN))
              ERR-COOLDOWN-ACTIVE)
    ;; Mark withdrawal as complete
    (map-set withdrawal-requests
      { inscription-id: inscription-id, requester: requester }
      (merge req { is-processed: true })
    )
    ;; Burn the synthetic NFT derivative
    (map-set synthetic-nfts
      { token-id: (get synthetic-token-id req) }
      (merge nft { is-redeemable: false })
    )
    ;; Decrement pool synthetic reserve
    (map-set liquidity-pools
      { pool-id: (get pool-id nft) }
      (merge pool {
        synthetic-reserve: (if (> (get synthetic-reserve pool) u0)
                             (- (get synthetic-reserve pool) u1)
                             u0)
      })
    )
    (ok true)
  )
)

;; ============================================================
;; PROTOCOL FEE COLLECTION
;; ============================================================

;; Owner sweeps accumulated protocol fees from a pool to the treasury
(define-public (collect-protocol-fees (pool-id uint))
  (let
    (
      (fees (unwrap! (map-get? protocol-fees { pool-id: pool-id }) ERR-POOL-NOT-FOUND))
      (amount (get accumulated-stx fees))
      (treasury (var-get treasury-address))
    )
    (asserts! (is-owner) ERR-NOT-AUTHORIZED)
    (asserts! (> amount u0) ERR-ZERO-AMOUNT)
    (try! (send-stx-from-contract amount treasury))
    (map-set protocol-fees { pool-id: pool-id } { accumulated-stx: u0 })
    (ok amount)
  )
)

;; ============================================================
;; ADMIN FUNCTIONS
;; ============================================================

(define-public (set-bridge-paused (paused bool))
  (begin
    (asserts! (is-owner) ERR-NOT-AUTHORIZED)
    (var-set bridge-paused paused)
    (ok true)
  )
)

(define-public (set-treasury (new-treasury principal))
  (begin
    (asserts! (is-owner) ERR-NOT-AUTHORIZED)
    (var-set treasury-address new-treasury)
    (ok true)
  )
)

(define-public (set-protocol-fee-rate (new-rate uint))
  (begin
    (asserts! (is-owner) ERR-NOT-AUTHORIZED)
    (asserts! (<= new-rate u200) ERR-NOT-AUTHORIZED)  ;; cap at 2%
    (var-set protocol-fee-rate new-rate)
    (ok true)
  )
)

(define-public (deactivate-pool (pool-id uint))
  (let ((pool (unwrap! (get-pool pool-id) ERR-POOL-NOT-FOUND)))
    (asserts! (is-owner) ERR-NOT-AUTHORIZED)
    (map-set liquidity-pools { pool-id: pool-id } (merge pool { is-active: false }))
    (ok true)
  )
)

;; ============================================================
;; READ-ONLY VIEWS
;; ============================================================

(define-read-only (get-inscription (inscription-id (string-ascii 80)))
  (map-get? inscriptions { inscription-id: inscription-id })
)

(define-read-only (get-synthetic-nft (token-id uint))
  (map-get? synthetic-nfts { token-id: token-id })
)

(define-read-only (get-pool-info (pool-id uint))
  (map-get? liquidity-pools { pool-id: pool-id })
)

(define-read-only (get-lp-balance (pool-id uint) (provider principal))
  (default-to { lp-tokens: u0 }
    (map-get? lp-balances { pool-id: pool-id, provider: provider }))
)

(define-read-only (get-user-synthetic-balance (user principal))
  (default-to { balance: u0 }
    (map-get? user-stx-balances { user: user }))
)

(define-read-only (get-relayer-info (relayer principal))
  (map-get? relayers { relayer: relayer })
)

(define-read-only (get-withdrawal-request (inscription-id (string-ascii 80)) (requester principal))
  (map-get? withdrawal-requests { inscription-id: inscription-id, requester: requester })
)

(define-read-only (get-accumulated-protocol-fees (pool-id uint))
  (default-to { accumulated-stx: u0 }
    (map-get? protocol-fees { pool-id: pool-id }))
)

;; Quote how much synthetic value you receive for a given STX input
(define-read-only (quote-stx-to-synthetic (pool-id uint) (stx-in uint))
  (match (get-pool pool-id)
    pool (let ((oracle-result (get-oracle-price (get inscription-type pool))))
           (match oracle-result
             price (ok (get-output-amount stx-in
                          (get stx-reserve pool)
                          (* (get synthetic-reserve pool) price)
                          (get swap-fee pool)))
             e (err e)
           )
         )
    ERR-POOL-NOT-FOUND
  )
)

;; Quote how much STX you receive for a given synthetic value input
(define-read-only (quote-synthetic-to-stx (pool-id uint) (synthetic-value-in uint))
  (match (get-pool pool-id)
    pool (let ((oracle-result (get-oracle-price (get inscription-type pool))))
           (match oracle-result
             price (ok (get-output-amount synthetic-value-in
                          (* (get synthetic-reserve pool) price)
                          (get stx-reserve pool)
                          (get swap-fee pool)))
             e (err e)
           )
         )
    ERR-POOL-NOT-FOUND
  )
)

;; Global protocol statistics snapshot
(define-read-only (get-bridge-stats)
  {
    total-pools: (var-get total-pools),
    total-inscriptions-bridged: (var-get total-inscriptions-bridged),
    bridge-paused: (var-get bridge-paused),
    next-synthetic-id: (var-get next-synthetic-id),
    current-block: stacks-block-height
  }
)
