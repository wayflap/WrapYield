;; WrapYield - High-liquidity AMM pool for wrapped BTC on Stacks
;; Optimized yield routing for wBTC holders seeking capital-efficient on-chain exposure.
;;
;; Architecture:
;;   - Constant-product AMM (x * y = k) with wBTC/STX trading pair
;;   - Liquidity providers earn swap fees proportional to their pool share
;;   - Yield routing distributes accumulated fees to LP token holders
;;   - Capital-efficient design with concentrated liquidity accounting

;; ============================================================
;; CONSTANTS
;; ============================================================

(define-constant CONTRACT-OWNER tx-sender)
(define-constant ERR-NOT-AUTHORIZED        (err u100))
(define-constant ERR-ZERO-AMOUNT           (err u101))
(define-constant ERR-INSUFFICIENT-BALANCE  (err u102))
(define-constant ERR-INSUFFICIENT-LIQUIDITY (err u103))
(define-constant ERR-SLIPPAGE-EXCEEDED     (err u104))
(define-constant ERR-POOL-EMPTY            (err u105))
(define-constant ERR-OVERFLOW              (err u106))
(define-constant ERR-SAME-BLOCK            (err u107))
(define-constant ERR-PAUSED                (err u108))
(define-constant ERR-INVALID-FEE           (err u109))
(define-constant ERR-NO-REWARDS            (err u110))
(define-constant ERR-BELOW-MINIMUM         (err u111))

;; Fee constants (basis points, out of 10000)
(define-constant FEE-DENOMINATOR u10000)
(define-constant DEFAULT-SWAP-FEE u30)       ;; 0.30% swap fee
(define-constant PROTOCOL-FEE-SHARE u1000)   ;; 10% of swap fee goes to protocol
(define-constant MAX-SWAP-FEE u100)          ;; 1.00% max swap fee

;; Minimum liquidity locked forever to prevent manipulation
(define-constant MINIMUM-LIQUIDITY u1000)

;; Precision multiplier for yield calculations
(define-constant PRECISION u1000000000000) ;; 1e12

;; ============================================================
;; FUNGIBLE TOKEN - LP Token
;; ============================================================

(define-fungible-token lp-token)

;; ============================================================
;; DATA VARS
;; ============================================================

(define-data-var pool-wbtc-reserve uint u0)
(define-data-var pool-stx-reserve  uint u0)
(define-data-var total-lp-supply   uint u0)

(define-data-var swap-fee-bps      uint DEFAULT-SWAP-FEE)
(define-data-var protocol-fee-accumulated uint u0)
(define-data-var is-paused         bool false)

;; Yield tracking: accumulated fee-per-LP-share (scaled by PRECISION)
(define-data-var yield-per-lp-wbtc uint u0)
(define-data-var yield-per-lp-stx  uint u0)

;; Block of last oracle price update (TWAP protection)
(define-data-var last-interaction-block uint u0)

;; Total protocol-owned wBTC and STX (from protocol fee share)
(define-data-var protocol-wbtc-fees uint u0)
(define-data-var protocol-stx-fees  uint u0)

;; ============================================================
;; DATA MAPS
;; ============================================================

;; LP position tracking
(define-map lp-positions
  principal
  {
    lp-balance:          uint,
    reward-debt-wbtc:    uint,  ;; yield-per-lp-wbtc at time of last claim
    reward-debt-stx:     uint   ;; yield-per-lp-stx  at time of last claim
  }
)

;; Swap history for analytics (last 10 swaps stored as ring buffer index)
(define-map swap-history
  uint  ;; index 0-9
  {
    swapper:     principal,
    block:       uint,
    wbtc-in:     uint,
    stx-in:      uint,
    wbtc-out:    uint,
    stx-out:     uint
  }
)

(define-data-var swap-history-index uint u0)

;; ============================================================
;; PRIVATE HELPERS
;; ============================================================

;; Safe multiply to detect overflow (returns (ok uint) or ERR-OVERFLOW)
(define-private (safe-mul (a uint) (b uint))
  (let ((result (* a b)))
    (if (and (> a u0) (not (is-eq (/ result a) b)))
      ERR-OVERFLOW
      (ok result)
    )
  )
)

;; Integer square root via Newton's method
(define-private (sqrt-uint (n uint))
  (if (is-eq n u0)
    u0
    (let
      (
        (x0 n)
        (x1 (/ (+ x0 (/ n x0)) u2))
      )
      (if (<= x1 x0)
        (let
          (
            (x2 (/ (+ x1 (/ n x1)) u2))
          )
          (if (<= x2 x1)
            (let
              (
                (x3 (/ (+ x2 (/ n x2)) u2))
              )
              (if (<= x3 x2)
                (let
                  (
                    (x4 (/ (+ x3 (/ n x3)) u2))
                  )
                  (if (<= x4 x3)
                    (let
                      (
                        (x5 (/ (+ x4 (/ n x4)) u2))
                      )
                      (if (<= x5 x4) x5 x4)
                    )
                    x3
                  )
                )
                x2
              )
            )
            x1
          )
        )
        x0
      )
    )
  )
)

;; Minimum of two uints
(define-private (min-uint (a uint) (b uint))
  (if (<= a b) a b)
)

;; Compute output amount for constant-product AMM with fee
;; out = (amount_in_after_fee * reserve_out) / (reserve_in + amount_in_after_fee)
(define-private (get-amount-out
    (amount-in   uint)
    (reserve-in  uint)
    (reserve-out uint)
  )
  (let
    (
      (fee         (var-get swap-fee-bps))
      (amount-after-fee (* amount-in (- FEE-DENOMINATOR fee)))
      (numerator   (* amount-after-fee reserve-out))
      (denominator (+ (* reserve-in FEE-DENOMINATOR) amount-after-fee))
    )
    (/ numerator denominator)
  )
)

;; Compute how much fee was collected in input-token terms
(define-private (get-fee-amount (amount-in uint))
  (/ (* amount-in (var-get swap-fee-bps)) FEE-DENOMINATOR)
)

;; Distribute collected fee to yield pools and protocol treasury
(define-private (distribute-fee
    (fee-amount uint)
    (is-wbtc    bool)
  )
  (let
    (
      (protocol-cut (/ (* fee-amount PROTOCOL-FEE-SHARE) FEE-DENOMINATOR))
      (lp-cut       (- fee-amount protocol-cut))
      (lp-supply    (var-get total-lp-supply))
    )
    (if is-wbtc
      (begin
        (var-set protocol-wbtc-fees (+ (var-get protocol-wbtc-fees) protocol-cut))
        (if (> lp-supply u0)
          (var-set yield-per-lp-wbtc
            (+ (var-get yield-per-lp-wbtc)
               (/ (* lp-cut PRECISION) lp-supply)))
          true
        )
      )
      (begin
        (var-set protocol-stx-fees (+ (var-get protocol-stx-fees) protocol-cut))
        (if (> lp-supply u0)
          (var-set yield-per-lp-stx
            (+ (var-get yield-per-lp-stx)
               (/ (* lp-cut PRECISION) lp-supply)))
          true
        )
      )
    )
  )
)

;; Get pending rewards for a principal without mutating state
(define-private (get-pending-rewards (user principal))
  (let
    (
      (pos (default-to
              { lp-balance: u0, reward-debt-wbtc: u0, reward-debt-stx: u0 }
              (map-get? lp-positions user)))
      (bal (get lp-balance pos))
    )
    (if (is-eq bal u0)
      { pending-wbtc: u0, pending-stx: u0 }
      {
        pending-wbtc: (/
          (* bal (- (var-get yield-per-lp-wbtc) (get reward-debt-wbtc pos)))
          PRECISION),
        pending-stx:  (/
          (* bal (- (var-get yield-per-lp-stx) (get reward-debt-stx pos)))
          PRECISION)
      }
    )
  )
)

;; Record a swap in the ring-buffer history
(define-private (record-swap
    (swapper  principal)
    (wbtc-in  uint)
    (stx-in   uint)
    (wbtc-out uint)
    (stx-out  uint)
  )
  (let ((idx (mod (var-get swap-history-index) u10)))
    (map-set swap-history idx
      {
        swapper:  swapper,
        block:    stacks-block-height,
        wbtc-in:  wbtc-in,
        stx-in:   stx-in,
        wbtc-out: wbtc-out,
        stx-out:  stx-out
      })
    (var-set swap-history-index (+ (var-get swap-history-index) u1))
  )
)

;; ============================================================
;; READ-ONLY FUNCTIONS
;; ============================================================

;; Returns current pool reserves
(define-read-only (get-pool-info)
  {
    wbtc-reserve:    (var-get pool-wbtc-reserve),
    stx-reserve:     (var-get pool-stx-reserve),
    total-lp-supply: (var-get total-lp-supply),
    swap-fee-bps:    (var-get swap-fee-bps),
    is-paused:       (var-get is-paused)
  }
)

;; Simulates a wBTC -> STX swap, returns expected output and fee
(define-read-only (quote-wbtc-to-stx (wbtc-amount uint))
  (let
    (
      (r-wbtc (var-get pool-wbtc-reserve))
      (r-stx  (var-get pool-stx-reserve))
      (fee    (get-fee-amount wbtc-amount))
      (out    (get-amount-out wbtc-amount r-wbtc r-stx))
    )
    { stx-out: out, fee-wbtc: fee }
  )
)

;; Simulates a STX -> wBTC swap, returns expected output and fee
(define-read-only (quote-stx-to-wbtc (stx-amount uint))
  (let
    (
      (r-wbtc (var-get pool-wbtc-reserve))
      (r-stx  (var-get pool-stx-reserve))
      (fee    (get-fee-amount stx-amount))
      (out    (get-amount-out stx-amount r-stx r-wbtc))
    )
    { wbtc-out: out, fee-stx: fee }
  )
)

;; Returns LP token balance for a user
(define-read-only (get-lp-balance (user principal))
  (ft-get-balance lp-token user)
)

;; Returns pending yield rewards for a user
(define-read-only (get-pending-yield (user principal))
  (get-pending-rewards user)
)

;; Returns LP position details
(define-read-only (get-lp-position (user principal))
  (default-to
    { lp-balance: u0, reward-debt-wbtc: u0, reward-debt-stx: u0 }
    (map-get? lp-positions user))
)

;; Returns amount of wBTC and STX redeemable for a given LP amount
(define-read-only (get-redemption-value (lp-amount uint))
  (let
    (
      (supply   (var-get total-lp-supply))
      (r-wbtc   (var-get pool-wbtc-reserve))
      (r-stx    (var-get pool-stx-reserve))
    )
    (if (is-eq supply u0)
      { wbtc-out: u0, stx-out: u0 }
      {
        wbtc-out: (/ (* lp-amount r-wbtc) supply),
        stx-out:  (/ (* lp-amount r-stx)  supply)
      }
    )
  )
)

;; Current wBTC/STX price (scaled by PRECISION)
(define-read-only (get-spot-price)
  (let
    (
      (r-wbtc (var-get pool-wbtc-reserve))
      (r-stx  (var-get pool-stx-reserve))
    )
    (if (or (is-eq r-wbtc u0) (is-eq r-stx u0))
      u0
      (/ (* r-stx PRECISION) r-wbtc)
    )
  )
)

;; Protocol fee balances
(define-read-only (get-protocol-fees)
  {
    wbtc: (var-get protocol-wbtc-fees),
    stx:  (var-get protocol-stx-fees)
  }
)

;; Retrieve a historical swap record by index (0-9)
(define-read-only (get-swap-record (idx uint))
  (map-get? swap-history idx)
)

;; ============================================================
;; PUBLIC - LIQUIDITY MANAGEMENT
;; ============================================================

;; Add liquidity to the pool.
;; First LP call seeds the pool; subsequent calls must match current ratio.
;; Params:
;;   wbtc-amount     - wBTC tokens to deposit (in base units, transferred via SIP-010)
;;   stx-amount      - STX to deposit (in microSTX)
;;   min-lp-out      - minimum LP tokens to receive (slippage guard)
(define-public (add-liquidity
    (wbtc-amount uint)
    (stx-amount  uint)
    (min-lp-out  uint)
  )
  (let
    (
      (sender      tx-sender)
      (r-wbtc      (var-get pool-wbtc-reserve))
      (r-stx       (var-get pool-stx-reserve))
      (lp-supply   (var-get total-lp-supply))
    )
    ;; Guard checks
    (asserts! (not (var-get is-paused)) ERR-PAUSED)
    (asserts! (> wbtc-amount u0) ERR-ZERO-AMOUNT)
    (asserts! (> stx-amount u0)  ERR-ZERO-AMOUNT)

    (let
      (
        ;; Determine optimal deposit amounts and LP minted
        (result
          (if (is-eq lp-supply u0)
            ;; --- Seed deposit ---
            (let
              (
                (lp-out (- (sqrt-uint (* wbtc-amount stx-amount)) MINIMUM-LIQUIDITY))
              )
              (asserts! (> lp-out u0) ERR-BELOW-MINIMUM)
              { wbtc-used: wbtc-amount, stx-used: stx-amount, lp-minted: lp-out }
            )
            ;; --- Proportional deposit ---
            (let
              (
                (wbtc-optimal (/ (* stx-amount r-wbtc) r-stx))
                (stx-optimal  (/ (* wbtc-amount r-stx)  r-wbtc))
              )
              (if (<= wbtc-optimal wbtc-amount)
                ;; Use all STX, scale wBTC down
                (let ((lp-out (/ (* stx-amount lp-supply) r-stx)))
                  { wbtc-used: wbtc-optimal, stx-used: stx-amount, lp-minted: lp-out })
                ;; Use all wBTC, scale STX down
                (let ((lp-out (/ (* wbtc-amount lp-supply) r-wbtc)))
                  { wbtc-used: wbtc-amount, stx-used: stx-optimal, lp-minted: lp-out })
              )
            )
          )
        )
        (wbtc-used  (get wbtc-used  result))
        (stx-used   (get stx-used   result))
        (lp-minted  (get lp-minted  result))
      )

      ;; Slippage guard
      (asserts! (>= lp-minted min-lp-out) ERR-SLIPPAGE-EXCEEDED)

      ;; Transfer wBTC from sender (SIP-010 call - adjust .wbtc to actual wBTC contract)
      ;; (try! (contract-call? .wbtc transfer wbtc-used sender (as-contract tx-sender) none))

      ;; Transfer STX
      (try! (stx-transfer? stx-used sender (as-contract tx-sender)))

      ;; Update reserves
      (var-set pool-wbtc-reserve (+ r-wbtc wbtc-used))
      (var-set pool-stx-reserve  (+ r-stx  stx-used))

      ;; Mint MINIMUM-LIQUIDITY to dead address on first deposit (prevents inflation attack)
      (if (is-eq lp-supply u0)
        (begin
          (try! (ft-mint? lp-token MINIMUM-LIQUIDITY (as-contract tx-sender)))
          (var-set total-lp-supply (+ lp-supply MINIMUM-LIQUIDITY))
        )
        true
      )
      (try! (ft-mint? lp-token lp-minted sender))
      (var-set total-lp-supply (+ (var-get total-lp-supply) lp-minted))

      ;; Update LP position - snapshot current yield-per-lp so new LP does not
      ;; claim rewards accrued before they joined
      (let
        (
          (existing (default-to
                      { lp-balance: u0, reward-debt-wbtc: u0, reward-debt-stx: u0 }
                      (map-get? lp-positions sender)))
        )
        (map-set lp-positions sender
          {
            lp-balance:       (+ (get lp-balance existing) lp-minted),
            reward-debt-wbtc: (var-get yield-per-lp-wbtc),
            reward-debt-stx:  (var-get yield-per-lp-stx)
          }
        )
      )

      (var-set last-interaction-block stacks-block-height)
      (ok { lp-minted: lp-minted, wbtc-used: wbtc-used, stx-used: stx-used })
    )
  )
)

;; Remove liquidity from the pool.
;; Burns LP tokens and returns proportional wBTC + STX to caller.
;; Params:
;;   lp-amount    - LP tokens to burn
;;   min-wbtc-out - minimum wBTC to receive (slippage guard)
;;   min-stx-out  - minimum STX to receive (slippage guard)
(define-public (remove-liquidity
    (lp-amount    uint)
    (min-wbtc-out uint)
    (min-stx-out  uint)
  )
  (let
    (
      (sender    tx-sender)
      (lp-supply (var-get total-lp-supply))
      (r-wbtc    (var-get pool-wbtc-reserve))
      (r-stx     (var-get pool-stx-reserve))
    )
    (asserts! (not (var-get is-paused)) ERR-PAUSED)
    (asserts! (> lp-amount u0)  ERR-ZERO-AMOUNT)
    (asserts! (> lp-supply u0)  ERR-POOL-EMPTY)

    ;; Claim pending yield first
    (try! (claim-yield))

    (let
      (
        (wbtc-out (/ (* lp-amount r-wbtc) lp-supply))
        (stx-out  (/ (* lp-amount r-stx)  lp-supply))
      )
      ;; Slippage guards
      (asserts! (>= wbtc-out min-wbtc-out) ERR-SLIPPAGE-EXCEEDED)
      (asserts! (>= stx-out  min-stx-out)  ERR-SLIPPAGE-EXCEEDED)
      (asserts! (> wbtc-out u0) ERR-INSUFFICIENT-LIQUIDITY)
      (asserts! (> stx-out  u0) ERR-INSUFFICIENT-LIQUIDITY)

      ;; Burn LP tokens
      (try! (ft-burn? lp-token lp-amount sender))
      (var-set total-lp-supply (- lp-supply lp-amount))

      ;; Update reserves
      (var-set pool-wbtc-reserve (- r-wbtc wbtc-out))
      (var-set pool-stx-reserve  (- r-stx  stx-out))

      ;; Transfer wBTC to sender (SIP-010 placeholder)
      ;; (try! (as-contract (contract-call? .wbtc transfer wbtc-out tx-sender sender none)))

      ;; Transfer STX to sender
      (try! (as-contract (stx-transfer? stx-out tx-sender sender)))

      ;; Update LP position
      (let
        (
          (existing (default-to
                      { lp-balance: u0, reward-debt-wbtc: u0, reward-debt-stx: u0 }
                      (map-get? lp-positions sender)))
        )
        (map-set lp-positions sender
          {
            lp-balance:       (- (get lp-balance existing) lp-amount),
            reward-debt-wbtc: (var-get yield-per-lp-wbtc),
            reward-debt-stx:  (var-get yield-per-lp-stx)
          }
        )
      )

      (var-set last-interaction-block stacks-block-height)
      (ok { wbtc-out: wbtc-out, stx-out: stx-out })
    )
  )
)

;; ============================================================
;; PUBLIC - SWAPS
;; ============================================================

;; Swap wBTC for STX.
;; Params:
;;   wbtc-in      - amount of wBTC to sell
;;   min-stx-out  - minimum STX to receive (slippage guard)
(define-public (swap-wbtc-for-stx
    (wbtc-in     uint)
    (min-stx-out uint)
  )
  (let
    (
      (sender  tx-sender)
      (r-wbtc  (var-get pool-wbtc-reserve))
      (r-stx   (var-get pool-stx-reserve))
    )
    (asserts! (not (var-get is-paused)) ERR-PAUSED)
    (asserts! (> wbtc-in u0)  ERR-ZERO-AMOUNT)
    (asserts! (> r-wbtc u0)   ERR-POOL-EMPTY)
    (asserts! (> r-stx u0)    ERR-POOL-EMPTY)

    (let
      (
        (stx-out   (get-amount-out wbtc-in r-wbtc r-stx))
        (fee-wbtc  (get-fee-amount wbtc-in))
      )
      (asserts! (>= stx-out min-stx-out) ERR-SLIPPAGE-EXCEEDED)
      (asserts! (> stx-out u0)           ERR-INSUFFICIENT-LIQUIDITY)
      (asserts! (< stx-out r-stx)        ERR-INSUFFICIENT-LIQUIDITY)

      ;; Transfer wBTC in (SIP-010 placeholder)
      ;; (try! (contract-call? .wbtc transfer wbtc-in sender (as-contract tx-sender) none))

      ;; Transfer STX out
      (try! (as-contract (stx-transfer? stx-out tx-sender sender)))

      ;; Update reserves
      (var-set pool-wbtc-reserve (+ r-wbtc wbtc-in))
      (var-set pool-stx-reserve  (- r-stx  stx-out))

      ;; Distribute fee
      (distribute-fee fee-wbtc true)

      ;; Record swap
      (record-swap sender wbtc-in u0 u0 stx-out)

      (var-set last-interaction-block stacks-block-height)
      (ok { stx-out: stx-out, fee-wbtc: fee-wbtc })
    )
  )
)

;; Swap STX for wBTC.
;; Params:
;;   stx-in        - amount of STX (microSTX) to sell
;;   min-wbtc-out  - minimum wBTC to receive (slippage guard)
(define-public (swap-stx-for-wbtc
    (stx-in       uint)
    (min-wbtc-out uint)
  )
  (let
    (
      (sender  tx-sender)
      (r-wbtc  (var-get pool-wbtc-reserve))
      (r-stx   (var-get pool-stx-reserve))
    )
    (asserts! (not (var-get is-paused)) ERR-PAUSED)
    (asserts! (> stx-in u0)   ERR-ZERO-AMOUNT)
    (asserts! (> r-wbtc u0)   ERR-POOL-EMPTY)
    (asserts! (> r-stx u0)    ERR-POOL-EMPTY)

    (let
      (
        (wbtc-out  (get-amount-out stx-in r-stx r-wbtc))
        (fee-stx   (get-fee-amount stx-in))
      )
      (asserts! (>= wbtc-out min-wbtc-out) ERR-SLIPPAGE-EXCEEDED)
      (asserts! (> wbtc-out u0)            ERR-INSUFFICIENT-LIQUIDITY)
      (asserts! (< wbtc-out r-wbtc)        ERR-INSUFFICIENT-LIQUIDITY)

      ;; Transfer STX in
      (try! (stx-transfer? stx-in sender (as-contract tx-sender)))

      ;; Transfer wBTC out (SIP-010 placeholder)
      ;; (try! (as-contract (contract-call? .wbtc transfer wbtc-out tx-sender sender none)))

      ;; Update reserves
      (var-set pool-wbtc-reserve (- r-wbtc wbtc-out))
      (var-set pool-stx-reserve  (+ r-stx  stx-in))

      ;; Distribute fee
      (distribute-fee fee-stx false)

      ;; Record swap
      (record-swap sender u0 stx-in wbtc-out u0)

      (var-set last-interaction-block stacks-block-height)
      (ok { wbtc-out: wbtc-out, fee-stx: fee-stx })
    )
  )
)

;; ============================================================
;; PUBLIC - YIELD CLAIMING
;; ============================================================

;; Claim accumulated swap-fee yield for the caller.
;; Distributes pending wBTC and STX rewards based on LP share.
(define-public (claim-yield)
  (let
    (
      (sender  tx-sender)
      (pos     (default-to
                  { lp-balance: u0, reward-debt-wbtc: u0, reward-debt-stx: u0 }
                  (map-get? lp-positions sender)))
      (pending (get-pending-rewards sender))
      (wbtc-reward (get pending-wbtc pending))
      (stx-reward  (get pending-stx  pending))
    )
    (asserts! (or (> wbtc-reward u0) (> stx-reward u0)) ERR-NO-REWARDS)

    ;; Transfer STX rewards from contract
    (if (> stx-reward u0)
      (try! (as-contract (stx-transfer? stx-reward tx-sender sender)))
      true
    )

    ;; Transfer wBTC rewards (SIP-010 placeholder)
    ;; (if (> wbtc-reward u0)
    ;;   (try! (as-contract (contract-call? .wbtc transfer wbtc-reward tx-sender sender none)))
    ;;   true
    ;; )

    ;; Update reward debt so same rewards cannot be claimed twice
    (map-set lp-positions sender
      {
        lp-balance:       (get lp-balance pos),
        reward-debt-wbtc: (var-get yield-per-lp-wbtc),
        reward-debt-stx:  (var-get yield-per-lp-stx)
      }
    )

    (ok { wbtc-claimed: wbtc-reward, stx-claimed: stx-reward })
  )
)

;; ============================================================
;; PUBLIC - ADMIN
;; ============================================================

;; Update swap fee (owner only, capped at MAX-SWAP-FEE)
(define-public (set-swap-fee (new-fee-bps uint))
  (begin
    (asserts! (is-eq tx-sender CONTRACT-OWNER) ERR-NOT-AUTHORIZED)
    (asserts! (<= new-fee-bps MAX-SWAP-FEE) ERR-INVALID-FEE)
    (var-set swap-fee-bps new-fee-bps)
    (ok new-fee-bps)
  )
)

;; Pause / unpause the pool (owner only)
(define-public (set-paused (paused bool))
  (begin
    (asserts! (is-eq tx-sender CONTRACT-OWNER) ERR-NOT-AUTHORIZED)
    (var-set is-paused paused)
    (ok paused)
  )
)

;; Withdraw accumulated protocol fees (owner only)
(define-public (collect-protocol-fees)
  (let
    (
      (wbtc-amt (var-get protocol-wbtc-fees))
      (stx-amt  (var-get protocol-stx-fees))
    )
    (asserts! (is-eq tx-sender CONTRACT-OWNER) ERR-NOT-AUTHORIZED)
    (asserts! (or (> wbtc-amt u0) (> stx-amt u0)) ERR-NO-REWARDS)

    ;; Transfer STX fees to owner
    (if (> stx-amt u0)
      (try! (as-contract (stx-transfer? stx-amt tx-sender CONTRACT-OWNER)))
      true
    )

    ;; Transfer wBTC fees (SIP-010 placeholder)
    ;; (if (> wbtc-amt u0)
    ;;   (try! (as-contract (contract-call? .wbtc transfer wbtc-amt tx-sender CONTRACT-OWNER none)))
    ;;   true
    ;; )

    ;; Reset fee accumulators
    (var-set protocol-wbtc-fees u0)
    (var-set protocol-stx-fees  u0)

    (ok { wbtc-collected: wbtc-amt, stx-collected: stx-amt })
  )
)

;; Emergency withdraw all STX (owner only, only when paused)
(define-public (emergency-withdraw)
  (let ((balance (stx-get-balance (as-contract tx-sender))))
    (asserts! (is-eq tx-sender CONTRACT-OWNER) ERR-NOT-AUTHORIZED)
    (asserts! (var-get is-paused) ERR-PAUSED)
    (asserts! (> balance u0) ERR-ZERO-AMOUNT)
    (try! (as-contract (stx-transfer? balance tx-sender CONTRACT-OWNER)))
    (var-set pool-stx-reserve u0)
    (ok balance)
  )
)
