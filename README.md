# email-validation.org Racket SDK

Official Racket client for the [email-validation.org](https://email-validation.org) API: validate single addresses, read
credits, usage and service status, run bulk jobs (upload, wait, results, download) and verify webhook signatures. It
needs nothing but the `base` package, which every Racket has, Minimal Racket too. For Racket 9.3 or later; tested on
Racket CS 9.3 on Linux, and its downloads also on Windows 11 with Racket 9.4.

Documentation: https://email-validation.org/docs/sdks/racket/

## Install

From the [Racket package catalog](https://pkgs.racket-lang.org/package/email-validation-sdk):

```sh
raco pkg install email-validation-sdk
```

Or this version alone, from its tag:

```sh
raco pkg install --name email-validation-sdk "https://github.com/email-validation-dev/email-validation-racket.git#v1.0.4"
```

The library is then `email-validation`. Its names are short, so give them a prefix. The examples below use `ev:`

```racket
(require (prefix-in ev: email-validation))
```

HTTPS uses the OpenSSL library that Racket finds on your system. The SDK always checks the server's certificate and its
host name, with the certificate authorities of your system. A minimal Linux image can lack them: install its
`ca-certificates` package, or every call ends with a `connection_error`.

## Quick start

Save this as `check.rkt`, set `EV_API_KEY` and run `racket check.rkt`:

```racket
#lang racket/base
(require (prefix-in ev: email-validation))

(define client (ev:make-client (getenv "EV_API_KEY")))
(define result (ev:validate client "accepted@sandbox.email-validation.org"))
(printf "~a ~a ~a\n" (hash-ref result 'status) (hash-ref result 'reason) (hash-ref result 'action))
; valid accepted send
```

Every result has one of five statuses: `valid`, `invalid`, `catch_all`, `unknown` or `disposable`. Addresses at
`sandbox.email-validation.org` are free and answer with the reason in their local part (`ev:sandbox-address`).

Keep the API key on your server: read it from the environment, never from source code others can read.

## Client options

```racket
(define my-client
  (ev:make-client (getenv "EV_API_KEY")
                  #:region (getenv "EV_REGION") ; "us" or "eu"; not set: the US
                  #:timeout 30                  ; seconds, per attempt
                  #:max-retries 2               ; retries after the first attempt
                  #:max-retry-wait 10))         ; the longest wait before a retry it accepts
```

- `#:region`: `"eu"` for EU data residency: the same API, with addresses validated and stored in the EU. `"us"`, or `#f`
  as `getenv` gives for a variable that is not set, is the US. Any other text, a blank one too, is refused before
  anything is sent.
- `#:base-url`, in place of a region: `ev:default-base-url` (`https://api.email-validation.org`), `ev:eu-base-url`
  (`https://api-eu.email-validation.org`), or a test server of your own. Only `https://` (plain `http://` to
  `localhost`, `127.0.0.1` or `[::1]` for local testing).
- `#:timeout` (default 30 s) bounds each attempt. A JSON call (validate, credits, a job's status, ...) must finish
  within it: connecting, sending and reading the whole answer. A file upload or a results download is a transfer: it
  fails only when no byte has moved for that long, so a slow but steady transfer is never cut.
- `#:max-retries` (default 2) and `#:max-retry-wait` (default 10 s): see "Retries, timeouts and cancellation".
- `#:transport`: your own HTTP layer (see "Bring your own HTTP client").

Nothing in a client changes, so make it once and use it from any thread. A missing or malformed key, a region or base URL
that is not allowed, or a timeout that is not positive raises Racket's `exn:fail:contract`.

## Validate an address

```racket
(define result
  (ev:validate client "accepted@sandbox.email-validation.org"
               #:ip-address "203.0.113.7" ; the sign-up's IP
               #:timeout 10               ; seconds the API may spend (5 to 15)
               #:fresh? #f))              ; #t: check again instead of reusing a recent result

(case (hash-ref result 'action)
  [("send" "send_with_caution") (printf "accept\n")]
  [("remove") (printf "refuse: ~a\n" (hash-ref result 'reason))]
  ;; retry_later, or a word newer than this SDK
  [else (printf "no answer for now: accept, and check again later\n")])
```

The address is always sent in a POST body, never in a URL. `#:timeout` here is the time the API may spend; keep the
client's own a few seconds above it.

A result is an immutable hash of the API's own fields, with symbols as keys, as Racket's `json` library reads it:
`(hash-ref (hash-ref job 'counts) 'valid)`. A fact that the check did not find out is the symbol `'null`, which counts as
true in an `if`: compare with `eq?`. `jsexpr->bytes` of the `json` library writes a result back.

## Credits, usage and status

```racket
(printf "~a credits\n" (hash-ref (ev:credits client) 'balance))

(for ([day (hash-ref (ev:usage client) 'items)])
  (printf "~a ~a\n" (hash-ref day 'date) (hash-ref day 'credits_used)))

(for ([key (hash-ref (ev:usage client #:group-by "key") 'items)])
  (printf "~a ~a\n" (hash-ref key 'key_id) (hash-ref key 'credits_used)))

(printf "~a\n" (hash-ref (ev:status client) 'status)) ; operational, degraded or outage
```

`ev:usage` covers the last 90 days unless you pass `#:from` and `#:to` (`"YYYY-MM-DD"`, UTC).

## Bulk jobs

```racket
;; create from a list (sent as JSON), and wait for the end
(define job
  (ev:bulk-create client #:emails '("accepted@sandbox.email-validation.org"
                                    "no_mailbox@sandbox.email-validation.org")))
(define id (hash-ref job 'id))
(define done (ev:bulk-wait client id #:timeout 3600))
(cond [(equal? (hash-ref done 'status) "completed")
       ;; all rows, to a file: mail only the rows whose ev_action is "send"
       (ev:bulk-download client id "results.csv")]
      ;; failed, cancelled or expired; or still ready: it could not start, e.g. insufficient_credits
      ;; (buy credits, then (ev:bulk-start client id))
      [else (raise-user-error (format "job ~a: ~a (~a)" id (hash-ref done 'status) (hash-ref done 'error_code)))])
```

Each block creates one job: copy one of them, not several (every create is a new job, and a job that starts uses
credits). Or from a file (a path, or its content as bytes, a string or an input port), reviewed before it starts:

```racket
(define job
  (ev:bulk-create client #:file (string->path "customers.csv") #:column "email" #:start? #f))
(define id (hash-ref job 'id))

;; #:start? #f: the job is analyzed first, and a start before it is ready answers 409. Ask until it is ready.
(define deadline (+ (current-seconds) 600))
(define ready
  (let ask ([job job])
    (cond [(and (equal? (hash-ref job 'status) "analyzing") (< (current-seconds) deadline))
           (sleep 5)
           (ask (ev:bulk-get client id))]
          [else job])))

(if (equal? (hash-ref ready 'status) "ready")
    (printf "~a: ~a addresses to check\n" id (hash-ref ready 'unique_emails))
    (printf "not ready: ~a\n" (hash-ref ready 'status))) ; still analyzing, or failed
```

Stop here and look at the number: nothing has started, and nothing is charged yet. Starting a list of your own spends
credits, at most one for each address counted. To start it, use the id printed above:

```racket
(define id "job_3Fv8QpL2xM7nC1rT9kW4yB") ; the id printed above
(ev:bulk-start client id)
(define done
  (ev:bulk-wait client id #:timeout 3600
                #:on-progress (lambda (job) (printf "~a\n" (hash-ref job 'processed)))))
(when (equal? (hash-ref done 'status) "completed")
  ;; to a file, streamed: the best way for a large list
  (ev:bulk-download client id "results.csv"))
```

`ev:bulk-results` gives the whole file as bytes and `ev:bulk-results-for-each` hands them over piece by piece, both with a
filter, the columns or a range:

```racket
(define picked (ev:bulk-results client job-id #:filter '("valid" "catch_all") #:columns "email_only"))
(printf "~a bytes\n" (bytes-length picked))

(define size 0)
(ev:bulk-results-for-each client job-id (lambda (piece) (set! size (+ size (bytes-length piece)))))

(ev:bulk-results client job-id #:range "bytes=0-1048575")
```

A piece can end in the middle of a line. A failure on the way is raised, never taken for the end of the file.

A job created with `#:start? #f` is analyzed first and then waits in `ready`: call `ev:bulk-start` once it is `ready` (a
start while it is still `analyzing` answers `409`), then `ev:bulk-wait`, and check the job's status before downloading.
`ev:bulk-wait` also returns a job that waits in `ready` with an `error_code` (its start was refused).

`ev:bulk-download` writes into `<path>.<job id>.<options>.part` beside your file and moves it onto the path once it is
complete, replacing what was there. A symbolic link's target is replaced, and the file keeps its permission bits; on
macOS and Linux, a new file is readable only by you. A download that fails leaves the path as it was, and the next call
goes on where it stopped, when the API serves this file in parts: all rows, or `valid`, `invalid` or `unknown` alone
with `#:escape-formulas? #f`, each with the original columns. `#:resume? #f` starts over: do that when a call says that
the partial download does not match the result file. A directory or another non-file at either name raises
`exn:fail:filesystem` before any request. Run one download for each path at a time; leftover `.part` files hold result
rows and can be deleted.

On Windows, use version 1.0.3 or later: with 1.0.0 every `ev:bulk-download` failed there, and 1.0.1 and 1.0.2 left the
file read-only, so a second download to the same path failed. A download always starts over on Windows, and `#:resume?`
changes nothing: each call writes a new file of its own beside the path (`<path>.<job id>.<options>.<random>.part`) and
deletes it when the call fails. A program that is killed leaves that file: delete it. A symbolic link at the path raises
`exn:fail:filesystem` before any request, and the file gets the folder's permissions, also while it is being written and
when it replaces one. A read-only file is replaced too, and the new one is not read-only. Close a file that is open in
another program first: Windows does not let it be replaced.

Only an answer that says it is CSV is taken as a file, so the sign-in page of a hotel network never replaces your
results. A `#:range` that the API answers with the whole file (`200`) is refused with an `invalid-request-error`.

## Handle errors

Every failed call raises an `ev:api-error?`, a kind of `exn:fail`, with `ev:api-error-kind`, `ev:api-error-status` (0 when
no answer arrived), `ev:api-error-code`, `ev:api-error-message`, `ev:api-error-request-id` and
`ev:api-error-retry-after` (whole seconds, or `#f`). Branch on the kind or the code, never on the message.

```racket
(with-handlers ([ev:insufficient-credits-error?
                 (lambda (e) (printf "Buy credits; nothing was charged.\n"))]
                [ev:rate-limit-error?
                 (lambda (e) (printf "Retry in ~a seconds.\n" (or (ev:api-error-retry-after e) "a few")))]
                [ev:connection-error?
                 (lambda (e) (printf "No answer: ~a\n" (ev:api-error-code e)))] ; connection_error or timeout
                [ev:api-error?
                 (lambda (e) (printf "~a\n" (exn-message e)))]) ; the kind, the status, the code and the request id
  (ev:validate client "accepted@sandbox.email-validation.org"))
```

Kinds, each with its predicate (`ev:rate-limit-error?` and so on): `invalid-request-error` (400, 411, 413 and other 4xx,
a malformed job id before any request), `authentication-error` (401), `insufficient-credits-error` (402),
`permission-denied-error` (403), `not-found-error` (404), `conflict-error` (409), `rate-limit-error` (429),
`service-unavailable-error` (503), `server-error` (500, other 5xx, a redirect), `connection-error` (no answer, or a
certificate that was refused) and `email-validation-error` (an answer that is not what the API sends). A wrong argument,
such as an empty results filter, is an `exn:fail:contract` before any request.

## Retries, timeouts and cancellation

- A `429` or `503` of our API is never charged, so it is retried for every call (except `key_daily_cap`, which resets the
  next day), after its `Retry-After` (seconds or an HTTP date) or else a backoff with jitter (0.25 to 0.5 s, then 0.5
  to 1 s, doubling up to 4 to 8 s), at most `#:max-retries` times and only when the wait is at most `#:max-retry-wait`.
- A `429` or `503` without our error code and request id can come from a proxy after our API got the request. After one,
  as after no answer at all (network failure or timeout), only a GET or `ev:bulk-create` is retried. A validate, a bulk
  start or cancel may already have been charged or applied, so it is never sent twice.
- Nothing else is retried (other 4xx, 500, 502, 504).
- `ev:bulk-create` sends an `Idempotency-Key`, the same on every attempt of one call, so a list whose answer was lost
  is sent again and still makes one job, charged once. That key is random and ends with the call. **If your program
  may run twice** (a cron job, a queue, a restart), pass your own `#:idempotency-key`, the same for the same list, such
  as the SHA-256 of the file: within 24 hours the API answers with the first job, also when that one failed or was
  canceled. The API does not compare the content: another list of the same size under the same key gets the first job.
  The same key with another size, type or option is a `conflict-error`. A conflict with a `Retry-After` means the
  first upload is still being stored: look for its job before you send the list without that key.
- A bulk upload that still ends in a timeout or connection error may have created the job (and, unless `#:start?` was
  `#f`, charged it). Call it again with the same key of your own; without one, look first under **Bulk lists** in the
  dashboard (`/app/bulk/`, where an API job is an "Untitled list" with its upload time). A webhook cannot tell you: an
  API job sends `bulk.completed` or `bulk.failed` only to the endpoint passed as `#:webhook-endpoint-id`, and only when
  it ends.
- Every call takes `#:request-timeout`, seconds in place of the client's `#:timeout`.
- A break (Ctrl-C, or `break-thread` from another thread) stops a call or its wait at once with Racket's own
  `exn:break`, and nothing is sent after it. What was sent before may have been charged or applied.

```racket
(ev:credits client #:request-timeout 5)
```

For a large upload the timeout allows up to 32 seconds more, for bytes that still sit in the system's buffers. Every call
blocks its thread. To run several at once, call from several Racket threads, or use a bulk job.

## Verify webhooks

```racket
;; body: the request body exactly as received, as bytes or a string
;; headers: a hash or a list of pairs, with names in any case, as strings, symbols or bytes
(define (handle body headers)
  (with-handlers ([ev:webhook-verification-error? (lambda (e) 400)])
    (define event (ev:verify-webhook body headers (getenv "EV_WEBHOOK_SECRET")))
    (case (hash-ref event 'type #f)
      [("bulk.completed" "bulk.failed")
       (printf "~a has ended\n" (hash-ref (hash-ref event 'data) 'job_id))]
      [("credits.low")
       (printf "~a credits left\n" (hash-ref (hash-ref event 'data) 'balance))]
      [else (void)]) ; "Send test" in the dashboard, or a newer event
    204))
```

In a servlet of Racket's web server the body is `(request-post-data/raw request)`, and the headers are
`(map (lambda (h) (cons (header-field h) (header-value h))) (request-headers/raw request))`.

A failed check raises a `webhook-verification-error` whose `exn-message` is a fixed text. The timestamp may be at most
`#:tolerance` (default 300 seconds) from now. Retries reuse the `webhook-id` header: deduplicate on it, and answer 2xx
quickly. `ev:sign-webhook` signs a body to test your endpoint locally.

## Constants

```racket
ev:statuses                          ; '("valid" "invalid" "catch_all" "unknown" "disposable")
(assoc "valid" ev:reasons-by-status) ; the reasons of a status
(ev:reason-status "no_mailbox")      ; "invalid"
(ev:reason-action "no_mailbox")      ; "remove"
(ev:sandbox-address "catch_all")     ; "catch_all@sandbox.email-validation.org"
```

Also `reasons`, `actions`, `smtp-providers`, `bulk-job-statuses`, `terminal-bulk-job-statuses`, `bulk-job-error-codes`,
`error-codes`, `client-error-codes`, `webhook-events`, `default-base-url`, `eu-base-url`, `sandbox-domain`,
`default-webhook-tolerance` and `sdk-version`.

## Bring your own HTTP client

A transport is a procedure from a request to a response, for example on another HTTP library or for tests:

```racket
;; a transport for your tests, which sends nothing
(define test-client
  (ev:make-client "test"
                  #:transport (lambda (request)
                                (ev:make-response 200
                                                  #:headers '(("Content-Type" . "application/json"))
                                                  #:body "{\"balance\": 5}"))))
(unless (equal? 5 (hash-ref (ev:credits test-client) 'balance))
  (error "unexpected balance"))
```

`ev:request-method`, `-url`, `-headers` (a list of pairs), `-body` (bytes or `#f`), `-timeout`, `-transfer?` and `-drain`
read the request. A response's body is bytes, a string, an input port, or a procedure that writes the body to the output
port it is given and raises when the body ends early. Pass the answer's `Content-Type` on: results without `text/csv` are
refused. Call `ev:raise-transport-failure` when no answer arrived, with `#:timeout? #t` when it took too long.

The SDK runs the transport in a thread of its own, does the retries, and stops the thread with everything it opened when
the time is up. Call `(ev:request-progress! request)` whenever bytes of a large upload have moved: without it the whole
upload gets the timeout plus the time that 128 KiB a second would take. A transport of your own must check the server's
certificate and host name (Racket's own HTTP libraries do so only with `'secure`), never follow redirects (the key must
not travel to another host), never retry by itself, and use a fresh connection for each request.

The built-in one speaks HTTP/1.1 on Racket's TCP and TLS ports, opens a connection for each attempt and closes it after
the answer. It uses no proxy.

## Privacy

The API key travels only in the `Authorization` header: never in a URL, a log line, an error message, or the printed
form of the client or a request. A server's message or request id that quotes the key is left out of the error; the
error's code stands in for such a message. Checked addresses and file contents are never in an error. The SDK writes
nothing to standard output and has no telemetry.

## Licence

MIT, see LICENSE.
