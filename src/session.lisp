(in-package #:repl-backend-powershell)

;;; The repl-protocol operations on a PowerShell session.

(defmethod repl-capabilities ((conn powershell-connection))
  "What this session's PowerShell can do, as its helper reported: Windows
PowerShell 5.1 has no debugger capabilities."
  (connection-capabilities conn))

(defun context-name (package context)
  "The module name or directory for the wire. :PACKAGE is the Lisp name of
:CONTEXT and wins."
  (let ((name (or package context)))
    (etypecase name
      (null :null)
      (string name)
      (pathname (uiop:native-namestring name))
      (symbol (string name)))))

(defun file-name (file)
  (etypecase file
    (null :null)
    (string file)
    (pathname (uiop:native-namestring file))))

;;; Connection info

(defmethod repl-connection-info ((conn powershell-connection))
  (let ((info (ask conn "info" '())))
    (make-instance 'connection-info
                   :pid (jget info "pid")
                   :language :powershell
                   :implementation (jget info "implementation")
                   :version (jget info "version")
                   :features (jlist info "features")
                   :context (jget info "context")
                   :server-version (jget info "server_version"))))

;;; Evaluation

(defmethod repl-eval ((conn powershell-connection) string
                      &key package context (timeout *repl-timeout*))
  "Run STRING at the top level of the session, or in CONTEXT: a loaded module
(its script scope) or a directory (the location for this run). The values
are the output objects, each printed as PowerShell code where that is
possible; the output is what the host and the other streams showed. Code
that does not parse is an aborted result."
  (run conn "eval" `(("code" . ,string) ("context" . ,(context-name package context)))
       :timeout timeout))

(defmethod repl-interrupt ((conn powershell-connection) &key thread)
  "Stop the running pipeline, as Ctrl-C does."
  (declare (ignore thread))
  (post conn "interrupt" '() :wait nil)
  t)

(defmethod repl-load-system ((conn powershell-connection) name)
  "Import module NAME (a name, a .psm1 or a .psd1) with -Force, so a changed
module is loaded again; a .ps1 file is dot-sourced into the global scope."
  (run conn "load" `(("name" . ,(file-name name)))))

(defmethod repl-compile-string ((conn powershell-connection) string
                                &key package context filename position line
                                  (timeout *repl-timeout*))
  "Parse STRING, report what the parser found as notes and, when it parsed,
define it globally (or in module CONTEXT) as code of FILENAME starting at
LINE (1-based) or at character POSITION (0-based) of the file."
  (run conn "compile" `(("code" . ,string)
                        ("context" . ,(context-name package context))
                        ("filename" . ,(file-name filename))
                        ("position" . ,(opt position))
                        ("line" . ,(opt line)))
       :timeout timeout))

(defmethod repl-compile-file ((conn powershell-connection) pathname &key load)
  "Parse the file for its notes; with LOAD also load it as REPL-LOAD-SYSTEM does."
  (run conn "compile-file" `(("path" . ,(file-name pathname)) ("load" . ,(and load t)))))

;;; Debugger

(defun stop-argument (state)
  (cons "stop" (debugger-state-id state)))

(defun in-stop (conn capability op &rest arguments)
  "Ask OP about the innermost stop."
  (require-capability conn capability)
  (let ((state (session-require-debugger conn)))
    (ask conn op (cons (stop-argument state) arguments) :state state)))

(defmethod repl-backtrace ((conn powershell-connection) &key (start 0) end)
  (parse-frames (in-stop conn :backtrace "backtrace" (cons "start" start) (cons "end" (opt end)))))

(defmethod repl-frame-locals ((conn powershell-connection) frame)
  "The variables of FRAME's own scope; for the top-level frame the globals
the session added."
  (map 'list (lambda (local)
               (make-instance 'frame-local :name (jget local "name")
                                           :id (jget local "id")
                                           :value (jget local "value")))
       (in-stop conn :frame-locals "frame-locals" (cons "frame" frame))))

(defmethod repl-frame-source ((conn powershell-connection) frame)
  (parse-location (in-stop conn :frame-source "frame-source" (cons "frame" frame))))

(defmethod repl-eval-in-frame ((conn powershell-connection) frame string
                               &key package context (timeout *repl-timeout*))
  "Run STRING where the code stopped (frame 0: it reads and sets the live
variables) or with the variables of an outer FRAME. → the printed values
joined by newlines (a string)."
  (declare (ignore package context))
  (require-capability conn :eval-in-frame)
  (let* ((state (session-require-debugger conn))
         (result (run conn "frame-eval" `(,(stop-argument state) ("frame" . ,frame) ("code" . ,string))
                      :timeout timeout :state state)))
    (cond ((not (typep result 'eval-result)) result)
          ((eval-result-aborted-p result)
           (error 'repl-remote-error :reason (eval-result-reason result)))
          (t (session-note-output conn (eval-result-output result))
             (format nil "~{~A~^~%~}" (eval-result-values result))))))

(defun stop-at-level (conn level)
  "The stop of LEVEL, or the innermost one."
  (if level
      (or (find-stop conn #'debugger-state-level level)
          (error 'repl-not-in-debugger))
      (session-require-debugger conn)))

(defmethod repl-invoke-restart ((conn powershell-connection) restart
                                &key level (timeout *repl-timeout*))
  "ABORT stops the run: an aborted result. CONTINUE lets the code go on: an
error takes its course (a handler, the next statement, or the end of the
run), a break or step stop resumes."
  (require-capability conn :break-on-error 'repl-invoke-restart)
  (let* ((state (stop-at-level conn level))
         (count (length (debugger-state-restarts state))))
    (unless (and (integerp restart) (< -1 restart count))
      (error 'repl-invalid-restart :index restart :count count))
    (run conn "restart" `(,(stop-argument state) ("index" . ,restart))
         :timeout timeout :state state)))

(defmethod repl-step ((conn powershell-connection) frame
                      &key (mode :into) (timeout *repl-timeout*))
  "Resume a stop with the debugger's own stepping: into the next statement
(:INTO), over calls (:NEXT), or out of the current function (:OUT). FRAME
is not used: PowerShell steps from where it stopped."
  (check-type mode (member :into :next :out))
  (require-capability conn :step)
  (let ((state (session-require-debugger conn)))
    (run conn "step" `(,(stop-argument state) ("frame" . ,frame)
                       ("mode" . ,(string-downcase mode)))
         :timeout timeout :state state)))

;;; Inspector

(defun parse-view (view)
  (and view
       (make-instance 'inspector-view
                      :title (jget view "title")
                      :id (jget view "id")
                      :parts (loop for part in (jlist view "parts")
                                   collect (make-instance
                                            'inspector-part
                                            :kind (if (equal (jget part "kind") "value") :value :text)
                                            :text (jget part "text")
                                            :index (jget part "index"))))))

(defmethod repl-inspect ((conn powershell-connection) string &key package context)
  "Run STRING and inspect what it gave: one object, or the array of them."
  (parse-view (ask conn "inspect" `(("code" . ,string)
                                    ("context" . ,(context-name package context))))))

(defmethod repl-inspect-result ((conn powershell-connection) (result eval-result) &optional (index 0))
  (parse-view (ask conn "inspect-result" `(("result" . ,(opt (eval-result-id result)))
                                           ("index" . ,index)))))

(defmethod repl-inspect-part ((conn powershell-connection) index)
  (parse-view (ask conn "inspect-part" `(("index" . ,index)))))

(defmethod repl-inspector-pop ((conn powershell-connection))
  (parse-view (ask conn "inspector-pop" '())))

(defmethod repl-inspector-next ((conn powershell-connection))
  (parse-view (ask conn "inspector-next" '())))

(defmethod repl-inspect-frame-var ((conn powershell-connection) frame var)
  "VAR is a FRAME-LOCAL-ID or a variable name."
  (parse-view (in-stop conn :inspect-frame-var "inspect-frame-var"
                       (cons "frame" frame) (cons "var" var))))

(defmethod repl-inspect-condition ((conn powershell-connection))
  (parse-view (in-stop conn :inspect-condition "inspect-condition")))

;;; Look-up

(defun look-up (conn op name package context)
  (ask conn op `(("name" . ,(string name)) ("context" . ,(context-name package context)))))

(defmethod repl-describe ((conn powershell-connection) name &key package context)
  "A command (cmdlet, function, alias, application) or a $variable."
  (look-up conn "describe" name package context))

(defmethod repl-documentation ((conn powershell-connection) name &key package context)
  "The synopsis and description of NAME's help, or NIL when it has none."
  (look-up conn "documentation" name package context))

(defmethod repl-arglist ((conn powershell-connection) name &key package context)
  "The syntax of command NAME, one parameter set per line."
  (look-up conn "arglist" name package context))

(defmethod repl-completions ((conn powershell-connection) prefix &key package context)
  "What tab completion offers for PREFIX."
  (declare (ignore package context))
  (coerce (ask conn "completions" `(("prefix" . ,prefix))) 'list))

(defmethod repl-apropos ((conn powershell-connection) pattern &key package context external-only)
  "Commands and $variables whose names contain PATTERN."
  (declare (ignore package context external-only))
  (coerce (ask conn "apropos" `(("pattern" . ,pattern))) 'list))

(defmethod repl-find-definitions ((conn powershell-connection) name &key package context)
  "Where function NAME was defined: file and line when it came from a file."
  (map 'list (lambda (entry)
               (make-instance 'xref-entry :name (jget entry "name")
                                          :location (parse-location entry)))
       (look-up conn "find-definitions" name package context)))

(defmethod repl-macroexpand ((conn powershell-connection) string &key package context all)
  "STRING with its aliases replaced by the commands they name; a
double-quoted string is expanded with its variables. A string with $(…)
is refused: expanding it would run code."
  (declare (ignore package context all))
  (ask conn "macroexpand" `(("code" . ,string))))

;;; Threads

(defmethod repl-list-threads ((conn powershell-connection))
  "The runspaces of the process and the session's jobs."
  (map 'list (lambda (thread)
               (make-instance 'thread-info :index (jget thread "index")
                                           :id (jget thread "id")
                                           :name (jget thread "name")
                                           :status (jget thread "status")))
       (ask conn "threads" '())))

(defmethod repl-kill-thread ((conn powershell-connection) index)
  "Stop the job at INDEX of the last REPL-LIST-THREADS. Runspaces are refused."
  (check-type index (integer 0))
  (ask conn "kill-thread" `(("index" . ,index)))
  t)

;;; Trace

(defun trace-request (conn op spec)
  (coerce (ask conn op `(("spec" . ,(if (eq spec :all) ":all" (string spec))))) 'list))

(defmethod repl-trace ((conn powershell-connection) spec &key package context)
  "Trace command SPEC: each call and what it returned is a :TRACE event. With
:ALL every line the session runs is one (Set-PSDebug -Trace 1)."
  (declare (ignore package context))
  (trace-request conn "trace" spec))

(defmethod repl-untrace ((conn powershell-connection) spec &key package context)
  "Stop tracing SPEC, or with :ALL everything."
  (declare (ignore package context))
  (trace-request conn "untrace" spec))
