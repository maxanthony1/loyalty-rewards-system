;; Loyalty Points Contract
;; Cross-merchant loyalty program with interoperable reward points and flexible redemption options

;; Constants
(define-constant ERR_UNAUTHORIZED (err u100))
(define-constant ERR_INSUFFICIENT_BALANCE (err u101))
(define-constant ERR_MERCHANT_NOT_FOUND (err u102))
(define-constant ERR_INVALID_AMOUNT (err u103))
(define-constant ERR_MERCHANT_NOT_ACTIVE (err u104))
(define-constant ERR_CUSTOMER_NOT_FOUND (err u105))
(define-constant ERR_TIER_NOT_FOUND (err u106))
(define-constant ERR_INVALID_RATE (err u107))
(define-constant ERR_POINTS_EXPIRED (err u108))
(define-constant ERR_TRANSFER_FAILED (err u109))
(define-constant ERR_REDEMPTION_FAILED (err u110))

(define-constant CONTRACT_OWNER tx-sender)
(define-constant MAX_POINTS_PER_TRANSACTION u1000000)
(define-constant MIN_POINTS_TRANSFER u10)
(define-constant POINTS_EXPIRY_BLOCKS u525600) ;; ~1 year in blocks
(define-constant BASE_EARNING_RATE u100) ;; 1 point per 100 STX spent

;; Data structures
(define-map merchants
    principal
    {
        name: (string-ascii 100),
        category: (string-ascii 50),
        earning-rate: uint, ;; Points per STX spent
        redemption-rate: uint, ;; STX value per point
        is-active: bool,
        registration-block: uint,
        total-points-issued: uint,
        total-points-redeemed: uint,
        tier-multipliers: (list 4 uint) ;; Bronze, Silver, Gold, VIP multipliers
    }
)

(define-map customers
    principal
    {
        total-points: uint,
        available-points: uint,
        points-earned: uint,
        points-redeemed: uint,
        tier-level: uint, ;; 0=Bronze, 1=Silver, 2=Gold, 3=VIP
        tier-progress: uint,
        registration-block: uint,
        last-activity: uint,
        favorite-merchants: (list 10 principal),
        referral-count: uint
    }
)

(define-map point-balances
    {customer: principal, merchant: principal}
    {
        balance: uint,
        last-earned: uint,
        last-redeemed: uint,
        earned-total: uint,
        redeemed-total: uint,
        expiry-block: uint
    }
)

(define-map transactions
    uint
    {
        customer: principal,
        merchant: principal,
        transaction-type: (string-ascii 20), ;; "earn", "redeem", "transfer", "expire"
        points: uint,
        stx-amount: (optional uint),
        block-height: uint,
        description: (string-ascii 200),
        bonus-multiplier: uint
    }
)

(define-map tier-requirements
    uint
    {
        min-points: uint,
        benefits: (string-ascii 300),
        earning-multiplier: uint,
        redemption-bonus: uint,
        tier-name: (string-ascii 20)
    }
)

(define-map promotions
    uint
    {
        merchant: principal,
        promotion-type: (string-ascii 50),
        multiplier: uint,
        min-purchase: uint,
        max-points: uint,
        start-block: uint,
        end-block: uint,
        is-active: bool,
        description: (string-ascii 200)
    }
)

(define-map referral-rewards
    principal
    {
        referrer: principal,
        referred-by: (optional principal),
        referral-bonus: uint,
        referral-date: uint,
        status: (string-ascii 20)
    }
)

;; Data variables
(define-data-var next-transaction-id uint u1)
(define-data-var next-promotion-id uint u1)
(define-data-var total-merchants uint u0)
(define-data-var total-customers uint u0)
(define-data-var total-points-circulation uint u0)
(define-data-var network-fee-rate uint u1) ;; 1% network fee on redemptions
(define-data-var referral-bonus-points uint u500)
(define-data-var max-daily-earning uint u10000)

;; Private functions
(define-private (is-contract-owner)
    (is-eq tx-sender CONTRACT_OWNER)
)

(define-private (is-merchant-active (merchant principal))
    (match (map-get? merchants merchant)
        merchant-data (get is-active merchant-data)
        false
    )
)

(define-private (calculate-tier-multiplier (customer principal) (base-points uint))
    (match (map-get? customers customer)
        customer-data
            (match (map-get? tier-requirements (get tier-level customer-data))
                tier-data
                    (* base-points (get earning-multiplier tier-data))
                base-points
            )
        base-points
    )
)

(define-private (update-customer-tier (customer principal))
    (match (map-get? customers customer)
        customer-data
            (let (
                (current-points (get total-points customer-data))
                (current-tier (get tier-level customer-data))
                (new-tier (get-tier-for-points current-points))
            )
                (if (> new-tier current-tier)
                    (map-set customers customer (merge customer-data {tier-level: new-tier}))
                    true
                )
            )
        false
    )
)

(define-private (get-tier-for-points (total-points uint))
    (if (>= total-points u100000) u3  ;; VIP: 100k+ points
        (if (>= total-points u50000) u2   ;; Gold: 50k+ points
            (if (>= total-points u10000) u1   ;; Silver: 10k+ points
                u0  ;; Bronze: < 10k points
            )
        )
    )
)

(define-private (process-referral-bonus (customer principal))
    (match (map-get? referral-rewards customer)
        referral-data
            (match (get referred-by referral-data)
                referrer
                    (let (
                        (bonus-points (var-get referral-bonus-points))
                    )
                        ;; Award bonus to referrer
                        (match (map-get? customers referrer)
                            referrer-data
                                (begin
                                    (map-set customers referrer 
                                        (merge referrer-data {
                                            total-points: (+ (get total-points referrer-data) bonus-points),
                                            available-points: (+ (get available-points referrer-data) bonus-points),
                                            points-earned: (+ (get points-earned referrer-data) bonus-points)
                                        })
                                    )
                                    (map-set referral-rewards customer 
                                        (merge referral-data {status: "completed"})
                                    )
                                )
                            false
                        )
                    )
                false
            )
        false
    )
)

(define-private (record-transaction 
    (customer principal) 
    (merchant principal) 
    (tx-type (string-ascii 20)) 
    (points uint) 
    (stx-amount (optional uint)) 
    (description (string-ascii 200))
    (multiplier uint)
)
    (let (
        (tx-id (var-get next-transaction-id))
    )
        (map-set transactions tx-id {
            customer: customer,
            merchant: merchant,
            transaction-type: tx-type,
            points: points,
            stx-amount: stx-amount,
            block-height: block-height,
            description: description,
            bonus-multiplier: multiplier
        })
        (var-set next-transaction-id (+ tx-id u1))
        tx-id
    )
)

;; Public functions

;; Register a new merchant
(define-public (register-merchant 
    (name (string-ascii 100)) 
    (category (string-ascii 50)) 
    (earning-rate uint) 
    (redemption-rate uint)
)
    (begin
        (asserts! (> earning-rate u0) ERR_INVALID_RATE)
        (asserts! (> redemption-rate u0) ERR_INVALID_RATE)
        
        (map-set merchants tx-sender {
            name: name,
            category: category,
            earning-rate: earning-rate,
            redemption-rate: redemption-rate,
            is-active: true,
            registration-block: block-height,
            total-points-issued: u0,
            total-points-redeemed: u0,
            tier-multipliers: (list u100 u110 u125 u150) ;; Bronze, Silver, Gold, VIP (100%, 110%, 125%, 150%)
        })
        
        (var-set total-merchants (+ (var-get total-merchants) u1))
        (ok true)
    )
)

;; Register a new customer
(define-public (register-customer (referred-by (optional principal)))
    (begin
        (asserts! (is-none (map-get? customers tx-sender)) ERR_UNAUTHORIZED)
        
        (map-set customers tx-sender {
            total-points: u0,
            available-points: u0,
            points-earned: u0,
            points-redeemed: u0,
            tier-level: u0,
            tier-progress: u0,
            registration-block: block-height,
            last-activity: block-height,
            favorite-merchants: (list),
            referral-count: u0
        })
        
        ;; Process referral if provided
        (match referred-by
            referrer
                (begin
                    (map-set referral-rewards tx-sender {
                        referrer: tx-sender,
                        referred-by: (some referrer),
                        referral-bonus: (var-get referral-bonus-points),
                        referral-date: block-height,
                        status: "pending"
                    })
                    ;; Update referrer's count
                    (match (map-get? customers referrer)
                        referrer-data
                            (map-set customers referrer 
                                (merge referrer-data {referral-count: (+ (get referral-count referrer-data) u1)})
                            )
                        false
                    )
                )
            true
        )
        
        (var-set total-customers (+ (var-get total-customers) u1))
        (ok true)
    )
)

;; Earn points from a purchase
(define-public (earn-points (customer principal) (purchase-amount uint))
    (let (
        (merchant-data (unwrap! (map-get? merchants tx-sender) ERR_MERCHANT_NOT_FOUND))
        (customer-data (unwrap! (map-get? customers customer) ERR_CUSTOMER_NOT_FOUND))
        (base-points (/ purchase-amount (get earning-rate merchant-data)))
        (tier-bonus-points (calculate-tier-multiplier customer base-points))
        (final-points (- tier-bonus-points base-points))
        (total-points (+ base-points final-points))
    )
        (asserts! (get is-active merchant-data) ERR_MERCHANT_NOT_ACTIVE)
        (asserts! (> purchase-amount u0) ERR_INVALID_AMOUNT)
        (asserts! (<= total-points MAX_POINTS_PER_TRANSACTION) ERR_INVALID_AMOUNT)
        
        ;; Update customer balances
        (map-set customers customer (merge customer-data {
            total-points: (+ (get total-points customer-data) total-points),
            available-points: (+ (get available-points customer-data) total-points),
            points-earned: (+ (get points-earned customer-data) total-points),
            last-activity: block-height
        }))
        
        ;; Update merchant stats
        (map-set merchants tx-sender (merge merchant-data {
            total-points-issued: (+ (get total-points-issued merchant-data) total-points)
        }))
        
        ;; Update point balance for this merchant
        (let (
            (current-balance (default-to 
                {balance: u0, last-earned: u0, last-redeemed: u0, earned-total: u0, redeemed-total: u0, expiry-block: u0}
                (map-get? point-balances {customer: customer, merchant: tx-sender})
            ))
        )
            (map-set point-balances {customer: customer, merchant: tx-sender} 
                (merge current-balance {
                    balance: (+ (get balance current-balance) total-points),
                    last-earned: block-height,
                    earned-total: (+ (get earned-total current-balance) total-points),
                    expiry-block: (+ block-height POINTS_EXPIRY_BLOCKS)
                })
            )
        )
        
        ;; Update tier if applicable
        (update-customer-tier customer)
        
        ;; Process referral bonus if first purchase
        (if (is-eq (get points-earned customer-data) u0)
            (process-referral-bonus customer)
            true
        )
        
        ;; Record transaction
        (record-transaction customer tx-sender "earn" total-points (some purchase-amount) 
                          "Points earned from purchase" (/ tier-bonus-points base-points))
        
        (var-set total-points-circulation (+ (var-get total-points-circulation) total-points))
        (ok total-points)
    )
)

;; Redeem points for rewards
(define-public (redeem-points (customer principal) (points-to-redeem uint))
    (let (
        (merchant-data (unwrap! (map-get? merchants tx-sender) ERR_MERCHANT_NOT_FOUND))
        (customer-data (unwrap! (map-get? customers customer) ERR_CUSTOMER_NOT_FOUND))
        (redemption-value (* points-to-redeem (get redemption-rate merchant-data)))
        (network-fee (/ (* redemption-value (var-get network-fee-rate)) u100))
        (final-value (- redemption-value network-fee))
    )
        (asserts! (get is-active merchant-data) ERR_MERCHANT_NOT_ACTIVE)
        (asserts! (> points-to-redeem u0) ERR_INVALID_AMOUNT)
        (asserts! (>= (get available-points customer-data) points-to-redeem) ERR_INSUFFICIENT_BALANCE)
        
        ;; Update customer balances
        (map-set customers customer (merge customer-data {
            available-points: (- (get available-points customer-data) points-to-redeem),
            points-redeemed: (+ (get points-redeemed customer-data) points-to-redeem),
            last-activity: block-height
        }))
        
        ;; Update merchant stats
        (map-set merchants tx-sender (merge merchant-data {
            total-points-redeemed: (+ (get total-points-redeemed merchant-data) points-to-redeem)
        }))
        
        ;; Transfer STX value to customer
        (try! (stx-transfer? final-value (as-contract tx-sender) customer))
        
        ;; Record transaction
        (record-transaction customer tx-sender "redeem" points-to-redeem (some final-value) 
                          "Points redeemed for STX" u100)
        
        (var-set total-points-circulation (- (var-get total-points-circulation) points-to-redeem))
        (ok final-value)
    )
)

;; Transfer points between customers
(define-public (transfer-points (recipient principal) (points uint))
    (let (
        (sender-data (unwrap! (map-get? customers tx-sender) ERR_CUSTOMER_NOT_FOUND))
        (recipient-data (unwrap! (map-get? customers recipient) ERR_CUSTOMER_NOT_FOUND))
    )
        (asserts! (>= points MIN_POINTS_TRANSFER) ERR_INVALID_AMOUNT)
        (asserts! (>= (get available-points sender-data) points) ERR_INSUFFICIENT_BALANCE)
        
        ;; Update sender balance
        (map-set customers tx-sender (merge sender-data {
            available-points: (- (get available-points sender-data) points),
            total-points: (- (get total-points sender-data) points)
        }))
        
        ;; Update recipient balance
        (map-set customers recipient (merge recipient-data {
            available-points: (+ (get available-points recipient-data) points),
            total-points: (+ (get total-points recipient-data) points)
        }))
        
        ;; Record transactions for both parties
        (record-transaction tx-sender CONTRACT_OWNER "transfer-out" points none 
                          "Points transferred to another customer" u100)
        (record-transaction recipient CONTRACT_OWNER "transfer-in" points none 
                          "Points received from another customer" u100)
        
        (ok true)
    )
)

;; Create a promotion
(define-public (create-promotion 
    (promotion-type (string-ascii 50)) 
    (multiplier uint) 
    (min-purchase uint) 
    (max-points uint) 
    (duration-blocks uint)
    (description (string-ascii 200))
)
    (let (
        (promotion-id (var-get next-promotion-id))
        (merchant-data (unwrap! (map-get? merchants tx-sender) ERR_MERCHANT_NOT_FOUND))
    )
        (asserts! (get is-active merchant-data) ERR_MERCHANT_NOT_ACTIVE)
        (asserts! (> multiplier u100) ERR_INVALID_AMOUNT)
        (asserts! (> duration-blocks u0) ERR_INVALID_AMOUNT)
        
        (map-set promotions promotion-id {
            merchant: tx-sender,
            promotion-type: promotion-type,
            multiplier: multiplier,
            min-purchase: min-purchase,
            max-points: max-points,
            start-block: block-height,
            end-block: (+ block-height duration-blocks),
            is-active: true,
            description: description
        })
        
        (var-set next-promotion-id (+ promotion-id u1))
        (ok promotion-id)
    )
)

;; Deactivate merchant
(define-public (deactivate-merchant)
    (let (
        (merchant-data (unwrap! (map-get? merchants tx-sender) ERR_MERCHANT_NOT_FOUND))
    )
        (map-set merchants tx-sender (merge merchant-data {is-active: false}))
        (ok true)
    )
)

;; Fund merchant for redemptions (merchants need to fund their redemption pool)
(define-public (fund-redemption-pool (amount uint))
    (let (
        (merchant-data (unwrap! (map-get? merchants tx-sender) ERR_MERCHANT_NOT_FOUND))
    )
        (try! (stx-transfer? amount tx-sender (as-contract tx-sender)))
        (ok true)
    )
)

;; Initialize tier system (only contract owner)
(define-public (initialize-tiers)
    (begin
        (asserts! (is-contract-owner) ERR_UNAUTHORIZED)
        
        ;; Bronze tier (0)
        (map-set tier-requirements u0 {
            min-points: u0,
            benefits: "Basic loyalty benefits, standard earning rate",
            earning-multiplier: u100,
            redemption-bonus: u0,
            tier-name: "Bronze"
        })
        
        ;; Silver tier (1)
        (map-set tier-requirements u1 {
            min-points: u10000,
            benefits: "10% earning bonus, priority support",
            earning-multiplier: u110,
            redemption-bonus: u5,
            tier-name: "Silver"
        })
        
        ;; Gold tier (2)
        (map-set tier-requirements u2 {
            min-points: u50000,
            benefits: "25% earning bonus, exclusive offers, early access",
            earning-multiplier: u125,
            redemption-bonus: u10,
            tier-name: "Gold"
        })
        
        ;; VIP tier (3)
        (map-set tier-requirements u3 {
            min-points: u100000,
            benefits: "50% earning bonus, concierge service, premium rewards",
            earning-multiplier: u150,
            redemption-bonus: u20,
            tier-name: "VIP"
        })
        
        (ok true)
    )
)

;; Read-only functions

(define-read-only (get-customer-info (customer principal))
    (map-get? customers customer)
)

(define-read-only (get-merchant-info (merchant principal))
    (map-get? merchants merchant)
)

(define-read-only (get-point-balance (customer principal) (merchant principal))
    (map-get? point-balances {customer: customer, merchant: merchant})
)

(define-read-only (get-transaction (tx-id uint))
    (map-get? transactions tx-id)
)

(define-read-only (get-tier-info (tier-level uint))
    (map-get? tier-requirements tier-level)
)

(define-read-only (get-promotion (promotion-id uint))
    (map-get? promotions promotion-id)
)

(define-read-only (get-network-stats)
    {
        total-merchants: (var-get total-merchants),
        total-customers: (var-get total-customers),
        total-points-circulation: (var-get total-points-circulation),
        next-transaction-id: (var-get next-transaction-id),
        network-fee-rate: (var-get network-fee-rate)
    }
)

(define-read-only (get-customer-tier (customer principal))
    (match (map-get? customers customer)
        customer-data (get tier-level customer-data)
        u0
    )
)

(define-read-only (calculate-earning-preview (merchant principal) (purchase-amount uint) (customer principal))
    (match (map-get? merchants merchant)
        merchant-data
            (match (map-get? customers customer)
                customer-data
                    (let (
                        (base-points (/ purchase-amount (get earning-rate merchant-data)))
                        (tier-bonus (calculate-tier-multiplier customer base-points))
                    )
                        (ok {base-points: base-points, bonus-points: (- tier-bonus base-points), total-points: tier-bonus})
                    )
                ERR_CUSTOMER_NOT_FOUND
            )
        ERR_MERCHANT_NOT_FOUND
    )
)


;; title: loyalty-points
;; version:
;; summary:
;; description:

;; traits
;;

;; token definitions
;;

;; constants
;;

;; data vars
;;

;; data maps
;;

;; public functions
;;

;; read only functions
;;

;; private functions
;;

