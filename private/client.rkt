#lang racket/base
;; The client: its options, the one place where a request is sent and repeated, and the calls without a job.
(require json
         openssl
         racket/string
         "errors.rkt"
         "transport.rkt"
         "vocabulary.rkt")
(provide make-client client? validate credits usage status
         ;; for bulk.rkt and webhooks.rkt
         unset call-json call-api exchange-response exchange-stop read-some answer-error unexpected query-string
         parse-object positive-seconds? digits?
         ;; for the tests
         current-pause current-clock current-monotonic-seconds default-transport parse-retry-after)

;; Nothing in a client changes, so any thread may use it. Printed, it shows no key.
(struct client (key base-url timeout max-retries max-retry-wait transport)
  #:property prop:custom-write
  (lambda (c port mode) (fprintf port "#<email-validation-client ~a>" (client-base-url c))))

;; for the tests: the wait, the seconds since 1970, a clock that only goes forward, and the transport without one given
(define current-pause (make-parameter sleep))
(define current-clock (make-parameter current-seconds))
(define current-monotonic-seconds
  (make-parameter (lambda () (/ (current-inexact-monotonic-milliseconds) 1000.0))))
(define default-transport (make-parameter http-transport))

;; an option left out, where #f means "no"
(define unset (string->uninterned-symbol "unset"))

;;; what is checked before anything is sent

(define (space-or-control? c)
  (or (char<=? c #\space) (char=? c #\rubout)))

;; Whether a host, percent-decoded, holds something other than dots and colons, and no space or control character.
(define (names-host? host)
  (define decoded
    (let loop ([chars (string->list host)])
      (cond [(null? chars) '()]
            [(char=? (car chars) #\%)
             (define hex (and (pair? (cdr chars)) (pair? (cddr chars)) (string (cadr chars) (caddr chars))))
             (define rest (and hex (regexp-match? #px"^[0-9a-fA-F]{2}$" hex) (loop (cdddr chars))))
             (and rest (cons (integer->char (string->number hex 16)) rest))]
            [else
             (define rest (loop (cdr chars)))
             (and rest (cons (car chars) rest))])))
  (and decoded
       (not (ormap space-or-control? decoded))
       (ormap (lambda (c) (not (memv c '(#\. #\:)))) decoded)))

(define (valid-base-url? url)
  (and (string? url)
       (not (ormap space-or-control? (string->list url)))
       ;; a query or a fragment would swallow the path of every call
       (not (regexp-match? #rx"[?#\\]" url))
       (cond [(regexp-match #rx"^https://([^/]*)" url)
              => (lambda (m)
                   (define place (regexp-replace #rx"^.*@" (cadr m) ""))
                   (define bracketed (regexp-match #rx"^\\[([^]]*)\\](.*)$" place))
                   (define rest (if bracketed (caddr bracketed) (regexp-replace #rx"^[^:]*" place "")))
                   (and (names-host? (cond [bracketed (cadr bracketed)]
                                           [(string-prefix? place "[") ""]
                                           [else (regexp-replace #rx":.*$" place "")]))
                        (regexp-match? #px"^(?::[0-9]*)?$" rest)))]
             ;; plain http only to this machine
             [else (regexp-match? #px"^http://(?:localhost|127[.]0[.]0[.]1|\\[::1\\])(?::[0-9]*)?(?:/|$)" url)])))

(define (positive-seconds? value) (and (real? value) (< 0 value 1e9)))

;; The base URL of a region: #f (a setting that is not there) is the US. Anything but us and eu, a blank text too, is
;; refused: a wrong word must not send the addresses of a customer in the EU to the US.
(define (region-base-url region)
  (case (cond [(not region) "us"]
              [(string? region) (string-downcase (string-trim region))]
              [else ""])
    [("us") default-base-url]
    [("eu") eu-base-url]
    [else (check 'make-client #f "The region must be \"us\" or \"eu\" (leave it out for the US).")]))

;; A client of the API; make one and share it.
;;   region: "us" or "eu"; the EU's checks and stores in the EU. #f, as getenv gives for a variable that is not set, is
;;     the US; a blank or any other text is refused
;;   base-url: in place of a region, such as a test server of your own
;;   timeout: seconds for each attempt; for a file upload and results the longest time without a byte moving
;;   max-retries: attempts after the first one (which calls are repeated: README.md)
;;   max-retry-wait: the longest wait before a retry; an answer that asks for more is raised
(define (make-client api-key #:region [region #f] #:base-url [base-url #f] #:timeout [timeout 30]
                     #:max-retries [max-retries 2] #:max-retry-wait [max-retry-wait 10]
                     #:transport [transport (default-transport)])
  (define (demand ok? message) (check 'make-client ok? message))
  (demand (and (string? api-key) (regexp-match? #px"^[!-~]+$" api-key)) "An API key is required (no whitespace).")
  (demand (not (and region base-url)) "Pass a region or a base URL, not both.")
  (define url (or base-url (region-base-url region)))
  (demand (valid-base-url? url) "The base URL must be an https URL that names a host (plain http only to localhost).")
  (demand (positive-seconds? timeout) "The timeout must be a positive number of seconds.")
  (demand (exact-integer? max-retries) "The number of retries must be a whole number.")
  (demand (and (real? max-retry-wait) (< max-retry-wait 1e9)) "The longest retry wait must be a number of seconds.")
  (demand (and (procedure? transport) (procedure-arity-includes? transport 1))
          "The transport must be a procedure that takes a request.")
  (demand (or ssl-available? (not (eq? transport http-transport)) (string-prefix? url "http:"))
          "Racket finds no OpenSSL library (libssl) on this system, and https needs it.")
  (client api-key (string-trim url "/" #:left? #f #:repeat? #t) timeout (max 0 max-retries) (max 0 max-retry-wait)
          transport))

;;; Retry-After

(define (digits? text) (regexp-match? #px"^[0-9]+$" text))

;; The days from 1970-01-01 to a date.
(define (days-from-civil year month day)
  (define y (if (<= month 2) (sub1 year) year))
  (+ (* 365 y) (floor (/ y 4)) (- (floor (/ y 100))) (floor (/ y 400))
     (floor (/ (+ (* 153 (modulo (+ month 9) 12)) 2) 5)) day -719469))

(define month-names '("Jan" "Feb" "Mar" "Apr" "May" "Jun" "Jul" "Aug" "Sep" "Oct" "Nov" "Dec"))
(define day-names "(?:Mon|Tue|Wed|Thu|Fri|Sat|Sun)")
(define long-day-names "(?:Monday|Tuesday|Wednesday|Thursday|Friday|Saturday|Sunday)")
(define clock "([0-9]{2}):([0-9]{2}):([0-9]{2})")

;; An HTTP date in any of its three forms (RFC 9110 section 5.6.7) as seconds since 1970; #f for anything else.
(define (parse-http-date text)
  (define (match pattern) (regexp-match (pregexp (string-append "^" pattern "$")) text))
  (define (seconds day name year hour minute second)
    (define month (add1 (- 12 (length (or (member name month-names) '())))))
    (define-values (d y h m s) (apply values (map string->number (list (string-trim day) year hour minute second))))
    (define full-year (cond [(= (string-length year) 4) y] [(< y 69) (+ 2000 y)] [else (+ 1900 y)]))
    (and (<= month 12) (< h 24) (< m 60) (< s 60) (<= 1 d)
         (let ([first (days-from-civil full-year month 1)]
               [next (if (= month 12) (days-from-civil (add1 full-year) 1 1) (days-from-civil full-year (add1 month) 1))])
           (and (<= d (- next first))
                (+ (* 86400 (+ first d -1)) (* 3600 h) (* 60 m) s)))))
  (cond [(or (match (string-append day-names ", ([0-9]{2}) ([A-Z][a-z]{2}) ([0-9]{4}) " clock " GMT"))
             (match (string-append long-day-names ", ([0-9]{2})-([A-Z][a-z]{2})-([0-9]{2}) " clock " GMT")))
         => (lambda (m) (apply seconds (cdr m)))]
        [(match (string-append day-names " ([A-Z][a-z]{2}) ([0-9 ][0-9]) " clock " ([0-9]{4})"))
         => (lambda (m)
              (define-values (name day hour minute second year) (apply values (cdr m)))
              (seconds day name year hour minute second))]
        [else #f]))

;; The whole seconds of a Retry-After header; #f for anything but digits and an HTTP date.
(define (parse-retry-after value now)
  (define text (string-trim (or value "")))
  (cond [(digits? text) (string->number text)]
        [(parse-http-date text) => (lambda (at) (max 0 (inexact->exact (ceiling (- at now)))))]
        [else #f]))

;;; a server's words that quote the request

;; Whether a text holds 12 characters of the key in a row, a shorter key as a whole, or an address (an @, or the %40 a
;; URL has for it): a proxy in front of the API can repeat the request, and an error's text ends in logs. Anything but a
;; text counts as one that does.
(define (quotes-request? c text)
  (define key (client-key c))
  (define run (min 12 (string-length key)))
  (or (not (string? text))
      (string-contains? text "@")
      (string-contains? text "%40")
      (for/or ([start (in-range (add1 (- (string-length key) run)))])
        (string-contains? text (substring key start (+ start run))))))

;; The answer without the headers that quote the key or an address: a request id and more of them go into errors.
(define (without-key c answer)
  (response (response-status answer)
            (for/list ([entry (in-list (response-headers answer))]
                       #:when (and (string? (car entry)) (not (quotes-request? c (cdr entry)))))
              entry)
            (response-body answer)))

;;; one attempt

;; An answer whose body is still arriving. outcome: #f until the transport has ended, then 'whole, 'failed or 'timeout.
;; The response has no header that quotes the key.
(struct exchange (response in outcome limit request custodian))

(define (now-ms) (current-inexact-monotonic-milliseconds))
(define (ms-after seconds) (+ (now-ms) (* 1000.0 seconds)))

;; Ends the attempt: its thread, its connection, and whatever else the transport had open.
(define (exchange-stop x) (custodian-shutdown-all (exchange-custodian x)))

;; Runs the transport in a thread of its own, so that a time limit holds whatever the transport does, and gives the
;; answer as soon as its head is there. A JSON call has one limit for the whole attempt; a transfer (a file upload,
;; results) has one that moves on with its bytes.
(define (start-exchange c method url headers body timeout transfer?)
  (define size (if body (bytes-length body) 0))
  (define drain (/ (min size (* 4 1024 1024)) (* 128 1024.0)))
  ;; a transport of your own that never reports progress gets the time a slow line takes for the whole upload
  (define limit (box (ms-after (+ timeout (if transfer? (/ size (* 128 1024.0)) drain)))))
  (define (progress extra)
    (when transfer? (set-box! limit (ms-after (+ timeout extra)))))
  (define r (request method url headers body timeout transfer? drain progress))
  (define custodian (make-custodian))
  (define-values (in out) (make-pipe 65536))
  (define answer (box #f))
  (define outcome (box #f))
  (define head-ready (make-semaphore 0))
  (define (work)
    (define result
      ;; whatever a transport raises can quote the request, the key included, so nothing of it is passed on
      (with-handlers ([(lambda (e) #t)
                       (lambda (e) (if (and (transport-failure? e) (transport-failure-timeout? e)) 'timeout 'failed))])
        (define given ((client-transport c) r))
        (cond [(response? given)
               (set-box! answer (without-key c given))
               (semaphore-post head-ready)
               (copy-response-body given out)
               'whole]
              [else 'failed])))
    (set-box! outcome result)
    (close-output-port out)
    (semaphore-post head-ready))
  (define (wait)
    (define left (- (unbox limit) (now-ms)))
    (cond [(sync/timeout (max 0 (/ left 1000.0)) head-ready) #t]
          [(> (unbox limit) (now-ms)) (wait)]
          [else #f]))
  (define kept? #f)
  (dynamic-wind
   void
   (lambda ()
     (parameterize ([current-custodian custodian]) (thread work))
     (unless (wait) (raise (connection-failure #t)))
     (unless (unbox answer) (raise (connection-failure (eq? (unbox outcome) 'timeout))))
     (set! kept? #t)
     (exchange (unbox answer) in outcome limit r custodian))
   (lambda () (unless kept? (custodian-shutdown-all custodian)))))

;; Reads what has arrived into the buffer: the number of bytes, or eof at the end of a whole answer. Raises a
;; connection-error when it ends early, or when nothing comes for too long: for a transfer the timeout of this one read
;; (time that your program takes in between does not count), else the limit of the attempt.
(define (read-some x buffer)
  (define r (exchange-request x))
  (define limit (if (request-transfer? r) (ms-after (request-timeout r)) (unbox (exchange-limit x))))
  (define in (exchange-in x))
  (let loop ()
    (define outcome (unbox (exchange-outcome x)))
    (define left (- limit (now-ms)))
    (cond [(and (not outcome) (<= left 0)) (raise (connection-failure #t))]
          ;; all of it is here: never thrown away because the time is up
          [(sync/timeout (and (not outcome) (/ left 1000.0)) in)
           (define n (read-bytes-avail!* buffer in))
           (cond [(eof-object? n)
                  (case (unbox (exchange-outcome x))
                    [(whole) n]
                    [else (raise (connection-failure (eq? (unbox (exchange-outcome x)) 'timeout)))])]
                 [(eqv? n 0) (loop)]
                 [else n])]
          [else (loop)])))

;; The whole body; #"" for one that is longer than `most`.
(define (read-all x [most +inf.0])
  (define buffer (make-bytes 65536))
  (define body (open-output-bytes))
  (let loop ([size 0])
    (define n (read-some x buffer))
    (cond [(eof-object? n) (get-output-bytes body)]
          [(> (+ size n) most) #""]
          [else (write-bytes buffer body 0 n) (loop (+ size n))])))

;;; answers

;; The JSON object in these bytes, a hash with symbols as keys and the symbol null for null; #f when they are not one.
(define (parse-object bytes)
  (with-handlers ([exn:fail? (lambda (e) #f)])
    (define in (open-input-bytes bytes))
    (define value (read-json in #:null 'null))
    (and (hash? value) (eof-object? (read-json in #:null 'null)) value)))

(define (field object name)
  (and (hash? object) (hash-ref object name #f)))

(define (request-id-of x) (header (response-headers (exchange-response x)) "X-Request-Id"))

;; The error of an answer outside 2xx. A message or a request id that quotes the key or an address is left out: the code
;; stands in for the one, the X-Request-Id header for the other.
(define (answer-error c x body)
  (define answer (exchange-response x))
  (define status (response-status answer))
  (define headers (response-headers answer))
  (define envelope (field (parse-object body) 'error))
  (define code (field envelope 'code))
  (define known? (and (member code error-codes) #t))
  (define message (field envelope 'message))
  (define id (field envelope 'request_id))
  (new-api-error (kind-of-status status) status (if known? code "unexpected_response")
                 (cond [(not known?) (format "Unexpected HTTP ~a from the API." status)]
                       [(not (quotes-request? c message)) message]
                       [else code])
                 #:request-id (if (quotes-request? c id) (request-id-of x) id)
                 #:retry-after (parse-retry-after (header headers "Retry-After") ((current-clock)))
                 #:content-range (header headers "Content-Range")))

;; The error of a 2xx answer that is not what the API sends.
(define (unexpected x message)
  (new-api-error 'email-validation-error (response-status (exchange-response x)) "unexpected_response" message
                 #:request-id (request-id-of x)))

(define (read-object x)
  (or (parse-object (read-all x))
      (raise (unexpected x "The API answered with something other than JSON."))))

;;; one call

(define (percent-encode text)
  (define out (open-output-string))
  (for ([byte (in-bytes (string->bytes/utf-8 text))])
    (define c (integer->char byte))
    (if (regexp-match? #px"^[A-Za-z0-9._~-]$" (string c))
        (write-char c out)
        (write-string (string-append "%" (if (< byte 16) "0" "") (string-upcase (number->string byte 16))) out)))
  (get-output-string out))

;; parameters: a list of (name value); one that is unset is not sent.
(define (query-string . parameters)
  (define parts
    (for/list ([parameter (in-list parameters)] #:unless (eq? (cadr parameter) unset))
      (define value (cadr parameter))
      (string-append (car parameter) "="
                     (cond [(string? value) (percent-encode value)]
                           [(boolean? value) (if value "true" "false")]
                           [else (percent-encode (format "~a" value))]))))
  (if (null? parts) "" (string-append "?" (string-join parts "&"))))

;; min(8, 0.5 x 2^attempt) seconds, the upper half of it at random
(define (backoff attempt)
  (define base (min 8 (* 0.5 (expt 2 (min attempt 10)))))
  (+ (/ base 2) (* (/ base 2) (random))))

;; Whether a 429 or 503 comes from our API, which then has charged nothing: our error code and a request id of ours. One
;; from a proxy in between does not say whether the API got the request.
(define (ours? e)
  (and (not (string=? (api-error-code e) "unexpected_response"))
       (api-error-request-id e)
       (string-prefix? (api-error-request-id e) "req_")))

;; The seconds to wait before the next attempt; #f when there is none.
(define (retry-delay c method key e attempt)
  (define free? (or (string=? method "GET") key)) ; a second time costs nothing
  (define after (api-error-retry-after e))
  (define status (api-error-status e))
  (cond [(>= attempt (client-max-retries c)) #f]
        [(connection-error? e) (and free? (backoff attempt))]
        ;; 409 with Retry-After: the first upload with this key is still being stored
        [(or (and key after (= status 409))
             (and (memv status '(429 503))
                  (not (string=? (api-error-code e) "key_daily_cap"))
                  (or free? (ours? e))))
         (define wait (or after (backoff attempt)))
         (and (<= wait (client-max-retry-wait c)) wait)]
        [else #f]))

;; Sends a request by the retry rules and gives what `use` makes of the exchange of a 2xx answer. `use` belongs to the
;; attempt. With leave-open? the exchange is still open afterwards, and the caller stops it.
(define (call-api c method path use #:body [body #f] #:content-type [content-type #f]
                  #:accept [accept "application/json"] #:range [range #f] #:transfer? [transfer? #f] #:key [key #f]
                  #:request-timeout [request-timeout #f] #:leave-open? [leave-open? #f])
  (check 'email-validation (client? c) "The first argument must be a client (make-client).")
  (check 'email-validation (or (not request-timeout) (positive-seconds? request-timeout))
         "The request timeout must be a positive number of seconds.")
  (define headers
    (append (list (cons "Authorization" (string-append "Bearer " (client-key c)))
                  (cons "Accept" accept)
                  (cons "User-Agent" (string-append "email-validation-racket/" sdk-version)))
            (if body (list (cons "Content-Type" content-type)) '())
            (if range (list (cons "Range" range)) '())
            (if key (list (cons "Idempotency-Key" key)) '())))
  (define (attempt)
    (define x (start-exchange c method (string-append (client-base-url c) path) headers body
                              (or request-timeout (client-timeout c)) transfer?))
    (define done? #f)
    (dynamic-wind
     void
     (lambda ()
       (unless (<= 200 (response-status (exchange-response x)) 299)
         (raise (answer-error c x (read-all x 1000000))))
       (begin0 (use x) (set! done? #t)))
     (lambda () (unless (and done? leave-open?) (exchange-stop x)))))
  (let loop ([n 0])
    (define result (with-handlers ([api-error? values]) (box (attempt))))
    (cond [(box? result) (unbox result)]
          [(retry-delay c method key result n)
           => (lambda (wait)
                ((current-pause) wait)
                (loop (add1 n)))]
          [else (raise result)])))

;; The same for an answer in JSON: the object.
(define (call-json c method path #:body [body #f] #:content-type [content-type "application/json"]
                   #:transfer? [transfer? #f] #:key [key #f] #:request-timeout [request-timeout #f])
  (call-api c method path read-object #:body body #:content-type content-type #:transfer? transfer? #:key key
            #:request-timeout request-timeout))

;;; the calls without a job

;; Checks one address, sent in the body of a POST and never in a URL. The result is a hash: (hash-ref result 'status).
;;   ip-address: the one the person gave you the address from. timeout: whole seconds the API may spend, 5 to 15 (its own
;;   default is 10). fresh?: #t checks again instead of reusing a recent result. request-timeout, which every call takes:
;;   seconds, in place of the client's timeout for this call
(define (validate c email #:ip-address [ip-address #f] #:timeout [timeout #f] #:fresh? [fresh? unset]
                  #:request-timeout [request-timeout #f])
  (check 'validate (string? email) "The email must be a string.")
  (check 'validate (or (not ip-address) (string? ip-address)) "The IP address must be a string.")
  (check 'validate (or (not timeout) (exact-integer? timeout)) "The timeout of a check must be a whole number of seconds.")
  (define body
    (for/hasheq ([entry (in-list (list (cons 'email email)
                                       (cons 'ip_address (or ip-address unset))
                                       (cons 'timeout (or timeout unset))
                                       (cons 'fresh (if (eq? fresh? unset) unset (and fresh? #t)))))]
                 #:unless (eq? (cdr entry) unset))
      (values (car entry) (cdr entry))))
  (call-json c "POST" "/v1/validate" #:body (jsexpr->bytes body #:null 'null) #:request-timeout request-timeout))

;; The account's credits: balance, debt, pending and lots.
(define (credits c #:request-timeout [request-timeout #f])
  (call-json c "GET" "/v1/credits" #:request-timeout request-timeout))

;; Credits used. from and to are dates ("2026-10-01"), group-by is "day" or "key".
(define (usage c #:from [from #f] #:to [to #f] #:group-by [group-by #f] #:request-timeout [request-timeout #f])
  (call-json c "GET"
             (string-append "/v1/usage" (query-string (list "from" (or from unset)) (list "to" (or to unset))
                                                      (list "group_by" (or group-by unset))))
             #:request-timeout request-timeout))

;; Whether the service is working; costs nothing.
(define (status c #:request-timeout [request-timeout #f])
  (call-json c "GET" "/v1/status" #:request-timeout request-timeout))
