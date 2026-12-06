(defpackage #:repl-backend-powershell
  (:use #:cl #:repl-protocol)
  (:export #:powershell-backend
           #:make-powershell-backend
           #:backend-command
           #:powershell-connection
           #:connection-log-file
           #:connection-capabilities
           #:powershell-debugger-state
           #:debugger-state-id
           #:debugger-state-kind
           #:*server-script*
           #:server-script
           #:*spawn-arguments*
           #:default-powershell-command))
