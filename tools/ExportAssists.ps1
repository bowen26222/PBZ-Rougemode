[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)][string]$WorkbookPath,
    [Parameter(Mandatory = $true)][string]$AssistConfigPath
)

# Usage (from the repository root):
# powershell -NoProfile -ExecutionPolicy Bypass -File tools/ExportAssists.ps1 -WorkbookPath <workbook.xlsx> -AssistConfigPath config/assists.json
# Requires only PowerShell 5.1+ and .NET; Excel and Python are not required.
# Reads assist offers and only the assists section of the shop-operation table.
# Pool keys come from column C; editable pool weights come from column E (no blank fallback).
# Unknown configuration fields, including native icons, are retained.
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
Add-Type -AssemblyName System.IO.Compression.FileSystem
Add-Type -AssemblyName System.IO.Compression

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

function Read-Table {
    param($Archive, $Workbook, $Relationships, $SharedStrings, [string]$SheetName, [string[]]$RequiredColumns,
        [string]$SectionColumn = '', [string]$SectionValue = '')
    $sheets = @($Workbook.SelectNodes("//*[local-name()='sheets']/*[local-name()='sheet']") | Where-Object { $_.GetAttribute('name') -ceq $SheetName })
    if ($sheets.Count -ne 1) { throw "Expected one worksheet named $SheetName." }
    $relationshipId = @($sheets[0].Attributes | Where-Object { $_.LocalName -eq 'id' -and $_.NamespaceURI })
    if ($relationshipId.Count -ne 1) { throw "Worksheet relationship ID is missing or ambiguous: $SheetName" }
    $links = @($Relationships.SelectNodes("/*/*[local-name()='Relationship']") | Where-Object { $_.GetAttribute('Id') -ceq $relationshipId[0].Value })
    if ($links.Count -ne 1 -or $links[0].GetAttribute('TargetMode') -eq 'External') {
        throw "Worksheet relationship is missing, ambiguous, or external: $SheetName"
    }
    $part = Resolve-PartName 'xl/workbook.xml' $links[0].GetAttribute('Target')
    $sheet = Read-ZipXml $Archive $part
    $rows = [Collections.Generic.List[object]]::new()
    $rowNumbers = [Collections.Generic.HashSet[int]]::new()
    foreach ($rowNode in $sheet.SelectNodes("//*[local-name()='sheetData']/*[local-name()='row']")) {
        $number = 0
        if (-not [int]::TryParse($rowNode.GetAttribute('r'), [ref]$number) -or $number -lt 1 -or -not $rowNumbers.Add($number)) {
            throw "Invalid or duplicate row number in $SheetName."
        }
        $cells = @{}
        foreach ($cell in $rowNode.SelectNodes("./*[local-name()='c']")) {
            $reference = $cell.GetAttribute('r')
            if ($reference -cnotmatch '^([A-Z]+)([1-9][0-9]*)$') { throw "Invalid cell reference: $reference" }
            $column = $Matches[1]
            if ($Matches[2] -cne [string]$number -or $cells.ContainsKey($column)) { throw "Duplicate or misplaced cell: $reference" }
            $cells[$column] = Read-Cell $cell $SharedStrings
        }
        $rows.Add([pscustomobject]@{ Number = $number; Cells = $cells })
    }
    $header = $null
    $columnMap = $null
    foreach ($row in $rows) {
        $candidate = @{}
        foreach ($column in $row.Cells.Keys) {
            $text = $row.Cells[$column].Text
            if ($RequiredColumns -ccontains $text) {
                if ($candidate.ContainsKey($text)) { throw "Duplicate header '$text' in $SheetName row $($row.Number)." }
                if ($row.Cells[$column].Formula) { throw "Header '$text' must not be a formula." }
                $candidate[$text] = $column
            }
        }
        if ($candidate.Count -eq $RequiredColumns.Count) {
            if ($null -ne $header) { throw "Multiple header rows found in $SheetName." }
            $header = $row
            $columnMap = $candidate
        }
    }
    if ($null -eq $header) { throw "Missing header in ${SheetName}: $($RequiredColumns -join ', ')" }
    foreach ($row in $rows) {
        if ($row.Number -le $header.Number) { continue }
        # Unrelated shop operations and guidance are not assist configuration.
        if ($SectionColumn) {
            $section = $row.Cells[$columnMap[$SectionColumn]]
            if ($null -eq $section -or $section.Text -cne $SectionValue) { continue }
        }
        $values = @{}
        $hasData = $false
        foreach ($name in $RequiredColumns) {
            $cell = $row.Cells[$columnMap[$name]]
            $values[$name] = if ($null -ne $cell) { $cell.Text } else { '' }
            if ($null -ne $cell) {
                if ($cell.Formula -or $cell.Type -eq 'e' -or $cell.Type -eq 'b') {
                    throw "$SheetName row $($row.Number), '$name' must be a literal, not a formula, error, or Boolean."
                }
                if ($cell.Text) { $hasData = $true }
            }
        }
        if ($hasData) { [pscustomobject]@{ Number = $row.Number; Values = $values } }
    }
}

function Read-Weight {
    param([string]$Text, [string]$Location)
    $value = 0.0
    if (-not $Text -or -not [double]::TryParse($Text, [Globalization.NumberStyles]::Float, [Globalization.CultureInfo]::InvariantCulture, [ref]$value) -or
        [double]::IsNaN($value) -or [double]::IsInfinity($value) -or $value -lt 0) {
        throw "$Location must be a finite nonnegative number; blank is not zero."
    }
    return $value
}

$WorkbookPath = (Resolve-Path -LiteralPath $WorkbookPath).ProviderPath
$AssistConfigPath = (Resolve-Path -LiteralPath $AssistConfigPath).ProviderPath
if ($WorkbookPath -eq $AssistConfigPath) { throw 'Workbook and assist configuration must be different files.' }
$config = [IO.File]::ReadAllText($AssistConfigPath, [Text.Encoding]::UTF8) | ConvertFrom-Json
if ($config -isnot [pscustomobject] -or $null -eq $config.PSObject.Properties['schema'] -or $config.schema -ne 1 -or
    $null -eq $config.PSObject.Properties['entries'] -or $config.entries -isnot [pscustomobject] -or
    $null -eq $config.PSObject.Properties['poolWeights'] -or $config.poolWeights -isnot [pscustomobject]) {
    throw 'Assist configuration must contain schema 1, entries, and poolWeights objects.'
}
$entries = [Collections.Generic.Dictionary[string,object]]::new([StringComparer]::Ordinal)
foreach ($property in $config.entries.PSObject.Properties) {
    $entry = $property.Value
    if ([string]::IsNullOrWhiteSpace($property.Name) -or $entry -isnot [pscustomobject] -or
        $null -eq $entry.PSObject.Properties['pool'] -or @('mobs', 'bosses') -cnotcontains $entry.pool) {
        throw "Entry '$($property.Name)' requires immutable pool metadata (mobs or bosses)."
    }
    $entries.Add($property.Name, $entry)
}
foreach ($pool in @('mobs', 'bosses')) {
    if ($null -eq $config.poolWeights.PSObject.Properties[$pool]) { throw "Missing poolWeights.$pool" }
}

# Unicode code points keep this script ASCII-safe under Windows PowerShell 5.1.
$offersSheet = -join @([char]0x52A9, [char]0x6218, [char]0x5546, [char]0x54C1)
$poolsSheet = -join @([char]0x5546, [char]0x5E97, [char]0x64CD, [char]0x4F5C, [char]0x6743, [char]0x91CD)
$sectionColumn = -join @([char]0x533A, [char]0x57DF)
$poolKeyColumn = -join @([char]0x914D, [char]0x7F6E, [char]0x952E)
$poolWeightColumn = -join @([char]0x65B0, [char]0x6743, [char]0x91CD, [char]0xFF08, [char]0x5F85, [char]0x586B, [char]0xFF09)
# Share reading with an open Excel session, but deny saves during the snapshot read.
$workbookStream = [IO.File]::Open($WorkbookPath, [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]::Read)
$archive = $null
try {
    $archive = [IO.Compression.ZipArchive]::new($workbookStream, [IO.Compression.ZipArchiveMode]::Read, $true)
    $workbook = Read-ZipXml $archive 'xl/workbook.xml'
    $relationships = Read-ZipXml $archive 'xl/_rels/workbook.xml.rels'
    $sharedStrings = [Collections.Generic.List[string]]::new()
    $stringRelationships = @($relationships.SelectNodes("/*/*[local-name()='Relationship']") | Where-Object { $_.GetAttribute('Type').EndsWith('/sharedStrings') })
    if ($stringRelationships.Count -gt 1) { throw 'Multiple shared string parts are not supported.' }
    if ($stringRelationships.Count -eq 1) {
        if ($stringRelationships[0].GetAttribute('TargetMode') -eq 'External') { throw 'External shared strings are not supported.' }
        $stringsPart = Resolve-PartName 'xl/workbook.xml' $stringRelationships[0].GetAttribute('Target')
        $stringsXml = Read-ZipXml $archive $stringsPart
        foreach ($item in $stringsXml.SelectNodes("/*/*[local-name()='si']")) { $sharedStrings.Add((Get-TextRuns $item)) }
    }
    $offerRows = @(Read-Table $archive $workbook $relationships $sharedStrings $offersSheet @('name', 'id', 'pool', 'tier', 'price', 'weight'))
    $poolRows = @(Read-Table $archive $workbook $relationships $sharedStrings $poolsSheet @($sectionColumn, $poolKeyColumn, $poolWeightColumn) $sectionColumn 'assists')
} finally {
    if ($null -ne $archive) { $archive.Dispose() }
    $workbookStream.Dispose()
}

$poolWeights = [Collections.Generic.Dictionary[string,double]]::new([StringComparer]::Ordinal)
foreach ($row in $poolRows) {
    $pool = $row.Values[$poolKeyColumn]
    if (@('mobs', 'bosses') -cnotcontains $pool) { throw "Unknown or blank assist pool in $poolsSheet row $($row.Number): '$pool'." }
    if ($poolWeights.ContainsKey($pool)) { throw "Duplicate assist pool in ${poolsSheet}: $pool" }
    $poolWeights.Add($pool, (Read-Weight $row.Values[$poolWeightColumn] "$poolsSheet row $($row.Number), $poolWeightColumn"))
}
if ($poolWeights.Count -ne 2) { throw "Exactly one mobs and one bosses row in the assists section of $poolsSheet are required." }
if ($poolWeights['mobs'] -eq 0 -and $poolWeights['bosses'] -eq 0) { throw 'Both assist pool weights cannot be zero.' }

$seen = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
$updates = [Collections.Generic.List[object]]::new()
$available = 0
foreach ($row in $offerRows) {
    $values = $row.Values
    $id = $values.id
    if (-not $id -or -not $entries.ContainsKey($id)) { throw "Unknown or blank assist ID on row $($row.Number): '$id'." }
    if (-not $seen.Add($id)) { throw "Duplicate assist ID: $id" }
    if ($values.pool -cne $entries[$id].pool) { throw "Assist '$id' must remain in pool '$($entries[$id].pool)'." }
    $price = 0
    if ($values.price -cnotmatch '^[0-9]+$' -or -not [int]::TryParse($values.price, [ref]$price) -or $price -gt 2000000000) {
        throw "Assist '$id' price must be an integer from 0 to 2000000000; blank is not zero."
    }
    $weight = Read-Weight $values.weight "Assist '$id' weight"
    if ($weight -gt 0 -and $poolWeights[$values.pool] -gt 0) { $available++ }
    $updates.Add([pscustomobject]@{ Id = $id; Price = $price; Weight = $weight })
}
if ($seen.Count -ne $entries.Count) {
    $missing = @($entries.Keys | Where-Object { -not $seen.Contains($_) })
    throw "Missing assist IDs: $($missing -join ', '). No configuration was written."
}
if ($available -lt 3) { throw 'At least three positive-weight entries in positive-weight pools are required.' }

# Change only editable values after every row passes. Preserve icon/native metadata
# and unknown fields at the root, poolWeights, and each individual entry.
foreach ($update in $updates) {
    $entry = $entries[$update.Id]
    $entry | Add-Member -MemberType NoteProperty -Name price -Value $update.Price -Force
    $entry | Add-Member -MemberType NoteProperty -Name weight -Value $update.Weight -Force
}
foreach ($pool in @('mobs', 'bosses')) { $config.poolWeights.$pool = $poolWeights[$pool] }
$json = ConvertTo-Json -InputObject $config -Depth 100
$tempPath = Join-Path ([IO.Path]::GetDirectoryName($AssistConfigPath)) ('.assists-' + [Guid]::NewGuid().ToString('N') + '.tmp')
try {
    [IO.File]::WriteAllText($tempPath, $json + [Environment]::NewLine, [Text.UTF8Encoding]::new($false))
    # Replace atomically on the same volume; failure leaves the destination intact.
    [IO.File]::Replace($tempPath, $AssistConfigPath, [System.Management.Automation.Language.NullString]::Value)
} finally {
    if ([IO.File]::Exists($tempPath)) { [IO.File]::Delete($tempPath) }
}
Write-Output "Exported $($updates.Count) assists and 2 pool weights to $AssistConfigPath"
