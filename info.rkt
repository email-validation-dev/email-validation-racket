#lang info
(define collection "email-validation")
(define pkg-desc "Official Racket SDK for the email-validation.org API")
(define pkg-authors '(support@email-validation.org))
;; sdk-version in private/vocabulary.rkt; Racket takes no third number that is 0: 1.1.0 is "1.1" here
(define version "1.0.1")
(define license 'MIT)
(define deps '(("base" #:version "9.3")))
