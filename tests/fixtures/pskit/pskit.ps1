function Get-Clamp {
    [OutputType([long])]
    param([long]$X, [long]$Lo = 0, [long]$Hi = 100)
    if ($Lo -gt $Hi) { throw [System.ArgumentException]::new("lo > hi") }
    [Math]::Max($Lo, [Math]::Min($X, $Hi))
}

function Join-Words {
    [OutputType([string])]
    param([string[]]$Words, [string]$Sep = "-")
    ($Words | Where-Object { $_ }) -join $Sep
}

function Get-Vowels {
    [OutputType([int])]
    param([string]$Text)
    ([regex]::Matches($Text, '[aeiouAEIOU]')).Count
}

function Measure-Stuff {
    process { $_ }
}
