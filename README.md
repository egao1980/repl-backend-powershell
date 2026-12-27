# repl-backend-powershell

PowerShell backend for [`repl-protocol`](https://github.com/egao1980/repl-protocol): a live PowerShell session you drive from Lisp with the same CLOS API as a live Lisp image. Eval with state, output, interrupt, the real PowerShell debugger with frames and stepping, inspector, look-up, redefinition, trace.

- PowerShell 7 (`pwsh`) on macOS, Linux and Windows gets everything below. Windows PowerShell 5.1 (`powershell`) gets everything except the debugger.
- The PowerShell side is one file, `powershell/repl-server.ps1`. It needs no modules. It does for PowerShell what Swank does for Lisp.
- Lisp and the helper talk over a loopback TCP socket, one JSON object per line (`json-protocol`, `io-socket`). The helper writes its port and a random token to a private file; the first message must carry the token.
- Your code runs in its own runspace inside the helper, so the helper can stop it, watch its debugger and collect its output.
- Alpha: the API follows repl-protocol 0.6, which is new as well.

```lisp
(asdf:load-system "repl-backend-powershell")
(asdf:load-system "process-backend-uiop")
(process-backend-uiop:use-uiop-process-backend)

(defvar *ps* (stack-repl:repl-spawn (repl-backend-powershell:make-powershell-backend)))

(stack-repl:repl-eval *ps* "1+2")                       ; → #<EVAL-RESULT 3>
(stack-repl:repl-eval *ps* "$x = 41")
(stack-repl:repl-eval *ps* "Write-Host 'hi'; $x + 1")   ; → #<EVAL-RESULT 42>, output "hi"
(stack-repl:repl-eval *ps* "Get-ChildItem | Select-Object -First 2 -ExpandProperty Name")
(stack-repl:repl-disconnect *ps* :kill t)
```

The default command is `pwsh` when it is on `PATH`, else `powershell`. Another one: `(make-powershell-backend :command '("powershell"))` or `'("/opt/pwsh-preview/pwsh")`. `repl-spawn` also takes `:directory`, `:env` and `:timeout`. The session starts with `-NoProfile`.

## Values and output

- `eval-result-values` has one string per object the code gave. Strings, numbers, booleans, arrays, hashtables and `[pscustomobject]` print as PowerShell code (`'it''s'`, `3`, `$true`, `@(1, 2)`, `@{k = 1}`). Other objects print as `[Type.Name] text`.
- The objects themselves stay in the helper under `eval-result-id`, for `repl-inspect-result`. The last 50 results are kept.
- `eval-result-output` is what you would have seen on the screen, in order: `Write-Host`, warnings, verbose and information messages, error reports, `Out-Host`, formatted tables, and the stdout and stderr of native programs.
- What the run wrote before a stop is the stop's `debugger-state-output` (0.4.0). It also goes to `repl-output`; the result after a restart has the rest.
- A native program's stdout is output text. To get its lines as values, assign them or pipe them: `$lines = git status`, `git status | Select-Object -First 1`.
- `Read-Host` and other prompts fail: nobody is there to type.
- `exit` ends the run and keeps the session.

## Stop on error (PowerShell 7)

An error does not end the request. `repl-eval` returns a `debugger-state`; the code waits at the failing line inside the PowerShell debugger, with its frames and variables alive.

```lisp
(stack-repl:repl-eval *ps* "function Get-Ratio($a, $b) {
    $sum = $a + $b
    $a / $b
}
Get-Ratio 1 0
'next line'")
;; → #<POWERSHELL-DEBUGGER-STATE level 1 thread Runspace 2: Attempted to divide by zero.>
;;   restarts: 0 ABORT, 1 CONTINUE

(stack-repl:repl-backtrace *ps*)               ; Get-Ratio (line 3): $a / $b ...
(stack-repl:repl-frame-locals *ps* 0)          ; a = 1, b = 0, sum = 1
(stack-repl:repl-eval-in-frame *ps* 0 "$a + $sum")   ; → "2"
(stack-repl:repl-eval-in-frame *ps* 0 "$b = 4")      ; sets the live variable

(stack-repl:repl-invoke-restart *ps* 1)        ; CONTINUE → #<EVAL-RESULT 'next line'>
```

- `ABORT` stops the run: an aborted result with the error message as the reason.
- `CONTINUE` lets the error take its course, as if no debugger were there. After `1/0` the next statement runs. A `throw` goes up to its handler, or ends the run.
- What stops: errors that would end a statement or the run. `throw`, .NET exceptions, `-ErrorAction Stop`.
- What does not stop: plain error reports (`Write-Error`, a cmdlet that reports and goes on), and errors raised inside a `try` with a `catch` or in a script with a `trap`. They are the code's own business.
- A plain `repl-eval` while stopped runs at the debugger prompt, in the stopped scope. An error there is an aborted result; there are no nested levels.
- `repl-load-system`, `repl-compile-string` and `repl-inspect` wait until the stop is over.
- `Wait-Debugger` and breakpoints (`Set-PSBreakpoint`) are stops too, of kind `:break`. `repl-step conn frame :mode :into / :next / :out` uses the debugger's own stepping; each step gives a new stop of kind `:step` or the final result.
- `debugger-state-kind` says which: `:error`, `:break` or `:step`.

Windows PowerShell 5.1 has no way to break at an error with the frames alive. There an error is an aborted `eval-result` with the message as the reason, and the debugger operations signal `repl-not-supported`.

## What you get

| Capability | In PowerShell | 7 | 5.1 |
|------------|---------------|---|-----|
| `:eval` `:output` | See "Values and output". | yes | yes |
| `:interrupt` | `repl-interrupt` stops the running pipeline, as Ctrl-C does. It ends a `Start-Sleep` and a busy loop. The result is aborted. | yes | yes |
| `:eval-context` `:namespaces` | `:context "ModuleName"` (or `:package`) runs the code in that loaded module's script scope. `:context "/some/dir"` runs it with that directory as the location, for that run only. | yes | yes |
| `:load-unit` `:reload-unit` | `repl-load-system` imports a module by name or by `.psm1` / `.psd1` path with `-Force`, so a changed module is loaded again. A `.ps1` file is dot-sourced into the global scope. | yes | yes |
| `:compile-string` `:compile-file` `:compiler-notes` | `repl-compile-string code :filename f :line n` parses first. Parse errors are notes with file, line and column, and nothing runs. Code that parses is defined globally with the file name and line numbers kept, so `repl-find-definitions` points at the file. `repl-compile-file` parses a file; with `:load t` it loads it too. | yes | yes |
| `:redefine-function` | A new `function` replaces the old one for every caller. | yes | yes |
| `:break-on-error` `:backtrace` `:frame-locals` `:frame-source` `:eval-in-frame` `:step` `:inspect-frame-var` `:inspect-condition` | See "Stop on error". Frame locals are the variables of that frame's own scope. | yes | no |
| `:inspect` | `repl-inspect code`, `repl-inspect-result`, `repl-inspect-part`, back and forward. Arrays show elements, hashtables entries, objects their properties. | yes | yes |
| `:describe` `:documentation` `:arglist` | Commands (cmdlets, functions, aliases, programs) and `$variables`. Documentation is the synopsis and description of the help; `NIL` when none was written. The arglist is the command's syntax, one parameter set per line. | yes | yes |
| `:completions` `:apropos` | Tab completion for a prefix (`"Get-Ch"`, `"$ho"`, `"Get-Item -Li"`). Apropos searches command and variable names. | yes | yes |
| `:find-definitions` | Where a function was defined: file and line when it came from a file. A cmdlet gives its assembly. | yes | yes |
| `:macroexpand` | Aliases written out: `gci \| % Name` → `Get-ChildItem \| ForEach-Object Name`. A double-quoted string is expanded with its variables. A string with `$(…)` is refused, because expanding it would run code. | yes | yes |
| `:trace-function` `:trace-values` | `repl-trace conn "Get-Thing"` wraps the command. Each call and each return is a `:trace` event: `0: Get-Thing 4 -b 4`, `0: Get-Thing returned 8`. Nested calls are indented. Cmdlets can be traced too. `repl-untrace` puts the original back. | yes | yes |
| `:trace-all` | `repl-trace conn :all` is `Set-PSDebug -Trace 1`: every line that runs is a `:trace` event. | yes | yes |
| `:threads` `:kill-thread` | `repl-list-threads` lists the runspaces of the process and the session's jobs. `repl-kill-thread` stops a job, which stays in the list as `Stopped`, as in `Get-Job`. | yes | yes |

Not there, because PowerShell has no such thing: `:restarts` beyond `ABORT` and `CONTINUE`, `:restart-frame`, `:return-from-frame`, `:patch-live-frame`, `:inspect-actions`, `:xref`, `:channels`. `:redefine-class-in-place` is left out too: a class defined again is a new type, and old instances keep the old methods.

`repl-capabilities` reports the list per connection, so a 5.1 session says what it can do.

## Timeouts

`repl-eval` and the other calls that run code take `:timeout` (default `*repl-timeout*`). When it runs out, `repl-timeout` is signalled with two restarts: `keep-waiting` and `interrupt`. A caller that unwinds leaves the request running; its late output still reaches `repl-output`, and a late stop still shows in `repl-debugger-state`.

## Attach to a running helper

```
pwsh -NoProfile -File powershell/repl-server.ps1 -Port 4010 -Token my-secret -Keep
```

```lisp
(stack-repl:repl-connect (repl-backend-powershell:make-powershell-backend)
                         :port 4010 :token "my-secret")
```

- `-Keep` keeps the helper and its session when a client leaves. Without it the helper exits with its client.
- Without `-Token` the helper makes one. `-PortFile path` writes `PORT TOKEN` to a file only you can read.
- The token can also come from the `REPL_SERVER_TOKEN` environment variable.
- `REPL_SERVER_DEBUG=1` makes the helper log what it does to stderr. A spawned helper's own output goes to `connection-log-file`. It names the stages of the start, and `repl-spawn-error-log` holds it when the start ran out of `:timeout`: an empty log means PowerShell itself never got to the helper.

## Good to know

- The helper compiles a small piece of C# at start (`Add-Type`): the host that collects output and the debugger hook. This takes about half a second.
- Stop on error uses `$ErrorActionPreference = 'Break'` in the session. Code that sets `$ErrorActionPreference` itself changes what stops.
- One run at a time: a second `repl-eval` waits for the first, unless the first is stopped in the debugger.
- Calls from several Lisp threads (0.3.0): `repl-concurrent-p` is true, replies come by id; debugger calls take turns in repl-protocol 0.11.1 (repl-protocol#60).
- Look-ups run none of the session's code (0.2.1). `describe`, `documentation`, `arglist`, `find-definitions`, `completions`, `apropos` and the inspector do not import modules: a command of a module that is not loaded is described from its file, parsed (`Module: Zmod (not loaded)`). `ScriptProperty` and `CodeProperty` values show as `<ScriptProperty, not evaluated>`. Objects of a class the session defined are not printed with their `ToString` or enumerated. Completion runs no argument completers and no `DynamicParam` block: an argument gets file names, and a member chain is followed only through plain properties. `repl-eval` is unchanged.
- If PowerShell exits or is killed, waiting and later calls signal `repl-connection-error`, and the listener gets `:closed` with a reason, once (0.2.0, repl-protocol 0.6.0). `repl-disconnect` sends none.

## Tests

```
cl-repo test
```

Rove. The suite runs the repl-protocol capability conformance with PowerShell phrases, then PowerShell's own cases. It skips when there is no `pwsh` or `powershell`. `REPL_BACKEND_POWERSHELL_COMMAND` picks another command. Where both `pwsh` and `powershell` exist (Windows), the conformance runs against both.

## License

MIT
