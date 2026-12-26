(defsystem "event-backend-nio"
  :version "0.1.5"
  :description "JVM NIO Selector backend for event-protocol (ABCL)"
  :author "Nikolai Matiushev"
  :license "MIT"
  :depends-on ((:version "event-protocol" "0.9.0") "bordeaux-threads" "cl-stack-executors")
  :serial t
  :pathname "src"
  :components ((:file "package")
               (:file "backend")
               (:file "submit"))
  :in-order-to ((test-op (test-op "event-backend-nio/tests")))
  :properties
  (:cl-repo (:provides ("event-backend-nio"))))

(defsystem "event-backend-nio/tests"
  :depends-on ("event-backend-nio" "event-protocol/conformance" (:version "rove" "0.15.1") (:version "rove-fixtures" "0.1.2"))
  :pathname "tests"
  :serial t
  :components ((:file "package")
               (:file "conformance")
               (:file "non-abcl"))
  :perform (test-op (o c)
             (unless (symbol-call :event-backend-nio/tests :run-conformance)
               (error "event-protocol/conformance failed against nio"))))
