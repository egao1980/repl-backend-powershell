(in-package #:repl-backend-powershell/tests)

(process-backend-uiop:use-uiop-process-backend)

(defparameter *powershell-command*
  (let ((command (uiop:getenv "REPL_BACKEND_POWERSHELL_COMMAND")))
    (if (and command (plusp (length command)))
        (uiop:split-string command :separator " ")
        (default-powershell-command)))
  "How the tests start PowerShell; REPL_BACKEND_POWERSHELL_COMMAND overrides it.")

(defun program-path (name)
  "Full path of program NAME, or NIL when it is not on PATH."
  (multiple-value-bind (path found) (find-program name)
    (and found path)))

(defun powershell-available-p ()
  (and (program-path (first *powershell-command*)) t))

(defun windows-powershell-command ()
  "(\"powershell\") when Windows PowerShell is there and is not what the tests
already run, else NIL."
  (and (program-path "powershell")
       (not (equal (first *powershell-command*) "powershell"))
       (not (equal (program-path "powershell") (program-path (first *powershell-command*))))
       '("powershell")))

(defmacro with-session ((conn &key (command '*powershell-command*)) &body body)
  "Run BODY with CONN, a fresh PowerShell session; skip when there is no PowerShell."
  `(if (powershell-available-p)
       (let ((,conn (repl-spawn (make-powershell-backend :command ,command))))
         (unwind-protect (progn ,@body)
           (repl-disconnect ,conn :kill t)))
       (skip "no pwsh or powershell on PATH")))

(defmacro with-debugger-session ((conn) &body body)
  "As WITH-SESSION, for tests of the debugger: skipped when this PowerShell
has none (Windows PowerShell 5.1)."
  `(with-session (,conn)
     (if (repl-capability-p ,conn :break-on-error)
         (progn ,@body)
         (skip "this PowerShell does not stop on errors"))))

(defun lines (&rest lines)
  "LINES joined with newlines: a PowerShell snippet."
  (format nil "~{~A~^~%~}" lines))

(defun value (result)
  "The first printed value of an EVAL-RESULT, else the object itself."
  (if (typep result 'eval-result)
      (first (eval-result-values result))
      result))

(defun quoted (text)
  "TEXT as a PowerShell single-quoted string."
  (format nil "'~A'" (uiop:frob-substrings text '("'") "''")))

(defun restart-named (state name)
  (let ((restart (find name (debugger-state-restarts state)
                       :key #'restart-info-name :test #'string-equal)))
    (and restart (restart-info-index restart))))

(defun leave-debugger (conn)
  (loop for state = (repl-debugger-state conn)
        while state
        do (repl-invoke-restart conn (restart-named state "ABORT"))))

(defun trace-texts (conn)
  "Texts of the queued :TRACE events, oldest first."
  (loop for event in (repl-events conn)
        when (eq (repl-event-kind event) :trace)
          collect (repl-event-data event)))

(defun wait-until (predicate &optional (seconds 5))
  "Poll PREDICATE for SECONDS. → its value, or NIL."
  (loop with deadline = (+ (get-internal-real-time) (* seconds internal-time-units-per-second))
        do (let ((value (funcall predicate)))
             (when value (return value)))
           (when (> (get-internal-real-time) deadline) (return nil))
           (sleep 0.02)))

(defun delete-directory-when-free (directory &optional (seconds 5))
  "Delete DIRECTORY and what is in it. On Windows a process that was just
killed holds its files a moment longer, so try for SECONDS."
  (loop with deadline = (+ (get-internal-real-time) (* seconds internal-time-units-per-second))
        do (handler-case
               (return (uiop:delete-directory-tree directory :validate t
                                                             :if-does-not-exist :ignore))
             (file-error (e)
               (when (> (get-internal-real-time) deadline) (error e))
               (sleep 0.1)))))

(defmacro with-temporary-directory ((directory) &body body)
  `(let ((,directory (uiop:ensure-directory-pathname
                      (uiop:merge-pathnames*
                       (format nil "repl-powershell-test-~36R/"
                               (random (expt 36 8) (make-random-state t)))
                       (uiop:temporary-directory)))))
     (ensure-directories-exist ,directory)
     (unwind-protect (progn ,@body)
       (delete-directory-when-free ,directory))))

(defun write-file (path text)
  (with-open-file (out path :direction :output :if-exists :supersede :external-format :utf-8)
    (write-string text out))
  path)

(defun in-order-p (text &rest parts)
  "True when PARTS show in TEXT one after another."
  (loop with start = 0
        for part in parts
        for at = (search part text :start2 start)
        always at
        do (setf start (+ at (length part)))))
