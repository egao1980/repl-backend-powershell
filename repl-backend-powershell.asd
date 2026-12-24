(defsystem "repl-backend-powershell"
  :version "0.3.0"
  :description "PowerShell backend for repl-protocol: a live PowerShell session (eval, debugger, inspector, look-up, trace)"
  :author "Nikolai Matiushev"
  :license "MIT"
  :depends-on ((:version "repl-protocol" "0.11.1")
               (:version "process-protocol" "0.4.0")
               "json-protocol"
               "json-backend-jzon"
               (:version "io-socket" "0.3.0")
               "usocket"
               "bordeaux-threads")
  :components ((:module "src"
                :serial t
                :components ((:file "package")
                             (:file "wire")
                             (:file "backend")
                             (:file "session")))
               ;; the helper the spawned PowerShell runs
               (:module "powershell"
                :components ((:static-file "repl-server.ps1"))))
  :in-order-to ((test-op (test-op "repl-backend-powershell/tests"))))

(defsystem "repl-backend-powershell/tests"
  :depends-on ("repl-backend-powershell" "repl-protocol/conformance" "process-backend-uiop" (:version "rove" "0.15.1")
               (:version "rove-fixtures" "0.1.2")
               (:feature :sbcl (:require "sb-introspect")))
  :pathname "tests"
  :serial t
  :components ((:file "package")
               (:file "support")
               (:file "conformance-test")
               (:file "session-test"))
  :perform (test-op (o c)
             (unless (symbol-call :rove :run c)
               (error "tests failed for ~A" (component-name c)))))
