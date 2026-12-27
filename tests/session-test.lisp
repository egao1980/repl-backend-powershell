(in-package #:repl-backend-powershell/tests)

;;; What the conformance suite does not ask: PowerShell's own behaviour.

;;; The package uses REPL-PROTOCOL, so a DEFUN under one of its exported names
;;; replaces the protocol's function for every backend in the image.
(deftest protocol-functions-left-alone
  (let ((own (asdf:system-source-directory "repl-backend-powershell")))
    (do-external-symbols (symbol '#:repl-protocol)
      (when (and (fboundp symbol)
                 (not (typep (fdefinition symbol) 'generic-function))
                 (not (macro-function symbol)))
        (let ((file #+sbcl (let ((source (sb-introspect:find-definition-source (fdefinition symbol))))
                             (sb-introspect:definition-source-pathname source))
                    #-sbcl nil))
          (when file
            (ng (uiop:subpathp (translate-logical-pathname file) own)
                (format nil "~(~A~) is not defined here" symbol))))))))

(deftest eval-values
  (with-session (conn)
    (testing "one printed string per output object"
      (ok (equal (eval-result-values (repl-eval conn "1+2")) '("3")))
      (ok (equal (eval-result-values (repl-eval conn "'a'; 2; $true; 1.5"))
                 '("'a'" "2" "$true" "1.5")))
      (ok (equal (eval-result-values (repl-eval conn "@(1, 2)")) '("1" "2"))
          "a pipeline unrolls an array")
      (ok (equal (eval-result-values (repl-eval conn ",@(1, 2)")) '("@(1, 2)")))
      (ok (equal (eval-result-values (repl-eval conn "@{ k = 1 }")) '("@{k = 1}")))
      (ok (equal (eval-result-values (repl-eval conn "'it''s'")) '("'it''s'"))))
    (testing "no objects, no values"
      (let ((result (repl-eval conn "$quiet = 5")))
        (ok (null (eval-result-values result)))
        (ok (not (eval-result-aborted-p result)))))
    (testing "state stays: variables, functions, classes"
      (repl-eval conn "function Get-Kept { $quiet * 2 }")
      (ok (equal (value (repl-eval conn "Get-Kept")) "10"))
      (repl-eval conn "class Kept { [int] Twice([int] $x) { return $x * 2 } }")
      (ok (equal (value (repl-eval conn "[Kept]::new().Twice(4)")) "8")))
    (testing "code that does not parse is an aborted result"
      (let ((result (repl-eval conn "function Get-Broken { (")))
        (ok (eval-result-aborted-p result))
        (ok (search "line 1" (eval-result-reason result)))))
    (testing "exit does not end the session"
      (repl-eval conn "exit 3")
      (ok (equal (value (repl-eval conn "$quiet")) "5")))
    (testing "unicode both ways"
      (let ((result (repl-eval conn "'héllo ✓ 日本語'; Write-Host 'grüße ✓'")))
        (ok (equal (value result) "'héllo ✓ 日本語'"))
        (ok (search "grüße ✓" (eval-result-output result)))))
    (testing "large output"
      (let ((result (repl-eval conn "Write-Host ('x' * 2000000); 'done'")))
        (ok (equal (value result) "'done'"))
        (ok (>= (length (eval-result-output result)) 2000000))))
    (testing "the result's objects are kept for the inspector"
      (let ((result (repl-eval conn "@{ k = 1 }")))
        (ok (integerp (eval-result-id result)))
        (ok (search "Hashtable" (inspector-view-title (repl-inspect-result conn result 0))))))))

(deftest output
  (with-session (conn)
    (testing "the streams, in the order they were written"
      (let ((result (repl-eval conn (lines "Write-Host 'first'"
                                           "Write-Warning 'second'"
                                           "Write-Output 'a value'"
                                           "Write-Verbose 'third' -Verbose"
                                           "Write-Information 'fourth' -InformationAction Continue"
                                           "Write-Error 'fifth'"
                                           "Write-Host 'sixth'"))))
        (ok (equal (eval-result-values result) '("'a value'")))
        (ok (not (eval-result-aborted-p result)) "Write-Error does not end the run")
        (ok (in-order-p (eval-result-output result)
                        "first" "WARNING: second" "VERBOSE: third" "fourth" "fifth" "sixth"))))
    (testing "what the host shows: Out-Host, formatted tables, $Host.UI"
      (let ((output (eval-result-output
                     (repl-eval conn (lines "'to host' | Out-Host"
                                            "[pscustomobject]@{ Name = 'row'; Size = 7 } | Format-Table | Out-Host"
                                            "$Host.UI.WriteLine('from ui')")))))
        (ok (in-order-p output "to host" "Name" "row" "from ui"))))
    (testing "a native program's stdout and stderr"
      (let* ((program (quoted (program-path (first *powershell-command*))))
             (result (repl-eval conn (lines "Write-Host 'before'"
                                            (format nil "& ~A -NoLogo -NoProfile -Command \"'native out'; [Console]::Error.WriteLine('native err')\""
                                                    program)
                                            "Write-Host 'after'"
                                            "'value'"))))
        (ok (equal (eval-result-values result) '("'value'")))
        (ok (in-order-p (eval-result-output result) "before" "native out" "after"))
        (ok (search "native err" (eval-result-output result)))))
    (testing "input is refused: nobody is there to type"
      (let ((result (repl-eval conn "Read-Host 'name'")))
        (ok (or (typep result 'debugger-state) (eval-result-aborted-p result)))
        (leave-debugger conn)))))

(deftest contexts
  (with-session (conn)
    (with-temporary-directory (directory)
      (repl-eval conn (lines "New-Module -Name ContextOne -ScriptBlock {"
                             "    $script:where = 'in-module'"
                             "    function Get-Where { $script:where }"
                             "} | Import-Module"))
      (testing "a module context: its script scope"
        (ok (equal (value (repl-eval conn "$where" :context "ContextOne")) "'in-module'"))
        (repl-eval conn "$private = 1; function Get-Private { 'p' }" :context "ContextOne")
        (ok (equal (eval-result-values (repl-eval conn "$private; Get-Private" :context "ContextOne"))
                   '("1" "'p'")))
        (ok (equal (value (repl-eval conn "$null -eq $private")) "$true")
            "the top level does not see the module's variable")
        (repl-eval conn "$where = 'changed'" :context "ContextOne")
        (ok (equal (value (repl-eval conn "Get-Where")) "'changed'")))
      (testing ":package is the same thing"
        (ok (equal (value (repl-eval conn "$where" :package "ContextOne")) "'changed'")))
      (testing "a directory context: the location for that run"
        (let ((before (value (repl-eval conn "(Get-Location).Path")))
              (name (file-namestring (write-file (merge-pathnames "here.txt" directory) "x"))))
          (ok (equal (value (repl-eval conn (format nil "Test-Path ~A" (quoted name))
                                       :context (uiop:native-namestring directory)))
                     "$true"))
          (ok (equal (value (repl-eval conn (format nil "Test-Path ~A" (quoted name)) :context directory))
                     "$true")
              "a pathname works too")
          (ok (equal (value (repl-eval conn "(Get-Location).Path")) before)
              "the session's own location is back")))
      (testing "an unknown context is an aborted result"
        (let ((result (repl-eval conn "1" :context "NoSuchContextAnywhere")))
          (ok (eval-result-aborted-p result))
          (ok (search "NoSuchContextAnywhere" (eval-result-reason result)))))
      (testing "connection info"
        (let ((info (repl-connection-info conn)))
          (ok (eq (connection-info-language info) :powershell))
          (ok (member (connection-info-implementation info) '("Core" "Desktop") :test #'equal))
          (ok (digit-char-p (char (connection-info-version info) 0)))
          (ok (integerp (connection-info-pid info)))
          (ok (equal (quoted (connection-info-context info)) (value (repl-eval conn "(Get-Location).Path")))
              "the context is the location")
          (ok (equal (connection-info-server-version info) "0.1.0")))))))

(deftest errors-without-a-debugger
  (with-session (conn)
    (if (repl-capability-p conn :break-on-error)
        (skip "this PowerShell stops on errors")
        (testing "Windows PowerShell: an error is an aborted result"
          (let ((result (repl-eval conn "function Get-Fail { throw 'boom' }; Get-Fail; 'not here'")))
            (ok (typep result 'eval-result))
            (ok (eval-result-aborted-p result))
            (ok (search "boom" (eval-result-reason result))))
          (ok (signals (repl-backtrace conn) 'repl-not-supported))
          (ok (equal (value (repl-eval conn "1+1")) "2"))))))

(deftest debugger
  (with-debugger-session (conn)
    (testing "an error stops where it happened, with live frames"
      (let ((state (repl-eval conn (lines "function Get-Inner($a, $b) {"
                                          "    $total = $a + $b"
                                          "    throw 'bad thing'"
                                          "}"
                                          "function Get-Outer($n) { Get-Inner $n 1 }"
                                          "$top = 7"
                                          "Get-Outer 41"))))
        (ok (typep state 'powershell-debugger-state))
        (ok (eq (debugger-state-kind state) :error))
        (ok (equal (debugger-state-condition state) "bad thing"))
        (ok (search "RuntimeException" (debugger-state-condition-type state)))
        (ok (equal (mapcar #'restart-info-name (debugger-state-restarts state)) '("ABORT" "CONTINUE")))
        (ok (= (debugger-state-level state) 1))
        (testing "the call stack"
          (let ((frames (repl-backtrace conn)))
            (ok (= (length frames) 3))
            (ok (search "Get-Inner" (frame-info-description (first frames))))
            (ok (search "throw 'bad thing'" (frame-info-description (first frames))))
            (ok (search "Get-Outer" (frame-info-description (second frames))))
            (ok (search "Get-Outer 41" (frame-info-description (third frames))))
            (ok (= (length (repl-backtrace conn :start 1 :end 2)) 1))))
        (testing "each frame's own variables"
          (flet ((locals (frame)
                   (loop for local in (repl-frame-locals conn frame)
                         collect (cons (frame-local-name local) (frame-local-value local)))))
            (ok (equal (locals 0) '(("a" . "41") ("b" . "1") ("total" . "42"))))
            (ok (equal (locals 1) '(("n" . "41"))))
            (ok (equal (cdr (assoc "top" (locals 2) :test #'equal)) "7"))))
        (testing "the source of a frame"
          (let ((location (repl-frame-source conn 0)))
            (ok (= (source-location-line location) 3))
            (ok (search "throw 'bad thing'" (source-location-snippet location)))))
        (testing "eval in the frame reads and sets its live variables"
          (ok (equal (repl-eval-in-frame conn 0 "$total + 1") "43"))
          (repl-eval-in-frame conn 0 "$total = 100")
          (ok (equal (repl-eval-in-frame conn 0 "$total") "100"))
          (ok (equal (repl-eval-in-frame conn 1 "$n + 1") "42") "an outer frame")
          (ok (signals (repl-eval-in-frame conn 0 "throw 'inner'") 'repl-remote-error))
          (ok (signals (repl-eval-in-frame conn 9 "1") 'repl-remote-error)))
        (testing "a plain eval while stopped runs at the debugger prompt"
          (ok (equal (value (repl-eval conn "$total")) "100"))
          (ok (eq (repl-debugger-state conn) state)))
        (testing "inspect a variable and the error"
          (ok (search "Int32" (inspector-view-title (repl-inspect-frame-var conn 0 "a"))))
          (let ((id (frame-local-id (find "b" (repl-frame-locals conn 0)
                                          :key #'frame-local-name :test #'equal))))
            (ok (search "1" (inspector-view-title (repl-inspect-frame-var conn 0 id)))))
          (ok (search "bad thing" (inspector-view-title (repl-inspect-condition conn)))))
        (testing "a wrong restart"
          (ok (signals (repl-invoke-restart conn 7) 'repl-invalid-restart)))
        (testing "ABORT ends the run"
          (let ((result (repl-invoke-restart conn (restart-named state "ABORT"))))
            (ok (typep result 'eval-result))
            (ok (eval-result-aborted-p result))
            (ok (equal (eval-result-reason result) "bad thing"))
            (ok (null (repl-debugger-state conn)))
            (ok (signals (repl-backtrace conn) 'repl-not-in-debugger))))))
    (testing "CONTINUE: the error takes its course"
      (testing "a statement-terminating error: the next statement runs"
        (let ((state (repl-eval conn "Write-Host 'shown'; 1/0; 'went on'")))
          (ok (typep state 'debugger-state))
          (ok (search "divide by zero" (debugger-state-condition state)))
          (ok (search "shown" (repl-output conn)) "output before the stop is in the session's output")
          (let ((result (repl-invoke-restart conn (restart-named state "CONTINUE"))))
            (ok (typep result 'eval-result))
            (ok (equal (eval-result-values result) '("'went on'")))
            (ok (search "divide by zero" (eval-result-output result))))))
      (testing "a throw out of functions: one stop, then the run ends"
        (let ((state (repl-eval conn "function Get-Thrown { throw 'thrown' }; function Get-Via { Get-Thrown }; Get-Via; 'not here'")))
          (ok (typep state 'debugger-state))
          (let ((result (repl-invoke-restart conn (restart-named state "CONTINUE"))))
            (ok (typep result 'eval-result) "no second stop in the caller")
            (ok (eval-result-aborted-p result))
            (ok (equal (eval-result-reason result) "thrown"))))))
    (testing "what does not stop"
      (testing "an error the code catches"
        (ok (equal (value (repl-eval conn "function Get-Caught { throw 'inside' }; try { Get-Caught } catch { \"caught $_\" }"))
                   "'caught inside'")))
      (testing "a non-terminating error"
        (let ((result (repl-eval conn "Write-Error 'only a report'; Get-Item no-such-item-zz; 'after'")))
          (ok (typep result 'eval-result))
          (ok (equal (eval-result-values result) '("'after'")))
          (ok (search "only a report" (eval-result-output result)))
          (ok (search "no-such-item-zz" (eval-result-output result))))))
    (testing "-ErrorAction Stop turns a cmdlet's error into a stop"
      (let ((state (repl-eval conn "Get-Item no-such-item-zz -ErrorAction Stop")))
        (ok (typep state 'debugger-state))
        (ok (search "no-such-item-zz" (debugger-state-condition state)))
        (leave-debugger conn)))
    (testing "an error in a module function stops there too"
      (repl-eval conn (lines "New-Module -Name DebugModule -ScriptBlock {"
                             "    $script:secret = 'module-secret'"
                             "    function Get-ModuleFailure { $local = 1; throw 'module failure' }"
                             "} | Import-Module"))
      (let ((state (repl-eval conn "Get-ModuleFailure")))
        (ok (typep state 'debugger-state))
        (ok (equal (frame-local-name (first (repl-frame-locals conn 0))) "local"))
        (ok (equal (repl-eval-in-frame conn 0 "$secret") "'module-secret'"))
        (leave-debugger conn)))
    (testing "the session works after all that"
      (ok (equal (value (repl-eval conn "1+1")) "2")))))

(deftest stepping
  (with-debugger-session (conn)
    (let ((state (repl-eval conn (lines "function Get-Stepped($x) {"
                                        "    $y = $x + 1"
                                        "    $y * 2"
                                        "}"
                                        "Wait-Debugger"
                                        "$r = Get-Stepped 1"
                                        "\"result $r\""))))
      (testing "Wait-Debugger is a break stop"
        (ok (typep state 'powershell-debugger-state))
        (ok (eq (debugger-state-kind state) :break))
        (ok (search "Wait-Debugger" (frame-info-description (first (debugger-state-frames state))))))
      (testing "step to the next statement"
        (setf state (repl-step conn 0 :mode :next))
        (ok (eq (debugger-state-kind state) :step))
        (ok (search "Get-Stepped 1" (frame-info-description (first (debugger-state-frames state)))))
        (ok (eq state (repl-debugger-state conn)) "the old stop is gone, the new one is current"))
      (testing "step into the function"
        (setf state (repl-step conn 0 :mode :into))
        (ok (= (length (debugger-state-frames state)) 2))
        (ok (search "Get-Stepped" (frame-info-description (first (debugger-state-frames state)))))
        (setf state (repl-step conn 0 :mode :into))
        (setf state (repl-step conn 0 :mode :into))
        (ok (search "$y * 2" (frame-info-description (first (debugger-state-frames state)))))
        (ok (equal (repl-eval-in-frame conn 0 "$y") "2"))
        (repl-eval-in-frame conn 0 "$y = 10"))
      (testing "step out: back in the caller"
        (setf state (repl-step conn 0 :mode :out))
        (ok (typep state 'debugger-state))
        (ok (= (length (debugger-state-frames state)) 1)))
      (testing "CONTINUE finishes the run with the changed variable"
        (let ((result (repl-invoke-restart conn (restart-named state "CONTINUE"))))
          (ok (typep result 'eval-result))
          (ok (equal (eval-result-values result) '("'result 20'")))))
      (testing "stepping needs a stop"
        (ok (signals (repl-step conn 0) 'repl-not-in-debugger))))
    (testing "a breakpoint set from code stops as well"
      (repl-eval conn "function Get-Marked { 'marked' }; $null = Set-PSBreakpoint -Command Get-Marked")
      (let ((state (repl-eval conn "Get-Marked")))
        (ok (typep state 'powershell-debugger-state))
        (ok (eq (debugger-state-kind state) :break))
        (ok (equal (value (repl-invoke-restart conn (restart-named state "CONTINUE"))) "'marked'")))
      (repl-eval conn "Get-PSBreakpoint | Remove-PSBreakpoint"))))

(deftest interrupt-and-timeout
  (with-session (conn)
    (flet ((interrupted (code)
             (let* ((result nil)
                    (worker (bt2:make-thread
                             (lambda () (setf result (repl-eval conn code :timeout 30))))))
               (sleep 0.7)
               (repl-interrupt conn)
               (bt2:join-thread worker)
               result)))
      (testing "interrupt breaks a sleep"
        (let ((result (interrupted "Start-Sleep -Seconds 60; 'not here'")))
          (ok (typep result 'eval-result))
          (ok (eval-result-aborted-p result))
          (ok (null (eval-result-values result)))))
      (testing "interrupt breaks a busy loop"
        (let ((result (interrupted "$i = 0; while ($true) { $i++ }")))
          (ok (typep result 'eval-result))
          (ok (eval-result-aborted-p result))))
      (testing "the session is the same one after an interrupt"
        (ok (plusp (parse-integer (value (repl-eval conn "$i")))))))
    (testing "interrupt with nothing running is harmless"
      (repl-interrupt conn)
      (ok (equal (value (repl-eval conn "1 + 1")) "2")))
    (testing "the timeout's INTERRUPT restart stops the evaluation"
      (let ((result (handler-bind ((repl-timeout (lambda (c)
                                                   (declare (ignore c))
                                                   (invoke-restart 'interrupt))))
                      (repl-eval conn "Start-Sleep -Seconds 60" :timeout 0.3))))
        (ok (typep result 'eval-result))
        (ok (eval-result-aborted-p result))))
    (testing "the timeout's KEEP-WAITING restart waits for the reply"
      (let* ((timeouts 0)
             (result (handler-bind ((repl-timeout (lambda (c)
                                                    (declare (ignore c))
                                                    (incf timeouts)
                                                    (invoke-restart 'keep-waiting))))
                       (repl-eval conn "Start-Sleep -Milliseconds 600; 'slept'" :timeout 0.2))))
        (ok (plusp timeouts))
        (ok (equal (value result) "'slept'"))))
    (testing "a caller that unwinds abandons the request; its late output is kept"
      (repl-output conn :clear t)
      (ok (signals (repl-eval conn "Start-Sleep -Milliseconds 400; Write-Host 'late words'" :timeout 0.1)
              'repl-timeout))
      (ok (wait-until (lambda () (search "late words" (repl-output conn)))))
      (ok (equal (value (repl-eval conn "2 + 2")) "4")))
    (when (repl-capability-p conn :break-on-error)
      (testing "an abandoned request's late stop is still known"
        (ok (signals (repl-eval conn "Start-Sleep -Milliseconds 400; 1/0" :timeout 0.1)
                'repl-timeout))
        (ok (wait-until (lambda () (repl-debugger-state conn))))
        (leave-debugger conn)
        (ok (equal (value (repl-eval conn "2 + 2")) "4"))))))

(deftest load-and-reload
  (with-session (conn)
    (with-temporary-directory (directory)
      (let ((module (merge-pathnames "ReloadUnit.psm1" directory))
            (script (merge-pathnames "plain.ps1" directory)))
        (write-file module (lines "function Get-Answer {" "    1" "}" ""))
        (testing "load a module file"
          (let ((result (repl-load-system conn module)))
            (ok (typep result 'eval-result))
            (ok (not (eval-result-aborted-p result))))
          (ok (equal (value (repl-eval conn "Get-Answer")) "1")))
        (testing "load it again by name after it changed"
          (write-file module (lines "function Get-Answer {" "    2" "}"
                                    "function Get-Added { 'added' }" ""))
          (ok (not (eval-result-aborted-p (repl-load-system conn "ReloadUnit"))))
          (ok (equal (value (repl-eval conn "Get-Answer")) "2"))
          (ok (equal (value (repl-eval conn "Get-Added")) "'added'")))
        (testing "where a loaded function is defined"
          (let ((location (xref-entry-location (first (repl-find-definitions conn "Get-Added")))))
            (ok (equal (pathname-name (source-location-file location)) "ReloadUnit"))
            (ok (= (source-location-line location) 4))))
        (testing "a script file is dot-sourced: its functions and variables stay"
          (write-file script (lines "function Get-FromScript { 'from script' }" "$scriptValue = 5"
                                    "Write-Host 'script ran'" ""))
          (let ((result (repl-load-system conn (uiop:native-namestring script))))
            (ok (not (eval-result-aborted-p result)))
            (ok (search "script ran" (eval-result-output result))))
          (ok (equal (eval-result-values (repl-eval conn "Get-FromScript; $scriptValue"))
                     '("'from script'" "5"))))
        (testing "nothing by that name"
          (let ((result (repl-load-system conn "NoSuchModuleAnywhereZz")))
            (ok (eval-result-aborted-p result))
            (ok (search "NoSuchModuleAnywhereZz" (eval-result-reason result)))))
        (testing "compile a file: notes only, or load as well"
          (let ((bad (write-file (merge-pathnames "bad.ps1" directory)
                                 (lines "function Get-Fine { 1 }" "function Get-Bad { (" ""))))
            (let ((result (repl-compile-file conn bad)))
              (ok (typep result 'compile-result))
              (ok (not (compile-result-success-p result)))
              (let ((location (compiler-note-location (first (compile-result-notes result)))))
                (ok (= (source-location-line location) 2))
                (ok (equal (pathname-name (source-location-file location)) "bad")))))
          (write-file script (lines "function Get-FromScript { 'second version' }" ""))
          (let ((result (repl-compile-file conn script)))
            (ok (compile-result-success-p result))
            (ok (not (compile-result-loaded-p result))))
          (ok (equal (value (repl-eval conn "Get-FromScript")) "'from script'") "not loaded yet")
          (let ((result (repl-compile-file conn script :load t)))
            (ok (compile-result-success-p result))
            (ok (compile-result-loaded-p result)))
          (ok (equal (value (repl-eval conn "Get-FromScript")) "'second version'")))))))

(deftest compile-string
  (with-session (conn)
    (testing "define and redefine a function"
      (let ((result (repl-compile-string conn "function Get-Shape { 'round' }")))
        (ok (compile-result-success-p result))
        (ok (compile-result-loaded-p result))
        (ok (null (compile-result-notes result))))
      (ok (equal (value (repl-eval conn "Get-Shape")) "'round'"))
      (repl-compile-string conn "function Get-Shape { 'square' }")
      (ok (equal (value (repl-eval conn "Get-Shape")) "'square'")))
    (testing "callers see the new definition"
      (repl-compile-string conn "function Get-Caller { \"a $(Get-Shape)\" }")
      (repl-compile-string conn "function Get-Shape { 'flat' }")
      (ok (equal (value (repl-eval conn "Get-Caller")) "'a flat'")))
    (testing "a parse error is a note with the place; nothing is defined"
      (let* ((result (repl-compile-string conn (lines "function Get-Half {" "    $x = (" "}")
                                          :filename "/somewhere/half.ps1" :line 10))
             (note (first (compile-result-notes result))))
        (ok (not (compile-result-success-p result)))
        (ok (not (compile-result-loaded-p result)))
        (ok (eq (compiler-note-severity note) :error))
        (ok (plusp (length (compiler-note-message note))))
        (ok (= (source-location-line (compiler-note-location note)) 11)
            "the line counts from :LINE")
        (ok (equal (source-location-file (compiler-note-location note)) "/somewhere/half.ps1")))
      (ok (null (repl-find-definitions conn "Get-Half"))))
    (testing "the file name and line stay with the function"
      (repl-compile-string conn (lines "function Get-Placed {" "    'placed'" "}")
                           :filename "/somewhere/placed.ps1" :line 7)
      (let ((location (xref-entry-location (first (repl-find-definitions conn "Get-Placed")))))
        (ok (equal (source-location-file location) "/somewhere/placed.ps1"))
        (ok (= (source-location-line location) 7))))
    (testing "what the code writes is in the session's output"
      (repl-output conn :clear t)
      (repl-compile-string conn "Write-Host 'while defining'")
      (ok (search "while defining" (repl-output conn))))
    (testing "a class is defined again; old instances keep the old methods"
      (repl-compile-string conn "class Shape { [string] Name() { return 'old' } }")
      (repl-eval conn "$shape = [Shape]::new()")
      (repl-compile-string conn "class Shape { [string] Name() { return 'new' } }")
      (ok (equal (value (repl-eval conn "[Shape]::new().Name()")) "'new'"))
      (ok (equal (value (repl-eval conn "$shape.Name()")) "'old'")
          "which is why :REDEFINE-CLASS-IN-PLACE is not claimed"))))

(deftest inspector
  (with-session (conn)
    (testing "an array: its count and its elements"
      (let ((view (repl-inspect conn "@(10, 'two', @{ k = 1 })")))
        (ok (search "Object[]" (inspector-view-title view)))
        (ok (= (count :value (inspector-view-parts view) :key #'inspector-part-kind) 3))
        (testing "open a part, go back, go forward"
          (let ((part (repl-inspect-part conn 2)))
            (ok (search "Hashtable" (inspector-view-title part)))
            (ok (find "1" (inspector-view-parts part) :key #'inspector-part-text :test #'equal)))
          (ok (search "Object[]" (inspector-view-title (repl-inspector-pop conn))))
          (ok (search "Hashtable" (inspector-view-title (repl-inspector-next conn))))
          (ok (null (repl-inspector-next conn)) "nothing further"))
        (ok (signals (repl-inspect-part conn 99) 'repl-remote-error))))
    (testing "an object: its properties"
      (let* ((view (repl-inspect conn "[pscustomobject]@{ Name = 'x'; Items = @(1, 2) }"))
             (texts (mapcar #'inspector-part-text (inspector-view-parts view))))
        (ok (search "PSCustomObject" (inspector-view-title view)))
        (ok (member "Name = " texts :test #'equal))
        (ok (member "'x'" texts :test #'equal))
        (ok (member "@(1, 2)" texts :test #'equal))))
    (testing "a long array is cut in the title, counted in full"
      (let ((view (repl-inspect conn "1..1000")))
        (ok (search "..." (inspector-view-title view)))
        (ok (find "Count: 1000" (inspector-view-parts view)
                  :key #'inspector-part-text :test #'search))))
    (testing "code that fails"
      (ok (signals (repl-inspect conn "$nothingHere.Method()") 'repl-remote-error))
      (ok (null (repl-debugger-state conn)) "no stop is left behind"))
    (testing "a result that is no longer kept"
      (ok (signals (repl-inspect-result conn (make-instance 'eval-result :id 99999 :values '("1")))
              'repl-remote-error)))))

(deftest look-up
  (with-session (conn)
    (repl-eval conn (lines "function Get-Documented {"
                           "    <#"
                           "    .SYNOPSIS"
                           "    Gives forty-one."
                           "    .DESCRIPTION"
                           "    A longer text about it."
                           "    #>"
                           "    param([int] $Count, [string] $Label = 'x')"
                           "    41"
                           "}"
                           "function Get-Plain { 1 }"
                           "$lookedUp = 7"))
    (testing "describe"
      (ok (search "Cmdlet" (repl-describe conn "Get-Item")))
      (ok (search "Get-ChildItem" (repl-describe conn "gci")) "an alias names its command")
      (ok (search "Function" (repl-describe conn "Get-Documented")))
      (let ((text (repl-describe conn "$lookedUp")))
        (ok (search "Variable" text))
        (ok (search "7" text)))
      (ok (signals (repl-describe conn "no-such-thing-zz") 'repl-remote-error)))
    (testing "documentation"
      (let ((text (repl-documentation conn "Get-Documented")))
        (ok (search "Gives forty-one." text))
        (ok (search "A longer text about it." text)))
      (ok (null (repl-documentation conn "Get-Plain")) "none written, none made up"))
    (testing "arglist"
      (let ((text (repl-arglist conn "Get-Documented")))
        (ok (search "-Count" text))
        (ok (search "-Label" text)))
      (ok (search "-LiteralPath" (repl-arglist conn "Get-Item")) "every parameter set"))
    (testing "completions"
      (ok (member "Get-Documented" (repl-completions conn "Get-Docu") :test #'equal))
      (ok (member "$lookedUp" (repl-completions conn "$looked") :test #'equal))
      (ok (member "-Count" (repl-completions conn "Get-Documented -Co") :test #'equal)))
    (testing "apropos"
      (ok (member "Get-Documented" (repl-apropos conn "et-Docum") :test #'equal))
      (ok (member "$lookedUp" (repl-apropos conn "lookedU") :test #'equal))
      (ok (null (repl-apropos conn "no-such-thing-zz-qq")))
      (let ((program (file-namestring (program-path (first *powershell-command*)))))
        (ng (member program (repl-apropos conn (pathname-name program)) :test #'string-equal)
            "no program files from PATH"))
      (repl-eval conn "function Get-Ratio { 1 }")
      (ok (every (lambda (name) (search "ratio" name :test #'char-equal)) (repl-apropos conn "Ratio"))
          "only names that contain the text")
      (ok (member "Get-Ratio" (repl-apropos conn "Ratio") :test #'equal)))
    (testing "find definitions"
      (let ((found (repl-find-definitions conn "Get-Documented")))
        (ok (= (length found) 1))
        (ok (search "Get-Documented" (xref-entry-name (first found)))))
      (let ((found (repl-find-definitions conn "Get-Item")))
        (ok (search "cmdlet Get-Item" (xref-entry-name (first found))))
        (ok (search ".dll" (source-location-file (xref-entry-location (first found)))
                    :test #'char-equal)
            "a cmdlet's place is its assembly"))
      (ok (null (repl-find-definitions conn "no-such-thing-zz"))))
    (testing "macroexpand: aliases become commands"
      (ok (equal (repl-macroexpand conn "gci") "Get-ChildItem"))
      (ok (equal (repl-macroexpand conn "gci | % { $_.Name } | select -First 1")
                 "Get-ChildItem | ForEach-Object { $_.Name } | Select-Object -First 1")))
    (testing "macroexpand: a string is expanded with its variables"
      (ok (equal (repl-macroexpand conn "\"value is $lookedUp\"") "value is 7")))
    (testing "macroexpand refuses what would run code"
      (repl-eval conn "$global:expansionRan = 0")
      (ok (signals (repl-macroexpand conn "\"now $($global:expansionRan = 1; 'x')\"")
              'repl-remote-error))
      (ok (signals (repl-macroexpand conn "\"count $(Get-Date)\"") 'repl-remote-error))
      (ok (equal (value (repl-eval conn "$global:expansionRan")) "0") "nothing ran"))
    (testing "what PowerShell cannot do refuses"
      (ok (signals (repl-xref conn :calls "Get-Plain") 'repl-not-supported)))))

(deftest look-ups-run-no-code
  (with-session (conn)
    (with-temporary-directory (directory)
      (let* ((marker (namestring (merge-pathnames "marker.txt" directory)))
             (modules (merge-pathnames "modules/" directory))
             (module (merge-pathnames "Zmod/Zmod.psm1" modules))
             (write (format nil "Add-Content -Path ~A -Value" (quoted marker))))
        (ensure-directories-exist module)
        (write-file module (lines (format nil "~A 'module-loaded'" write)
                                  "function Get-Zmark {"
                                  "    <#"
                                  "    .SYNOPSIS"
                                  "    Marks z."
                                  "    #>"
                                  "    param($a)"
                                  "    'z'"
                                  "}"
                                  "Export-ModuleMember -Function Get-Zmark"))
        (repl-eval conn (lines (format nil "$env:PSModulePath = ~A + [IO.Path]::PathSeparator + $env:PSModulePath"
                                       (quoted (namestring modules)))
                               "$o = [pscustomobject]@{ plain = 1 }"
                               (format nil "$o | Add-Member -MemberType ScriptProperty -Name Boom -Value { ~A 'script-property'; 'xx' }" write)
                               (format nil "$o | Add-Member -MemberType AliasProperty -Name Bang -Value Boom")
                               "function Add-Two($a, $b) { $a + $b }"
                               (format nil "Register-ArgumentCompleter -CommandName Add-Two -ParameterName a -ScriptBlock { ~A 'arg-completer'; 'one' }" write)
                               (format nil "Register-ArgumentCompleter -Native -CommandName zprog -ScriptBlock { ~A 'native-completer'; 'two' }" write)
                               (format nil "function Attr { param([ArgumentCompleter({ ~A 'attr-completer'; 'q' })] $p) }" write)
                               "function Dyn {"
                               "    <#"
                               "    .SYNOPSIS"
                               "    Has dynamic parameters."
                               "    #>"
                               "    [CmdletBinding()]"
                               "    param([int] $Size)"
                               (format nil "    DynamicParam { ~A 'dynamic-param'; $null }" write)
                               "    end { 1 }"
                               "}"))
        (flet ((ran ()
                 "True when something wrote the marker since the last call; clears it."
                 (prog1 (probe-file marker)
                   (uiop:delete-file-if-exists marker))))
          (testing "a module on PSModulePath is not loaded"
            (ok (search "Zmod" (repl-describe conn "Get-Zmark")))
            (ok (search "Marks z." (or (repl-documentation conn "Get-Zmark") "")))
            (ok (search "-a" (repl-arglist conn "Get-Zmark")))
            (let ((definition (first (repl-find-definitions conn "Get-Zmark"))))
              (ok definition)
              (ok (search "Zmod.psm1" (princ-to-string (source-location-file (xref-entry-location definition))))))
            (ok (member "Get-Zmark" (repl-completions conn "Get-Zm") :test #'equal))
            (ok (member "Get-Zmark" (repl-apropos conn "Get-Zm") :test #'equal))
            (ok (equal (value (repl-eval conn "[bool](Get-Module Zmod)")) "$false") "still not loaded")
            (ng (ran)))
          (testing "ScriptProperty getters do not run"
            (let ((text (repl-describe conn "$o")))
              (ok (search "plain = 1" text))
              (ok (search "not evaluated" text)))
            (ok (member "Boom" (repl-completions conn "$o.Bo") :test #'equal))
            (ok (member "Boom" (repl-completions conn "Add-Two -a $o.Bo") :test #'equal))
            (ok (listp (repl-completions conn "$o.Boom.")))
            (ok (listp (repl-completions conn "$o.Bang.Le")))
            (let ((texts (mapcar #'inspector-part-text (inspector-view-parts (repl-inspect conn "$o")))))
              (ok (find "not evaluated" texts :test #'search))
              (ok (find "1" texts :test #'equal)))
            (ng (ran)))
          (testing "methods of a class the session defined do not run"
            (repl-compile-string conn (format nil "class Kls { [int] $n = 3; [string] ToString() { ~A 'to-string'; return 'k' } }" write))
            (repl-eval conn "$k = [Kls]::new()")
            (ok (search "Kls" (repl-describe conn "$k")))
            (ok (find "3" (mapcar #'inspector-part-text (inspector-view-parts (repl-inspect conn "$k"))) :test #'equal))
            (ng (ran)))
          (testing "argument completers and dynamic parameters do not run"
            (ok (listp (repl-completions conn "Add-Two -a ")))
            (ok (listp (repl-completions conn "Add-Two ")))
            (ok (listp (repl-completions conn "zprog ")))
            (ok (listp (repl-completions conn "Attr -p ")))
            (ok (member "-a" (repl-completions conn "Add-Two -") :test #'equal))
            (ok (member "-Size" (repl-completions conn "Dyn -S") :test #'equal))
            (ok (search "-Size" (repl-arglist conn "Dyn")))
            (ok (search "Function" (repl-describe conn "Dyn")))
            (ok (search "Has dynamic parameters." (or (repl-documentation conn "Dyn") "")))
            (ng (ran)))
          (testing "evaluation still runs them"
            (ok (equal (value (repl-eval conn "$o.Boom")) "'xx'"))
            (ok (ran))))))))

(deftest tracing
  (with-session (conn)
    (repl-eval conn "function Add-Two($a, $b = 1) { $a + $b }; function Get-Twice($x) { Add-Two $x -b $x }")
    (testing "calls and returns of traced functions are :TRACE events, nested"
      (ok (equal (repl-trace conn "Add-Two") '("Add-Two")))
      (ok (equal (repl-trace conn "Get-Twice") '("Add-Two" "Get-Twice")))
      (repl-events conn :clear t)
      (ok (equal (value (repl-eval conn "Get-Twice 4")) "8") "the value is the same")
      (ok (wait-until (lambda () (= (length (trace-texts conn)) 4))))
      (ok (equal (trace-texts conn)
                 '("0: Get-Twice 4"
                   "  1: Add-Two 4 -b 4"
                   "  1: Add-Two returned 8"
                   "0: Get-Twice returned 8"))))
    (testing "a traced function still takes the pipeline and still fails"
      (repl-eval conn "function Get-Doubled { process { $_ * 2 } }; function Get-Failing { throw 'traced failure' }")
      (repl-trace conn "Get-Doubled")
      (ok (equal (eval-result-values (repl-eval conn "1, 2 | Get-Doubled")) '("2" "4")))
      (repl-trace conn "Get-Failing")
      (repl-events conn :clear t)
      (let ((result (repl-eval conn "Get-Failing")))
        (leave-debugger conn)
        (ok (or (typep result 'debugger-state) (eval-result-aborted-p result))))
      (ok (wait-until (lambda () (member "0: Get-Failing did not return" (trace-texts conn)
                                         :test #'equal)))))
    (testing "a cmdlet can be traced as well"
      (repl-trace conn "Get-Date")
      (repl-events conn :clear t)
      (ok (equal (value (repl-eval conn "(Get-Date -Year 2020).Year")) "2020"))
      (ok (wait-until (lambda () (member "0: Get-Date -Year 2020" (trace-texts conn) :test #'equal)))))
    (testing "untrace one, then all: the originals are back"
      (ok (not (member "Add-Two" (repl-untrace conn "Add-Two") :test #'equal)))
      (ok (null (repl-untrace conn :all)))
      (repl-events conn :clear t)
      (ok (equal (eval-result-values (repl-eval conn "Get-Twice 4; (Get-Date -Year 2021).Year; 3 | Get-Doubled"))
                 '("8" "2021" "6")))
      (sleep 0.2)
      (ok (null (trace-texts conn)))
      (ok (search "Cmdlet" (repl-describe conn "Get-Date"))))
    (testing "a function redefined while traced is left alone"
      (repl-trace conn "Add-Two")
      (repl-compile-string conn "function Add-Two($a, $b = 1) { 'new body' }")
      (ok (null (repl-untrace conn :all)))
      (ok (equal (value (repl-eval conn "Add-Two 1")) "'new body'")))
    (testing "nothing to trace by that name"
      (ok (signals (repl-trace conn "No-SuchCommandZz") 'repl-remote-error)))
    (testing "trace everything: each line that runs"
      (ok (equal (repl-trace conn :all) '("*")))
      (repl-events conn :clear t)
      (ok (equal (value (repl-eval conn "Get-Twice 5")) "'new body'"))
      (repl-untrace conn :all)
      (ok (wait-until (lambda () (find "Get-Twice 5" (trace-texts conn) :test #'search))))
      (ok (find "Add-Two $x -b $x" (trace-texts conn) :test #'search) "lines inside functions too")
      (repl-events conn :clear t)
      (repl-eval conn "Get-Twice 5")
      (sleep 0.2)
      (ok (null (trace-texts conn)) "and it stops"))))

(deftest jobs-and-threads
  (with-session (conn)
    (testing "the runspaces of the process"
      (let ((threads (repl-list-threads conn)))
        (ok (find "session" threads :key #'thread-info-name :test #'equal))
        (ok (loop for thread in threads
                  for index from 0
                  always (= (thread-info-index thread) index)))))
    (testing "a job shows up and can be stopped"
      (repl-eval conn "$job = Start-Job { Start-Sleep -Seconds 120 }")
      (flet ((job ()
               (find "job:" (repl-list-threads conn)
                     :key #'thread-info-id :test (lambda (prefix id) (eql (search prefix id) 0)))))
        (let ((job (job)))
          (ok job)
          (ok (search "Job" (thread-info-name job)))
          (ok (repl-kill-thread conn (thread-info-index job)))
          (ok (wait-until (lambda () (equal (thread-info-status (job)) "Stopped")) 20))
          (ok (equal (value (repl-eval conn "[string]$job.State")) "'Stopped'")))))
    (testing "a runspace is not a job"
      (ok (signals (repl-kill-thread conn 0) 'repl-remote-error)))
    (testing "an index that is not there"
      (ok (signals (repl-kill-thread conn 999) 'repl-remote-error)))
    (repl-eval conn "Get-Job | Remove-Job -Force")))

(deftest concurrency
  (with-session (conn)
    (testing "two Lisp threads evaluate on one connection"
      (let* ((results (make-array 2 :initial-element nil))
             (threads (loop for index below 2
                            collect (let ((index index))
                                      (bt2:make-thread
                                       (lambda ()
                                         (setf (aref results index)
                                               (loop for i below 40
                                                     collect (value (repl-eval
                                                                     conn
                                                                     (format nil "~D * 1000 + ~D" index i)))))))))))
        (mapc #'bt2:join-thread threads)
        (dotimes (index 2)
          (ok (equal (aref results index)
                     (loop for i below 40 collect (princ-to-string (+ (* index 1000) i))))))))
    (testing "threads and info answer while an evaluation runs"
      (let ((worker (bt2:make-thread
                     (lambda () (repl-eval conn "Start-Sleep -Seconds 60" :timeout 30)))))
        (sleep 0.5)
        (ok (equal (thread-info-status (find "session" (repl-list-threads conn)
                                             :key #'thread-info-name :test #'equal))
                   "Busy"))
        (ok (integerp (connection-info-pid (repl-connection-info conn))))
        (repl-interrupt conn)
        (ok (eval-result-aborted-p (bt2:join-thread worker)))))
    (when (repl-capability-p conn :break-on-error)
      (testing "a stop goes to the request that failed; the other request runs at the prompt"
        (let* ((stopped (repl-eval conn "function Get-Held { $held = 'kept'; throw 'held' }; Get-Held"))
               (other (bt2:make-thread (lambda () (repl-eval conn "$held")))))
          (ok (typep stopped 'debugger-state))
          (ok (equal (value (bt2:join-thread other)) "'kept'"))
          (ok (eq stopped (repl-debugger-state conn)))
          (leave-debugger conn))))))

(deftest lifecycle
  (unless (powershell-available-p)
    (skip "no pwsh or powershell on PATH"))
  (when (powershell-available-p)
    (flet ((spawn () (repl-spawn (make-powershell-backend :command *powershell-command*))))
      (testing "the helper dies: waiting and later requests get REPL-CONNECTION-ERROR"
        (let ((conn (spawn)))
          (unwind-protect
               (progn
                 (ok (repl-connected-p conn))
                 (ok (signals (repl-eval conn "[Environment]::Exit(3)") 'repl-connection-error))
                 (ok (not (repl-connected-p conn)))
                 (ok (signals (repl-eval conn "1") 'repl-connection-error))
                 (ok (null (repl-debugger-state conn))))
            (repl-disconnect conn :kill t))))
      (testing "disconnect :kill stops the process"
        (let* ((conn (spawn))
               (process (connection-process conn))
               (log (connection-log-file conn)))
          (ok (process-protocol:alive-p process))
          (ok (search "compiling the bridge" (uiop:read-file-string log)) "it holds the stages of the start")
          (repl-eval conn "$x = 1")
          (repl-disconnect conn :kill t)
          (ok (not (process-protocol:alive-p process)))
          (ok (not (repl-connected-p conn)))
          (ok (not (probe-file log)) "the log file is removed")
          (ok (signals (repl-eval conn "$x") 'repl-connection-error))))
      (testing "a plain disconnect: the helper leaves on its own"
        (let* ((conn (spawn))
               (process (connection-process conn)))
          (repl-disconnect conn)
          (ok (wait-until (lambda () (not (process-protocol:alive-p process))) 15))))
      (testing "a plain disconnect while code runs: the helper still leaves"
        (let* ((conn (spawn))
               (process (connection-process conn)))
          (ok (signals (repl-eval conn "Start-Sleep -Seconds 300" :timeout 0.3) 'repl-timeout))
          (repl-disconnect conn)
          (ok (wait-until (lambda () (not (process-protocol:alive-p process))) 15))))
      (testing "a command that is not there"
        (ok (signals (repl-spawn (make-powershell-backend :command '("no-such-powershell-anywhere")))
                'repl-spawn-error)))
      (testing "PowerShell that fails to start the helper: the error has its output"
        (let ((*server-script* (merge-pathnames "no-such-repl-server.ps1" (uiop:temporary-directory))))
          (handler-case (progn (repl-disconnect (spawn) :kill t)
                               (fail "no error"))
            (repl-spawn-error (e)
              (ok (search "no-such-repl-server.ps1" (repl-spawn-error-log e)))))))
      (testing "a helper that gets stuck: the error says how far it came"
        (with-temporary-directory (directory)
          (let ((*server-script* (merge-pathnames "stuck.ps1" directory)))
            (with-open-file (out *server-script* :direction :output)
              (write-string "[Console]::Out.WriteLine('half way'); [Console]::Out.Flush(); Start-Sleep 300" out))
            (handler-case (progn (repl-disconnect (repl-spawn (make-powershell-backend
                                                               :command *powershell-command*)
                                                              :timeout 8)
                                                  :kill t)
                            (fail "no error"))
              (repl-spawn-error (e)
                (ok (search "half way" (repl-spawn-error-log e))))))))
      (testing "attach to a kept helper with its token; the session survives the client"
        (with-temporary-directory (directory)
          (let* ((port-file (merge-pathnames "port" directory))
                 (process (process-protocol:launch
                           (append (list (program-path (first *powershell-command*)))
                                   (rest *powershell-command*)
                                   *spawn-arguments*
                                   (list "-File" (server-script) "-Keep" "-Token" "test-secret"
                                         "-PortFile" (uiop:native-namestring port-file)))
                           :output (merge-pathnames "log" directory) :error :output
                           :process-group (and (process-protocol:supports-p :process-group) t))))
            (unwind-protect
                 (let ((port (wait-until (lambda () (repl-backend-powershell::read-port-file port-file))
                                         60))
                       (backend (make-powershell-backend)))
                   (ok (integerp port))
                   (ok (signals (repl-connect backend :port port :token "wrong")
                           'repl-connection-error))
                   (let ((conn (repl-connect backend :port port :token "test-secret")))
                     (repl-eval conn "$keptValue = 'still here'")
                     (repl-eval conn "1/0")
                     (repl-disconnect conn))
                   (let ((conn (repl-connect backend :port port :token "test-secret")))
                     (unwind-protect
                          (progn
                            (ok (equal (value (repl-eval conn "$keptValue")) "'still here'"))
                            (ok (null (repl-debugger-state conn)) "the old client's stop is gone")
                            (ok (equal (value (repl-eval conn "1+1")) "2")))
                       (repl-disconnect conn)))
                   (ok (process-protocol:alive-p process)))
              (repl-backend-powershell::kill-process process))))))))

(defun closed-events (conn)
  "Record CONN's :CLOSED events. → a function giving the reasons, oldest first."
  (let ((lock (bt2:make-lock)) (seen '()))
    (setf (repl-event-listener conn)
          (lambda (kind data)
            (when (eq kind :closed)
              (bt2:with-lock-held (lock) (push data seen)))))
    (lambda () (bt2:with-lock-held (lock) (reverse seen)))))

(deftest closed-event
  ;; 0.2.0: the process going away reaches the listener as :CLOSED, once
  (unless (powershell-available-p)
    (skip "no pwsh or powershell on PATH"))
  (when (powershell-available-p)
    (flet ((spawn () (repl-spawn (make-powershell-backend :command *powershell-command*))))
      (testing "the helper is killed from outside: one :closed with a reason"
        (let* ((conn (spawn))
               (seen (closed-events conn)))
          (unwind-protect
               (progn
                 (process-protocol:kill (connection-process conn) :force t :tree t)
                 (ok (wait-until (lambda () (funcall seen)) 10) ":closed within 10 s")
                 (ok (not (repl-connected-p conn)))
                 (ok (signals (repl-eval conn "1") 'repl-connection-error))
                 (sleep 0.2)
                 (ok (= 1 (length (funcall seen))))
                 (ok (stringp (first (funcall seen)))))
            (repl-disconnect conn :kill t))
          (ok (= 1 (length (funcall seen))) "disconnect after it adds none")))
      (testing "the helper exits by itself"
        (let* ((conn (spawn))
               (seen (closed-events conn)))
          (unwind-protect
               (progn
                 (ok (signals (repl-eval conn "[Environment]::Exit(3)") 'repl-connection-error))
                 (ok (wait-until (lambda () (funcall seen)) 10))
                 (ok (= 1 (length (funcall seen)))))
            (repl-disconnect conn :kill t))))
      (testing "a deliberate disconnect sends none"
        (dolist (kill '(nil t))
          (let* ((conn (spawn))
                 (seen (closed-events conn)))
            (repl-disconnect conn :kill kill)
            (sleep 0.2)
            (ok (null (funcall seen)))))))))
