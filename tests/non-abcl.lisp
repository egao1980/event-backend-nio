(in-package #:event-backend-nio/tests)

;;; Off ABCL the system must load and the JVM-only entry points must
;;; signal EVENT-PROTOCOL:UNSUPPORTED-OPERATION (issue #8).

#-abcl
(defun %fake-loop (backend)
  (make-instance 'event-backend-nio::nio-loop :backend backend :selector nil))

#-abcl
(deftest non-abcl-unsupported-operation
  (let* ((backend (make-instance 'event-backend-nio:nio-backend))
         (lp (%fake-loop backend))
         (handle (make-instance 'event-backend-nio::nio-handle
                                :loop lp :kind :io :fn nil)))
    (testing "make-nio-backend"
      (ok (signals (event-backend-nio:make-nio-backend)
            'event-protocol:unsupported-operation)))
    (testing "make-event-loop"
      (ok (signals (event-protocol:make-event-loop backend)
            'event-protocol:unsupported-operation)))
    (testing "register-io"
      (ok (signals (event-protocol:register-io backend lp nil :read
                                               (lambda ()))
            'event-protocol:unsupported-operation)))
    (testing "update-io"
      (ok (signals (event-protocol:update-io backend handle :write
                                             :callback (lambda ()))
            'event-protocol:unsupported-operation)))))
