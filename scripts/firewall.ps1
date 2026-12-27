#Requires -RunAsAdministrator
[CmdletBinding(SupportsShouldProcess)]
param(
    [string]$ExePath = (Join-Path $PSScriptRoot 'DormCast.exe'),
    [ValidateRange(1024, 65535)][int]$Port = 8080,
    [switch]$AllowTailnet,
    [switch]$Remove
)
$ErrorActionPreference = 'Stop'
$resolvedExe = (Resolve-Path -LiteralPath $ExePath).Path
if ([IO.Path]::GetFileName($resolvedExe) -ne 'DormCast.exe') { throw 'Select the published DormCast.exe.' }
$hashBytes = [Security.Cryptography.SHA256]::Create().ComputeHash([Text.Encoding]::UTF8.GetBytes($resolvedExe.ToLowerInvariant()))
$pathKey = ([BitConverter]::ToString($hashBytes) -replace '-', '').Substring(0, 12)
$rulePrefix = "DormCast-$pathKey"
if ($Remove) {
    $rules = Get-NetFirewallRule -Name "$rulePrefix-*" -ErrorAction SilentlyContinue
    if ($rules -and $PSCmdlet.ShouldProcess($resolvedExe, 'Remove only DormCast firewall rules')) { $rules | Remove-NetFirewallRule }
    return
}
if ($PSCmdlet.ShouldProcess($resolvedExe, "Allow Private-profile LocalSubnet TCP $Port and WebRTC UDP")) {
    $common = @{Program=$resolvedExe; Direction='Inbound'; Action='Allow'; Profile='Private'; RemoteAddress='LocalSubnet'; EdgeTraversalPolicy='Block'}
    if (-not (Get-NetFirewallRule -Name "$rulePrefix-TCP-$Port" -ErrorAction SilentlyContinue)) {
        New-NetFirewallRule @common -Name "$rulePrefix-TCP-$Port" -DisplayName "DormCast LAN HTTP TCP $Port" -Protocol TCP -LocalPort $Port | Out-Null
    }
    if (-not (Get-NetFirewallRule -Name "$rulePrefix-UDP" -ErrorAction SilentlyContinue)) {
        New-NetFirewallRule @common -Name "$rulePrefix-UDP" -DisplayName 'DormCast LAN WebRTC UDP' -Protocol UDP | Out-Null
    }
    Write-Host 'DormCast rules added. Private network + LocalSubnet only. No Public-profile rule was added.'
}
if ($AllowTailnet) {
    # Tailscale may have a different Windows network profile than the LAN.
    # Scope to the specific adapter AND address instead of allowing the CGNAT range on all adapters.
    $tailscaleName = '^Tailscale(?:[0-9]+|[ -]Tunnel)?(?: #?[0-9]+)?$'
    $addresses = @(Get-NetAdapter | Where-Object {
        $_.Status -eq 'Up' -and ($_.Name -match $tailscaleName -or $_.InterfaceDescription -match $tailscaleName)
    } | ForEach-Object {
        Get-NetIPAddress -InterfaceIndex $_.ifIndex -AddressFamily IPv4 -AddressState Preferred -ErrorAction SilentlyContinue
    } | Where-Object { $_.IPAddress -match '^100\.(6[4-9]|[7-9][0-9]|1[01][0-9]|12[0-7])\.' })
    if ($addresses.Count -ne 1) { throw 'Connect exactly one Tailscale IPv4 interface and try again.' }
    $ts = $addresses[0]
    $alias = [WildcardPattern]::Escape($ts.InterfaceAlias)
    $ruleName = "$rulePrefix-Tailnet-TCP-$Port"
    if ($PSCmdlet.ShouldProcess($resolvedExe, "Allow TCP $Port and DormCast UDP on $($ts.InterfaceAlias) at $($ts.IPAddress) for Tailnet peers only")) {
        $params = @{
            Program=$resolvedExe; Direction='Inbound'; Action='Allow'; Profile='Any'; Protocol='TCP'; LocalPort=$Port
            InterfaceAlias=$alias; LocalAddress=$ts.IPAddress; RemoteAddress='100.64.0.0/10'; EdgeTraversalPolicy='Block'
        }
        if (Get-NetFirewallRule -Name $ruleName -ErrorAction SilentlyContinue) {
            Set-NetFirewallRule @params -Name $ruleName | Out-Null
        } else {
            New-NetFirewallRule @params -Name $ruleName -DisplayName "DormCast Tailnet Stream TCP $Port" | Out-Null
        }
        $ruleName = "$rulePrefix-Tailnet-UDP"
        $params.Protocol = 'UDP'
        $params.LocalPort = 'Any' # Browser ICE uses dynamic ports. Room announcements use UDP 41642.
        if (Get-NetFirewallRule -Name $ruleName -ErrorAction SilentlyContinue) {
            Set-NetFirewallRule @params -Name $ruleName | Out-Null
        } else {
            New-NetFirewallRule @params -Name $ruleName -DisplayName "DormCast Tailnet WebRTC and discovery UDP" | Out-Null
        }
        Write-Host 'DormCast Tailnet TCP and UDP rules applied only to the detected Tailscale interface and IP.'
    }
}
