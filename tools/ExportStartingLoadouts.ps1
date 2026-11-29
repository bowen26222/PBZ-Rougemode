[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)][string]$WorkbookPath,
    [Parameter(Mandatory = $true)][string]$ItemsConfigPath
)

# Usage (from the repository root):
# powershell -NoProfile -ExecutionPolicy Bypass -File tools/ExportStartingLoadouts.ps1 -WorkbookPath <workbook.xlsx> -ItemsConfigPath config/items.json
# Requires only PowerShell 5.1+ and .NET; Excel and Python are not required.
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
Add-Type -AssemblyName System.IO.Compression.FileSystem

function Read-ZipXml {
    param($Archive, [string]$EntryName)
    $entry = $Archive.GetEntry($EntryName)
    if ($null -eq $entry) { throw "Missing XLSX part: $EntryName" }
    $stream = $entry.Open()
    $reader = $null
    try {
        $settings = [Xml.XmlReaderSettings]::new()
        $settings.DtdProcessing = [Xml.DtdProcessing]::Prohibit
        $settings.XmlResolver = $null
        $reader = [Xml.XmlReader]::Create($stream, $settings)
        $document = [Xml.XmlDocument]::new()
        $document.XmlResolver = $null
        $document.Load($reader)
        return ,$document
    } finally {
        if ($null -ne $reader) { $reader.Dispose() }
        $stream.Dispose()
    }
}

function Get-TextRuns {
    param($Node)
    $builder = [Text.StringBuilder]::new()
    foreach ($part in $Node.SelectNodes(".//*[local-name()='t']")) {
        [void]$builder.Append($part.InnerText)
    }
    return $builder.ToString()
}

function Resolve-PartName {
    param([string]$SourcePart, [string]$Target)
    $base = [Uri]::new('https://xlsx.invalid/' + $SourcePart)
    $resolved = [Uri]::new($base, $Target)
    if ($resolved.Host -ne 'xlsx.invalid' -or $resolved.Scheme -ne 'https' -or $resolved.Query -or $resolved.Fragment) {
        throw "Invalid internal XLSX target: $Target"
    }
    return [Uri]::UnescapeDataString($resolved.AbsolutePath.TrimStart('/'))
}

function Read-Cell {
    param($Cell, $SharedStrings)
    $type = $Cell.GetAttribute('t')
    $valueNode = $Cell.SelectSingleNode("./*[local-name()='v']")
    $value = if ($null -ne $valueNode) { $valueNode.InnerText } else { '' }
    if ($type -eq 'inlineStr') {
        $value = Get-TextRuns $Cell
    } elseif ($type -eq 's') {
        $index = 0
        if (-not [int]::TryParse($value, [ref]$index) -or $index -lt 0 -or $index -ge $SharedStrings.Count) {
            throw "Invalid shared string index at $($Cell.GetAttribute('r'))."
        }
        $value = $SharedStrings[$index]
    }
    return [pscustomobject]@{
        Text = $value.Trim()
        Formula = ($null -ne $Cell.SelectSingleNode("./*[local-name()='f']"))
        Type = $type
    }
}

function New-EquipmentSlot {
    param([string]$Id, [string]$LevelText, $Pool, $Seen, [string]$Location, [string]$Kind)
    if (-not $Id -and -not $LevelText) { return $false }
    if (-not $Id -or -not $LevelText) { throw "$Location requires both an ID and a level, or both blank." }
    $level = 0
    if ($LevelText -notmatch '^[0-9]+$' -or -not [int]::TryParse($LevelText, [ref]$level) -or $level -lt 1) {
        throw "$Location level must be a positive integer (maximum 2147483647): $LevelText"
    }
    # A weapon slot may request a random weapon from an inclusive tier range
    # (for example T3-T5). The game rolls it once per run; the level still applies.
    if ($Id -cmatch '^T([1-5])-T([1-5])$') {
        if ($Kind -cne 'weapons') { throw "$Location random tier ranges are only valid for weapons: $Id" }
        $low = [int]$Matches[1]
        $high = [int]$Matches[2]
        if ($low -gt $high) { throw "$Location random tier range must be ascending: $Id" }
        return [pscustomobject][ordered]@{
            randomTiers = @(for ($tier = $low; $tier -le $high; $tier++) { "T$tier" })
            level = $level
        }
    }
    if (-not $Pool.Contains($Id)) { throw "$Location has an unknown or wrong-category native ID: $Id" }
    if (-not $Seen.Add($Id)) { throw "$Location repeats equipment within the same category: $Id" }
    return [pscustomobject][ordered]@{ id = $Id; level = $level }
}

$WorkbookPath = (Resolve-Path -LiteralPath $WorkbookPath).ProviderPath
$ItemsConfigPath = (Resolve-Path -LiteralPath $ItemsConfigPath).ProviderPath
if ($WorkbookPath -eq $ItemsConfigPath) { throw 'Workbook and items configuration must be different files.' }
$config = [IO.File]::ReadAllText($ItemsConfigPath, [Text.Encoding]::UTF8) | ConvertFrom-Json
if ($config -isnot [pscustomobject] -or $null -eq $config.PSObject.Properties['pools'] -or $null -eq $config.PSObject.Properties['initial']) {
    throw 'Items configuration must be an object containing pools and initial.'
}
if ($config.initial -isnot [pscustomobject]) { throw 'initial must be an object.' }
$pools = @{}
foreach ($kind in @('weapons', 'shadow')) {
    if ($null -eq $config.pools.PSObject.Properties[$kind] -or $config.pools.$kind -isnot [array]) {
        throw "Missing equipment pool array: $kind"
    }
    $pool = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
    foreach ($id in $config.pools.$kind) {
        if ($id -isnot [string] -or [string]::IsNullOrWhiteSpace($id)) { throw "Invalid native ID in pool: $kind" }
        [void]$pool.Add($id)
    }
    $pools[$kind] = $pool
}

# Unicode code points keep this script ASCII-safe under Windows PowerShell 5.1.
$sheetName = -join @([char]0x521D, [char]0x59CB, [char]0x914D, [char]0x88C5)
$requiredColumns = @('id', 'name', 'nameEn', 'weapon1Id', 'weapon1Level', 'weapon2Id', 'weapon2Level', 'shadow1Id', 'shadow1Level', 'shadow2Id', 'shadow2Level')
$archive = [IO.Compression.ZipFile]::OpenRead($WorkbookPath)
try {
    $workbook = Read-ZipXml $archive 'xl/workbook.xml'
    $relationships = Read-ZipXml $archive 'xl/_rels/workbook.xml.rels'
    $sheets = @($workbook.SelectNodes("//*[local-name()='sheets']/*[local-name()='sheet']") | Where-Object { $_.GetAttribute('name') -ceq $sheetName })
    if ($sheets.Count -ne 1) { throw "Expected one worksheet named $sheetName." }
    $relationshipId = @($sheets[0].Attributes | Where-Object { $_.LocalName -eq 'id' -and $_.NamespaceURI })
    if ($relationshipId.Count -ne 1) { throw 'Worksheet relationship ID is missing or ambiguous.' }
    $matches = @($relationships.SelectNodes("/*/*[local-name()='Relationship']") | Where-Object { $_.GetAttribute('Id') -ceq $relationshipId[0].Value })
    if ($matches.Count -ne 1 -or $matches[0].GetAttribute('TargetMode') -eq 'External') { throw 'Worksheet relationship is missing, ambiguous, or external.' }
    $sheetPart = Resolve-PartName 'xl/workbook.xml' $matches[0].GetAttribute('Target')
    $sheet = Read-ZipXml $archive $sheetPart
    $sharedStrings = [Collections.Generic.List[string]]::new()
    $stringRelationships = @($relationships.SelectNodes("/*/*[local-name()='Relationship']") | Where-Object { $_.GetAttribute('Type').EndsWith('/sharedStrings') })
    if ($stringRelationships.Count -gt 1) { throw 'Multiple shared string parts are not supported.' }
    if ($stringRelationships.Count -eq 1) {
        if ($stringRelationships[0].GetAttribute('TargetMode') -eq 'External') { throw 'External shared strings are not supported.' }
        $stringsPart = Resolve-PartName 'xl/workbook.xml' $stringRelationships[0].GetAttribute('Target')
        $stringsXml = Read-ZipXml $archive $stringsPart
        foreach ($item in $stringsXml.SelectNodes("/*/*[local-name()='si']")) { $sharedStrings.Add((Get-TextRuns $item)) }
    }
    $rows = [Collections.Generic.List[object]]::new()
    foreach ($rowNode in $sheet.SelectNodes("//*[local-name()='sheetData']/*[local-name()='row']")) {
        $cells = @{}
        foreach ($cell in $rowNode.SelectNodes("./*[local-name()='c']")) {
            $reference = $cell.GetAttribute('r')
            if ($reference -cnotmatch '^([A-Z]+)[1-9][0-9]*$') { throw "Invalid cell reference: $reference" }
            $column = $Matches[1]
            if ($cells.ContainsKey($column)) { throw "Duplicate cell column in worksheet row: $reference" }
            $cells[$column] = Read-Cell $cell $sharedStrings
        }
        $rows.Add([pscustomobject]@{ Number = [int]$rowNode.GetAttribute('r'); Cells = $cells })
    }
    $header = $null
    $columnMap = $null
    foreach ($row in $rows) {
        $candidate = @{}
        foreach ($column in $row.Cells.Keys) {
            $text = $row.Cells[$column].Text
            if ($requiredColumns -ccontains $text) {
                if ($candidate.ContainsKey($text)) { throw "Duplicate header '$text' on row $($row.Number)." }
                if ($row.Cells[$column].Formula) { throw "Header '$text' must not be a formula." }
                $candidate[$text] = $column
            }
        }
        if ($candidate.Count -eq $requiredColumns.Count) {
            if ($null -ne $header) { throw 'Multiple loadout header rows found.' }
            $header = $row
            $columnMap = $candidate
        }
    }
    if ($null -eq $header) { throw ('Missing loadout header row. Required columns: ' + ($requiredColumns -join ', ')) }
    $dataRows = [Collections.Generic.List[object]]::new()
    foreach ($row in $rows) {
        if ($row.Number -le $header.Number) { continue }
        $values = @{}
        $hasData = $false
        foreach ($name in $requiredColumns) {
            $cell = $row.Cells[$columnMap[$name]]
            $values[$name] = if ($null -ne $cell) { $cell.Text } else { '' }
            if ($null -ne $cell) {
                if ($cell.Formula -or $cell.Type -eq 'e' -or $cell.Type -eq 'b') {
                    throw "Row $($row.Number), column '$name' must contain a literal text or number, not a formula, error, or Boolean."
                }
                if ($cell.Text) { $hasData = $true }
            }
        }
        if ($hasData) { $dataRows.Add([pscustomobject]@{ Number = $row.Number; Values = $values }) }
    }
} finally {
    $archive.Dispose()
}

if ($dataRows.Count -ne 3) { throw "Exactly 3 loadout rows are required; found $($dataRows.Count). No configuration was written." }
$loadouts = [Collections.Generic.List[object]]::new()
$loadoutIds = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
foreach ($row in $dataRows) {
    $values = $row.Values
    foreach ($name in @('id', 'name', 'nameEn')) {
        if (-not $values[$name]) { throw "Row $($row.Number) requires '$name'." }
    }
    if ($values.id -cnotmatch '^[A-Za-z0-9_-]+$') { throw "Row $($row.Number) loadout ID must use letters, numbers, underscores or hyphens." }
    if (-not $loadoutIds.Add($values.id)) { throw "Duplicate loadout ID: $($values.id)" }
    $equipment = @{}
    foreach ($kind in @('weapons', 'shadow')) {
        $prefix = if ($kind -eq 'weapons') { 'weapon' } else { 'shadow' }
        $seen = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
        $equipment[$kind] = @(
            foreach ($slot in 1..2) {
                New-EquipmentSlot -Id $values["${prefix}${slot}Id"] -LevelText $values["${prefix}${slot}Level"] -Pool $pools[$kind] -Seen $seen -Location "Row $($row.Number), ${prefix}${slot}" -Kind $kind
            }
        )
        $configured = @($equipment[$kind] | Where-Object { $null -ne $_ -and $_ -ne $false }).Count
        if ($kind -eq 'weapons' -and $configured -eq 0) { throw "Row $($row.Number) requires at least one weapon." }
    }
    $loadouts.Add([pscustomobject][ordered]@{
        id = $values.id
        name = $values.name
        nameEn = $values.nameEn
        weapons = $equipment.weapons
        shadow = $equipment.shadow
    })
}

# Mutate only after all rows pass validation. Preserve every unrelated property,
# including initial.medicine and initial.accessory; retire only the old slots.
$config | Add-Member -MemberType NoteProperty -Name loadouts -Value $loadouts.ToArray() -Force
$config.initial.PSObject.Properties.Remove('weapons')
$config.initial.PSObject.Properties.Remove('shadow')
$json = ConvertTo-Json -InputObject $config -Depth 100
$tempPath = Join-Path ([IO.Path]::GetDirectoryName($ItemsConfigPath)) ('.loadouts-' + [Guid]::NewGuid().ToString('N') + '.tmp')
try {
    [IO.File]::WriteAllText($tempPath, $json + [Environment]::NewLine, [Text.UTF8Encoding]::new($false))
    # Same-directory atomic replacement: no truncated config if writing fails.
    [IO.File]::Replace($tempPath, $ItemsConfigPath, [System.Management.Automation.Language.NullString]::Value)
} finally {
    if ([IO.File]::Exists($tempPath)) { [IO.File]::Delete($tempPath) }
}
Write-Output "Exported 3 starting loadouts to $ItemsConfigPath"
