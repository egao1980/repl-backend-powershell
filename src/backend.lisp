(in-package #:repl-backend-powershell)

;;; Starting the helper, attaching to one, leaving.

(defun default-powershell-command ()
  "(\"pwsh\") when PowerShell 7 is on PATH, else (\"powershell\") when only
Windows PowerShell is there, else (\"pwsh\")."
  (cond ((nth-value 1 (find-program "pwsh")) '("pwsh"))
        ((nth-value 1 (find-program "powershell")) '("powershell"))
        (t '("pwsh"))))

(defclass powershell-backend (repl-backend)
  ((command :initarg :command :initform (default-powershell-command) :accessor backend-command
            :type list
            :documentation "Program and leading arguments that start PowerShell; the
options, the helper script and its parameters are added after them."))
  (:documentation "PowerShell sessions through powershell/repl-server.ps1."))

(defun make-powershell-backend (&key (command (default-powershell-command)))
  "COMMAND starts PowerShell: (\"pwsh\"), (\"powershell\") for Windows PowerShell
5.1, (\"/opt/pwsh-preview/pwsh\") …"
  (check-type command cons)
  (make-instance 'powershell-backend :command command))

(defvar *server-script* nil
  "Pathname of the helper script, or NIL for the one shipped with the system.")

(defun server-script ()
  "Native namestring of the helper script."
  (uiop:native-namestring
   (or *server-script*
       (asdf:system-relative-pathname "repl-backend-powershell" "powershell/repl-server.ps1"))))

(defvar *spawn-arguments*
  '("-NoLogo" "-NoProfile" "-NonInteractive" "-ExecutionPolicy" "Bypass")
  "PowerShell's own options when the helper is spawned. No profile: the session
starts the same way everywhere. The execution policy matters on Windows only,
where the default refuses script files.")

;;; Connecting

(defun capability-keywords (names)
  "The known capability keywords the helper named, in table order."
  (remove-if-not (lambda (capability)
                   (member (string-downcase capability) names :test #'equal))
                 (known-capabilities)))

(defun open-connection (backend host port token &key process log-file)
  "Connect to a helper on HOST:PORT, start the reader thread and say hello
with TOKEN. → POWERSHELL-CONNECTION"
  (let* ((stream (handler-case
                     (io-socket:socket-connect host port :connect-timeout *connect-timeout*
                                                         :write-timeout *write-timeout*)
                   ((or io-socket:io-timeout io-socket:io-socket-error
                        usocket:socket-error usocket:ns-error)
                       (e)
                     (error 'repl-connection-error
                            :message (format nil "cannot connect to ~A:~D" host port) :cause e))))
         (conn (make-instance 'powershell-connection :backend backend :process process
                                                     :stream stream :host host :port port
                                                     :log-file log-file))
         (ready nil))
    (setf (reader-thread conn)
          (bt2:make-thread (lambda () (reader-loop conn))
                           :name (format nil "powershell repl reader ~A:~D" host port)))
    (unwind-protect
         (let ((reply (handler-case
                          (request conn "hello" `(("token" . ,token))
                                   :timeout (or *connect-timeout* 30))
                        (repl-timeout (e)
                          (error 'repl-connection-error
                                 :message "the helper did not answer the hello" :cause e)))))
           (when (jget reply "error")
             (error 'repl-connection-error
                    :message (format nil "the helper refused the connection: ~A"
                                     (jget (jget reply "error") "message"))))
           (setf (connection-capabilities conn)
                 (capability-keywords (jlist (jget reply "value") "capabilities")))
           (setf ready t)
           conn)
      (unless ready (close-wire conn "the hello failed")))))

(defmethod repl-connect ((backend powershell-backend) &key (host "127.0.0.1") port token)
  "Attach to a helper started by hand (pwsh -File repl-server.ps1 -Port N
-Token T -Keep). TOKEN is the secret it was started with or printed."
  (check-type port (integer 1 65535))
  (check-type token string)
  (open-connection backend host port token))

;;; Spawning

(defun file-tail (path &optional (max 4000))
  "The last MAX characters of the file at PATH, or NIL."
  (when (and path (probe-file path))
    (let ((text (handler-case (uiop:read-file-string path :external-format :utf-8)
                  ((or stream-error file-error) () ""))))
      (subseq text (max 0 (- (length text) max))))))

(defun read-port-file (path)
  "→ (values port token) once the helper wrote them, else NIL."
  (when (probe-file path)
    (let ((parts (uiop:split-string
                  (string-trim '(#\Space #\Newline #\Return)
                               (handler-case (uiop:read-file-string path)
                                 ((or stream-error file-error) () "")))
                  :separator " ")))
      (when (= (length parts) 2)
        (let ((port (parse-integer (first parts) :junk-allowed t)))
          (when port (values port (second parts))))))))

(defun reap-process (process &optional (seconds 5))
  "Wait up to SECONDS for PROCESS to exit, so it leaves no zombie. → NIL"
  (handler-case (process-protocol:wait process :timeout seconds)
    (process-protocol:process-error () nil))
  nil)

(defun kill-process (process)
  "Force-kill PROCESS and its descendants, then reap it. Errors from a process
that already exited are dropped. → NIL"
  (handler-case
      (handler-bind ((process-protocol:process-group-error
                       (lambda (c)
                         (let ((restart (find-restart 'continue c)))
                           (when restart (invoke-restart restart))))))
        (process-protocol:kill process :force t :tree t))
    (process-protocol:process-error () nil))
  (reap-process process))

(defun delete-file-when-free (path &optional (seconds 3))
  "Delete the file at PATH, trying for SECONDS: on Windows a process that
just died holds its files a moment longer. → true when the file is gone"
  (loop with deadline = (deadline-after seconds)
        do (handler-case (uiop:delete-file-if-exists path)
             (file-error () nil))
           (unless (probe-file path) (return t))
           (when (> (get-internal-real-time) deadline) (return nil))
           (sleep 0.05)))

(defun temporary-file (stamp type)
  (merge-pathnames (format nil "repl-powershell-~A.~A" stamp type) (uiop:temporary-directory)))

(defmethod repl-spawn ((backend powershell-backend) &key command directory env (timeout 60))
  "Start COMMAND (default: the backend's) running the helper, wait TIMEOUT
seconds for its port and connect. The helper's own stdout and stderr go to
CONNECTION-LOG-FILE; the session's output is captured over the wire."
  (let* ((command (or command (backend-command backend)))
         (stamp (format nil "~36R" (random (expt 36 10) (make-random-state t))))
         (port-file (temporary-file stamp "port"))
         (log-file (temporary-file stamp "log")))
    (multiple-value-bind (program found) (find-program (first command))
      (unless found
        (error 'repl-spawn-error :message (format nil "cannot find ~A" (first command))))
      (let ((process
              (handler-case
                  (process-protocol:launch
                   (append (list program) (rest command) *spawn-arguments*
                           (list "-File" (server-script)
                                 "-PortFile" (uiop:native-namestring port-file)))
                   :output log-file :error :output :directory directory :env env
                   :process-group (and (process-protocol:supports-p :process-group) t))
                ;; SBCL's RUN-PROGRAM signals a SIMPLE-ERROR for a missing program
                ((or process-protocol:process-error file-error simple-error) (e)
                  (error 'repl-spawn-error :message (format nil "cannot run ~{~A~^ ~}" command)
                                           :cause e))))
            (connected nil))
        (flet ((fail (message &optional cause)
                 (error 'repl-spawn-error :message message :cause cause
                                          :log (file-tail log-file))))
          (unwind-protect
               (let ((deadline (deadline-after timeout)))
                 (loop
                   (multiple-value-bind (port token) (read-port-file port-file)
                     (when port
                       (return
                         (prog1 (handler-case
                                    (open-connection backend "127.0.0.1" port token
                                                     :process process :log-file log-file)
                                  (repl-connection-error (e)
                                    (fail "cannot connect to the helper" e)))
                           (setf connected t)))))
                   (unless (process-protocol:alive-p process)
                     (fail "PowerShell exited before the helper was listening"))
                   (when (> (get-internal-real-time) deadline)
                     (fail (format nil "no helper port after ~D s" timeout)))
                   (sleep 0.02)))
            (delete-file-when-free port-file)
            (unless connected
              (kill-process process)
              (delete-file-when-free log-file))))))))

(defmethod repl-disconnect ((conn powershell-connection) &key kill)
  "Close CONN. A spawned helper exits when its client leaves; with KILL it is
killed with everything it started."
  (close-wire conn)
  (let ((process (connection-process conn)))
    (when process
      (if kill
          (kill-process process)
          (reap-process process))))
  (when (connection-log-file conn)
    (delete-file-when-free (connection-log-file conn)))
  conn)
