;; weather-oracle
;; Integrates weather data and satellite imagery for crop monitoring
;; Provides parametric insurance triggers and automated payout calculations

;; constants
(define-constant contract-owner tx-sender)
(define-constant err-owner-only (err u100))
(define-constant err-not-authorized (err u101))
(define-constant err-invalid-coordinates (err u102))
(define-constant err-invalid-date (err u103))
(define-constant err-policy-not-found (err u104))
(define-constant err-already-paid (err u105))
(define-constant err-trigger-not-met (err u106))
(define-constant err-data-source-not-found (err u107))
(define-constant err-invalid-threshold (err u108))

;; weather event types
(define-constant drought-event u1)
(define-constant flood-event u2)
(define-constant frost-event u3)
(define-constant hail-event u4)
(define-constant wind-event u5)

;; payout calculation constants
(define-constant basis-points-multiplier u10000)
(define-constant min-payout-threshold u1000) ;; minimum 10% of coverage
(define-constant max-payout-cap u10000) ;; maximum 100% of coverage

;; data maps and vars
(define-map insurance-policies 
    uint 
    {
        farmer: principal,
        farm-location: { latitude: int, longitude: int },
        crop-type: (string-ascii 32),
        coverage-amount: uint,
        premium-paid: uint,
        policy-start: uint,
        policy-end: uint,
        weather-triggers: (list 5 {
            event-type: uint,
            threshold-value: int,
            measurement-period: uint,
            payout-percentage: uint
        }),
        active: bool,
        payout-claimed: bool,
        total-payout: uint
    }
)

(define-map weather-data-sources 
    principal 
    {
        active: bool,
        data-provider: (string-ascii 64),
        authorization-level: uint,
        added-at: uint,
        data-points-submitted: uint,
        reliability-score: uint
    }
)

(define-map weather-observations 
    { location: { latitude: int, longitude: int }, date: uint, data-source: principal }
    {
        temperature-max: int,
        temperature-min: int,
        precipitation: uint,
        humidity: uint,
        wind-speed: uint,
        soil-moisture: uint,
        vegetation-index: uint,
        recorded-at: uint,
        verified: bool
    }
)

(define-map payout-calculations 
    uint 
    {
        policy-id: uint,
        trigger-event: uint,
        measurement-value: int,
        threshold-value: int,
        payout-percentage: uint,
        calculated-amount: uint,
        calculation-date: uint,
        verified: bool
    }
)

(define-map crop-risk-profiles 
    (string-ascii 32)
    {
        base-premium-rate: uint,
        drought-risk-weight: uint,
        flood-risk-weight: uint,
        frost-risk-weight: uint,
        growing-season-start: uint,
        growing-season-end: uint,
        critical-growth-periods: (list 3 { start: uint, end: uint, multiplier: uint })
    }
)

(define-map regional-risk-zones 
    { latitude-zone: int, longitude-zone: int }
    {
        historical-drought-frequency: uint,
        historical-flood-frequency: uint,
        historical-frost-frequency: uint,
        climate-zone: (string-ascii 16),
        risk-adjustment-factor: uint
    }
)

(define-data-var next-policy-id uint u1)
(define-data-var next-calculation-id uint u1)
(define-data-var total-policies uint u0)
(define-data-var total-payouts uint u0)
(define-data-var total-premium-collected uint u0)
(define-data-var oracle-reliability-threshold uint u80)

;; Initialize contract owner as first authorized data source
(map-set weather-data-sources contract-owner {
    active: true,
    data-provider: "System Oracle",
    authorization-level: u10,
    added-at: stacks-block-height,
    data-points-submitted: u0,
    reliability-score: u100
})

;; Initialize common crop risk profiles
(map-set crop-risk-profiles "corn" {
    base-premium-rate: u300, ;; 3%
    drought-risk-weight: u40,
    flood-risk-weight: u20,
    frost-risk-weight: u15,
    growing-season-start: u120, ;; ~April
    growing-season-end: u270, ;; ~October
    critical-growth-periods: (list 
        { start: u150, end: u180, multiplier: u150 } ;; pollination
        { start: u210, end: u240, multiplier: u130 } ;; grain filling
        { start: u250, end: u270, multiplier: u120 } ;; harvest
    )
})
(map-set crop-risk-profiles "wheat" {
    base-premium-rate: u250, ;; 2.5%
    drought-risk-weight: u50,
    flood-risk-weight: u15,
    frost-risk-weight: u25,
    growing-season-start: u90, ;; ~March
    growing-season-end: u210, ;; ~July
    critical-growth-periods: (list 
        { start: u120, end: u150, multiplier: u140 } ;; heading
        { start: u170, end: u200, multiplier: u160 } ;; grain filling
        { start: u200, end: u210, multiplier: u120 } ;; harvest
    )
})

;; private functions
(define-private (is-authorized-data-source (user principal))
    (match (map-get? weather-data-sources user)
        source-data (and (get active source-data) (>= (get reliability-score source-data) (var-get oracle-reliability-threshold)))
        false
    )
)

(define-private (increment-policy-id)
    (let ((current-id (var-get next-policy-id)))
        (var-set next-policy-id (+ current-id u1))
        current-id
    )
)

(define-private (increment-calculation-id)
    (let ((current-id (var-get next-calculation-id)))
        (var-set next-calculation-id (+ current-id u1))
        current-id
    )
)

(define-private (validate-coordinates (lat int) (lon int))
    (and (>= lat -900000) (<= lat 900000) (>= lon -1800000) (<= lon 1800000))
)

(define-private (calculate-distance-weight (policy-lat int) (policy-lon int) (data-lat int) (data-lon int))
    ;; Simplified distance calculation - in production would use proper haversine formula
    (let ((lat-diff (if (> policy-lat data-lat) (- policy-lat data-lat) (- data-lat policy-lat)))
          (lon-diff (if (> policy-lon data-lon) (- policy-lon data-lon) (- data-lon policy-lon)))
          (distance-factor (+ lat-diff lon-diff)))
        (if (<= distance-factor 10000) ;; within ~1 degree
            u100
            (if (<= distance-factor 50000) ;; within ~5 degrees
                u80
                (if (<= distance-factor 100000) ;; within ~10 degrees
                    u60
                    u20
                )
            )
        )
    )
)

(define-private (calculate-drought-severity (precipitation uint) (threshold uint) (period uint))
    (if (<= precipitation threshold)
        (let ((deficit (- threshold precipitation))
              (severity-percentage (/ (* deficit u100) threshold)))
            (if (<= severity-percentage u100) severity-percentage u100)
        )
        u0
    )
)

(define-private (calculate-payout-amount (coverage-amount uint) (payout-percentage uint))
    (/ (* coverage-amount payout-percentage) basis-points-multiplier)
)

(define-private (is-within-policy-period (policy-start uint) (policy-end uint) (check-date uint))
    (and (>= check-date policy-start) (<= check-date policy-end))
)

;; public functions
(define-public (add-weather-data-source (new-source principal) (provider-name (string-ascii 64)) (auth-level uint))
    (begin
        (asserts! (is-eq tx-sender contract-owner) err-owner-only)
        (asserts! (<= auth-level u10) err-invalid-threshold)
        (map-set weather-data-sources new-source {
            active: true,
            data-provider: provider-name,
            authorization-level: auth-level,
            added-at: stacks-block-height,
            data-points-submitted: u0,
            reliability-score: u100
        })
        (ok true)
    )
)

(define-public (create-insurance-policy 
    (farmer principal)
    (farm-lat int) (farm-lon int)
    (crop-type (string-ascii 32))
    (coverage-amount uint)
    (premium-amount uint)
    (policy-duration-blocks uint)
    (weather-triggers (list 5 { event-type: uint, threshold-value: int, measurement-period: uint, payout-percentage: uint })))
    (let ((policy-id (increment-policy-id))
          (policy-start stacks-block-height)
          (policy-end (+ stacks-block-height policy-duration-blocks)))
        
        (asserts! (validate-coordinates farm-lat farm-lon) err-invalid-coordinates)
        (asserts! (> coverage-amount u0) err-invalid-threshold)
        (asserts! (> premium-amount u0) err-invalid-threshold)
        
        (map-set insurance-policies policy-id {
            farmer: farmer,
            farm-location: { latitude: farm-lat, longitude: farm-lon },
            crop-type: crop-type,
            coverage-amount: coverage-amount,
            premium-paid: premium-amount,
            policy-start: policy-start,
            policy-end: policy-end,
            weather-triggers: weather-triggers,
            active: true,
            payout-claimed: false,
            total-payout: u0
        })
        
        (var-set total-policies (+ (var-get total-policies) u1))
        (var-set total-premium-collected (+ (var-get total-premium-collected) premium-amount))
        
        (ok policy-id)
    )
)

(define-public (submit-weather-data 
    (lat int) (lon int)
    (observation-date uint)
    (temp-max int) (temp-min int)
    (precipitation uint) (humidity uint)
    (wind-speed uint) (soil-moisture uint)
    (vegetation-index uint))
    (begin
        (asserts! (is-authorized-data-source tx-sender) err-not-authorized)
        (asserts! (validate-coordinates lat lon) err-invalid-coordinates)
        (asserts! (<= observation-date stacks-block-height) err-invalid-date)
        
        (map-set weather-observations 
            { location: { latitude: lat, longitude: lon }, date: observation-date, data-source: tx-sender }
            {
                temperature-max: temp-max,
                temperature-min: temp-min,
                precipitation: precipitation,
                humidity: humidity,
                wind-speed: wind-speed,
                soil-moisture: soil-moisture,
                vegetation-index: vegetation-index,
                recorded-at: stacks-block-height,
                verified: false
            }
        )
        
        (let ((source-data (unwrap-panic (map-get? weather-data-sources tx-sender))))
            (map-set weather-data-sources tx-sender 
                (merge source-data {
                    data-points-submitted: (+ (get data-points-submitted source-data) u1)
                })
            )
        )
        
        (ok true)
    )
)

(define-public (evaluate-trigger-and-calculate-payout (policy-id uint) (trigger-index uint))
    (let ((calculation-id (increment-calculation-id)))
        (match (map-get? insurance-policies policy-id)
            policy-data (begin
                (asserts! (get active policy-data) err-policy-not-found)
                (asserts! (not (get payout-claimed policy-data)) err-already-paid)
                (asserts! (< trigger-index (len (get weather-triggers policy-data))) err-trigger-not-met)
                
                (let ((trigger (unwrap-panic (element-at (get weather-triggers policy-data) trigger-index)))
                      (farm-location (get farm-location policy-data))
                      (policy-start (get policy-start policy-data))
                      (policy-end (get policy-end policy-data)))
                    
                    ;; In a real implementation, this would aggregate multiple weather observations
                    ;; For demonstration, we'll use a simplified calculation
                    (let ((sample-precipitation u500) ;; This would come from actual weather data aggregation
                          (threshold (if (> (get threshold-value trigger) 0) 
                                       (to-uint (get threshold-value trigger))
                                       u1000))
                          (trigger-met (< sample-precipitation threshold))
                          (payout-percentage (if trigger-met (get payout-percentage trigger) u0))
                          (calculated-amount (if trigger-met 
                                              (calculate-payout-amount (get coverage-amount policy-data) payout-percentage)
                                              u0)))
                        
                        (map-set payout-calculations calculation-id {
                            policy-id: policy-id,
                            trigger-event: (get event-type trigger),
                            measurement-value: (to-int sample-precipitation),
                            threshold-value: (get threshold-value trigger),
                            payout-percentage: payout-percentage,
                            calculated-amount: calculated-amount,
                            calculation-date: stacks-block-height,
                            verified: false
                        })
                        
                        (if trigger-met
                            (begin
                                (map-set insurance-policies policy-id 
                                    (merge policy-data {
                                        payout-claimed: true,
                                        total-payout: calculated-amount
                                    })
                                )
                                (var-set total-payouts (+ (var-get total-payouts) calculated-amount))
                                (ok { payout-amount: calculated-amount, calculation-id: calculation-id })
                            )
                            (ok { payout-amount: u0, calculation-id: calculation-id })
                        )
                    )
                )
            )
            err-policy-not-found
        )
    )
)

(define-public (verify-payout-calculation (calculation-id uint))
    (begin
        (asserts! (is-authorized-data-source tx-sender) err-not-authorized)
        (match (map-get? payout-calculations calculation-id)
            calc-data (begin
                (map-set payout-calculations calculation-id 
                    (merge calc-data { verified: true })
                )
                (ok true)
            )
            (err u404)
        )
    )
)

(define-public (update-crop-risk-profile 
    (crop-type (string-ascii 32))
    (base-rate uint) (drought-weight uint) (flood-weight uint) (frost-weight uint)
    (season-start uint) (season-end uint))
    (begin
        (asserts! (is-eq tx-sender contract-owner) err-owner-only)
        (map-set crop-risk-profiles crop-type {
            base-premium-rate: base-rate,
            drought-risk-weight: drought-weight,
            flood-risk-weight: flood-weight,
            frost-risk-weight: frost-weight,
            growing-season-start: season-start,
            growing-season-end: season-end,
            critical-growth-periods: (list 
                { start: season-start, end: (+ season-start u30), multiplier: u120 }
                { start: (+ season-start u60), end: (+ season-start u90), multiplier: u140 }
                { start: (- season-end u30), end: season-end, multiplier: u110 }
            )
        })
        (ok true)
    )
)

;; read-only functions
(define-read-only (get-policy-info (policy-id uint))
    (map-get? insurance-policies policy-id)
)

(define-read-only (get-weather-data (lat int) (lon int) (date uint) (data-source principal))
    (map-get? weather-observations { location: { latitude: lat, longitude: lon }, date: date, data-source: data-source })
)

(define-read-only (get-payout-calculation (calculation-id uint))
    (map-get? payout-calculations calculation-id)
)

(define-read-only (get-data-source-info (source principal))
    (map-get? weather-data-sources source)
)

(define-read-only (get-crop-risk-profile (crop-type (string-ascii 32)))
    (map-get? crop-risk-profiles crop-type)
)

(define-read-only (get-regional-risk-zone (lat-zone int) (lon-zone int))
    (map-get? regional-risk-zones { latitude-zone: lat-zone, longitude-zone: lon-zone })
)

(define-read-only (get-platform-statistics)
    {
        total-policies: (var-get total-policies),
        total-payouts: (var-get total-payouts),
        total-premium-collected: (var-get total-premium-collected),
        next-policy-id: (var-get next-policy-id),
        oracle-reliability-threshold: (var-get oracle-reliability-threshold)
    }
)

(define-read-only (calculate-premium-estimate (coverage-amount uint) (crop-type (string-ascii 32)) (risk-zone-factor uint))
    (match (map-get? crop-risk-profiles crop-type)
        crop-profile (let ((base-premium (/ (* coverage-amount (get base-premium-rate crop-profile)) basis-points-multiplier))
                          (risk-adjusted-premium (/ (* base-premium risk-zone-factor) u100)))
                         (some risk-adjusted-premium)
                     )
        none
    )
)
