# zig-anything PowerShell driver (pwsh 7.4+).
#
#   driver.ps1 analyze <file.ps1|.psm1>     print analyze@1 JSON
#   driver.ps1 original <unit.json>         JSONL requests on stdin -> outcomes
#   driver.ps1 port <unit.json>             same, through the generated wrapper
#   driver.ps1 bench <unit.json> <cases.jsonl> <ms>
param(
    [Parameter(Position = 0)][string]$Mode,
    [Parameter(Position = 1)][string]$Arg1,
    [Parameter(Position = 2)][string]$Arg2,
    [Parameter(Position = 3)][string]$Arg3
)
$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = [System.Text.UTF8Encoding]::new($false)
[Console]::InputEncoding = [System.Text.UTF8Encoding]::new($false)
if (-not ('ZaPsCodec' -as [type])) {
    Add-Type -TypeDefinition (Get-Content -Raw (Join-Path $PSScriptRoot 'ps_driver_codec.cs')) -ReferencedAssemblies @(
        'System.Text.Json', 'System.Runtime.Numerics', 'System.Collections', 'System.Collections.Specialized',
        'System.Linq', 'System.Text.Encodings.Web', 'System.Memory', 'System.Runtime', 'System.Collections.NonGeneric',
        'System.ComponentModel.Primitives', 'System.Private.CoreLib', 'netstandard', 'System.Management.Automation')
}

function J([object]$v) { [ZaPsCodec]::Enc($v) }

# A .NET type as the generator's type dialect, or $null when not portable.
function Dialect([type]$t) {
    if ($null -eq $t -or $t -eq [object]) { return 'any' }
    switch ($t.FullName) {
        'System.String' { return 'str' }
        'System.Int32' { return 'i32' }
        'System.Int64' { return 'i64' }
        'System.Int16' { return 'i16' }
        'System.Byte' { return 'u8' }
        'System.Double' { return 'float' }
        'System.Single' { return 'f32' }
        'System.Boolean' { return 'bool' }
        'System.Management.Automation.SwitchParameter' { return 'bool' }
        'System.Collections.Hashtable' { return 'dict[str, any]' }
        'System.Collections.Specialized.OrderedDictionary' { return 'dict[str, any]' }
        'System.Object[]' { return 'list[any]' }
        'System.Byte[]' { return 'bytes' }
    }
    if ($t.IsArray) {
        $e = Dialect $t.GetElementType()
        if ($null -eq $e) { return $null }
        return "list[$e]"
    }
    return $null
}

function Analyze([string]$path) {
    $tokens = $null; $errs = $null
    $full = (Resolve-Path $path).Path
    $ast = [System.Management.Automation.Language.Parser]::ParseFile($full, [ref]$tokens, [ref]$errs)
    $fns = [System.Collections.Generic.List[string]]::new()
    $risks = [System.Collections.Generic.List[string]]::new()
    foreach ($f in $ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] }, $false)) {
        $line = $f.Extent.StartLineNumber
        if ($f.IsFilter -or $f.IsWorkflow) {
            $risks.Add('{"line":' + $line + ',"kind":"pipeline","detail":' + (J ($f.Name + ' is a filter; kept in PowerShell')) + '}'); continue
        }
        if ($null -ne $f.Body.BeginBlock -or $null -ne $f.Body.ProcessBlock) {
            $risks.Add('{"line":' + $line + ',"kind":"pipeline","detail":' + (J ($f.Name + ' has begin/process blocks (pipeline input); kept in PowerShell')) + '}'); continue
        }
        $pb = $f.Body.ParamBlock
        $ps = if ($null -ne $pb) { $pb.Parameters } elseif ($null -ne $f.Parameters) { $f.Parameters } else { @() }
        $sig = if ($null -ne $pb) { $pb.Extent.Text } else { 'param(' + (($ps | ForEach-Object { $_.Extent.Text }) -join ', ') + ')' }
        $params = [System.Collections.Generic.List[string]]::new()
        $why = $null
        foreach ($p in $ps) {
            $t = $p.StaticType
            if ($t -eq [ref] -or $t -eq [scriptblock]) { $why = '[' + $t.Name + '] parameter $' + $p.Name.VariablePath.UserPath; break }
            foreach ($a in $p.Attributes) {
                if ($a -is [System.Management.Automation.Language.AttributeAst] -and $a.TypeName.Name -eq 'Parameter') {
                    foreach ($na in $a.NamedArguments) { if ($na.ArgumentName -like 'ValueFromPipeline*') { $why = 'pipeline input ($' + $p.Name.VariablePath.UserPath + ')' } }
                }
            }
            $d = Dialect $t
            if ($null -eq $d) { $why = 'a [' + $t.FullName + '] parameter the bridge does not carry'; break }
            $params.Add('{"name":' + (J $p.Name.VariablePath.UserPath) + ',"type":' + (J $d) + ',"ctype":' + (J $t.FullName) + ($(if ($null -ne $p.DefaultValue) { ',"optional":true' } else { '' })) + '}')
        }
        if ($null -ne $why) {
            $risks.Add('{"line":' + $line + ',"kind":"signature","detail":' + (J ($f.Name + ' has ' + $why + '; kept in PowerShell')) + '}'); continue
        }
        $ret = 'any'
        if ($null -ne $pb) {
            foreach ($a in $pb.Attributes) {
                if ($a.TypeName.Name -eq 'OutputType' -and $a.PositionalArguments.Count -gt 0 -and $a.PositionalArguments[0] -is [System.Management.Automation.Language.TypeExpressionAst]) {
                    $rt = $a.PositionalArguments[0].TypeName.GetReflectionType()
                    $rd = Dialect $rt
                    if ($null -ne $rd) { $ret = $rd }
                }
            }
        }
        $fns.Add('{"name":' + (J $f.Name) + ',"params":[' + ($params -join ',') + '],"returns":' + (J $ret) + ',"signature":' + (J $sig) + ',"line":' + $line + '}')
    }
    foreach ($m in [regex]::Matches((Get-Content -Raw $full), '\b(Get-Date|Get-Random|New-Guid|\[DateTime\]::Now)\b')) {
        $risks.Add('{"line":0,"kind":"nondeterministic","detail":' + (J ('uses ' + $m.Value)) + '}')
    }
    [Console]::Out.Write('{"schema":"zig-anything/analyze@1","lang":"powershell","source":' + (J $path) + ',"functions":[' + ($fns -join ',') + '],"risks":[' + ($risks -join ',') + ']}' + "`n")
}

function Outcome([string]$fn, [string[]]$names, [object[]]$values) {
    $splat = @{}
    for ($i = 0; $i -lt $values.Count -and $i -lt $names.Count; $i++) { $splat[$names[$i]] = $values[$i] }
    try {
        $out = @(& $fn @splat 3>$null 4>$null 5>$null 6>$null)
        return [ZaPsHelp]::Outcome($out)
    } catch {
        $e = $_.Exception
        while (($e -is [System.Management.Automation.MethodInvocationException] -or $e -is [System.Reflection.TargetInvocationException]) -and $null -ne $e.InnerException) { $e = $e.InnerException }
        return '{"err":{"type":' + (J $e.GetType().Name) + ',"message":' + (J $e.Message) + '}}'
    }
}

function Load($unit, [string]$what) {
    if ($what -eq 'original') {
        $env:ZIG_ANYTHING_IMPORTING = '1'
        try { . (Resolve-Path $unit.source).Path } finally { Remove-Item Env:ZIG_ANYTHING_IMPORTING -ErrorAction SilentlyContinue }
    } else {
        . (Resolve-Path $unit.wrapper).Path
    }
}

function Serve($unit, [string]$what) {
    . Load $unit $what
    $names = @{}
    foreach ($f in $unit.functions) { $names[$f.name] = [string[]]@($f.params | ForEach-Object { $_.name }) }
    $out = [System.Text.StringBuilder]::new()
    while ($null -ne ($line = [Console]::In.ReadLine())) {
        if (-not $line.Trim()) { continue }
        $req = [System.Text.Json.Nodes.JsonNode]::Parse($line)
        $fn = $req['fn'].GetValue[string]()
        if (-not $names.ContainsKey($fn)) { [void]$out.Append('{"err":{"type":"ZartUnknownFunction","message":' + (J $fn) + '}}' + "`n"); continue }
        $values = [ZaPsHelp]::DecArgs($req['args'].ToJsonString())
        [void]$out.Append((Outcome $fn $names[$fn] $values) + "`n")
    }
    [Console]::Out.Write($out.ToString())
}

function Bench($unit, [string]$casesPath, [int]$minMs) {
    $names = @{}
    foreach ($f in $unit.functions) { $names[$f.name] = [string[]]@($f.params | ForEach-Object { $_.name }) }
    $cases = @{}
    foreach ($l in Get-Content $casesPath) {
        if (-not $l.Trim()) { continue }
        $c = [System.Text.Json.Nodes.JsonNode]::Parse($l)
        if ($null -ne $c['flaky'] -and $c['flaky'].GetValue[bool]()) { continue }
        $fn = $c['fn'].GetValue[string]()
        if (-not $cases.ContainsKey($fn)) { $cases[$fn] = [System.Collections.Generic.List[object]]::new() }
        $cases[$fn].Add([ZaPsHelp]::DecArgs($c['args'].ToJsonString()))
    }
    $times = @{}
    foreach ($side in 'original', 'port') {
        # Each side in its own scope: both define the same function names.
        & {
            . Load $unit $side
            foreach ($fn in $cases.Keys) {
                $sw = [System.Diagnostics.Stopwatch]::StartNew(); $rounds = 0
                do { foreach ($a in $cases[$fn]) { [void](Outcome $fn $names[$fn] $a) }; $rounds++ } while ($sw.ElapsedMilliseconds -lt $minMs)
                $times["$side/$fn"] = [long]($sw.Elapsed.TotalMilliseconds * 1e6 / ($rounds * [Math]::Max(1, $cases[$fn].Count)))
            }
        }
    }
    $rows = foreach ($fn in ($cases.Keys | Sort-Object)) { '{"fn":' + (J $fn) + ',"calls":' + $cases[$fn].Count + ',"original_ns":' + $times["original/$fn"] + ',"port_ns":' + $times["port/$fn"] + '}' }
    [Console]::Out.Write('{"schema":"zig-anything/bench@1","functions":[' + ($rows -join ',') + ']}' + "`n")
}

switch ($Mode) {
    'analyze' { Analyze $Arg1 }
    'original' { Serve (Get-Content -Raw $Arg1 | ConvertFrom-Json) 'original' }
    'port' { Serve (Get-Content -Raw $Arg1 | ConvertFrom-Json) 'port' }
    'bench' { Bench (Get-Content -Raw $Arg1 | ConvertFrom-Json) $Arg2 ([int]$Arg3) }
    default { [Console]::Error.WriteLine("unknown mode $Mode"); exit 2 }
}
