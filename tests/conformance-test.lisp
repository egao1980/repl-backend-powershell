(in-package #:repl-backend-powershell/tests)

(defparameter *powershell-phrases*
  (list :value '("1+2" "3")
        :output '("Write-Host 'hi'; 42" "hi")
        :state (list (lines "$conformance_s = 41"
                            "function Get-ConformanceS {"
                            "    <#"
                            "    .SYNOPSIS"
                            "    Gives the conformance number."
                            "    #>"
                            "    $conformance_s"
                            "}")
                     "$conformance_s + 1" "42")
        :error (list (lines "function Get-ConformanceE($n) {"
                            "    throw \"boom $n\""
                            "}"
                            "Get-ConformanceE 1")
                     "boom 1")
        :long "while ($true) { Start-Sleep -Milliseconds 10 }"
        :context (lambda (conn)
                   (repl-eval conn (lines "New-Module -Name ConformanceContext -ScriptBlock {"
                                          "    $script:inside = 'in-context'"
                                          "    function Get-ConformanceInside { $script:inside }"
                                          "} | Import-Module"))
                   '("ConformanceContext" "$inside" "in-context"))
        :load-unit (lambda (conn directory)
                     (declare (ignore conn))
                     (let ((file (merge-pathnames "ConformanceUnit.psm1" directory)))
                       (write-file file (lines "function Get-ConformanceUnit {"
                                               "    'unit-loaded'"
                                               "}" ""))
                       (list (uiop:native-namestring file) "Get-ConformanceUnit" "unit-loaded"
                             "Get-ConformanceUnit")))
        :redefine '("function Get-ConformanceR($n) { 'one' }" "function Get-ConformanceR($n) { 'two' }"
                    "Get-ConformanceR" "one" "two")
        :bad-code '("function Get-ConformanceB { (" 1)
        ;; frame 0 of the :error stop is Get-ConformanceE, where $n is 1
        :frame-eval '("$n + 41" "42")
        :step (lines "function Get-ConformanceStep($x) {"
                     "    $y = $x + 1"
                     "    $y * 2"
                     "}"
                     "Wait-Debugger"
                     "Get-ConformanceStep 1")
        :inspect '("@(1, 2, 3)" "Object[]")
        :describe '("Get-Item" "Cmdlet")
        :documentation '("Get-ConformanceS" "conformance number")
        :arglist '("Get-Item" "-Path")
        :completions '("Get-ConformanceS" "Get-ConformanceS")
        :apropos '("ConformanceS" "Get-ConformanceS")
        :macroexpand '("gci" "Get-ChildItem")
        :trace '("Get-ConformanceR" "Get-ConformanceR" "Get-ConformanceR returned")
        :trace-all '("Get-ConformanceR" "Get-ConformanceR")
        :concurrent
        (lambda (i)
          (list (format nil "Write-Host 'c~D-out'; ~D * 7" i i)
                (format nil "~D" (* i 7))
                (format nil "c~D-out" i)))
        :trace-values
        '("Get-ConformanceR" "Get-ConformanceR 4" "Get-ConformanceR 4" "returned 'two'")
        :compile-file
        (lambda (conn directory)
          (declare (ignore conn))
          (let ((file (merge-pathnames "ConformanceFile.psm1" directory)))
            (write-file file (lines "function Get-ConformanceFile { 'from-file' }" ""))
            (list file "Get-ConformanceFile" "from-file")))
        :reload-unit
        (lambda (conn directory version)
          (declare (ignore conn))
          (let ((file (merge-pathnames "ConformanceReload.psm1" directory)))
            (write-file file (lines (format nil "function Get-ConformanceReload { 'version-~D' }" version) ""))
            (list (uiop:native-namestring file) "Get-ConformanceReload" (format nil "version-~D" version))))
        :inspect-result
        '("@(1, 2, 3)" "Int32: 1")
        :eval-while-stopped
        '("6 * 7" "42")
        :continue
        '("Wait-Debugger; 'went-on'" "CONTINUE" "went-on")
        :output-before-stop
        '("Write-Host 'half'; throw 'no'" "half"))
  "Phrases for a PowerShell session.")

(defparameter *base-capabilities*
  '(:eval :output :interrupt :eval-context :namespaces
    :load-unit :reload-unit :compile-string :compile-file :compiler-notes
    :redefine-function :inspect
    :describe :documentation :arglist :completions :apropos :find-definitions :macroexpand
    :trace-function :trace-all :trace-values :threads :kill-thread)
  "What every PowerShell session has.")

(defparameter *debugger-capabilities*
  '(:break-on-error :backtrace :frame-locals :frame-source :eval-in-frame :step
    :inspect-frame-var :inspect-condition)
  "What PowerShell 7 adds.")

(defun core-p (conn)
  (equal (connection-info-implementation (repl-connection-info conn)) "Core"))

(defun check-capabilities (conn)
  (let ((capabilities (repl-capabilities conn)))
    (ok (null (set-difference capabilities (known-capabilities))) "only known keywords")
    (ok (null (set-difference *base-capabilities* capabilities)) "the base set")
    (if (core-p conn)
        (ok (null (set-difference *debugger-capabilities* capabilities)) "PowerShell 7: the debugger")
        (dolist (missing *debugger-capabilities*)
          (ng (repl-capability-p conn missing)
              (format nil "Windows PowerShell: no ~(~A~)" missing))))
    (dolist (missing '(:restarts :restart-frame :return-from-frame :patch-live-frame
                       :redefine-class-in-place :inspect-actions :xref :channels))
      (ng (repl-capability-p conn missing) (format nil "no ~(~A~)" missing)))))

(deftest powershell-conformance
  (with-session (conn)
    (repl-protocol/conformance:run-capability-conformance conn *powershell-phrases*)))

(deftest capabilities
  (with-session (conn)
    (check-capabilities conn)))

(deftest windows-powershell-conformance
  ;; Windows PowerShell 5.1 next to PowerShell 7: the same suite, fewer capabilities
  (let ((command (windows-powershell-command)))
    (if command
        (with-session (conn :command command)
          (check-capabilities conn)
          (repl-protocol/conformance:run-capability-conformance conn *powershell-phrases*))
        (skip "no separate Windows PowerShell"))))
