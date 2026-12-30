#lang racket/base
;; Webhook signatures (the Standard Webhooks scheme): HMAC-SHA256 over "<id>.<timestamp>.<raw body>".
(require net/base64
         racket/string
         "client.rkt"
         "errors.rkt"
         "vocabulary.rkt")
(provide verify-webhook sign-webhook hmac-sha256)

(define (refuse message)
  (raise (webhook-verification-error message (current-continuation-marks))))

(define (hmac-sha256 key message)
  (define short (if (> (bytes-length key) 64) (sha256-bytes key) key))
  (define block (bytes-append short (make-bytes (- 64 (bytes-length short)) 0)))
  (define (pad with) (apply bytes (for/list ([byte (in-bytes block)]) (bitwise-xor byte with))))
  (sha256-bytes (bytes-append (pad #x5c) (sha256-bytes (bytes-append (pad #x36) message)))))

;; Every byte is looked at, so the time says nothing about where two values differ.
(define (same-bytes? a b)
  (and (= (bytes-length a) (bytes-length b))
       (zero? (for/fold ([difference 0]) ([x (in-bytes a)] [y (in-bytes b)])
                (bitwise-ior difference (bitwise-xor x y))))))

;; Strict base64 with its padding; #f for anything else (Racket's own decoder skips what it does not know).
(define (decode-base64 text)
  (and (regexp-match? #px"^(?:[A-Za-z0-9+/]{4})*(?:[A-Za-z0-9+/]{2}==|[A-Za-z0-9+/]{3}=)?$" text)
       (base64-decode (string->bytes/latin-1 text))))

(define (payload-bytes who payload)
  (check who (or (bytes? payload) (string? payload)) "The payload must be the raw body, as bytes or a string.")
  (if (string? payload) (string->bytes/utf-8 payload) payload))

(define (signature-of secret id timestamp body)
  (when (or (not secret) (equal? secret "")) (refuse "Missing webhook secret."))
  (define key (and (string? secret) (decode-base64 (string-trim secret "whsec_" #:right? #f))))
  (when (or (not key) (equal? key #""))
    (refuse "The webhook secret is not valid (expected whsec_ followed by base64)."))
  (hmac-sha256 key (bytes-append (string->bytes/utf-8 (format "~a.~a." id timestamp)) body)))

(define (->text value)
  (cond [(string? value) value]
        [(symbol? value) (symbol->string value)]
        [(bytes? value) (bytes->string/latin-1 value)]
        [else #f]))

;; The values of a header joined with a space; "" when it is missing or not a text.
(define (header-text headers name)
  (define entries (cond [(hash? headers) (hash->list headers)] [(list? headers) headers] [else '()]))
  (define found
    (for*/list ([entry (in-list entries)]
                #:when (and (pair? entry) (string-ci=? (or (->text (car entry)) "") name))
                [value (in-list (if (list? (cdr entry)) (cdr entry) (list (cdr entry))))])
      (->text value)))
  (if (andmap string? found) (string-join found " ") ""))

;; Checks that a delivery is genuine and recent, and gives its event: a hash with type, timestamp and data.
;;   payload: the request's body exactly as it came, bytes or a string, before any JSON library read it
;;   headers: a hash or a list of pairs; names in any case, as strings, symbols or bytes; values strings, bytes or lists
;;   secret: the endpoint's (whsec_...). tolerance: seconds the timestamp may be from now
;; Raises a webhook-verification-error for a delivery not to be trusted. One that is sent again keeps its webhook-id: use
;; it to handle each event once.
(define (verify-webhook payload headers secret #:tolerance [tolerance default-webhook-tolerance]
                        #:now [now ((current-clock))])
  (define body (payload-bytes 'verify-webhook payload))
  (define id (header-text headers "webhook-id"))
  (define timestamp (header-text headers "webhook-timestamp"))
  (define signatures (header-text headers "webhook-signature"))
  (when (ormap (lambda (text) (string=? text "")) (list id timestamp signatures))
    (refuse "Missing webhook headers."))
  (unless (and (digits? timestamp) (<= (string-length timestamp) 12))
    (refuse "Invalid webhook timestamp."))
  (unless (<= (abs (- now (string->number timestamp))) tolerance)
    (refuse "Webhook timestamp is outside the allowed tolerance."))
  (define expected (signature-of secret id timestamp body))
  (unless (for/or ([entry (in-list (string-split signatures))])
            ;; a server that joins repeated headers with ", " leaves a comma behind
            (define m (regexp-match #rx"^v1,(.*)$" (regexp-replace #rx",$" entry "")))
            (define given (and m (decode-base64 (cadr m))))
            (and given (same-bytes? given expected)))
    (refuse "No webhook signature matched."))
  (or (parse-object body) (refuse "The webhook body is not JSON.")))

;; The webhook-signature value of a payload, for your own tests.
(define (sign-webhook message-id timestamp payload secret)
  (define signature (signature-of secret message-id timestamp (payload-bytes 'sign-webhook payload)))
  (string-append "v1," (bytes->string/latin-1 (base64-encode signature #""))))
