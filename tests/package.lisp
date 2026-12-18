(defpackage #:event-backend-nio/tests
  (:use #:cl #:rove)
  (:export #:run-conformance))
(in-package #:event-backend-nio/tests)

(defun run-conformance ()
  "Set backend maker and run shared event-protocol/conformance suite.
Off ABCL, run this package's checks that JVM-only entry points signal
UNSUPPORTED-OPERATION."
  #+abcl
  (progn
    (assert (typep (funcall event-protocol:*default-event-backend-maker*)
                   'event-protocol:event-backend))
    (setf event-protocol/conformance:*test-backend-maker*
          #'event-backend-nio:make-nio-backend)
    (rove:run (asdf:find-system "event-protocol/conformance")))
  #-abcl
  (progn
    (format t "~&; event-backend-nio conformance skipped (ABCL only)~%")
    (rove:run-suite :event-backend-nio/tests)))
