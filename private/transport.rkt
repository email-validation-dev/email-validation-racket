#lang racket/base
;; One HTTP attempt: what a transport gets and gives, and the built-in one, HTTP/1.1 on Racket's own TCP and TLS ports.
;; It opens a connection of its own for each request, asks for nothing twice and follows no redirect.
(require openssl
         racket/tcp
         "errors.rkt")
(provide (struct-out request) request-progress!
         (struct-out response) make-response
         transport-failure? transport-failure-timeout? raise-transport-failure
         http-transport split-url header copy-response-body)

;; headers: a list of (name . value) strings. body: bytes or #f. timeout: seconds. transfer?: a file upload or results,
;; for which the timeout bounds the time without a byte moving. drain: seconds more while an upload may still sit in
;; buffers. Printed, it shows neither the key nor the body.
(struct request (method url headers body timeout transfer? drain progress)
  #:property prop:custom-write
  (lambda (r port mode) (fprintf port "#<email-validation-request ~a>" (request-method r))))

;; Tells the SDK that bytes have moved; `extra`: seconds to wait beyond the timeout until the next ones.
(define (request-progress! r [extra 0]) ((request-progress r) extra))

;; headers as in a request. body: bytes, a string, an input port, or a procedure that writes the body to the port it
;; is given and raises when the body ends early.
(struct response (status headers body))

(define (make-response status #:headers [headers '()] #:body [body #""])
  (check 'make-response (and (exact-integer? status) (<= 100 status 999)) "The status must be an HTTP status.")
  (response status headers body))

(struct transport-failure exn:fail (timeout?))

;; For a transport: no answer arrived.
(define (raise-transport-failure #:timeout? [timeout? #f])
  (raise (transport-failure "no answer arrived" (current-continuation-marks) timeout?)))

;; The first value of a header, whose name may be in any case; #f without one.
(define (header headers name)
  (for/first ([entry (in-list headers)] #:when (string-ci=? (car entry) name)) (cdr entry)))

(define (copy-response-body answer out)
  (define body (response-body answer))
  (cond [(bytes? body) (void (write-bytes body out))]
        [(string? body) (void (write-string body out))]
        [(input-port? body)
         (define buffer (make-bytes 65536))
         (let loop ()
           (define n (read-bytes-avail! buffer body))
           (when (exact-integer? n)
             (write-bytes buffer out 0 n)
             (loop)))]
        [else (body out)]))

;;; the built-in transport

(define (broken) (raise-transport-failure))

;; Whether TLS is used, the host to connect to, the port, the Host header, and the target of the request line.
(define (split-url url)
  (define parts (or (regexp-match #px"^(https?)://([^/]*)(/.*)$" url) (broken)))
  (define secure? (string=? (cadr parts) "https"))
  (define authority (regexp-replace #rx"^.*@" (caddr parts) ""))
  (define place (or (regexp-match #px"^(\\[[^]]*\\]|[^:]*)(?::([0-9]*))?$" authority) (broken)))
  (define host (regexp-replace* #rx"[][]" (cadr place) ""))
  (define digits (caddr place))
  (define port (if (and digits (not (string=? digits ""))) (string->number digits) (if secure? 443 80)))
  (unless (<= 1 port 65535) (broken))
  (values secure? host port authority (cadddr parts)))

(define (connect secure? host port)
  (if secure?
      ;; 'secure, never left out: Racket's default checks no certificate. This one takes only a certificate that the
      ;; system's authorities stand for and that names this host
      (ssl-connect host port 'secure)
      (tcp-connect host port)))

(define (write-request r out host target)
  (define body (request-body r))
  (define (line text) (write-string text out) (write-bytes #"\r\n" out))
  (line (string-append (request-method r) " " target " HTTP/1.1"))
  (line (string-append "Host: " host))
  (for ([entry (in-list (request-headers r))])
    (line (string-append (car entry) ": " (cdr entry))))
  (cond [body (line (format "Content-Length: ~a" (bytes-length body)))]
        [(not (string=? (request-method r) "GET")) (line "Content-Length: 0")])
  (line "Connection: close")
  (line "")
  (flush-output out)
  (request-progress! r)
  (when body
    (let loop ([at 0])
      (request-progress! r (request-drain r))
      (when (< at (bytes-length body))
        (define end (min (bytes-length body) (+ at 65536)))
        (write-bytes body out at end)
        (flush-output out)
        (loop end)))))

;; A line without its end; an answer whose lines never end is no answer.
(define (read-head-line in)
  (define text (open-output-bytes))
  (let loop ([n 0])
    (define byte (read-byte in))
    (cond [(or (eof-object? byte) (> n 65536)) (broken)]
          [(eqv? byte 10) (regexp-replace #rx#"\r$" (get-output-bytes text) #"")]
          [else (write-byte byte text) (loop (add1 n))])))

(define (read-headers in)
  (let loop ([found '()])
    (define line (read-head-line in))
    (cond [(equal? line #"") (reverse found)]
          [(> (length found) 200) (broken)]
          [(regexp-match #rx#"^([^: \t]+):[ \t]*(.*)$" line)
           => (lambda (m)
                (define value (regexp-replace #rx#"[ \t]+$" (caddr m) #""))
                (loop (cons (cons (bytes->string/latin-1 (cadr m)) (bytes->string/latin-1 value)) found)))]
          [else (broken)])))

;; The status and the headers of the answer; the interim ones (1xx) are passed over.
(define (read-head in)
  (let loop ([interim 0])
    (define m (or (regexp-match #px#"^HTTP/1[.][0-9] ([0-9]{3})(?: |$)" (read-head-line in)) (broken)))
    (define status (string->number (bytes->string/latin-1 (cadr m))))
    (define headers (read-headers in))
    (cond [(>= status 200) (values status headers)]
          [(< interim 20) (loop (add1 interim))]
          [else (broken)])))

;; Exactly `size` bytes, or a failure: an answer cut short is never taken for a whole one.
(define (copy-exactly in out size)
  (define buffer (make-bytes (max 1 (min size 65536))))
  (let loop ([left size])
    (when (positive? left)
      (define n (read-bytes-avail! buffer in 0 (min left (bytes-length buffer))))
      (unless (exact-integer? n) (broken))
      (write-bytes buffer out 0 n)
      (loop (- left n)))))

(define (copy-chunks in out)
  (let loop ()
    (define m (or (regexp-match #px#"^([0-9a-fA-F]{1,15})[ \t]*(?:;.*)?$" (read-head-line in)) (broken)))
    (define size (string->number (bytes->string/latin-1 (cadr m)) 16))
    (cond [(zero? size) (void (read-headers in))]
          [else (copy-exactly in out size)
                (unless (equal? (read-head-line in) #"") (broken))
                (loop)])))

(define (copy-to-end in out)
  (define buffer (make-bytes 65536))
  (let loop ()
    (define n (read-bytes-avail! buffer in))
    (when (exact-integer? n)
      (write-bytes buffer out 0 n)
      (loop))))

(define (http-transport r)
  (define-values (secure? host port shown target) (split-url (request-url r)))
  (request-progress! r)
  (define-values (in out) (connect secure? host port))
  ;; a server that refuses an upload may answer and close before it has read everything: its answer counts
  (define failed
    (with-handlers ([exn:fail? values])
      (write-request r out shown target)
      #f))
  (define-values (status headers)
    (with-handlers ([exn:fail? (lambda (e) (raise (or failed e)))])
      (read-head in)))
  (define coding (header headers "Transfer-Encoding"))
  (define size (header headers "Content-Length"))
  (response
   status headers
   (lambda (to)
     (cond [(memv status '(204 304)) (void)]
           [coding (if (string-ci=? coding "chunked") (copy-chunks in to) (broken))]
           [size (if (regexp-match? #px"^[0-9]{1,18}$" size) (copy-exactly in to (string->number size)) (broken))]
           ;; without either, a file that was cut short would look whole
           [(and (request-transfer? r) (string=? (request-method r) "GET") (< status 300)) (broken)]
           [else (copy-to-end in to)]))))
