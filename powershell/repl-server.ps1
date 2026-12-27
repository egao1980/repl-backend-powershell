# Helper process of repl-backend-powershell: a live PowerShell session over a socket.
#
# It plays the role Swank plays for a Lisp image. PowerShell 7 (pwsh) or
# Windows PowerShell 5.1.
#
# Wire: one JSON object per line, UTF-8, over a loopback TCP socket.
#
#     client -> helper   {"id": N, "op": NAME, ...arguments}
#     helper -> client   {"id": N, "value": V}                  plain answer
#                        {"id": N, "result": {...}}             a run finished
#                        {"id": N, "debug": {...}, "output": S} a run stopped
#                        {"id": N, "error": {"kind": K, "message": M}}
#                        {"event": "output" | "trace" | "closed", ...}
#
# Every request gets one reply. The first request must be "hello" with the
# token. A run (eval, load, compile, inspect) that stops in the debugger
# replies with "debug"; the "restart" or "step" request that resumes it gets
# the run's next outcome.
#
# Threads: this script is the server and runs in the process's first runspace.
# User code runs in a second runspace, so the server answers while code runs.
# A small C# class joins them: a thread reads request lines, the debugger's
# stop handler waits on the pipeline thread for commands, and the session's
# host sends what is written to it.

param(
    [string]$PortFile,
    [int]$Port = 0,
    [string]$Token = $env:REPL_SERVER_TOKEN,
    [string]$BindAddress = '127.0.0.1',
    [switch]$Keep
)

Set-StrictMode -Off
$ErrorActionPreference = 'Stop'
$ServerVersion = '0.1.0'

# How far the start got, for the log a failed spawn shows.
function Write-Stage([string]$text) {
    [Console]::Out.WriteLine("repl-server: $text")
    [Console]::Out.Flush()
}

# ---------------------------------------------------------------------------
# C#: what must not run as script (other threads, the host, the stop handler)

$BridgeSource = @'
using System;
using System.Collections;
using System.Collections.Concurrent;
using System.Collections.Generic;
using System.Collections.ObjectModel;
using System.Globalization;
using System.IO;
using System.Management.Automation;
using System.Management.Automation.Host;
using System.Management.Automation.Runspaces;
using System.Security;
using System.Text;
using System.Threading;

namespace ReplServer
{
    // Text written to the host, kept in order among a run's output objects.
    public sealed class HostText
    {
        public readonly string Text;
        public HostText(string text) { Text = text; }
        public override string ToString() { return Text; }
    }

    public sealed class Bridge
    {
        public static Bridge Current;
        // Everything the server loop reacts to: {"line", text, generation},
        // {"eof", null, generation}, {"stop", args, managed stack},
        // {"done", shell}, {"ran", tag, error}, {"output", text}, {"trace", text}.
        public readonly BlockingCollection<object[]> Inbox = new BlockingCollection<object[]>();
        // To the stop handler: {"resume", action} or {"run", command, output, tag}.
        public readonly BlockingCollection<object[]> Commands = new BlockingCollection<object[]>();
        // Traced command name -> its record (a hashtable made by the service).
        public readonly Hashtable Traced = Hashtable.Synchronized(new Hashtable(StringComparer.OrdinalIgnoreCase));
        // True while the server's own code runs in the session: no stops, no trace lines.
        public volatile bool Quiet;
        public volatile bool TraceAll;
        // Where host text goes while a run collects its output.
        public volatile PSDataCollection<PSObject> Sink;
        // The service call in flight: {entry, operation, parameters}.
        public object[] Call;
        // Source of the function that stands in for a traced command.
        public string WrapperSource;
        private int depth;

        public Bridge() { Current = this; }

        public void HostWrite(string text)
        {
            if (string.IsNullOrEmpty(text)) return;
            PSDataCollection<PSObject> sink = Sink;
            if (sink != null)
            {
                try { sink.Add(new PSObject(new HostText(text))); return; }
                catch (Exception) { }
            }
            Inbox.Add(new object[] { "output", text });
        }

        // Set-PSDebug -Trace writes its lines here.
        public void DebugLine(string text)
        {
            if (TraceAll)
            {
                // not the server's own line that runs the code
                if (!Quiet && text.IndexOf("Parser]::ParseInput($args[0]", StringComparison.Ordinal) < 0)
                    Inbox.Add(new object[] { "trace", text.TrimEnd() });
            }
            else HostWrite("DEBUG: " + text + "\n");
        }

        public int Enter() { return Interlocked.Increment(ref depth) - 1; }
        public void Leave() { Interlocked.Decrement(ref depth); }
        public void Trace(int level, string text)
        {
            if (Quiet) return;
            Inbox.Add(new object[] { "trace", new string(' ', 2 * level) + level + ": " + text });
        }

        public void Attach(Debugger debugger) { debugger.DebuggerStop += OnStop; }
        public void Watch(PowerShell shell) { shell.InvocationStateChanged += OnState; }

        // What script passes may be wrapped.
        private static object Bare(object value)
        {
            PSObject wrapped = value as PSObject;
            return wrapped == null ? value : wrapped.BaseObject;
        }

        // Runs on the session's pipeline thread, with the script stopped.
        private void OnStop(object sender, DebuggerStopEventArgs e)
        {
            if (Quiet) { e.ResumeAction = DebuggerResumeAction.Continue; return; }
            Inbox.Add(new object[] { "stop", e, new System.Diagnostics.StackTrace().ToString() });
            while (true)
            {
                object[] c = Commands.Take();
                if ((string)Bare(c[0]) == "resume") { e.ResumeAction = (DebuggerResumeAction)Bare(c[1]); return; }
                string error = null;
                try { ((Debugger)sender).ProcessCommand((PSCommand)Bare(c[1]), (PSDataCollection<PSObject>)Bare(c[2])); }
                catch (Exception ex) { error = ex.Message; }
                Inbox.Add(new object[] { "ran", Bare(c[3]), error });
            }
        }

        private void OnState(object sender, PSInvocationStateChangedEventArgs e)
        {
            PSInvocationState state = e.InvocationStateInfo.State;
            if (state == PSInvocationState.Completed || state == PSInvocationState.Failed
                || state == PSInvocationState.Stopped)
                Inbox.Add(new object[] { "done", sender });
        }

        public void StartReader(Stream stream, int generation)
        {
            Thread thread = new Thread(delegate()
            {
                try
                {
                    StreamReader reader = new StreamReader(stream, new UTF8Encoding(false));
                    string line;
                    while ((line = reader.ReadLine()) != null)
                        Inbox.Add(new object[] { "line", line, generation });
                }
                catch (Exception) { }
                Inbox.Add(new object[] { "eof", null, generation });
            });
            thread.IsBackground = true;
            thread.Name = "repl reader";
            thread.Start();
        }
    }

    // The session's host: what is written to it is output; it has no input.
    public sealed class SessionHost : PSHost, IHostSupportsInteractiveSession
    {
        // The engine asks the host for its runspace when an error breaks into the debugger.
        public Runspace Session;
        public bool IsRunspacePushed { get { return false; } }
        public Runspace Runspace { get { return Session; } }
        public void PushRunspace(Runspace runspace) { throw new NotSupportedException("A repl session stays in its own runspace."); }
        public void PopRunspace() { }
        private readonly Guid id = Guid.NewGuid();
        private readonly SessionUI ui;
        private readonly CultureInfo culture = Thread.CurrentThread.CurrentCulture;
        private readonly CultureInfo uiCulture = Thread.CurrentThread.CurrentUICulture;
        public SessionHost(Bridge bridge) { ui = new SessionUI(bridge); }
        public override string Name { get { return "ReplServerHost"; } }
        public override Version Version { get { return new Version(0, 1, 0); } }
        public override Guid InstanceId { get { return id; } }
        public override PSHostUserInterface UI { get { return ui; } }
        public override CultureInfo CurrentCulture { get { return culture; } }
        public override CultureInfo CurrentUICulture { get { return uiCulture; } }
        private bool debuggerEnabled = true;
        public override bool DebuggerEnabled { get { return debuggerEnabled; } set { debuggerEnabled = value; } }
        public override void SetShouldExit(int exitCode) { }
        public override void EnterNestedPrompt() { throw new NotSupportedException("A repl session has no nested prompt."); }
        public override void ExitNestedPrompt() { }
        public override void NotifyBeginApplication() { }
        public override void NotifyEndApplication() { }
    }

    public sealed class SessionUI : PSHostUserInterface
    {
        private readonly Bridge bridge;
        public SessionUI(Bridge bridge) { this.bridge = bridge; }
        private static Exception NoInput() { return new InvalidOperationException("The session has no input: it runs without a console."); }
        public override PSHostRawUserInterface RawUI { get { return null; } }
        public override void Write(string value) { bridge.HostWrite(value); }
        public override void Write(ConsoleColor foregroundColor, ConsoleColor backgroundColor, string value) { bridge.HostWrite(value); }
        public override void WriteLine(string value) { bridge.HostWrite(value + "\n"); }
        public override void WriteErrorLine(string value) { bridge.HostWrite(value + "\n"); }
        public override void WriteDebugLine(string message) { bridge.DebugLine(message); }
        public override void WriteVerboseLine(string message) { bridge.HostWrite("VERBOSE: " + message + "\n"); }
        public override void WriteWarningLine(string message) { bridge.HostWrite("WARNING: " + message + "\n"); }
        public override void WriteProgress(long sourceId, ProgressRecord record) { }
        public override string ReadLine() { throw NoInput(); }
        public override SecureString ReadLineAsSecureString() { throw NoInput(); }
        public override Dictionary<string, PSObject> Prompt(string caption, string message, Collection<FieldDescription> descriptions) { throw NoInput(); }
        public override int PromptForChoice(string caption, string message, Collection<ChoiceDescription> choices, int defaultChoice) { throw NoInput(); }
        public override PSCredential PromptForCredential(string caption, string message, string userName, string targetName) { throw NoInput(); }
        public override PSCredential PromptForCredential(string caption, string message, string userName, string targetName, PSCredentialTypes allowedCredentialTypes, PSCredentialUIOptions options) { throw NoInput(); }
    }
}
'@

Write-Stage 'compiling the bridge'
if ($PSVersionTable.PSVersion.Major -ge 7) {
    # Without a list, PowerShell 7 reads some 160 reference assemblies: about a
    # second more on a disk that has not cached them.
    $references = 'System.Runtime', 'System.Collections', 'System.Collections.Concurrent',
        'System.Collections.NonGeneric', 'System.Diagnostics.StackTrace', 'System.ObjectModel',
        'System.Text.Encoding.Extensions', 'System.Threading', 'System.Threading.Thread',
        'System.Management.Automation'
    try { Add-Type -TypeDefinition $BridgeSource -ReferencedAssemblies $references }
    catch { Add-Type -TypeDefinition $BridgeSource }   # a .NET that splits them differently
}
else { Add-Type -TypeDefinition $BridgeSource }

# ---------------------------------------------------------------------------
# The service: code of ours that runs inside the session's runspace, in a
# module of its own that the session does not see. Everything that touches a
# value of the session (printing, inspecting, look-ups) happens there.

$ServiceSource = @'
$ErrorActionPreference = 'Stop'
$Invariant = [System.Globalization.CultureInfo]::InvariantCulture
$Bridge = [ReplServer.Bridge]::Current

function Limit-ReplText([string]$text, [int]$max) {
    $text = $text.Replace("`r`n", ' ').Replace("`n", ' ').Replace("`r", ' ')
    if ($text.Length -gt $max) { return $text.Substring(0, $max) + '...' }
    return $text
}

# --- look-ups run no session code
#
# A look-up (describe, inspect, completions, ...) reads values; it does not
# run the session's code. So while one runs: ScriptProperty and CodeProperty
# getters are not called, types the session defined are not printed or
# enumerated, and modules are not auto-loaded.

$script:LookUp = $false
$script:UserAutoLoad = $null

# True for a type the session made: a PowerShell class or an Add-Type type.
# Their ToString, enumerators and (Add-Type) getters are the session's code.
function Test-ReplSessionType($type) {
    if ($null -eq $type) { return $false }
    $assembly = $type.Assembly
    if ($assembly.IsDynamic) { return $true }
    $location = ''
    try { $location = [string]$assembly.Location } catch { $location = '' }
    -not $location
}

# True when reading MEMBER of OWNER runs no session code.
function Test-ReplReadable($member, $owner, [int]$depth = 0) {
    if (-not $script:LookUp) { return $true }
    switch ([string]$member.MemberType) {
        'NoteProperty' { return $true }
        'Property' {
            $type = $null
            if ($null -ne $owner) { $type = $owner.psobject.BaseObject.GetType() }
            # PowerShell classes have no getters of their own; Add-Type types may
            return (-not (Test-ReplSessionType $type) -or $type.Assembly.IsDynamic)
        }
        'AliasProperty' {
            if ($depth -ge 5 -or $null -eq $owner) { return $false }
            $target = $owner.psobject.Members[$member.ReferencedMemberName]
            return ($null -ne $target -and (Test-ReplReadable $target $owner ($depth + 1)))
        }
    }
    $false
}

function Format-ReplSkipped($member) {
    '<' + [string]$member.MemberType + ', not evaluated>'
}

# Module auto-loading off (on) for the session while a look-up runs.
function Set-ReplAutoLoad([bool]$on) {
    if (-not $on) {
        if ($null -eq $script:UserAutoLoad) {
            $variable = Get-Variable -Name PSModuleAutoLoadingPreference -Scope Global -ErrorAction SilentlyContinue
            $script:UserAutoLoad = @{ had = [bool]$variable; value = $(if ($variable) { $variable.Value } else { $null }) }
        }
        $global:PSModuleAutoLoadingPreference = 'None'
        return
    }
    $saved = $script:UserAutoLoad
    if ($null -eq $saved) { return }
    if ($saved.had) { $global:PSModuleAutoLoadingPreference = $saved.value }
    else { Remove-Variable -Name PSModuleAutoLoadingPreference -Scope Global -Force -ErrorAction SilentlyContinue }
    $script:UserAutoLoad = $null
}

# One line for a value: literals as PowerShell writes them, containers
# shortened, other objects as [Type] text.
function Format-ReplValue($value, [int]$depth = 0) {
    if ($null -eq $value) { return '$null' }
    $o = $value.psobject.BaseObject
    if ($o -is [string]) {
        $text = "'" + $o.Replace("'", "''") + "'"
        if ($depth -gt 0) { return (Limit-ReplText $text 80) }
        return $text
    }
    if ($o -is [bool]) { if ($o) { return '$true' } else { return '$false' } }
    if ($o -is [char]) { return "'" + $o + "'" }
    if ($o -is [double] -or $o -is [single]) { return $o.ToString('R', $Invariant) }
    if ($o -is [enum]) { return $o.ToString() }
    if ($o -is [System.IFormattable] -and ($o.GetType().IsPrimitive -or $o -is [decimal] -or $o -is [bigint])) { return $o.ToString($null, $Invariant) }
    if ($o -is [datetime]) { return $o.ToString('yyyy-MM-dd HH:mm:ss', $Invariant) }
    if ($o -is [type]) { return '[' + $o.FullName + ']' }
    if ($o -is [scriptblock]) { return '{' + (Limit-ReplText $o.ToString() 120) + '}' }
    if ($script:LookUp -and (Test-ReplSessionType $o.GetType())) { return '[' + $o.GetType().FullName + ']' }
    if ($o -is [System.Collections.IDictionary]) {
        if ($depth -ge 2) { return '@{...}' }
        $parts = [System.Collections.Generic.List[string]]::new()
        $n = 0
        foreach ($key in @($o.Keys)) {
            if ($n -ge 10) { $parts.Add('...'); break }
            $parts.Add(([string]$key) + ' = ' + (Format-ReplValue $o[$key] ($depth + 1)))
            $n++
        }
        return '@{' + ($parts -join '; ') + '}'
    }
    if ($o -is [System.Management.Automation.PSCustomObject]) {
        if ($depth -ge 2) { return '[pscustomobject]@{...}' }
        $parts = [System.Collections.Generic.List[string]]::new()
        $n = 0
        foreach ($property in $value.psobject.Properties) {
            if ($n -ge 10) { $parts.Add('...'); break }
            if (Test-ReplReadable $property $value) { $parts.Add($property.Name + ' = ' + (Format-ReplValue $property.Value ($depth + 1))) }
            else { $parts.Add($property.Name + ' = ' + (Format-ReplSkipped $property)) }
            $n++
        }
        return '[pscustomobject]@{' + ($parts -join '; ') + '}'
    }
    if ($o -is [System.Collections.IEnumerable]) {
        if ($depth -ge 2) { return '@(...)' }
        $parts = [System.Collections.Generic.List[string]]::new()
        $n = 0
        foreach ($element in $o) {
            if ($n -ge 10) { $parts.Add('...'); break }
            $parts.Add((Format-ReplValue $element ($depth + 1)))
            $n++
        }
        return '@(' + ($parts -join ', ') + ')'
    }
    $type = $o.GetType().FullName
    $text = ''
    try { $text = [string]$o } catch { $text = '' }
    if (-not $text -or $text -eq $type) { return '[' + $type + ']' }
    return '[' + $type + '] ' + (Limit-ReplText $text 200)
}

function Format-ReplError($record) {
    $id = [string]$record.FullyQualifiedErrorId
    if ($id.StartsWith('NativeCommandError')) {
        # a line a native command wrote to stderr
        $line = ''
        if ($record.Exception) { $line = $record.Exception.Message }
        return $line + "`n"
    }
    $name = 'Error'
    if ($record.InvocationInfo -and $record.InvocationInfo.MyCommand -and $record.InvocationInfo.MyCommand.Name) { $name = $record.InvocationInfo.MyCommand.Name }
    return $name + ': ' + ([string]$record) + "`n"
}

# Items of a run, from index START: stream records and host text become the
# output text; everything else is a value.
function Get-ReplRender($p) {
    $values = [System.Collections.Generic.List[string]]::new()
    $objects = [System.Collections.Generic.List[object]]::new()
    $text = [System.Text.StringBuilder]::new()
    $format = [System.Collections.Generic.List[object]]::new()
    $items = $p.items
    $count = @($items).Count
    for ($i = [int]$p.start; $i -lt $count; $i++) {
        $item = $items[$i]
        $o = $null
        if ($null -ne $item) { $o = $item.psobject.BaseObject }
        if ($null -ne $o -and $o.GetType().FullName.StartsWith('Microsoft.PowerShell.Commands.Internal.Format.')) {
            $format.Add($item)
            continue
        }
        if ($format.Count) {
            [void]$text.Append(($format | Out-String))
            $format.Clear()
        }
        if ($o -is [ReplServer.HostText]) { [void]$text.Append($o.Text) }
        elseif ($o -is [System.Management.Automation.InformationRecord]) {
            $data = $o.MessageData
            if ($data -is [System.Management.Automation.HostInformationMessage]) {
                [void]$text.Append($data.Message)
                if (-not $data.NoNewLine) { [void]$text.Append("`n") }
            }
            else { [void]$text.Append(([string]$data) + "`n") }
        }
        elseif ($o -is [System.Management.Automation.WarningRecord]) { [void]$text.Append('WARNING: ' + $o.Message + "`n") }
        elseif ($o -is [System.Management.Automation.VerboseRecord]) { [void]$text.Append('VERBOSE: ' + $o.Message + "`n") }
        elseif ($o -is [System.Management.Automation.DebugRecord]) { [void]$text.Append('DEBUG: ' + $o.Message + "`n") }
        elseif ($o -is [System.Management.Automation.ErrorRecord]) { [void]$text.Append((Format-ReplError $o)) }
        else {
            $values.Add((Format-ReplValue $item))
            $objects.Add($item)
        }
    }
    if ($format.Count) { [void]$text.Append(($format | Out-String)) }
    @{ values = $values; objects = $objects; output = $text.ToString() }
}

function Format-ReplArguments($arguments) {
    $parts = [System.Collections.Generic.List[string]]::new()
    foreach ($argument in $arguments) {
        # $args keeps -Name tokens as strings with a marker property
        if ($argument -is [string] -and $argument.psobject.Properties['<CommandParameterName>']) { $parts.Add($argument) }
        else { $parts.Add((Format-ReplValue $argument 1)) }
    }
    $parts -join ' '
}

function Format-ReplReturn($values) {
    if (@($values).Count -eq 0) { return 'nothing' }
    $parts = [System.Collections.Generic.List[string]]::new()
    foreach ($value in $values) { $parts.Add((Format-ReplValue $value 1)) }
    $parts -join ', '
}

# --- context

function Get-ReplContext($p) {
    $name = [string]$p.context
    if ($name.IndexOfAny([char[]]'/\') -lt 0) {
        $module = Get-Module -Name $name -ErrorAction SilentlyContinue | Select-Object -First 1
        if ($module) { return @{ kind = 'module'; module = $module } }
    }
    if (Test-Path -LiteralPath $name -PathType Container) {
        $before = (Get-Location).Path
        Set-Location -LiteralPath $name
        return @{ kind = 'directory'; before = $before }
    }
    throw "No loaded module or directory named $name"
}

function Set-ReplLocation($p) {
    Set-Location -LiteralPath $p.path
    @{ ok = $true }
}

function Get-ReplApplications($p) {
    $found = [System.Collections.Generic.List[string]]::new()
    foreach ($name in $p.names) {
        $command = Get-Command -Name $name -ErrorAction SilentlyContinue | Select-Object -First 1
        if ($command -and $command.CommandType -eq 'Application') { $found.Add($name) }
    }
    @{ names = $found }
}

function Get-ReplLoadPlan($p) {
    $name = [string]$p.name
    if (Test-Path -LiteralPath $name -PathType Leaf) {
        $path = (Resolve-Path -LiteralPath $name).ProviderPath
        if ([System.IO.Path]::GetExtension($path) -eq '.ps1') { return @{ kind = 'script'; target = $path } }
        return @{ kind = 'module'; target = $path }
    }
    if (Test-Path -LiteralPath $name -PathType Container) {
        return @{ kind = 'module'; target = (Resolve-Path -LiteralPath $name).ProviderPath }
    }
    $loaded = Get-Module -Name $name -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($loaded) {
        # a module loaded from a file reloads from that file
        if ($loaded.Path -and (Test-Path -LiteralPath $loaded.Path -PathType Leaf)) { return @{ kind = 'module'; target = $loaded.Path } }
        return @{ kind = 'module'; target = $name }
    }
    if (Get-Module -ListAvailable -Name $name -ErrorAction SilentlyContinue) { return @{ kind = 'module'; target = $name } }
    @{ kind = 'missing'; message = "The module or script '$name' was not found" }
}

# --- debugger

$HiddenLocals = @('input', 'MyInvocation', 'PSBoundParameters', 'PSCommandPath', 'PSScriptRoot', 'PSDebugContext',
    'null', 'true', 'false', '?', '^', '$')
# What the global scope holds before the user defines anything.
$GlobalNames = @{}
foreach ($variable in (Get-Variable -Scope Global)) { $GlobalNames[$variable.Name] = $true }

function Get-ReplFrameText($frame) {
    $text = ''
    if ($frame.Position) { $text = [string]$frame.Position.Text }
    $place = 'line ' + $frame.ScriptLineNumber
    if ($frame.ScriptName) { $place = (Split-Path -Leaf $frame.ScriptName) + ':' + $frame.ScriptLineNumber }
    $frame.FunctionName + ' (' + $place + '): ' + (Limit-ReplText $text 120)
}

# True when a frame is inside a try with a catch, or its script has a trap:
# the error will most likely be handled there.
function Test-ReplHandled($frames) {
    foreach ($frame in $frames) {
        $block = $null
        try { $block = $frame.InvocationInfo.MyCommand.ScriptBlock } catch { $block = $null }
        if (-not $block -or -not $block.Ast -or -not $frame.Position) { continue }
        $ast = $block.Ast
        if ($ast -is [System.Management.Automation.Language.FunctionDefinitionAst]) { $ast = $ast.Body }
        $start = $frame.Position.StartOffset
        $end = $frame.Position.EndOffset
        $guards = $ast.FindAll({
                param($node)
                ($node -is [System.Management.Automation.Language.TrapStatementAst]) -or
                ($node -is [System.Management.Automation.Language.TryStatementAst] -and
                 $node.CatchClauses.Count -gt 0 -and
                 $node.Body.Extent.StartOffset -le $start -and $node.Body.Extent.EndOffset -ge $end)
            }, $false)
        if (@($guards).Count -gt 0) { return $true }
    }
    $false
}

# What a stop is: an error (surfaced or passed over), a breakpoint, a step.
function Get-ReplStopInfo($p) {
    $frames = @($p.frames)
    $trigger = $p.trigger
    $info = @{ surface = $true; kind = 'break'; type = 'Break'; exception = $null; record = $null }
    if ($null -ne $trigger) {
        $exception = $trigger
        $record = $null
        if ($trigger -is [System.Management.Automation.ErrorRecord]) { $record = $trigger; $exception = $trigger.Exception }
        elseif ($trigger -is [System.Management.Automation.IContainsErrorRecord]) { $record = $trigger.ErrorRecord }
        $info.kind = 'error'
        $info.exception = $exception
        $info.record = $record
        if ($record) { $info.subject = $record } else { $info.subject = $exception }
        $info.type = 'Error'
        if ($exception) { $info.type = $exception.GetType().FullName }
        $message = ''
        if ($record) { $message = [string]$record }
        if (-not $message -and $exception) { $message = $exception.Message }
        $info.condition = $message
        # an error a cmdlet reports and goes on from is not a stop
        if ($p.stack -match 'MshCommandRuntime\.\w*WriteError' -and $p.stack -notmatch 'CheckActionPreference') { $info.surface = $false }
        elseif ($exception -is [System.Management.Automation.PipelineStoppedException]) { $info.surface = $false }
        elseif ($null -ne $exception -and [object]::ReferenceEquals($exception, $p.passed)) { $info.surface = $false }
        elseif (Test-ReplHandled $frames) { $info.surface = $false }
    }
    else {
        if ($p.stepping) { $info.kind = 'step'; $info.type = 'Step' }
        $where = 'stopped'
        if ($frames.Count) { $where = Get-ReplFrameText $frames[0] }
        $info.condition = $where
    }
    $descriptions = [System.Collections.Generic.List[string]]::new()
    foreach ($frame in $frames) { $descriptions.Add((Get-ReplFrameText $frame)) }
    $info.frames = $descriptions
    $info
}

# The variables of a frame worth showing. P.variables are the scope's
# PSVariables; for the global scope only what the user added.
function Get-ReplFrameVariables($p) {
    $variables = [System.Collections.Generic.List[object]]::new()
    foreach ($variable in ($p.variables | Sort-Object Name)) {
        if ($variable -isnot [psvariable]) { continue }
        $name = $variable.Name
        if ($HiddenLocals -contains $name) { continue }
        # variables every scope has are not a frame's own
        if ($variable.Options -band [System.Management.Automation.ScopedItemOptions]::AllScope) { continue }
        if ($p.global -and $GlobalNames.ContainsKey($name)) { continue }
        if ($name -eq 'args' -and @($variable.Value).Count -eq 0) { continue }
        $variables.Add($variable)
    }
    , $variables
}

function Get-ReplFrameLocals($p) {
    $locals = [System.Collections.Generic.List[object]]::new()
    $index = 0
    foreach ($variable in (Get-ReplFrameVariables $p)) {
        $locals.Add(@{ name = $variable.Name; id = $index; value = (Format-ReplValue $variable.Value) })
        $index++
    }
    @{ locals = $locals }
}

function Get-ReplFrameVariable($p) {
    $variables = Get-ReplFrameVariables $p
    $var = $p.var
    if ($var -is [string]) {
        foreach ($variable in $variables) { if ($variable.Name -eq $var) { return (Get-ReplView @{ object = $variable.Value }) } }
        throw "No variable $var in the frame"
    }
    if ($var -lt 0 -or $var -ge $variables.Count) { throw "No variable $var in the frame" }
    Get-ReplView @{ object = $variables[[int]$var].Value }
}

function Get-ReplFrameSource($p) {
    $frame = $p.frame
    $snippet = $null
    $line = $frame.ScriptLineNumber
    if ($frame.Position) { $snippet = [string]$frame.Position.Text; $line = $frame.Position.StartLineNumber }
    $file = $null
    if ($frame.ScriptName) { $file = [string]$frame.ScriptName }
    @{ file = $file; line = $line; snippet = $snippet }
}

# Run CODE with the variables of an outer frame visible (assignments stay local).
function Invoke-ReplInFrame($p) {
    $variables = [System.Collections.Generic.List[psvariable]]::new()
    foreach ($variable in (Get-ReplFrameVariables $p)) {
        if ($variable.Name -ne 'args') { $variables.Add($variable) }
    }
    $block = [scriptblock]::Create($p.code)
    $items = $block.InvokeWithContext($null, $variables, @())
    Get-ReplRender @{ items = @($items); start = 0 }
}

# --- inspector

function Get-ReplView($p) {
    $value = $p.object
    $parts = [System.Collections.Generic.List[object]]::new()
    $objects = [System.Collections.Generic.List[object]]::new()
    $addText = { param($text) $parts.Add(@{ kind = 'text'; text = [string]$text }) }
    $addValue = {
        param($part)
        $parts.Add(@{ kind = 'value'; text = (Limit-ReplText (Format-ReplValue $part) 200); index = $objects.Count })
        $objects.Add($part)
    }
    if ($null -eq $value) {
        return @{ title = '$null'; parts = $parts; objects = $objects }
    }
    $o = $value.psobject.BaseObject
    $type = $o.GetType()
    $title = $type.Name + ': ' + (Limit-ReplText (Format-ReplValue $value) 80)
    & $addText ('Type: ' + $type.FullName + "`n")
    $limit = 100
    # a type the session made shows its properties: its enumerator is its code
    $own = $script:LookUp -and (Test-ReplSessionType $type)
    if ($o -is [string]) {
        & $addText ('Length: ' + $o.Length + "`n")
        & $addText ((Limit-ReplText $o 2000) + "`n")
    }
    elseif ($type.IsPrimitive -or $o -is [decimal] -or $o -is [enum]) { }
    elseif ($own) { Add-ReplProperties $value $addText $addValue $limit }
    elseif ($o -is [System.Collections.IDictionary]) {
        & $addText ('Entries: ' + $o.Count + "`n")
        $n = 0
        foreach ($key in @($o.Keys)) {
            if ($n -ge $limit) { & $addText ('... ' + ($o.Count - $n) + " more`n"); break }
            & $addText ((Limit-ReplText ([string]$key) 80) + ' = ')
            & $addValue $o[$key]
            & $addText "`n"
            $n++
        }
    }
    elseif ($o -is [System.Collections.IEnumerable]) {
        $total = $null
        if ($o -is [System.Collections.ICollection]) { $total = $o.Count; & $addText ('Count: ' + $total + "`n") }
        $n = 0
        foreach ($element in $o) {
            if ($n -ge $limit) {
                if ($null -ne $total) { & $addText ('... ' + ($total - $n) + " more`n") } else { & $addText "... more`n" }
                break
            }
            & $addText ('[' + $n + '] ')
            & $addValue $element
            & $addText "`n"
            $n++
        }
    }
    else { Add-ReplProperties $value $addText $addValue $limit }
    @{ title = $title; parts = $parts; objects = $objects }
}

function Add-ReplProperties($value, $addText, $addValue, [int]$limit) {
    $n = 0
    foreach ($property in $value.psobject.Properties) {
        if ($n -ge $limit) { & $addText "... more`n"; break }
        & $addText ($property.Name + ' = ')
        if (-not (Test-ReplReadable $property $value)) { & $addText (Format-ReplSkipped $property) }
        else {
            $got = $false
            $propertyValue = $null
            try { $propertyValue = $property.Value; $got = $true } catch { & $addText ('<' + $_.Exception.Message + '>') }
            if ($got) { & $addValue $propertyValue }
        }
        & $addText "`n"
        $n++
    }
}

# --- look-up

function Resolve-ReplCommand($name, $module) {
    $command = $null
    if ($module) { $command = & $module { param($n) Get-Command -Name $n -ErrorAction SilentlyContinue | Select-Object -First 1 } $name }
    if (-not $command) { $command = Get-Command -Name $name -ErrorAction SilentlyContinue | Select-Object -First 1 }
    $command
}

function Get-ReplModule($context) {
    if (-not $context) { return $null }
    Get-Module -Name ([string]$context) -ErrorAction SilentlyContinue | Select-Object -First 1
}

function Get-ReplTarget($command) {
    $seen = 0
    while ($command -and $command.CommandType -eq 'Alias' -and $command.ResolvedCommand -and $seen -lt 10) {
        $command = $command.ResolvedCommand
        $seen++
    }
    $command
}

# The function a name runs, without our trace wrapper.
function Get-ReplBody($command) {
    $traced = $Bridge.Traced[$command.Name]
    if ($traced -and $traced.Original -is [scriptblock] -and [string]$command.ScriptBlock -eq $traced.Source) { return $traced.Original }
    $command.ScriptBlock
}

function Get-ReplPlace($command) {
    if ($command.CommandType -eq 'Function' -or $command.CommandType -eq 'Filter') {
        $body = Get-ReplBody $command
        $line = $null
        $snippet = $null
        if ($body.Ast) {
            $line = $body.Ast.Extent.StartLineNumber
            $snippet = ($body.Ast.Extent.Text -split "`r?`n")[0]
        }
        $file = $null
        if ($body.File) { $file = [string]$body.File }
        return @{ file = $file; line = $line; snippet = $snippet }
    }
    $file = $null
    if ($command.CommandType -eq 'Cmdlet') {
        if ($command.DLL) { $file = [string]$command.DLL }
        elseif ($command.Module -and $command.Module.Path) { $file = [string]$command.Module.Path }
    }
    elseif ($command.Path) { $file = [string]$command.Path }
    elseif ($command.Source) { $file = [string]$command.Source }
    @{ file = $file; line = $null; snippet = $null }
}

# The AST of a function's own body (not our trace wrapper), else $null.
function Get-ReplFunctionAst($command) {
    if ($command.CommandType -ne 'Function' -and $command.CommandType -ne 'Filter') { return $null }
    $body = Get-ReplBody $command
    if (-not $body -or -not $body.Ast) { return $null }
    $body.Ast
}

# True for a function with a DynamicParam block: its parameters, syntax and
# help run that block, so look-ups read its param block instead.
function Test-ReplDynamic($ast) {
    if (-not $ast) { return $false }
    $block = $ast
    if ($ast -is [System.Management.Automation.Language.FunctionDefinitionAst]) { $block = $ast.Body }
    [bool]$block.DynamicParamBlock
}

function Get-ReplStaticParameters($ast) {
    if ($ast -is [System.Management.Automation.Language.FunctionDefinitionAst]) {
        if ($ast.Parameters) { return @($ast.Parameters) }
        $ast = $ast.Body
    }
    if ($ast.ParamBlock) { return @($ast.ParamBlock.Parameters) }
    @()
}

# NAME [-P <Type>] ... from the param block: nothing runs.
function Format-ReplStaticSyntax([string]$name, $ast) {
    $parts = [System.Collections.Generic.List[string]]::new()
    $parts.Add($name)
    foreach ($parameter in (Get-ReplStaticParameters $ast)) {
        $text = '-' + $parameter.Name.VariablePath.UserPath
        $type = $parameter.StaticType
        if ($type -and $type -ne [System.Management.Automation.SwitchParameter]) { $text = $text + ' <' + $type.Name + '>' }
        $parts.Add('[' + $text + ']')
    }
    $parts -join ' '
}

# Comment-based help read from the AST.
function Format-ReplAstHelp($ast) {
    $definition = $ast
    if ($definition -isnot [System.Management.Automation.Language.FunctionDefinitionAst] -and
        $definition.Parent -is [System.Management.Automation.Language.FunctionDefinitionAst]) { $definition = $definition.Parent }
    if ($definition -isnot [System.Management.Automation.Language.FunctionDefinitionAst]) { return $null }
    $help = $definition.GetHelpContent()
    if (-not $help) { return $null }
    $synopsis = ([string]$help.Synopsis).Trim()
    $description = ([string]$help.Description).Trim()
    if (-not $synopsis) { $synopsis = $description; $description = '' }
    if (-not $synopsis) { return $null }
    if ($description -and $description -ne $synopsis) { return $synopsis + "`n`n" + $description }
    $synopsis
}

# A command of a module that is not loaded. A wildcard search finds it and
# does not import the module; the session's own setting decides, as it would.
function Find-ReplUnloaded([string]$name) {
    if (-not $name -or [System.Management.Automation.WildcardPattern]::ContainsWildcardCharacters($name)) { return $null }
    $last = $name[$name.Length - 1]
    if ('`[]*?'.IndexOf($last) -ge 0) { return $null }
    $pattern = [System.Management.Automation.WildcardPattern]::Escape($name.Substring(0, $name.Length - 1)) + '[' + $last + ']'
    $off = $null -ne $script:UserAutoLoad
    if ($off) { $saved = $script:UserAutoLoad; Set-ReplAutoLoad $true }
    try {
        foreach ($command in (Get-Command -Name $pattern -CommandType Function, Filter, Cmdlet -ErrorAction SilentlyContinue)) {
            if ($command.Name -eq $name -and $command.Module -and -not (Get-Module -Name $command.Module.Name)) { return $command }
        }
    }
    finally { if ($off) { Set-ReplAutoLoad $false; $script:UserAutoLoad = $saved } }
    $null
}

# The script file of an unloaded module: its .psm1, or a manifest's root module.
function Get-ReplModuleScript($module) {
    $path = [string]$module.Path
    if (-not $path -or -not (Test-Path -LiteralPath $path -PathType Leaf)) { return $null }
    $extension = [System.IO.Path]::GetExtension($path)
    if ($extension -eq '.psm1' -or $extension -eq '.ps1') { return $path }
    if ($extension -ne '.psd1') { return $null }
    $ast = [System.Management.Automation.Language.Parser]::ParseFile($path, [ref]$null, [ref]$null)
    $table = $ast.Find({ param($n) $n -is [System.Management.Automation.Language.HashtableAst] }, $false)
    if (-not $table) { return $null }
    foreach ($pair in $table.KeyValuePairs) {
        $key = [string]$pair.Item1.SafeGetValue()
        if ($key -eq 'RootModule' -or $key -eq 'ModuleToProcess') {
            $root = $null
            try { $root = [string]$pair.Item2.SafeGetValue() } catch { $root = $null }
            if ($root -and [System.IO.Path]::GetExtension($root) -eq '.psm1') {
                $file = Join-Path (Split-Path -Parent $path) $root
                if (Test-Path -LiteralPath $file -PathType Leaf) { return $file }
            }
        }
    }
    $null
}

# The definition of an unloaded module's function, parsed, not run.
function Get-ReplUnloadedAst($command) {
    if ($command.CommandType -ne 'Function' -and $command.CommandType -ne 'Filter') { return $null }
    $file = Get-ReplModuleScript $command.Module
    if (-not $file) { return $null }
    $ast = [System.Management.Automation.Language.Parser]::ParseFile($file, [ref]$null, [ref]$null)
    $name = [string]$command.Name
    $ast.Find({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq $name }, $true)
}

function Get-ReplUnloadedPlace($command, $ast) {
    if ($ast) { return @{ file = [string]$ast.Extent.File; line = $ast.Extent.StartLineNumber; snippet = ($ast.Extent.Text -split "`r?`n")[0] } }
    @{ file = [string]$command.Module.Path; line = $null; snippet = $null }
}

function Get-ReplDescribe($p) {
    $name = [string]$p.name
    if ($name.StartsWith('$')) {
        $variable = Get-Variable -Name $name.Substring(1) -ErrorAction SilentlyContinue | Select-Object -First 1
        if (-not $variable) { throw "No variable named $name" }
        $type = 'null'
        if ($null -ne $variable.Value) { $type = $variable.Value.GetType().FullName }
        return @{ text = ($name + ': Variable [' + $type + '] = ' + (Limit-ReplText (Format-ReplValue $variable.Value) 300)) }
    }
    $command = Resolve-ReplCommand $name (Get-ReplModule $p.context)
    $lines = [System.Collections.Generic.List[string]]::new()
    if (-not $command) {
        $unloaded = Find-ReplUnloaded $name
        if (-not $unloaded) { throw "No command or variable named $name" }
        $ast = Get-ReplUnloadedAst $unloaded
        $lines.Add($unloaded.Name + ': ' + $unloaded.CommandType)
        $lines.Add('Module: ' + $unloaded.Module.Name + ' (not loaded)')
        if ($ast) { $lines.Add('Syntax: ' + (Format-ReplStaticSyntax $unloaded.Name $ast)) }
        $place = Get-ReplUnloadedPlace $unloaded $ast
        if ($place.line) { $lines.Add('Source: ' + $place.file + ':' + $place.line) } elseif ($place.file) { $lines.Add('Source: ' + $place.file) }
        return @{ text = ($lines -join "`n") }
    }
    $lines.Add($command.Name + ': ' + $command.CommandType)
    $target = Get-ReplTarget $command
    if (-not [object]::ReferenceEquals($target, $command)) { $lines.Add('Resolves to: ' + $target.Name + ' (' + $target.CommandType + ')') }
    if ($target.ModuleName) { $lines.Add('Module: ' + $target.ModuleName) }
    $ast = Get-ReplFunctionAst $target
    $syntax = ''
    if (Test-ReplDynamic $ast) { $syntax = Format-ReplStaticSyntax $target.Name $ast }
    else { try { $syntax = ((Get-Command -Name $target.Name -Syntax -ErrorAction SilentlyContinue | Out-String).Trim()) } catch { $syntax = '' } }
    if ($syntax) { $lines.Add('Syntax: ' + $syntax) }
    $place = Get-ReplPlace $target
    if ($place.file) {
        if ($place.line) { $lines.Add('Source: ' + $place.file + ':' + $place.line) } else { $lines.Add('Source: ' + $place.file) }
    }
    if ($target.CommandType -eq 'Function' -or $target.CommandType -eq 'Filter') {
        $lines.Add('Definition: ' + (Limit-ReplText ([string](Get-ReplBody $target)) 400))
    }
    @{ text = ($lines -join "`n") }
}

function Get-ReplDocumentation($p) {
    $name = [string]$p.name
    $command = Get-ReplTarget (Resolve-ReplCommand $name (Get-ReplModule $p.context))
    if (-not $command) {
        $unloaded = Find-ReplUnloaded $name
        if ($unloaded) {
            $ast = Get-ReplUnloadedAst $unloaded
            if ($ast) { return @{ text = (Format-ReplAstHelp $ast) } }
            return @{ text = $null }
        }
    }
    $ast = Get-ReplFunctionAst $command
    if (Test-ReplDynamic $ast) { return @{ text = (Format-ReplAstHelp $ast) } }
    $help = $null
    try { $help = Get-Help -Name $name -ErrorAction SilentlyContinue | Select-Object -First 1 } catch { $help = $null }
    if ($null -eq $help) { return @{ text = $null } }
    if ($help -is [string]) { return @{ text = $help.Trim() } }
    $synopsis = ([string]$help.Synopsis).Trim()
    # no help written: the synopsis is just the syntax
    $shown = $name
    if ($command) { $shown = $command.Name }
    if (-not $synopsis -or $synopsis.StartsWith($shown, [System.StringComparison]::OrdinalIgnoreCase)) { return @{ text = $null } }
    $text = $synopsis
    $description = ''
    try { $description = (($help.description | Out-String).Trim()) } catch { $description = '' }
    if ($description -and $description -ne $synopsis) { $text = $text + "`n`n" + $description }
    @{ text = $text }
}

function Get-ReplArglist($p) {
    $name = [string]$p.name
    $command = Resolve-ReplCommand $name (Get-ReplModule $p.context)
    if (-not $command) {
        $unloaded = Find-ReplUnloaded $name
        if ($unloaded) {
            $ast = Get-ReplUnloadedAst $unloaded
            if ($ast) { return @{ text = (Format-ReplStaticSyntax $unloaded.Name $ast) } }
            throw ("$name is in module " + $unloaded.Module.Name + ', which is not loaded')
        }
        throw "No command named $name"
    }
    $target = Get-ReplTarget $command
    $ast = Get-ReplFunctionAst $target
    if (Test-ReplDynamic $ast) { return @{ text = (Format-ReplStaticSyntax $target.Name $ast) } }
    if ($target.CommandType -eq 'Function' -or $target.CommandType -eq 'Filter' -or $target.CommandType -eq 'Cmdlet') {
        $sets = [System.Collections.Generic.List[string]]::new()
        foreach ($set in $target.ParameterSets) { $sets.Add($target.Name + ' ' + $set.ToString()) }
        if ($sets.Count) { return @{ text = ($sets -join "`n").Trim() } }
    }
    @{ text = ((Get-Command -Name $target.Name -Syntax | Out-String).Trim()) }
}

# --- completions
#
# CompleteInput runs argument completers (registered or [ArgumentCompleter]),
# DynamicParam blocks and getters along a member chain. So it gets only the
# input where it runs none of those: command names, variables, types, the
# members of a value we reach ourselves, and parameter names.

$CompletionSentinel = 'ReplZq'

# What kind of completion PREFIX asks for.
function Get-ReplCompletionPlan([string]$prefix) {
    $probe = $prefix + $CompletionSentinel
    $ast = [System.Management.Automation.Language.Parser]::ParseInput($probe, [ref]$null, [ref]$null)
    $end = $probe.Length
    $node = $null
    foreach ($candidate in $ast.FindAll({ param($n) $n.Extent.EndOffset -eq $end -and $n.Extent.StartOffset -lt $end }, $true)) {
        if ($null -eq $node -or ($candidate.Extent.EndOffset - $candidate.Extent.StartOffset) -lt ($node.Extent.EndOffset - $node.Extent.StartOffset)) { $node = $candidate }
    }
    if ($null -eq $node) { return @{ kind = 'input' } }
    $word = $node.Extent.Text
    if ($word.EndsWith($CompletionSentinel)) { $word = $word.Substring(0, $word.Length - $CompletionSentinel.Length) }
    $parent = $node.Parent
    if ($parent -is [System.Management.Automation.Language.MemberExpressionAst] -and [object]::ReferenceEquals($parent.Member, $node)) {
        return @{ kind = 'member'; target = $parent.Expression; static = [bool]$parent.Static; word = $word }
    }
    $element = $node
    $command = $node
    while ($command -and $command -isnot [System.Management.Automation.Language.CommandAst]) {
        $element = $command
        $command = $command.Parent
    }
    if (-not $command) { return @{ kind = 'input' } }
    if ($command -is [System.Management.Automation.Language.CommandAst] -and $command.CommandElements.Count -and
        [object]::ReferenceEquals($command.CommandElements[0], $element)) { return @{ kind = 'input' } }
    if ($node -is [System.Management.Automation.Language.CommandParameterAst]) { return @{ kind = 'parameter'; command = $command; word = $word } }
    if ($node -is [System.Management.Automation.Language.VariableExpressionAst]) { return @{ kind = 'input' } }
    @{ kind = 'path'; word = $word }
}

# The value EXPRESSION stands for, read without running code: variables,
# constants, members that are safe to read, constant indexes. → @{ ok; value }
function Get-ReplSafeValue($expression, [int]$depth = 0) {
    $no = @{ ok = $false }
    if ($depth -gt 20) { return $no }
    if ($expression -is [System.Management.Automation.Language.VariableExpressionAst]) {
        $path = $expression.VariablePath
        if ($expression.Splatted -or -not ($path.IsUnqualified -or $path.IsGlobal -or $path.IsScript -or $path.IsLocal)) { return $no }
        $variableName = $path.UserPath
        if (-not $path.IsUnqualified) { $variableName = $variableName.Substring($variableName.IndexOf(':') + 1) }
        $variable = Get-Variable -Name $variableName -Scope Global -ErrorAction SilentlyContinue
        if (-not $variable) { return $no }
        return @{ ok = $true; value = $variable.Value }
    }
    if ($expression -is [System.Management.Automation.Language.ConstantExpressionAst]) { return @{ ok = $true; value = $expression.Value } }
    if ($expression -is [System.Management.Automation.Language.ParenExpressionAst]) {
        $pipeline = $expression.Pipeline
        if ($pipeline -is [System.Management.Automation.Language.PipelineAst] -and $pipeline.PipelineElements.Count -eq 1 -and
            $pipeline.PipelineElements[0] -is [System.Management.Automation.Language.CommandExpressionAst]) {
            return (Get-ReplSafeValue $pipeline.PipelineElements[0].Expression ($depth + 1))
        }
        return $no
    }
    if ($expression -is [System.Management.Automation.Language.MemberExpressionAst] -and
        $expression -isnot [System.Management.Automation.Language.InvokeMemberExpressionAst]) {
        if ($expression.Member -isnot [System.Management.Automation.Language.StringConstantExpressionAst]) { return $no }
        $name = $expression.Member.Value
        if ($expression.Static) {
            if ($expression.Expression -isnot [System.Management.Automation.Language.TypeExpressionAst]) { return $no }
            $type = $expression.Expression.TypeName.GetReflectionType()
            if (-not $type -or (Test-ReplSessionType $type)) { return $no }
            $flags = [System.Reflection.BindingFlags]'Public, Static, IgnoreCase'
            $field = $type.GetField($name, $flags)
            if ($field) { return @{ ok = $true; value = $field.GetValue($null) } }
            $property = $null
            try { $property = $type.GetProperty($name, $flags) } catch { $property = $null }
            if ($property -and $property.GetIndexParameters().Count -eq 0) { return @{ ok = $true; value = $property.GetValue($null) } }
            return $no
        }
        $owner = Get-ReplSafeValue $expression.Expression ($depth + 1)
        if (-not $owner.ok -or $null -eq $owner.value) { return $no }
        $value = $owner.value
        $base = $value.psobject.BaseObject
        if ($base -is [System.Collections.IDictionary] -and -not (Test-ReplSessionType $base.GetType()) -and $base.Contains($name)) {
            return @{ ok = $true; value = $base[$name] }
        }
        $member = $value.psobject.Properties[$name]
        if (-not $member -or -not (Test-ReplReadable $member $value)) { return $no }
        return @{ ok = $true; value = $member.Value }
    }
    if ($expression -is [System.Management.Automation.Language.IndexExpressionAst]) {
        $owner = Get-ReplSafeValue $expression.Target ($depth + 1)
        if (-not $owner.ok -or $null -eq $owner.value -or $expression.Index -isnot [System.Management.Automation.Language.ConstantExpressionAst]) { return $no }
        $base = $owner.value.psobject.BaseObject
        $index = $expression.Index.Value
        if (Test-ReplSessionType $base.GetType()) { return $no }
        if ($base -is [array] -and $index -is [int]) {
            if ($index -lt 0) { $index = $base.Length + $index }
            if ($index -ge 0 -and $index -lt $base.Length) { return @{ ok = $true; value = $base[$index] } }
            return $no
        }
        if ($base -is [System.Collections.IDictionary] -and $base.Contains($index)) { return @{ ok = $true; value = $base[$index] } }
        return $no
    }
    $no
}

function Get-ReplMemberCompletions([string]$prefix, $plan) {
    $target = $plan.target
    # members of a variable or a type: listed, nothing read ($_ in a script block too)
    if ($target -is [System.Management.Automation.Language.VariableExpressionAst] -or
        ($plan.static -and $target -is [System.Management.Automation.Language.TypeExpressionAst])) {
        return [System.Management.Automation.CommandCompletion]::CompleteInput($prefix, $prefix.Length, $null).CompletionMatches
    }
    $reached = Get-ReplSafeValue $target
    if (-not $reached.ok) { return @() }
    # the members of the value, through a variable of ours: no getter runs
    $separator = '.'
    if ($plan.static) { $separator = '::' }
    $text = '$global:__replCompletionTarget' + $separator + $plan.word
    Set-Variable -Name __replCompletionTarget -Scope Global -Value $reached.value
    try { [System.Management.Automation.CommandCompletion]::CompleteInput($text, $text.Length, $null).CompletionMatches }
    finally { Remove-Variable -Name __replCompletionTarget -Scope Global -Force -ErrorAction SilentlyContinue }
}

function Get-ReplParameterCompletions([string]$prefix, $plan) {
    Set-ReplAutoLoad $false
    try {
        $name = $plan.command.GetCommandName()
        $command = $null
        if ($name) { $command = Get-ReplTarget (Resolve-ReplCommand $name $null) }
        $ast = Get-ReplFunctionAst $command
        if (Test-ReplDynamic $ast) {
            $word = $plan.word.TrimStart('-')
            $names = [System.Collections.Generic.List[string]]::new()
            foreach ($parameter in (Get-ReplStaticParameters $ast)) {
                $parameterName = $parameter.Name.VariablePath.UserPath
                if ($parameterName.StartsWith($word, [System.StringComparison]::OrdinalIgnoreCase)) { $names.Add('-' + $parameterName) }
            }
            return , $names
        }
        if (-not $command) { return @() }
        [System.Management.Automation.CommandCompletion]::CompleteInput($prefix, $prefix.Length, $null).CompletionMatches
    }
    finally { Set-ReplAutoLoad $true }
}

function Get-ReplCompletions($p) {
    $prefix = [string]$p.prefix
    $found = [System.Collections.Generic.List[string]]::new()
    $plan = Get-ReplCompletionPlan $prefix
    $results = @()
    switch ($plan.kind) {
        'member' { $results = Get-ReplMemberCompletions $prefix $plan }
        'parameter' { $results = Get-ReplParameterCompletions $prefix $plan }
        'path' { $results = [System.Management.Automation.CompletionCompleters]::CompleteFilename($plan.word) }
        default { $results = [System.Management.Automation.CommandCompletion]::CompleteInput($prefix, $prefix.Length, $null).CompletionMatches }
    }
    foreach ($match in $results) {
        if ($found.Count -ge 300) { break }
        if ($match -is [string]) { $found.Add($match) } else { $found.Add([string]$match.CompletionText) }
    }
    @{ names = $found }
}

function Get-ReplApropos($p) {
    $pattern = '*' + [System.Management.Automation.WildcardPattern]::Escape([string]$p.pattern) + '*'
    $found = [System.Collections.Generic.List[string]]::new()
    $seen = @{}
    # by name only, and no program files from PATH
    foreach ($command in (Get-Command -Name $pattern -CommandType Function, Filter, Cmdlet, Alias -ErrorAction SilentlyContinue)) {
        if ($found.Count -ge 500) { break }
        if (-not $seen.ContainsKey($command.Name)) { $seen[$command.Name] = $true; $found.Add([string]$command.Name) }
    }
    foreach ($variable in (Get-Variable -Name $pattern -Scope Global -ErrorAction SilentlyContinue)) {
        if ($found.Count -ge 500) { break }
        $found.Add('$' + $variable.Name)
    }
    @{ names = $found }
}

function Get-ReplDefinitions($p) {
    $name = [string]$p.name
    $found = [System.Collections.Generic.List[object]]::new()
    $command = Resolve-ReplCommand $name (Get-ReplModule $p.context)
    if ($command) {
        $target = Get-ReplTarget $command
        $place = Get-ReplPlace $target
        $place.name = ([string]$target.CommandType).ToLowerInvariant() + ' ' + $target.Name
        $found.Add($place)
    }
    else {
        $unloaded = Find-ReplUnloaded $name
        if ($unloaded) {
            $place = Get-ReplUnloadedPlace $unloaded (Get-ReplUnloadedAst $unloaded)
            $place.name = ([string]$unloaded.CommandType).ToLowerInvariant() + ' ' + $unloaded.Name
            $found.Add($place)
        }
    }
    @{ definitions = $found }
}

# Aliases written out, or a string with its variables filled in. Runs nothing.
function Get-ReplExpansion($p) {
    $code = [string]$p.code
    $errors = $null
    $tokens = $null
    $ast = [System.Management.Automation.Language.Parser]::ParseInput($code, [ref]$tokens, [ref]$errors)
    if ($errors -and $errors.Count) { throw ('Does not parse: ' + $errors[0].Message) }
    $statements = @()
    if ($ast.EndBlock) { $statements = @($ast.EndBlock.Statements) }
    if ($statements.Count -eq 1 -and $statements[0] -is [System.Management.Automation.Language.PipelineAst] -and
        $statements[0].PipelineElements.Count -eq 1 -and
        $statements[0].PipelineElements[0] -is [System.Management.Automation.Language.CommandExpressionAst]) {
        $expression = $statements[0].PipelineElements[0].Expression
        if ($expression -is [System.Management.Automation.Language.ExpandableStringExpressionAst]) {
            foreach ($nested in $expression.NestedExpressions) {
                if ($nested -isnot [System.Management.Automation.Language.VariableExpressionAst]) {
                    throw 'Refused: the string has an expression that would run code; only plain variables are expanded'
                }
            }
            return @{ text = $ExecutionContext.InvokeCommand.ExpandString($expression.Value) }
        }
    }
    $edits = [System.Collections.Generic.List[object]]::new()
    foreach ($node in $ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.CommandAst] }, $true)) {
        $name = $node.GetCommandName()
        if (-not $name) { continue }
        $command = Get-Command -Name $name -ErrorAction SilentlyContinue | Select-Object -First 1
        if ($command -and $command.CommandType -eq 'Alias') {
            $target = Get-ReplTarget $command
            if ($target -and $target.Name -ne $name) {
                $edits.Add(@{ start = $node.CommandElements[0].Extent.StartOffset; end = $node.CommandElements[0].Extent.EndOffset; text = $target.Name })
            }
        }
    }
    $text = $code
    foreach ($edit in ($edits | Sort-Object { $_.start } -Descending)) {
        $text = $text.Substring(0, $edit.start) + $edit.text + $text.Substring($edit.end)
    }
    @{ text = $text }
}

# --- trace

$TraceWrapper = $Bridge.WrapperSource

function Get-ReplTraced {
    $names = [System.Collections.Generic.List[string]]::new()
    foreach ($name in @($Bridge.Traced.Keys | Sort-Object)) { $names.Add([string]$name) }
    if ($Bridge.TraceAll) { $names.Add('*') }
    @{ names = $names }
}

function Remove-ReplTrace($name) {
    $record = $Bridge.Traced[$name]
    if (-not $record) { return }
    $path = 'function:global:' + $record.Name
    $current = Get-Command -Name $record.Name -CommandType Function, Filter -ErrorAction SilentlyContinue | Select-Object -First 1
    # leave a function that was redefined since
    if ($current -and [string]$current.ScriptBlock -eq $record.Source) {
        if ($record.Original -is [scriptblock]) { Set-Item -LiteralPath $path -Value $record.Original }
        else { Remove-Item -LiteralPath ('function:' + $record.Name) }
    }
    $Bridge.Traced.Remove($name)
}

function Add-ReplTrace($p) {
    if ($p.all) {
        $Bridge.TraceAll = $true
        Set-PSDebug -Trace 1
        return (Get-ReplTraced)
    }
    $name = [string]$p.spec
    $command = Get-ReplTarget (Resolve-ReplCommand $name $null)
    if (-not $command) { throw "No command named $name" }
    if ($command.CommandType -eq 'Application' -or $command.CommandType -eq 'ExternalScript') {
        throw "$name is a program or script file: only functions and cmdlets are traced"
    }
    $name = [string]$command.Name
    if ($Bridge.Traced[$name]) { Remove-ReplTrace $name; $command = Get-ReplTarget (Resolve-ReplCommand $name $null) }
    $original = $command
    if ($command.CommandType -eq 'Function' -or $command.CommandType -eq 'Filter') { $original = $command.ScriptBlock }
    $wrapper = [scriptblock]::Create($TraceWrapper.Replace('NAME', $name.Replace("'", "''")))
    $Bridge.Traced[$name] = @{
        Name      = $name
        Original  = $original
        Source    = [string]$wrapper
        Arguments = ${function:Format-ReplArguments}
        Returned  = ${function:Format-ReplReturn}
    }
    Set-Item -LiteralPath ('function:global:' + $name) -Value $wrapper
    Get-ReplTraced
}

function Clear-ReplTrace($p) {
    if ($p.all) {
        Set-PSDebug -Off
        $Bridge.TraceAll = $false
        foreach ($name in @($Bridge.Traced.Keys)) { Remove-ReplTrace $name }
        return (Get-ReplTraced)
    }
    $name = [string]$p.spec
    $command = Get-ReplTarget (Resolve-ReplCommand $name $null)
    if ($command) { $name = [string]$command.Name }
    Remove-ReplTrace $name
    Get-ReplTraced
}

function Get-ReplJobs {
    @{ jobs = @(Get-Job) }
}

$LookUpOps = @('stop-info', 'frame-locals', 'frame-variable', 'frame-source', 'view',
    'describe', 'documentation', 'arglist', 'completions', 'apropos', 'find-definitions', 'macroexpand')
# these resolve names exactly, which would import a module that has the name
$NoAutoLoadOps = @('describe', 'documentation', 'arglist', 'find-definitions', 'macroexpand')

function Invoke-ReplService($op, $p) {
    $wasLookUp = $script:LookUp
    $script:LookUp = ($LookUpOps -contains $op) -or ($op -eq 'render' -and $p.lookup)
    $noAutoLoad = $NoAutoLoadOps -contains $op
    try {
        if ($noAutoLoad) { Set-ReplAutoLoad $false }
        switch ($op) {
            'render' { Get-ReplRender $p }
            'context' { Get-ReplContext $p }
            'set-location' { Set-ReplLocation $p }
            'applications' { Get-ReplApplications $p }
            'load-plan' { Get-ReplLoadPlan $p }
            'stop-info' { Get-ReplStopInfo $p }
            'frame-locals' { Get-ReplFrameLocals $p }
            'frame-variable' { Get-ReplFrameVariable $p }
            'frame-source' { Get-ReplFrameSource $p }
            'frame-eval' { Invoke-ReplInFrame $p }
            'view' { Get-ReplView $p }
            'describe' { Get-ReplDescribe $p }
            'documentation' { Get-ReplDocumentation $p }
            'arglist' { Get-ReplArglist $p }
            'completions' { Get-ReplCompletions $p }
            'apropos' { Get-ReplApropos $p }
            'find-definitions' { Get-ReplDefinitions $p }
            'macroexpand' { Get-ReplExpansion $p }
            'trace' { Add-ReplTrace $p }
            'untrace' { Clear-ReplTrace $p }
            'jobs' { Get-ReplJobs }
            default { throw "unknown service operation $op" }
        }
    }
    catch {
        @{ error = [string]$_.Exception.Message; where = [string]$_.ScriptStackTrace }
    }
    finally {
        if ($noAutoLoad) { Set-ReplAutoLoad $true }
        $script:LookUp = $wasLookUp
    }
}
'@

# ---------------------------------------------------------------------------
# The session

$Bridge = New-Object ReplServer.Bridge
$Bridge.WrapperSource = @'
[System.Diagnostics.DebuggerHidden()]
param()
$__replBridge = [ReplServer.Bridge]::Current
$__replTrace = $__replBridge.Traced['NAME']
$__replLevel = $__replBridge.Enter()
$__replDone = $false
try {
    $__replBridge.Trace($__replLevel, ('NAME ' + (& $__replTrace.Arguments $args)).TrimEnd())
    if ($MyInvocation.ExpectingInput) { $__replValues = @($input | & $__replTrace.Original @args) }
    else { $__replValues = @(& $__replTrace.Original @args) }
    $__replDone = $true
    $__replBridge.Trace($__replLevel, 'NAME returned ' + (& $__replTrace.Returned $__replValues))
    $__replValues
}
finally {
    if (-not $__replDone) { $__replBridge.Trace($__replLevel, 'NAME did not return') }
    $__replBridge.Leave()
}
'@
$Utf8 = New-Object System.Text.UTF8Encoding($false)
$Core = $PSVersionTable.PSVersion.Major -ge 7

Write-Stage 'opening the session'
$sessionState = [System.Management.Automation.Runspaces.InitialSessionState]::CreateDefault2()
$SessionHost = [ReplServer.SessionHost]::new($Bridge)
$UserRunspace = [runspacefactory]::CreateRunspace($SessionHost, $sessionState)
$SessionHost.Session = $UserRunspace
$UserRunspace.Name = 'session'
$UserRunspace.Open()
try { [runspace]::DefaultRunspace.Name = 'repl-server' } catch { }

# The service module, and how errors stop: PowerShell 7 breaks into the
# debugger with $ErrorActionPreference = 'Break'.
$setup = [powershell]::Create()
$setup.Runspace = $UserRunspace
[void]$setup.AddScript(@'
param($source, $break)
# what the service calls, loaded now: look-ups turn module auto-loading off
Import-Module -Name Microsoft.PowerShell.Utility, Microsoft.PowerShell.Management
$module = New-Object System.Management.Automation.PSModuleInfo($true)
. $module ([scriptblock]::Create($source))
if ($break) { $global:ErrorActionPreference = 'Break' }
& $module { ${function:Invoke-ReplService} }
'@).AddArgument($ServiceSource).AddArgument($Core)
$ServiceEntry = @($setup.Invoke())[0]
if ($setup.Streams.Error.Count) { throw ('service setup failed: ' + $setup.Streams.Error[0]) }
$setup.Dispose()
if ($ServiceEntry -isnot [scriptblock]) { throw 'service setup failed: no entry' }

if ($Core) {
    $UserRunspace.Debugger.SetDebugMode([System.Management.Automation.DebugModes]::LocalScript)
    $Bridge.Attach($UserRunspace.Debugger)
}

$Capabilities = @('eval', 'output', 'interrupt', 'eval-context', 'namespaces',
    'load-unit', 'reload-unit',
    'compile-string', 'compile-file', 'compiler-notes', 'redefine-function',
    'inspect',
    'describe', 'documentation', 'arglist', 'completions', 'apropos', 'find-definitions', 'macroexpand',
    'trace-function', 'trace-all', 'trace-values',
    'threads', 'kill-thread')
if ($Core) {
    $Capabilities += @('break-on-error', 'backtrace', 'frame-locals', 'frame-source', 'eval-in-frame', 'step',
        'inspect-frame-var', 'inspect-condition')
}

# Server state
$script:Stream = $null
$script:ClientLost = $false
$script:Deferred = [System.Collections.Generic.Queue[object]]::new()
$script:Queue = [System.Collections.Generic.Queue[object]]::new()
$script:Run = $null             # the run in the session's pipeline, if any
$script:Stop = $null            # the debugger stop it waits in, if any
$script:StopCounter = 0
$script:Passed = $null          # the exception a CONTINUE let through
$script:Stepping = $false
$script:Results = @{}
$script:ResultCounter = 0
$script:Views = [System.Collections.Generic.List[object]]::new()
$script:ViewIndex = -1
$script:Location = (Get-Location).Path
$script:Threads = @()
$script:Jobs = @()
$script:Draining = $false

$Wrapper = '. ([System.Management.Automation.Language.Parser]::ParseInput($args[0], $args[1], [ref]$null, [ref]$null).GetScriptBlock()) *>&1'
$ModuleWrapper = '. $args[2] ([System.Management.Automation.Language.Parser]::ParseInput($args[0], $args[1], [ref]$null, [ref]$null).GetScriptBlock()) *>&1'

# A line for the helper's own log (its stderr).
function Write-Log([string]$text) {
    if ($env:REPL_SERVER_DEBUG) { [Console]::Error.WriteLine($text) }
}

function Send-Message($message) {
    if ($null -eq $script:Stream -or $script:ClientLost) { return }
    try {
        $json = ConvertTo-Json -InputObject $message -Compress -Depth 8
        $bytes = $Utf8.GetBytes($json + "`n")
        $script:Stream.Write($bytes, 0, $bytes.Length)
        $script:Stream.Flush()
    }
    catch { $script:ClientLost = $true }
}

function Send-Error($id, [string]$kind, [string]$message, $more) {
    $problem = @{ kind = $kind; message = $message }
    if ($more) { foreach ($key in $more.Keys) { $problem[$key] = $more[$key] } }
    Send-Message @{ id = $id; error = $problem }
}

function Get-Message {
    if ($script:Deferred.Count) { return , $script:Deferred.Dequeue() }
    return , $Bridge.Inbox.Take()
}

# The items of a collection that may still be open (enumerating one waits).
function Get-Items($collection) {
    $count = $collection.Count
    $items = New-Object object[] $count
    for ($i = 0; $i -lt $count; $i++) { $items[$i] = $collection[$i] }
    , $items
}

# Run COMMAND at the debugger's prompt of the current stop and wait for it.
function Invoke-AtStop($command, [bool]$quiet) {
    $output = [System.Management.Automation.PSDataCollection[psobject]]::new()
    $before = $Bridge.Quiet
    if ($quiet) { $Bridge.Quiet = $true }
    $Bridge.Commands.Add(@('run', $command, $output, 'sync'))
    while ($true) {
        $message = $Bridge.Inbox.Take()
        if ($message[0] -eq 'ran' -and $message[1] -eq 'sync') { break }
        $script:Deferred.Enqueue($message)
    }
    $Bridge.Quiet = $before
    if ($message[2]) {
        # the debugger no longer takes commands: let the code go on
        if ($script:Stop -and $script:Stop.Id) { Resume-Stop 'Continue' }
        throw [string]$message[2]
    }
    , (Get-Items $output)
}

function New-StopCommand([string]$script) {
    $command = [System.Management.Automation.PSCommand]::new()
    # the trailing comment keeps single letters from being debugger commands
    [void]$command.AddScript($script + "`n#")
    , $command
}

# Call the service in the session: at the stop's prompt, or in a pipeline of its own.
function Invoke-Service([string]$op, $parameters) {
    $Bridge.Call = @($ServiceEntry, $op, $parameters)
    if ($script:Stop) {
        $command = New-StopCommand '& ([ReplServer.Bridge]::Current.Call[0]) ([ReplServer.Bridge]::Current.Call[1]) ([ReplServer.Bridge]::Current.Call[2])'
        $output = Invoke-AtStop $command $true
    }
    else {
        $shell = [powershell]::Create()
        $shell.Runspace = $UserRunspace
        [void]$shell.AddScript('& ([ReplServer.Bridge]::Current.Call[0]) ([ReplServer.Bridge]::Current.Call[1]) ([ReplServer.Bridge]::Current.Call[2])', $true)
        $before = $Bridge.Quiet
        $Bridge.Quiet = $true
        try { $output = $shell.Invoke() }
        finally { $Bridge.Quiet = $before; $shell.Dispose() }
    }
    $answer = $null
    foreach ($item in $output) {
        if ($null -ne $item -and $item.psobject.BaseObject -is [hashtable]) { $answer = $item.psobject.BaseObject }
    }
    if ($null -eq $answer) { throw "the service gave no answer to $op" }
    if ($answer.ContainsKey('error')) {
        Write-Log ('service ' + $op + ': ' + $answer.error + "`n" + $answer.where)
        throw [string]$answer.error
    }
    $answer
}

function Get-SessionLocation {
    if (-not $script:Run) {
        try { $script:Location = [string]$UserRunspace.SessionStateProxy.Path.CurrentLocation.Path } catch { }
    }
    $script:Location
}

function Save-Result($objects) {
    if (@($objects).Count -eq 0) { return $null }
    $script:ResultCounter++
    $script:Results[$script:ResultCounter] = @($objects)
    # keep the last results only
    $old = $script:ResultCounter - 50
    if ($script:Results.ContainsKey($old)) { [void]$script:Results.Remove($old) }
    $script:ResultCounter
}

function Get-FailureMessage($exception) {
    while ($exception -and $exception.InnerException -and
        ($exception -is [System.Management.Automation.MethodInvocationException] -or
         $exception -is [System.Reflection.TargetInvocationException])) {
        $exception = $exception.InnerException
    }
    if ($exception -is [System.Management.Automation.IContainsErrorRecord] -and $exception.ErrorRecord) {
        $text = [string]$exception.ErrorRecord
        if ($text) { return $text }
    }
    [string]$exception.Message
}

# ---------------------------------------------------------------------------
# Runs: user code in the session's pipeline

function Start-Run($run) {
    $shell = [powershell]::Create()
    $shell.Runspace = $UserRunspace
    [void]$shell.AddScript($run.Script, $false)
    foreach ($argument in $run.Arguments) { [void]$shell.AddArgument($argument) }
    $run.Shell = $shell
    $run.Output = [System.Management.Automation.PSDataCollection[psobject]]::new()
    $run.Consumed = 0
    $run.Values = [System.Collections.Generic.List[string]]::new()
    $run.Objects = [System.Collections.Generic.List[object]]::new()
    $run.Started = [System.Diagnostics.Stopwatch]::StartNew()
    $script:Passed = $null
    $script:Stepping = $false
    $Bridge.Sink = $run.Output
    $Bridge.Quiet = [bool]$run.Quiet
    $Bridge.Watch($shell)
    $script:Run = $run
    # in the session's history, as typed code is; Set-PSDebug -Trace needs it too
    $settings = [System.Management.Automation.PSInvocationSettings]::new()
    if ($run.History) {
        $settings.AddToHistory = $true
        $shell.HistoryString = [string]$run.History
    }
    $run.Async = $shell.BeginInvoke([System.Management.Automation.PSDataCollection[psobject]]$null, $run.Output, $settings, $null, $null)
}

# Print what the run produced since the last time. → the output text
function Read-RunOutput($run) {
    $items = Get-Items $run.Output
    # an inspector's run (quiet) prints like a look-up: no getters run
    $rendered = Invoke-Service 'render' @{ items = $items; start = $run.Consumed; lookup = [bool]$run.Quiet }
    $run.Consumed = $items.Count
    foreach ($value in $rendered.values) { $run.Values.Add([string]$value) }
    foreach ($object in $rendered.objects) { $run.Objects.Add($object) }
    [string]$rendered.output
}

function Complete-Run {
    $run = $script:Run
    $failure = $null
    try { [void]$run.Shell.EndInvoke($run.Async) }
    catch { $failure = $_.Exception }
    $state = $run.Shell.InvocationStateInfo.State
    $Bridge.Sink = $null
    $Bridge.Quiet = $false
    $run.Shell.Dispose()
    $script:Run = $null
    $script:Stop = $null
    $outcome = @{ aborted = $false; reason = $null }
    if ($run.AbortReason) { $outcome.aborted = $true; $outcome.reason = $run.AbortReason }
    elseif ($run.Interrupted -or $state -eq 'Stopped' -or $failure -is [System.Management.Automation.PipelineStoppedException]) {
        $outcome.aborted = $true; $outcome.reason = 'interrupted'
    }
    elseif ($failure) { $outcome.aborted = $true; $outcome.reason = (Get-FailureMessage $failure) }
    $reply = $null
    try {
        if ($run.Before) { [void](Invoke-Service 'set-location' @{ path = $run.Before }) }
        $outcome.output = Read-RunOutput $run
        $reply = & $run.Finish $run $outcome
    }
    catch {
        Write-Log ('run: ' + $_.Exception.Message + "`n" + $_.ScriptStackTrace)
        $reply = @{ error = @{ kind = 'error'; message = [string]$_.Exception.Message } }
    }
    if ($null -ne $run.Id) {
        $reply.id = $run.Id
        Send-Message $reply
    }
    elseif ($outcome.output) { Send-Message @{ event = 'output'; text = $outcome.output } }
}

function Get-EvalReply($run, $outcome) {
    @{ result = @{
            values  = @($run.Values)
            output  = [string]$outcome.output
            id      = (Save-Result $run.Objects)
            aborted = [bool]$outcome.aborted
            reason  = $outcome.reason
        }
    }
}

function Get-AbortedReply([string]$reason) {
    @{ result = @{ values = @(); output = ''; id = $null; aborted = $true; reason = $reason } }
}

function Get-ParseMessage($errors) {
    $first = $errors[0]
    'Parse error at line ' + $first.Extent.StartLineNumber + ', column ' + $first.Extent.StartColumnNumber + ': ' + $first.Message
}

# CODE with " | Write-Host" after each top-level statement that only runs a
# program: its output is text for the display, as in a console.
function Add-NativeOutput([string]$code, $ast) {
    if ($ast.ParamBlock -or $ast.BeginBlock -or $ast.ProcessBlock -or $ast.DynamicParamBlock -or -not $ast.EndBlock) { return $code }
    $candidates = [System.Collections.Generic.List[object]]::new()
    foreach ($statement in $ast.EndBlock.Statements) {
        if ($statement -isnot [System.Management.Automation.Language.PipelineAst] -or $statement.Background) { continue }
        $last = $statement.PipelineElements[$statement.PipelineElements.Count - 1]
        if ($last -isnot [System.Management.Automation.Language.CommandAst] -or $last.Redirections.Count -gt 0) { continue }
        if ([string]$last.InvocationOperator -eq 'Dot') { continue }
        $name = $last.GetCommandName()
        if ($name) { $candidates.Add(@{ name = $name; offset = $statement.Extent.EndOffset }) }
    }
    if ($candidates.Count -eq 0) { return $code }
    $names = @($candidates | ForEach-Object { $_.name } | Select-Object -Unique)
    $programs = @((Invoke-Service 'applications' @{ names = $names }).names)
    if ($programs.Count -eq 0) { return $code }
    for ($i = $candidates.Count - 1; $i -ge 0; $i--) {
        if ($programs -contains $candidates[$i].name) { $code = $code.Insert($candidates[$i].offset, ' | Write-Host') }
    }
    $code
}

# Start CODE as a run in CONTEXT (a module, a directory, or nothing).
# → $true when it started; else the reply was sent.
function Start-CodeRun($request, [string]$code, $file, $finish, [bool]$quiet) {
    $run = @{ Id = $request.id; Script = $Wrapper; Arguments = @($code, $file); Finish = $finish; Quiet = $quiet }
    if (-not $quiet) { $run.History = $code }
    if ($request.context) {
        $context = Invoke-Service 'context' @{ context = [string]$request.context }
        if ($context.kind -eq 'module') { $run.Script = $ModuleWrapper; $run.Arguments = @($code, $file, $context.module); $run.Scoped = $true }
        else { $run.Before = $context.before }
    }
    Start-Run $run
}

function Start-Eval($request) {
    $code = [string]$request.code
    $errors = $null
    $tokens = $null
    $ast = [System.Management.Automation.Language.Parser]::ParseInput($code, [ref]$tokens, [ref]$errors)
    if ($errors -and $errors.Count) {
        Send-Message (@{ id = $request.id } + (Get-AbortedReply (Get-ParseMessage $errors)))
        return
    }
    try {
        $code = Add-NativeOutput $code $ast
        Start-CodeRun $request $code $null ${function:Get-EvalReply} $false
    }
    catch { Send-Message (@{ id = $request.id } + (Get-AbortedReply ([string]$_.Exception.Message))) }
}

function Start-Load($request) {
    $plan = Invoke-Service 'load-plan' @{ name = [string]$request.name }
    if ($plan.kind -eq 'missing') {
        Send-Message (@{ id = $request.id } + (Get-AbortedReply ([string]$plan.message)))
        return
    }
    $script = 'Import-Module -Name $args[0] -Force -DisableNameChecking *>&1'
    if ($plan.kind -eq 'script') { $script = '. $args[0] *>&1' }
    Start-Run @{ Id = $request.id; Script = $script; Arguments = @($plan.target); Finish = ${function:Get-EvalReply}; Scoped = ($plan.kind -ne 'script') }
}

function ConvertTo-Note($parseError, $file) {
    @{
        severity = 'error'
        message  = [string]$parseError.Message
        file     = $file
        line     = $parseError.Extent.StartLineNumber
        column   = $parseError.Extent.StartColumnNumber
        snippet  = [string]$parseError.Extent.Text
    }
}

function Get-CompileReply($run, $outcome) {
    $notes = @($run.Notes)
    if ($outcome.aborted) { $notes += @{ severity = 'error'; message = [string]$outcome.reason; file = $run.File; line = $null; column = $null; snippet = $null } }
    @{ result = @{
            output  = [string]$outcome.output
            compile = @{
                success  = (-not $outcome.aborted)
                notes    = @($notes)
                duration = $run.Started.Elapsed.TotalSeconds
                loaded   = (-not $outcome.aborted)
            }
        }
    }
}

function Get-CompileFailure($notes) {
    @{ result = @{ output = ''; compile = @{ success = $false; notes = @($notes); duration = 0; loaded = $false } } }
}

function Start-Compile($request) {
    $code = [string]$request.code
    $file = $null
    if ($request.filename) { $file = [string]$request.filename }
    $line = 1
    $column = 1
    if ($null -ne $request.line) { $line = [int]$request.line }
    elseif ($null -ne $request.position -and $file -and (Test-Path -LiteralPath $file -PathType Leaf)) {
        # the line and column of a character offset in the file
        $text = [System.IO.File]::ReadAllText($file)
        $offset = [Math]::Min([int]$request.position, $text.Length)
        $before = $text.Substring(0, $offset)
        $line = ($before.Split("`n")).Count
        $column = $offset - ($before.LastIndexOf("`n") + 1) + 1
    }
    # pad so that positions in the code are positions in the file
    $padded = ("`n" * ($line - 1)) + (' ' * ($column - 1)) + $code
    $errors = $null
    $tokens = $null
    [void][System.Management.Automation.Language.Parser]::ParseInput($padded, $file, [ref]$tokens, [ref]$errors)
    if ($errors -and $errors.Count) {
        $notes = @($errors | ForEach-Object { ConvertTo-Note $_ $file })
        Send-Message (@{ id = $request.id } + (Get-CompileFailure $notes))
        return
    }
    $run = @{ Id = $request.id; Script = $Wrapper; Arguments = @($padded, $file); Finish = ${function:Get-CompileReply}; Notes = @(); File = $file }
    if ($request.context) {
        $context = Invoke-Service 'context' @{ context = [string]$request.context }
        if ($context.kind -eq 'module') { $run.Script = $ModuleWrapper; $run.Arguments = @($padded, $file, $context.module); $run.Scoped = $true }
        else { $run.Before = $context.before }
    }
    Start-Run $run
}

function Start-CompileFile($request) {
    $path = [string]$request.path
    if (-not (Test-Path -LiteralPath $path -PathType Leaf)) { throw "No file $path" }
    $path = (Resolve-Path -LiteralPath $path).ProviderPath
    $errors = $null
    $tokens = $null
    [void][System.Management.Automation.Language.Parser]::ParseFile($path, [ref]$tokens, [ref]$errors)
    if ($errors -and $errors.Count) {
        $notes = @($errors | ForEach-Object { ConvertTo-Note $_ $path })
        Send-Message (@{ id = $request.id } + (Get-CompileFailure $notes))
        return
    }
    if (-not $request.load) {
        Send-Message @{ id = $request.id; result = @{ output = ''; compile = @{ success = $true; notes = @(); duration = 0; loaded = $false } } }
        return
    }
    $script = '. $args[0] *>&1'
    if ([System.IO.Path]::GetExtension($path) -ne '.ps1') { $script = 'Import-Module -Name $args[0] -Force -DisableNameChecking *>&1' }
    Start-Run @{ Id = $request.id; Script = $script; Arguments = @($path); Finish = ${function:Get-CompileReply}; Notes = @(); File = $path }
}

# ---------------------------------------------------------------------------
# Inspector

function Show-View($object) {
    $view = Invoke-Service 'view' @{ object = $object }
    while ($script:Views.Count -gt $script:ViewIndex + 1) { $script:Views.RemoveAt($script:Views.Count - 1) }
    $script:Views.Add($view)
    if ($script:Views.Count -gt 50) { $script:Views.RemoveAt(0) }
    $script:ViewIndex = $script:Views.Count - 1
    ConvertTo-WireView $view
}

function ConvertTo-WireView($view) {
    if ($null -eq $view) { return $null }
    @{ title = [string]$view.title; id = $script:ViewIndex; parts = @($view.parts) }
}

function Get-InspectReply($run, $outcome) {
    if ($outcome.aborted) { return @{ error = @{ kind = 'error'; message = [string]$outcome.reason } } }
    if ($run.Objects.Count -eq 0) {
        $text = ([string]$outcome.output).Trim()
        if ($text) { return @{ error = @{ kind = 'error'; message = $text } } }
        return @{ value = (Show-View $null) }
    }
    if ($run.Objects.Count -eq 1) { return @{ value = (Show-View $run.Objects[0]) } }
    @{ value = (Show-View @($run.Objects)) }
}

# ---------------------------------------------------------------------------
# Debugger stops

function Resume-Stop([string]$action) {
    $stop = $script:Stop
    $script:Stop = $null
    if ($stop -and $stop.Id) { Send-Message @{ event = 'closed'; stops = @($stop.Id) } }
    $Bridge.Commands.Add(@('resume', [System.Management.Automation.DebuggerResumeAction]$action))
}

function Enter-Stop($event, [string]$stack) {
    $run = $script:Run
    if (-not $run) {
        # nothing of ours is running: let it go on
        $Bridge.Commands.Add(@('resume', [System.Management.Automation.DebuggerResumeAction]::Continue))
        return
    }
    $script:Stop = @{ Id = $null; Event = $event; Run = $run }
    if ($script:Draining) { Resume-Stop 'Stop'; return }
    # the pipeline is being stopped: no questions to it now
    if ($run.Interrupted) { Resume-Stop 'Continue'; return }
    try {
        $frames = Invoke-AtStop (New-StopCommand 'Get-PSCallStack') $true
        # the bottom frame is the server's own line that runs the code
        if ($frames.Count -gt 1) { $frames = @($frames[0..($frames.Count - 2)]) }
        $trigger = $null
        $context = Invoke-AtStop (New-StopCommand '$PSDebugContext') $true
        if ($context.Count -and $null -ne $context[0]) { $trigger = $context[0].Trigger }
        $info = Invoke-Service 'stop-info' @{ frames = $frames; trigger = $trigger; stack = $stack; passed = $script:Passed; stepping = $script:Stepping }
    }
    catch {
        Write-Log ('stop: ' + $_.Exception.Message + "`n" + $_.ScriptStackTrace)
        Resume-Stop 'Continue'
        return
    }
    Write-Log ('stop ' + $info.kind + ' surface=' + $info.surface + ': ' + $info.condition)
    if (-not $info.surface) { Resume-Stop 'Continue'; return }
    $script:StopCounter++
    $stop = $script:Stop
    $stop.Id = $script:StopCounter
    $stop.Frames = $frames
    $stop.Info = $info
    $output = ''
    try { $output = Read-RunOutput $run } catch { $output = '' }
    $wireFrames = [System.Collections.Generic.List[object]]::new()
    for ($i = 0; $i -lt $info.frames.Count; $i++) { $wireFrames.Add(@{ index = $i; description = [string]$info.frames[$i] }) }
    $proceed = 'Go on from here'
    if ($info.kind -eq 'error') { $proceed = 'Let the error take its course' }
    $debug = @{
        id        = $stop.Id
        kind      = $info.kind
        thread    = 'Runspace ' + $UserRunspace.Id
        level     = 1
        condition = [string]$info.condition
        type      = [string]$info.type
        restarts  = @(, @('ABORT', 'Stop the evaluation')) + @(, @('CONTINUE', $proceed))
        frames    = @($wireFrames)
    }
    if ($null -ne $run.Id) {
        Send-Message @{ id = $run.Id; debug = $debug; output = $output }
        $run.Id = $null
    }
    else {
        # nobody waits for this run: give it up
        if ($output) { Send-Message @{ event = 'output'; text = $output } }
        $run.AbortReason = [string]$info.condition
        Resume-Stop 'Stop'
    }
}

function Get-StopFor($request) {
    $stop = $script:Stop
    if (-not $stop -or -not $stop.Id -or ($null -ne $request.stop -and $request.stop -ne $stop.Id)) {
        Send-Error $request.id 'not-in-debugger' 'The session is not stopped in the debugger'
        return $null
    }
    $stop
}

function Get-Frame($stop, $index) {
    if ($null -eq $index -or $index -lt 0 -or $index -ge $stop.Frames.Count) { throw "No frame $index" }
    $stop.Frames[[int]$index]
}

# The variables of a frame, as service parameters. Frame I is scope I counted
# from the stopped one; the frame of the evaluated code itself is the global scope.
function Get-FrameScope($stop, $index) {
    [void](Get-Frame $stop $index)
    $index = [int]$index
    $global = ($index -eq $stop.Frames.Count - 1) -and -not $stop.Run.Scoped
    $variables = @()
    if (-not $global) {
        $variables = Invoke-AtStop (New-StopCommand "Get-Variable -Scope $index") $true
        foreach ($item in $variables) { if ($item -isnot [psvariable]) { $global = $true } }
    }
    if ($global) { $variables = Invoke-AtStop (New-StopCommand 'Get-Variable -Scope Global') $true }
    @{ variables = $variables; global = $global }
}

# Code at the stop's prompt: in the stopped scope for frame 0, with an outer
# frame's variables otherwise. The reply comes when "ran" arrives.
function Start-StopEval($request, $stop, [int]$frame) {
    $code = [string]$request.code
    $errors = $null
    $tokens = $null
    [void][System.Management.Automation.Language.Parser]::ParseInput($code, [ref]$tokens, [ref]$errors)
    if ($errors -and $errors.Count) {
        Send-Message (@{ id = $request.id } + (Get-AbortedReply (Get-ParseMessage $errors)))
        return
    }
    $output = [System.Management.Automation.PSDataCollection[psobject]]::new()
    if ($frame -eq 0) { $command = New-StopCommand $code }
    else {
        $scope = Get-FrameScope $stop $frame
        $scope.code = $code
        $Bridge.Call = @($ServiceEntry, 'frame-eval', $scope)
        $command = New-StopCommand '& ([ReplServer.Bridge]::Current.Call[0]) ([ReplServer.Bridge]::Current.Call[1]) ([ReplServer.Bridge]::Current.Call[2])'
    }
    $stop.Busy = @{ Id = $request.id; Output = $output; Frame = $frame }
    $Bridge.Sink = $output
    $Bridge.Commands.Add(@('run', $command, $output, 'async'))
}

function Complete-StopEval($failure) {
    $stop = $script:Stop
    $busy = $stop.Busy
    $stop.Busy = $null
    $Bridge.Sink = $stop.Run.Output
    $reply = $null
    try {
        if ($busy.Interrupted) { $reply = Get-AbortedReply 'interrupted' }
        elseif ($failure) { $reply = Get-AbortedReply ([string]$failure) }
        else {
            $items = Get-Items $busy.Output
            if ($busy.Frame -eq 0) { $rendered = Invoke-Service 'render' @{ items = $items; start = 0 } }
            else {
                $rendered = $null
                foreach ($item in $items) { if ($null -ne $item -and $item.psobject.BaseObject -is [hashtable]) { $rendered = $item.psobject.BaseObject } }
                if ($null -eq $rendered) { throw 'the frame evaluation gave no answer' }
                if ($rendered.ContainsKey('error')) { throw [string]$rendered.error }
            }
            # an error that ended the code, with nothing returned, is its failure
            $last = $null
            if ($items.Count) { $last = $items[$items.Count - 1] }
            if ($busy.Frame -eq 0 -and @($rendered.values).Count -eq 0 -and $null -ne $last -and
                $last.psobject.BaseObject -is [System.Management.Automation.ErrorRecord] -and
                -not ([string]$last.psobject.BaseObject.FullyQualifiedErrorId).StartsWith('NativeCommandError')) {
                $reply = Get-AbortedReply ([string]$last.psobject.BaseObject)
                $reply.result.output = [string]$rendered.output
            }
            else {
                $reply = @{ result = @{
                        values  = @($rendered.values)
                        output  = [string]$rendered.output
                        id      = (Save-Result $rendered.objects)
                        aborted = $false
                        reason  = $null
                    }
                }
            }
        }
    }
    catch { $reply = Get-AbortedReply ([string]$_.Exception.Message) }
    $reply.id = $busy.Id
    Send-Message $reply
}

# ---------------------------------------------------------------------------
# Threads: runspaces and jobs

function Get-Threads {
    if (-not $script:Run -or $script:Stop) {
        try { $script:Jobs = @((Invoke-Service 'jobs' @{}).jobs) } catch { }
    }
    $threads = [System.Collections.Generic.List[object]]::new()
    foreach ($runspace in @(Get-Runspace)) {
        $threads.Add(@{ kind = 'runspace'; object = $runspace; id = 'runspace:' + $runspace.Id; name = [string]$runspace.Name; status = [string]$runspace.RunspaceAvailability })
    }
    foreach ($job in $script:Jobs) {
        if ($null -eq $job) { continue }
        $threads.Add(@{ kind = 'job'; object = $job; id = 'job:' + $job.Id; name = ([string]$job.Name + ' (' + $job.PSJobTypeName + ')'); status = [string]$job.State })
    }
    $script:Threads = $threads
    $wire = [System.Collections.Generic.List[object]]::new()
    for ($i = 0; $i -lt $threads.Count; $i++) { $wire.Add(@{ index = $i; id = $threads[$i].id; name = $threads[$i].name; status = $threads[$i].status }) }
    , $wire.ToArray()
}

# ---------------------------------------------------------------------------
# Requests

function Get-Info {
    $features = @([string]$PSVersionTable.PSEdition, [string][System.Environment]::OSVersion.Platform)
    if ($PSVersionTable.OS) { $features += [string]$PSVersionTable.OS }
    @{
        pid            = $PID
        implementation = [string]$PSVersionTable.PSEdition
        version        = [string]$PSVersionTable.PSVersion
        features       = @($features)
        context        = (Get-SessionLocation)
        server_version = $ServerVersion
        capabilities   = @($Capabilities)
    }
}

function Stop-Running {
    $stop = $script:Stop
    if ($stop) {
        if ($stop.Busy) {
            $stop.Busy.Interrupted = $true
            try { $UserRunspace.Debugger.StopProcessCommand() } catch { }
        }
        return
    }
    $run = $script:Run
    if ($run) {
        $run.Interrupted = $true
        [void]$run.Shell.BeginStop($null, $null)
    }
}

# A request that needs the session: called when it is idle, or stopped and
# not busy at its prompt.
function Invoke-Request($request) {
    $id = $request.id
    $op = [string]$request.op
    $stopped = [bool]$script:Stop
    switch ($op) {
        'eval' {
            if ($stopped) { Start-StopEval $request $script:Stop 0 } else { Start-Eval $request }
        }
        'load' {
            if ($stopped) { throw 'The session is stopped in the debugger: finish the stop first' }
            Start-Load $request
        }
        'compile' {
            if ($stopped) { throw 'The session is stopped in the debugger: finish the stop first' }
            Start-Compile $request
        }
        'compile-file' {
            if ($stopped) { throw 'The session is stopped in the debugger: finish the stop first' }
            Start-CompileFile $request
        }
        'inspect' {
            if ($stopped) { throw 'The session is stopped in the debugger: finish the stop first' }
            $code = [string]$request.code
            $errors = $null
            $tokens = $null
            [void][System.Management.Automation.Language.Parser]::ParseInput($code, [ref]$tokens, [ref]$errors)
            if ($errors -and $errors.Count) { throw (Get-ParseMessage $errors) }
            Start-CodeRun $request $code $null ${function:Get-InspectReply} $true
        }
        'restart' {
            $stop = Get-StopFor $request
            if (-not $stop) { return }
            $index = $request.index
            if ($index -eq 0) {
                $stop.Run.Id = $id
                $stop.Run.AbortReason = [string]$stop.Info.condition
                if (-not $stop.Run.AbortReason) { $stop.Run.AbortReason = 'aborted' }
                Resume-Stop 'Stop'
            }
            elseif ($index -eq 1) {
                $stop.Run.Id = $id
                $script:Passed = $stop.Info.exception
                $script:Stepping = $false
                Resume-Stop 'Continue'
            }
            else { Send-Error $id 'invalid-restart' "No restart $index" @{ index = $index; count = 2 } }
        }
        'step' {
            $stop = Get-StopFor $request
            if (-not $stop) { return }
            $action = 'StepInto'
            if ($request.mode -eq 'next') { $action = 'StepOver' }
            elseif ($request.mode -eq 'out') { $action = 'StepOut' }
            $stop.Run.Id = $id
            $script:Passed = $stop.Info.exception
            $script:Stepping = $true
            Resume-Stop $action
        }
        'backtrace' {
            $stop = Get-StopFor $request
            if (-not $stop) { return }
            $start = 0
            if ($null -ne $request.start) { $start = [int]$request.start }
            $end = $stop.Info.frames.Count
            if ($null -ne $request.end) { $end = [Math]::Min([int]$request.end, $end) }
            $frames = [System.Collections.Generic.List[object]]::new()
            for ($i = $start; $i -lt $end; $i++) { $frames.Add(@{ index = $i; description = [string]$stop.Info.frames[$i] }) }
            Send-Message @{ id = $id; value = @($frames) }
        }
        'frame-locals' {
            $stop = Get-StopFor $request
            if (-not $stop) { return }
            $locals = (Invoke-Service 'frame-locals' (Get-FrameScope $stop $request.frame)).locals
            Send-Message @{ id = $id; value = @($locals) }
        }
        'frame-source' {
            $stop = Get-StopFor $request
            if (-not $stop) { return }
            Send-Message @{ id = $id; value = (Invoke-Service 'frame-source' @{ frame = (Get-Frame $stop $request.frame) }) }
        }
        'frame-eval' {
            $stop = Get-StopFor $request
            if (-not $stop) { return }
            [void](Get-Frame $stop $request.frame)
            Start-StopEval $request $stop ([int]$request.frame)
        }
        'inspect-frame-var' {
            $stop = Get-StopFor $request
            if (-not $stop) { return }
            $scope = Get-FrameScope $stop $request.frame
            $scope.var = $request.var
            $view = Invoke-Service 'frame-variable' $scope
            while ($script:Views.Count -gt $script:ViewIndex + 1) { $script:Views.RemoveAt($script:Views.Count - 1) }
            $script:Views.Add($view)
            $script:ViewIndex = $script:Views.Count - 1
            Send-Message @{ id = $id; value = (ConvertTo-WireView $view) }
        }
        'inspect-condition' {
            $stop = Get-StopFor $request
            if (-not $stop) { return }
            if ($stop.Info.kind -ne 'error') { throw 'This stop has no error' }
            Send-Message @{ id = $id; value = (Show-View $stop.Info.subject) }
        }
        'inspect-result' {
            $key = 0
            if ($null -ne $request.result) { $key = [int]$request.result }
            if (-not $script:Results.ContainsKey($key)) { throw 'The result has no values, or they are no longer kept' }
            $objects = $script:Results[$key]
            $index = 0
            if ($null -ne $request.index) { $index = [int]$request.index }
            if ($index -lt 0 -or $index -ge $objects.Count) { throw "The result has no value $index" }
            Send-Message @{ id = $id; value = (Show-View $objects[$index]) }
        }
        'inspect-part' {
            if ($script:ViewIndex -lt 0) { throw 'Nothing is being inspected' }
            $view = $script:Views[$script:ViewIndex]
            $index = [int]$request.index
            if ($index -lt 0 -or $index -ge $view.objects.Count) { throw "The view has no part $index" }
            Send-Message @{ id = $id; value = (Show-View $view.objects[$index]) }
        }
        'inspector-pop' {
            if ($script:ViewIndex -le 0) { Send-Message @{ id = $id; value = $null }; return }
            $script:ViewIndex--
            Send-Message @{ id = $id; value = (ConvertTo-WireView $script:Views[$script:ViewIndex]) }
        }
        'inspector-next' {
            if ($script:ViewIndex + 1 -ge $script:Views.Count) { Send-Message @{ id = $id; value = $null }; return }
            $script:ViewIndex++
            Send-Message @{ id = $id; value = (ConvertTo-WireView $script:Views[$script:ViewIndex]) }
        }
        'describe' { Send-Message @{ id = $id; value = (Invoke-Service 'describe' @{ name = $request.name; context = $request.context }).text } }
        'documentation' { Send-Message @{ id = $id; value = (Invoke-Service 'documentation' @{ name = $request.name; context = $request.context }).text } }
        'arglist' { Send-Message @{ id = $id; value = (Invoke-Service 'arglist' @{ name = $request.name; context = $request.context }).text } }
        'completions' { Send-Message @{ id = $id; value = @((Invoke-Service 'completions' @{ prefix = $request.prefix }).names) } }
        'apropos' { Send-Message @{ id = $id; value = @((Invoke-Service 'apropos' @{ pattern = $request.pattern }).names) } }
        'find-definitions' { Send-Message @{ id = $id; value = @((Invoke-Service 'find-definitions' @{ name = $request.name; context = $request.context }).definitions) } }
        'macroexpand' { Send-Message @{ id = $id; value = (Invoke-Service 'macroexpand' @{ code = $request.code }).text } }
        'trace' { Send-Message @{ id = $id; value = @((Invoke-Service 'trace' @{ spec = $request.spec; all = ($request.spec -eq ':all') }).names) } }
        'untrace' { Send-Message @{ id = $id; value = @((Invoke-Service 'untrace' @{ spec = $request.spec; all = ($request.spec -eq ':all') }).names) } }
        'threads' { Send-Message @{ id = $id; value = (Get-Threads) } }
        'kill-thread' {
            $index = [int]$request.index
            if ($index -lt 0 -or $index -ge $script:Threads.Count) { throw "No thread ${index}: list the threads first" }
            $thread = $script:Threads[$index]
            if ($thread.kind -ne 'job') { throw 'Only jobs can be stopped' }
            $thread.object.StopJob()
            Send-Message @{ id = $id; value = $true }
        }
        'info' { Send-Message @{ id = $id; value = (Get-Info) } }
        default { Send-Error $id 'protocol' "unknown operation $op" }
    }
}

function Invoke-Queued {
    while ($script:Queue.Count) {
        if ($script:Run -and -not $script:Stop) { return }
        if ($script:Stop -and $script:Stop.Busy) { return }
        $request = $script:Queue.Dequeue()
        try { Invoke-Request $request }
        catch {
            Write-Log ('request ' + $request.op + ': ' + $_.Exception.Message + "`n" + $_.ScriptStackTrace)
            Send-Error $request.id 'error' ([string]$_.Exception.Message)
        }
    }
}

function Receive-Line([string]$line) {
    $request = $null
    try { $request = ConvertFrom-Json -InputObject $line } catch { $request = $null }
    if ($null -eq $request -or $null -eq $request.id) { return }
    $op = [string]$request.op
    # these answer while code runs
    if ($op -eq 'interrupt') { Stop-Running; return }
    $running = $script:Run -and -not $script:Stop
    if ($running -and $op -eq 'info') { Send-Message @{ id = $request.id; value = (Get-Info) }; return }
    if ($running -and $op -eq 'threads') { Send-Message @{ id = $request.id; value = (Get-Threads) }; return }
    $script:Queue.Enqueue($request)
}

function Test-Token([string]$given) {
    # compare digests, every byte: the time does not tell where they differ
    $sha = [System.Security.Cryptography.SHA256]::Create()
    $a = $sha.ComputeHash($Utf8.GetBytes($given))
    $b = $sha.ComputeHash($Utf8.GetBytes($Token))
    $difference = 0
    for ($i = 0; $i -lt $a.Length; $i++) { $difference = $difference -bor ($a[$i] -bxor $b[$i]) }
    $difference -eq 0
}

function Receive-Hello([string]$line) {
    $hello = $null
    try { $hello = ConvertFrom-Json -InputObject $line } catch { $hello = $null }
    if ($null -ne $hello -and $hello.op -eq 'hello' -and (Test-Token ([string]$hello.token))) {
        Send-Message @{ id = $hello.id; value = (Get-Info) }
        return $true
    }
    $id = $null
    if ($null -ne $hello) { $id = $hello.id }
    Send-Error $id 'protocol' 'bad hello or token'
    $false
}

# Give up what the session is doing: its client left.
function Reset-Session {
    $script:Draining = $true
    $script:Queue.Clear()
    if ($script:Stop) {
        if ($script:Stop.Busy) { try { $UserRunspace.Debugger.StopProcessCommand() } catch { } }
        else { $script:Stop.Run.AbortReason = 'the client left'; Resume-Stop 'Stop' }
    }
    elseif ($script:Run) { Stop-Running }
    while ($script:Run) {
        $message = Get-Message
        switch ([string]$message[0]) {
            'stop' { Enter-Stop $message[1] ([string]$message[2]) }
            'done' { if ($script:Run -and [object]::ReferenceEquals($message[1], $script:Run.Shell)) { $script:Run.Id = $null; Complete-Run } }
            'ran' {
                if ($script:Stop -and $script:Stop.Busy) {
                    $script:Stop.Busy = $null
                    $script:Stop.Run.AbortReason = 'the client left'
                    Resume-Stop 'Stop'
                }
            }
        }
    }
    $script:Draining = $false
    $script:Views.Clear()
    $script:ViewIndex = -1
}

# ---------------------------------------------------------------------------
# Listening

if (-not $Token) {
    $bytes = New-Object byte[] 16
    [System.Security.Cryptography.RandomNumberGenerator]::Create().GetBytes($bytes)
    $Token = -join ($bytes | ForEach-Object { $_.ToString('x2') })
}

$listener = New-Object System.Net.Sockets.TcpListener([System.Net.IPAddress]::Parse($BindAddress), $Port)
$listener.Start()
$Port = ([System.Net.IPEndPoint]$listener.LocalEndpoint).Port

if ($PortFile) {
    # atomic and private: the token lets a client run code here
    $temporary = $PortFile + '.tmp'
    [System.IO.File]::WriteAllText($temporary, '')
    if ($Core -and -not $IsWindows) {
        try { [System.IO.File]::SetUnixFileMode($temporary, [System.IO.UnixFileMode]'UserRead, UserWrite') }
        catch { & chmod 600 $temporary }
    }
    [System.IO.File]::WriteAllText($temporary, "$Port $Token`n")
    Move-Item -LiteralPath $temporary -Destination $PortFile -Force
    [Console]::Out.WriteLine("repl-server listening on ${BindAddress}:$Port")
}
else { [Console]::Out.WriteLine("repl-server listening on ${BindAddress}:$Port token $Token") }
[Console]::Out.Flush()

$generation = 0
$served = $false
while ($true) {
    $client = $listener.AcceptTcpClient()
    $client.NoDelay = $true
    $generation++
    $script:Stream = $client.GetStream()
    $script:Stream.WriteTimeout = 60000
    $script:ClientLost = $false
    $Bridge.StartReader($script:Stream, $generation)
    $greeted = $false
    while (-not $script:ClientLost) {
        $message = $null
        if ($greeted -or $script:Deferred.Count) { $message = Get-Message }
        elseif (-not $Bridge.Inbox.TryTake([ref]$message, 10000)) { break }   # a silent stranger
        switch ([string]$message[0]) {
            'line' {
                if ($message[2] -ne $generation) { break }
                if ($greeted) { Receive-Line ([string]$message[1]) }
                elseif (Receive-Hello ([string]$message[1])) { $greeted = $true }
                else { $script:ClientLost = $true }
            }
            'eof' { if ($message[2] -eq $generation) { $script:ClientLost = $true } }
            'stop' { Enter-Stop $message[1] ([string]$message[2]) }
            'done' { if ($script:Run -and [object]::ReferenceEquals($message[1], $script:Run.Shell)) { Complete-Run } }
            'ran' { if ($message[1] -eq 'async' -and $script:Stop -and $script:Stop.Busy) { Complete-StopEval $message[2] } }
            'output' { Send-Message @{ event = 'output'; text = [string]$message[1] } }
            'trace' { Send-Message @{ event = 'trace'; text = [string]$message[1] } }
        }
        if ($greeted -and -not $script:ClientLost) { Invoke-Queued }
    }
    try { $client.Close() } catch { }
    $script:Stream = $null
    Reset-Session
    if ($greeted) { $served = $true }
    if ($served -and -not $Keep) { break }
}
$listener.Stop()
