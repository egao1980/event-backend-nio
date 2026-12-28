(in-package #:event-backend-nio)

;;; JVM NIO Selector event loop for ABCL (java.nio.channels.Selector).
;;; register-io accepts a java.nio.channels.SelectableChannel (not an OS fd int).

(eval-when (:compile-toplevel :load-toplevel :execute)
  (define-condition non-abcl-warning (style-warning simple-condition) ()
    (:documentation "Signaled off ABCL: JVM NIO entry points signal
UNSUPPORTED-OPERATION there. A style warning so COMPILE-FILE still succeeds."))
  #-abcl
  (warn 'non-abcl-warning
        :format-control "event-backend-nio: designed for ABCL; other impls lack JVM NIO interop."))

(defclass nio-backend (event-backend)
  ()
  (:default-initargs :name "nio"))

(defun make-nio-backend ()
  #-abcl
  (error 'unsupported-operation
         :operation 'make-nio-backend
         :message "event-backend-nio requires ABCL (JVM NIO)")
  #+abcl
  (make-instance 'nio-backend))

#+abcl
(register-event-backend-maker #'make-nio-backend)

(defclass nio-loop (event-loop)
  ((selector :initarg :selector :reader nio-loop-selector)
   (lock :initform (stack-concurrency:make-lock :name "nio-loop") :reader nio-loop-lock)
   (defer-queue :initform nil :accessor nio-loop-defer-queue)
   (timers :initform nil :accessor nio-loop-timers) ; sorted by deadline ascending
   (stop-p :initform nil :accessor nio-loop-stop-p
           :documentation "True once the RUN in progress was told to return.")
   (io-count :initform 0 :accessor nio-loop-io-count)
   (submit-pool :initform nil :accessor nio-loop-submit-pool)))

(defclass nio-handle (event-handle)
  ((kind :initarg :kind :reader nio-handle-kind)
   (fn :initarg :fn :accessor nio-handle-fn)
   (deadline :initarg :deadline :accessor nio-handle-deadline :initform nil)
   (key :initarg :key :accessor nio-handle-key :initform nil)
   (direction :initarg :direction :accessor nio-handle-direction :initform nil)))

(defun %ensure-submit-pool (loop)
  "LOOP's submit pool, made on first use, and never once a close has begun."
  (with-open-event-loop (loop)
    (or (nio-loop-submit-pool loop)
        (setf (nio-loop-submit-pool loop)
              (make-thread-pool
               :name (format nil "event-submit-~A"
                             (backend-name (event-loop-backend loop))))))))

(defun %shutdown-submit-pool (loop)
  "Stop LOOP's submit pool without joining it: a worker ends when its thunk
returns, and thunks not started never run."
  (let ((pool (shiftf (nio-loop-submit-pool loop) nil)))
    (when pool
      (executor-shutdown pool :wait nil))))

(defun %now ()
  (/ (get-internal-real-time) (float internal-time-units-per-second 1d0)))

#+abcl
(defun %jcall (method obj &rest args)
  (apply #'java:jcall method obj args))

#+abcl
(defun %jstatic (method class &rest args)
  (apply #'java:jstatic method class args))

(defmethod make-event-loop ((backend nio-backend) &key)
  #+abcl
  (let ((sel (%jstatic "open" "java.nio.channels.Selector")))
    (make-instance 'nio-loop :backend backend :selector sel))
  #-abcl
  (error 'unsupported-operation :operation 'make-event-loop
         :message "event-backend-nio requires ABCL"))

(defmethod break-event-loop ((backend nio-backend) (loop nio-loop))
  (setf (nio-loop-stop-p loop) t))

(defmethod cancel-event-handles ((backend nio-backend) (loop nio-loop))
  (%shutdown-submit-pool loop)
  (stack-concurrency:with-lock ((nio-loop-lock loop))
    (setf (nio-loop-defer-queue loop) nil
          (nio-loop-timers loop) nil)))

(defmethod release-event-loop ((backend nio-backend) (loop nio-loop))
  "Closing the Selector cancels the keys REGISTER-IO made."
  #+abcl
  (%jcall "close" (nio-loop-selector loop)))

(defun %take-deferred (loop)
  "LOOP's deferred handles, oldest first; the queue is left empty."
  (stack-concurrency:with-lock ((nio-loop-lock loop))
    (nreverse (shiftf (nio-loop-defer-queue loop) nil))))

(defmethod signal-event-loop ((backend nio-backend) (loop nio-loop))
  #+abcl
  (%jcall "wakeup" (nio-loop-selector loop)))

(defmethod defer ((backend nio-backend) (loop nio-loop) function &key)
  (check-event-loop-open loop)
  (let ((h (make-instance 'nio-handle
                          :loop loop :kind :defer :fn function)))
    (stack-concurrency:with-lock ((nio-loop-lock loop))
      (push h (nio-loop-defer-queue loop)))
    (wake backend loop)
    h))

(defun %insert-timer (loop handle)
  "Insert HANDLE into LOOP's timer list sorted by ascending deadline."
  (let* ((dl (nio-handle-deadline handle))
         (timers (nio-loop-timers loop))
         (pos (or (position-if (lambda (h) (> (nio-handle-deadline h) dl)) timers)
                  (length timers))))
    (setf (nio-loop-timers loop)
          (append (subseq timers 0 pos) (list handle) (subseq timers pos)))))

(defmethod sleep* ((backend nio-backend) (loop nio-loop) seconds &key callback)
  (check-event-loop-open loop)
  (let* ((sec (max 0d0 (float seconds 1d0)))
         (h (make-instance 'nio-handle
                           :loop loop
                           :kind :timer
                           :fn (or callback (lambda ()))
                           :deadline (+ (%now) sec))))
    (stack-concurrency:with-lock ((nio-loop-lock loop))
      (%insert-timer loop h))
    (wake backend loop)
    h))

(defmethod cancel ((backend nio-backend) (handle nio-handle))
  (call-next-method)
  (let ((loop (event-handle-loop handle)))
    (case (nio-handle-kind handle)
      ;; A canceled timer is no work: a default RUN does not wait for it.
      (:timer
       (stack-concurrency:with-lock ((nio-loop-lock loop))
         (setf (nio-loop-timers loop) (remove handle (nio-loop-timers loop)))))
      #+abcl
      (:io
       (let ((key (shiftf (nio-handle-key handle) nil)))
         (when key
           (ignore-errors (%jcall "cancel" key))
           (unless (event-loop-closed-p loop)
             (decf (nio-loop-io-count loop))
             (ignore-errors (%jcall "selectNow" (nio-loop-selector loop)))))))))
  handle)

(defun %direction-ops (direction)
  #+abcl
  (let ((read (java:jfield "java.nio.channels.SelectionKey" "OP_READ"))
        (write (java:jfield "java.nio.channels.SelectionKey" "OP_WRITE")))
    (ecase direction
      (:read read)
      (:write write)
      (:read-write (logior read write))
      (:none 0)))
  #-abcl
  (declare (ignore direction))
  #-abcl
  0)

(defmethod register-io ((backend nio-backend) (loop nio-loop) fd direction callback &key)
  "FD must be a java.nio.channels.SelectableChannel (non-blocking)."
  (declare (ignorable fd direction callback))
  (check-event-loop-open loop)
  #+abcl
  (progn
    (unless (and (java:java-object-p fd)
                 (java:jinstance-of-p fd (java:jclass "java.nio.channels.SelectableChannel")))
      (error 'event-io-error
             :message "nio register-io expects a SelectableChannel"))
    (when (%jcall "isBlocking" fd)
      (%jcall "configureBlocking" fd (java:make-immediate-object nil :boolean)))
    (let* ((ops (%direction-ops direction))
           (h (make-instance 'nio-handle
                             :loop loop :kind :io :fn callback
                             :direction direction))
           (key (%jcall "register" fd (nio-loop-selector loop) ops h)))
      (setf (nio-handle-key h) key)
      (incf (nio-loop-io-count loop))
      (wake backend loop)
      h))
  #-abcl
  (error 'unsupported-operation :operation 'register-io
                                :message "event-backend-nio requires ABCL"))

(defmethod update-io ((backend nio-backend) (handle nio-handle) direction &key callback)
  (declare (ignorable direction callback))
  (unless (eq (nio-handle-kind handle) :io)
    (error 'unsupported-operation :operation 'update-io
                                  :message "update-io only applies to IO handles"))
  #+abcl
  (let ((key (nio-handle-key handle)))
    (unless key
      (error 'event-io-error :message "IO handle has no SelectionKey"))
    (when callback
      (setf (nio-handle-fn handle) callback))
    (setf (nio-handle-direction handle) direction)
    (%jcall "interestOps" key (%direction-ops direction))
    (wake backend (event-handle-loop handle))
    handle)
  #-abcl
  (error 'unsupported-operation :operation 'update-io
                                :message "event-backend-nio requires ABCL"))

(defun %call-handles (loop kind handles)
  (loop for h in handles
        until (event-loop-closed-p loop)
        unless (event-handle-canceled-p h)
          do (call-event-callback loop kind (nio-handle-fn h))))

(defun %take-due-timers (loop)
  "The timers of LOOP that are due, earliest first; they are timers of LOOP no more."
  (let ((now (%now)))
    (stack-concurrency:with-lock ((nio-loop-lock loop))
      (loop for h = (first (nio-loop-timers loop))
            while (and h (<= (nio-handle-deadline h) now))
            collect (pop (nio-loop-timers loop))))))

(defun %next-timeout-ms (loop)
  "Milliseconds until next timer, or NIL if none, or 0 if overdue/defer pending.
A WAKE-CALL queued meanwhile has woken the selector: its next select returns at once."
  (stack-concurrency:with-lock ((nio-loop-lock loop))
    (let ((h (first (nio-loop-timers loop))))
      (cond ((nio-loop-defer-queue loop) 0)
            (h (max 0 (ceiling (* 1000d0 (- (nio-handle-deadline h) (%now))))))))))

(defun %idle-p (loop)
  "True when nothing is left that can call back on LOOP."
  (and (not (event-loop-work-pending-p loop))
       (stack-concurrency:with-lock ((nio-loop-lock loop))
         (and (null (nio-loop-defer-queue loop))
              (null (nio-loop-timers loop))
              (zerop (nio-loop-io-count loop))))))

#+abcl
(defun %process-selected (loop)
  (let* ((sel (nio-loop-selector loop))
         (keys (%jcall "selectedKeys" sel))
         (iter (%jcall "iterator" keys)))
    (loop while (and (not (event-loop-closed-p loop))
                     (%jcall "hasNext" iter))
          do (let* ((key (%jcall "next" iter))
                    (h (%jcall "attachment" key)))
               (%jcall "remove" iter)
               (when (and (typep h 'nio-handle)
                          (not (event-handle-canceled-p h))
                          (nio-handle-fn h))
                 (call-event-callback loop "io" (nio-handle-fn h)
                                      (if (%jcall "isValid" key) :ok :error)))))))

(defmethod run ((backend nio-backend) (loop nio-loop) &key (stop-when-idle t))
  (declare (ignorable stop-when-idle))
  #+abcl
  (with-event-loop-run (backend loop)
    (unwind-protect
         (loop with selector = (nio-loop-selector loop)
               do (%call-handles loop "defer" (%take-deferred loop))
                  (run-wake-calls loop)
               until (nio-loop-stop-p loop)
               do (%call-handles loop "timer" (%take-due-timers loop))
               until (or (nio-loop-stop-p loop)
                         (and stop-when-idle (%idle-p loop)))
               do (let ((timeout (%next-timeout-ms loop)))
                    (cond ((null timeout)
                           ;; IO, submitted work or a STOP: each of them wakes the selector.
                           (%jcall "select" selector))
                          ((zerop timeout)
                           (%jcall "selectNow" selector))
                          (t
                           (%jcall "select" selector timeout))))
                  (%process-selected loop)
               until (nio-loop-stop-p loop))
      (setf (nio-loop-stop-p loop) nil)))
  #-abcl
  (error 'unsupported-operation :operation 'run
                                :message "event-backend-nio requires ABCL"))
