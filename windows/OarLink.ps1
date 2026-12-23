#Requires -Version 5.1
<#
  OarLink - Windows Desktop (v1.1.4)
  基于 VocabVictor/inode-cli (MIT) 原生 H3C SSL VPN 内核。
  特性：暗色 WPF 界面、交叉船桨图标、Windows DPAPI 加密记住密码、
        优雅 Ctrl+C 登出回收路由/Wintun、DHCP/静态 DNS 注册表级精准识别与恢复、
        关机/注销/异常残留 DNS 自动保护与自愈、异步 TLS 1.2 证书指纹探测、系统托盘与单实例唤醒。
#>
param(
    [switch]$Elevated
)

$ErrorActionPreference = 'Continue'
$AppDir = Split-Path -Parent $MyInvocation.MyCommand.Path
$InodeExe = Join-Path $AppDir 'bin\inode.exe'
$WintunDll = Join-Path $AppDir 'bin\wintun.dll'
$IconPath = Join-Path $AppDir 'AppIcon.ico'
$BrandPng = Join-Path $AppDir 'BrandIcon.png'
$PsExe = Join-Path $PSHOME 'powershell.exe'
if (-not (Test-Path -LiteralPath $PsExe)) {
    $PsExe = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
}

# Auto-elevate (UAC) using full $PSHOME path to prevent PATH hijacking
$identity = [Security.Principal.WindowsIdentity]::GetCurrent()
$principal = New-Object Security.Principal.WindowsPrincipal($identity)
if (-not $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
    $psArgs = "-NoProfile -ExecutionPolicy Bypass -STA -WindowStyle Hidden -File `"$($MyInvocation.MyCommand.Path)`" -Elevated"
    try {
        Start-Process -FilePath $PsExe -ArgumentList $psArgs -Verb RunAs | Out-Null
    } catch {
        Add-Type -AssemblyName PresentationFramework
        [System.Windows.MessageBox]::Show("OarLink 需要管理员权限以创建虚拟网卡和配置内网路由。", "OarLink", "OK", "Warning") | Out-Null
    }
    exit 0
}

# Single-instance mutex + show-window event so re-launching brings tray app to front
$ShowEventName = 'Local\OarLink_ShowWindow_Event'
$createdNew = $false
try {
    $script:Mutex = New-Object System.Threading.Mutex($true, 'Global\OarLink_SingleInstance', [ref]$createdNew)
} catch {
    $script:Mutex = New-Object System.Threading.Mutex($true, 'Local\OarLink_SingleInstance', [ref]$createdNew)
}
if (-not $createdNew) {
    try {
        $ev = [System.Threading.EventWaitHandle]::OpenExisting($ShowEventName)
        [void]$ev.Set()
        $ev.Dispose()
    } catch {}
    exit 0
}
$script:ShowEvent = New-Object System.Threading.EventWaitHandle($false, [System.Threading.EventResetMode]::AutoReset, $ShowEventName)

# Load WPF & WinForms (for NotifyIcon tray & retry-safe Clipboard)
Add-Type -AssemblyName PresentationFramework, PresentationCore, WindowsBase, System.Windows.Forms, System.Drawing

# Native C# 5.0 kernel bridge & async TLS 1.2 cert probe (100% compatible with stock Windows PowerShell 5.1)
if (-not ('OarLink.ProcessRunner' -as [type])) {
    Add-Type -TypeDefinition @'
using System;
using System.Collections.Concurrent;
using System.Diagnostics;
using System.Net.Security;
using System.Net.Sockets;
using System.Runtime.InteropServices;
using System.Security.Authentication;
using System.Security.Cryptography;
using System.Security.Cryptography.X509Certificates;
using System.Text;
using System.Threading.Tasks;

namespace OarLink {
    public class ProcessRunner : IDisposable {
        [DllImport("kernel32.dll")]
        private static extern IntPtr GetConsoleWindow();

        [DllImport("kernel32.dll", SetLastError = true)]
        private static extern uint GetConsoleProcessList(uint[] processList, uint processCount);

        [DllImport("kernel32.dll", SetLastError = true)]
        private static extern bool SetConsoleCtrlHandler(IntPtr handlerRoutine, bool add);

        [DllImport("kernel32.dll", SetLastError = true)]
        private static extern bool GenerateConsoleCtrlEvent(uint dwCtrlEvent, uint dwProcessGroupId);

        private readonly Process _proc;
        private readonly bool _canSendCtrlC;
        private readonly object _stopLock = new object();
        public readonly ConcurrentQueue<string> Lines = new ConcurrentQueue<string>();

        public bool HasExited {
            get { try { return _proc.HasExited; } catch { return true; } }
        }

        public int ExitCode {
            get { try { return _proc.ExitCode; } catch { return -1; } }
        }

        private static string QuoteWin32Arg(string arg) {
            if (arg == null || arg.Length == 0) return "\"\"";
            bool needQuotes = false;
            for (int i = 0; i < arg.Length; i++) {
                char c = arg[i];
                if (c == ' ' || c == '\t' || c == '"' || c == '\v') {
                    needQuotes = true;
                    break;
                }
            }
            if (!needQuotes) return arg;

            var sb = new StringBuilder();
            sb.Append('"');
            int backslashes = 0;
            for (int i = 0; i < arg.Length; i++) {
                char c = arg[i];
                if (c == '\\') {
                    backslashes++;
                } else if (c == '"') {
                    sb.Append('\\', backslashes * 2 + 1);
                    sb.Append('"');
                    backslashes = 0;
                } else {
                    if (backslashes > 0) {
                        sb.Append('\\', backslashes);
                        backslashes = 0;
                    }
                    sb.Append(c);
                }
            }
            if (backslashes > 0) {
                sb.Append('\\', backslashes * 2);
            }
            sb.Append('"');
            return sb.ToString();
        }

        private static string BuildArguments(string[] args) {
            if (args == null || args.Length == 0) return "";
            var sb = new StringBuilder();
            for (int i = 0; i < args.Length; i++) {
                if (i > 0) sb.Append(' ');
                sb.Append(QuoteWin32Arg(args[i]));
            }
            return sb.ToString();
        }

        public ProcessRunner(string exePath, string[] args, string workingDir, string passwordLine) {
            IntPtr cw = GetConsoleWindow();
            uint[] pids = new uint[8];
            uint attachedCount = (cw != IntPtr.Zero) ? GetConsoleProcessList(pids, 8) : 0;
            // Share hidden console ONLY when PowerShell is the sole attached owner,
            // enabling graceful CTRL_C_EVENT -> gateway logout + Wintun cleanup without flashing any window.
            _canSendCtrlC = (cw != IntPtr.Zero && attachedCount == 1);

            var psi = new ProcessStartInfo {
                FileName = exePath,
                Arguments = BuildArguments(args),
                WorkingDirectory = workingDir,
                UseShellExecute = false,
                CreateNoWindow = !_canSendCtrlC,
                RedirectStandardInput = true,
                RedirectStandardOutput = true,
                RedirectStandardError = true,
                StandardOutputEncoding = Encoding.UTF8,
                StandardErrorEncoding = Encoding.UTF8
            };
            _proc = new Process { StartInfo = psi };
            _proc.OutputDataReceived += delegate(object s, DataReceivedEventArgs e) {
                if (!string.IsNullOrEmpty(e.Data)) Lines.Enqueue(e.Data);
            };
            _proc.ErrorDataReceived += delegate(object s, DataReceivedEventArgs e) {
                if (!string.IsNullOrEmpty(e.Data)) Lines.Enqueue(e.Data);
            };
            _proc.Start();
            _proc.BeginOutputReadLine();
            _proc.BeginErrorReadLine();

            try {
                if (!string.IsNullOrEmpty(passwordLine)) {
                    // Write raw UTF-8 WITHOUT BOM so inode-cli never receives a leading U+FEFF byte
                    byte[] utf8NoBom = new UTF8Encoding(false).GetBytes(passwordLine + "\n");
                    _proc.StandardInput.BaseStream.Write(utf8NoBom, 0, utf8NoBom.Length);
                    _proc.StandardInput.BaseStream.Flush();
                }
            } catch {}
            try { _proc.StandardInput.Close(); } catch {}
        }

        public void StopAndWait(int gracefulMs, int killMs) {
            lock (_stopLock) {
                try {
                    if (!_proc.HasExited && _canSendCtrlC) {
                        SetConsoleCtrlHandler(IntPtr.Zero, true);
                        try {
                            if (GenerateConsoleCtrlEvent(0, 0)) {
                                _proc.WaitForExit(gracefulMs);
                            }
                        } catch {
                        } finally {
                            SetConsoleCtrlHandler(IntPtr.Zero, false);
                        }
                    }
                    if (!_proc.HasExited) {
                        _proc.Kill();
                        _proc.WaitForExit(killMs);
                    }
                } catch {}
            }
        }

        public Task StopAsync(int gracefulMs, int killMs) {
            return Task.Run(delegate { StopAndWait(gracefulMs, killMs); });
        }

        public void DrainWait(int timeoutMs) {
            try { _proc.WaitForExit(timeoutMs); } catch {}
        }

        public void Dispose() {
            try { _proc.Dispose(); } catch {}
        }
    }

    public static class CertProbe {
        public static string FetchSha256(string host, int port, int timeoutMs) {
            string capturedHex = "";
            try {
                using (var tcp = new TcpClient()) {
                    IAsyncResult ar = tcp.BeginConnect(host, port, null, null);
                    if (!ar.AsyncWaitHandle.WaitOne(timeoutMs, false)) {
                        return "";
                    }
                    tcp.EndConnect(ar);
                    tcp.ReceiveTimeout = timeoutMs;
                    tcp.SendTimeout = timeoutMs;

                    RemoteCertificateValidationCallback cb = delegate(
                        object sender,
                        X509Certificate certificate,
                        X509Chain chain,
                        SslPolicyErrors sslPolicyErrors
                    ) {
                        if (certificate != null) {
                            var cert2 = new X509Certificate2(certificate);
                            using (var sha = SHA256.Create()) {
                                byte[] hash = sha.ComputeHash(cert2.RawData);
                                var sb = new StringBuilder(64);
                                for (int i = 0; i < hash.Length; i++) {
                                    sb.Append(hash[i].ToString("x2"));
                                }
                                capturedHex = sb.ToString();
                            }
                        }
                        // Abort immediately after reading server leaf certificate — zero HTTP traffic sent.
                        return false;
                    };

                    using (var ssl = new SslStream(tcp.GetStream(), false, cb)) {
                        ssl.ReadTimeout = timeoutMs;
                        ssl.WriteTimeout = timeoutMs;
                        SslProtocols protos = SslProtocols.Tls12 | SslProtocols.Tls11 | SslProtocols.Tls;
                        try {
                            ssl.AuthenticateAsClient(host, null, protos, false);
                        } catch {}
                    }
                }
            } catch {}
            return capturedHex;
        }

        public static Task<string> FetchSha256Async(string host, int port, int timeoutMs) {
            return Task.Run<string>(delegate { return FetchSha256(host, port, timeoutMs); });
        }
    }
}
'@
}

# Strip proxy env vars so local Clash/v2ray proxies never hijack VPN gateway handshake
foreach ($name in @('INODE_PROXY', 'HTTP_PROXY', 'HTTPS_PROXY', 'ALL_PROXY', 'http_proxy', 'https_proxy', 'all_proxy')) {
    Remove-Item "Env:$name" -ErrorAction SilentlyContinue
}

# Per-user data directory (config + DPAPI encrypted password + DNS backup)
$DataDir = Join-Path $env:LOCALAPPDATA 'OarLink'
if (-not (Test-Path -LiteralPath $DataDir)) { New-Item -ItemType Directory -Path $DataDir -Force | Out-Null }
$ConfigFile = Join-Path $DataDir 'config.json'
$DnsBackupFile = Join-Path $DataDir 'dns-backup.json'

# Generic empty defaults — user configures their own H3C SSL VPN gateway
$DefaultGateway = ''
$DefaultCert = ''
$DefaultDNS = ''

function Normalize-Gateway([string]$rawInput) {
    if ([string]::IsNullOrWhiteSpace($rawInput)) { return '' }
    $raw = $rawInput.Trim()
    try {
        $uri = $null
        if ([Uri]::TryCreate($raw, [UriKind]::Absolute, [ref]$uri)) {
            if ($uri.Scheme -eq 'https' -and [string]::IsNullOrEmpty($uri.UserInfo) -and $uri.Host -match '^[A-Za-z0-9._-]+$') {
                $h = $uri.Host.ToLowerInvariant()
                if ($uri.IsDefaultPort -and $raw -notmatch ':443(/|\?|$)') {
                    return "https://$h"
                }
                if ($uri.Port -ge 1 -and $uri.Port -le 65535) {
                    return "https://${h}:$($uri.Port)"
                }
            }
        }
    } catch {}
    return $raw
}

function Normalize-Cert([string]$rawCert) {
    if ([string]::IsNullOrWhiteSpace($rawCert)) { return '' }
    $s = $rawCert.Trim()
    if ($s.Contains('=')) {
        $s = $s.Substring($s.LastIndexOf('=') + 1)
    }
    # Strip invisible bidi marks from Windows certmgr.msc copy-paste, plus colons, dashes, spaces
    $s = $s -replace "[\u200E\u200F\uFEFF:\-\s]", ''
    return $s.ToLowerInvariant()
}

function Is-ValidIPv4([string]$ip) {
    if ([string]::IsNullOrWhiteSpace($ip)) { return $false }
    if ($ip -notmatch '^([0-9]{1,3}\.){3}[0-9]{1,3}$') { return $false }
    foreach ($o in $ip.Split('.')) {
        if ($o -notmatch '^(0|[1-9][0-9]{0,2})$') { return $false }
        if ([int]$o -gt 255) { return $false }
    }
    return $true
}

function Split-DnsTokens([string]$rawDns) {
    if ([string]::IsNullOrWhiteSpace($rawDns)) { return @() }
    return @($rawDns -split '[,，;；\s]+' | ForEach-Object { $_.Trim() } | Where-Object { $_ -ne '' })
}

function Is-ValidGateway([string]$gw) {
    if ($gw -notmatch '^https://[A-Za-z0-9._-]+(:([0-9]{1,5}))?$') { return $false }
    if ($Matches[2]) {
        $p = [int]$Matches[2]
        if ($p -lt 1 -or $p -gt 65535) { return $false }
    }
    return $true
}

function Is-ValidCert([string]$cert) {
    return ($cert -match '^[0-9a-f]{64}$')
}

function Is-Configured {
    $gw = Normalize-Gateway $script:Config.gateway
    $cert = Normalize-Cert $script:Config.serverCert
    return ((Is-ValidGateway $gw) -and (Is-ValidCert $cert))
}

function Load-Config {
    $cfg = [ordered]@{
        gateway         = $DefaultGateway
        serverCert      = $DefaultCert
        username        = ''
        dnsServers      = $DefaultDNS
        autoDNS         = [bool]($DefaultDNS -ne '')
        directLanPrefix = ''
    }
    if (Test-Path -LiteralPath $ConfigFile) {
        try {
            $raw = Get-Content -LiteralPath $ConfigFile -Raw -Encoding UTF8 | ConvertFrom-Json
            if ($null -ne $raw.gateway -and '' -ne [string]$raw.gateway) { $cfg.gateway = Normalize-Gateway ([string]$raw.gateway) }
            if ($null -ne $raw.serverCert -and '' -ne [string]$raw.serverCert) { $cfg.serverCert = Normalize-Cert ([string]$raw.serverCert) }
            if ($null -ne $raw.username) { $cfg.username = ([string]$raw.username).Trim() }
            if ($null -ne $raw.dnsServers -and '' -ne [string]$raw.dnsServers) {
                $tokens = Split-DnsTokens ([string]$raw.dnsServers)
                if ($tokens.Count -gt 0) { $cfg.dnsServers = ($tokens -join ',') }
            }
            if ($null -ne $raw.autoDNS) { $cfg.autoDNS = [bool]$raw.autoDNS }
            if ($null -ne $raw.directLanPrefix) { $cfg.directLanPrefix = ([string]$raw.directLanPrefix).Trim() }
        } catch {}
    }
    return $cfg
}

function Save-Config($cfg) {
    $tmp = "$ConfigFile.tmp"
    $cfg | ConvertTo-Json | Set-Content -LiteralPath $tmp -Encoding UTF8
    Move-Item -LiteralPath $tmp -Destination $ConfigFile -Force
}

function Get-CredFile([string]$user) {
    $trimmed = if ($null -eq $user) { '' } else { $user.Trim() }
    $safe = ($trimmed -replace '[^A-Za-z0-9._-]', '_')
    if ([string]::IsNullOrWhiteSpace($safe)) { $safe = 'default' }
    return (Join-Path $DataDir "cred_$safe.dpapi")
}

function Save-Password([string]$user, [string]$plain) {
    $trimmed = if ($null -eq $user) { '' } else { $user.Trim() }
    if ([string]::IsNullOrWhiteSpace($trimmed) -or [string]::IsNullOrEmpty($plain)) { return $false }
    try {
        $sec = ConvertTo-SecureString -String $plain -AsPlainText -Force
        $enc = ConvertFrom-SecureString -SecureString $sec
        $dst = Get-CredFile $trimmed
        $tmp = "$dst.tmp"
        Set-Content -LiteralPath $tmp -Value $enc -Encoding Ascii -NoNewline
        Move-Item -LiteralPath $tmp -Destination $dst -Force
        return $true
    } catch { return $false }
}

function Load-Password([string]$user) {
    $trimmed = if ($null -eq $user) { '' } else { $user.Trim() }
    if ([string]::IsNullOrWhiteSpace($trimmed)) { return $null }
    $f = Get-CredFile $trimmed
    if (-not (Test-Path -LiteralPath $f)) { return $null }
    try {
        $enc = (Get-Content -LiteralPath $f -Raw -Encoding Ascii).Trim()
        if ([string]::IsNullOrEmpty($enc)) { return $null }
        $sec = ConvertTo-SecureString -String $enc
        $bstr = [Runtime.InteropServices.Marshal]::SecureStringToBSTR($sec)
        try {
            return [Runtime.InteropServices.Marshal]::PtrToStringUni($bstr)
        } finally {
            [Runtime.InteropServices.Marshal]::ZeroFreeBSTR($bstr)
        }
    } catch { return $null }
}

function Has-SavedPassword([string]$user) {
    $trimmed = if ($null -eq $user) { '' } else { $user.Trim() }
    if ([string]::IsNullOrWhiteSpace($trimmed)) { return $false }
    return (Test-Path -LiteralPath (Get-CredFile $trimmed))
}

function Clear-SavedPassword([string]$user) {
    $trimmed = if ($null -eq $user) { '' } else { $user.Trim() }
    if ([string]::IsNullOrWhiteSpace($trimmed)) {
        Get-ChildItem -LiteralPath $DataDir -Filter 'cred_*.dpapi' -ErrorAction SilentlyContinue |
            Remove-Item -Force -ErrorAction SilentlyContinue
        return
    }
    $f = Get-CredFile $trimmed
    if (Test-Path -LiteralPath $f) { Remove-Item -LiteralPath $f -Force -ErrorAction SilentlyContinue }
}

function Test-OfficeLAN {
    $prefix = ''
    if ($script:Config -and $script:Config.directLanPrefix) { $prefix = $script:Config.directLanPrefix.Trim() }
    if ([string]::IsNullOrEmpty($prefix)) { return $false }
    try {
        $ips = Get-NetIPAddress -AddressFamily IPv4 -ErrorAction SilentlyContinue |
            Where-Object {
                $_.InterfaceAlias -notlike '*Loopback*' -and
                $_.InterfaceAlias -notlike 'inode*' -and
                $_.IPAddress.StartsWith($prefix)
            }
        return ($null -ne $ips -and @($ips).Count -gt 0)
    } catch { return $false }
}

function Get-PrimaryAdapter {
    try {
        $routes = Get-NetRoute -DestinationPrefix '0.0.0.0/0' -ErrorAction SilentlyContinue |
            Where-Object { $_.NextHop -ne '0.0.0.0' } |
            Sort-Object RouteMetric, InterfaceMetric
        foreach ($r in $routes) {
            $ad = Get-NetAdapter -InterfaceIndex $r.InterfaceIndex -ErrorAction SilentlyContinue
            if ($ad -and $ad.Status -eq 'Up' -and $ad.InterfaceDescription -notmatch 'Wintun|TAP-Windows|Hyper-V|WireGuard') {
                return $ad
            }
        }
    } catch {}
    return $null
}

function Stop-OrphanInode {
    try {
        if (-not (Test-Path -LiteralPath $InodeExe)) { return }
        $targetPath = [System.IO.Path]::GetFullPath($InodeExe)
        $procs = Get-Process -Name 'inode' -ErrorAction SilentlyContinue
        foreach ($p in @($procs)) {
            try {
                if ($p.Path -and [string]::Equals([System.IO.Path]::GetFullPath($p.Path), $targetPath, [StringComparison]::OrdinalIgnoreCase)) {
                    $p.Kill()
                    [void]$p.WaitForExit(2000)
                }
            } catch {}
        }
    } catch {}
}

function Apply-VpnDns([string]$dnsRaw) {
    $servers = @(Split-DnsTokens $dnsRaw | Where-Object { Is-ValidIPv4 $_ })
    if ($servers.Count -eq 0) { return '' }
    $adapter = Get-PrimaryAdapter
    if (-not $adapter) { return '' }
    try {
        # Preserve original pre-VPN DNS backup if an unhealed backup file already exists on disk.
        if (-not (Test-Path -LiteralPath $DnsBackupFile)) {
            # Check Tcpip Interface Registry NameServer to distinguish DHCP ("") from manually configured static DNS!
            $regPath = "HKLM:\SYSTEM\CurrentControlSet\Services\Tcpip\Parameters\Interfaces\$($adapter.InterfaceGuid)"
            $regNs = ''
            try {
                $prop = Get-ItemProperty -LiteralPath $regPath -Name 'NameServer' -ErrorAction SilentlyContinue
                if ($null -ne $prop -and $null -ne $prop.NameServer) {
                    $regNs = ([string]$prop.NameServer).Trim()
                }
            } catch {}

            $isDhcp = [string]::IsNullOrWhiteSpace($regNs)
            $staticList = @()
            if (-not $isDhcp) {
                $staticList = @($regNs -split '[,\s]+' | ForEach-Object { $_.Trim() } | Where-Object { Is-ValidIPv4 $_ })
                if ($staticList.Count -eq 0) { $isDhcp = $true }
            }

            $backup = [ordered]@{
                ifIndex = [int]$adapter.ifIndex
                guid    = [string]$adapter.InterfaceGuid
                alias   = [string]$adapter.Name
                isDhcp  = [bool]$isDhcp
                servers = @($staticList)
            }
            $tmp = "$DnsBackupFile.tmp"
            $backup | ConvertTo-Json | Set-Content -LiteralPath $tmp -Encoding UTF8
            Move-Item -LiteralPath $tmp -Destination $DnsBackupFile -Force
        }

        Set-DnsClientServerAddress -InterfaceIndex $adapter.ifIndex -ServerAddresses $servers -ErrorAction Stop
        ipconfig /flushdns | Out-Null
        return ("$($servers -join ' · ') ($($adapter.Name))")
    } catch {
        Append-Log "设置 DNS 失败：$($_.Exception.Message)"
        return ''
    }
}

function Restore-VpnDns {
    if (-not (Test-Path -LiteralPath $DnsBackupFile)) { return }
    try {
        $backup = Get-Content -LiteralPath $DnsBackupFile -Raw -Encoding UTF8 | ConvertFrom-Json
        $idx = [int]$backup.ifIndex
        $isDhcp = ($null -ne $backup.isDhcp -and [bool]$backup.isDhcp)
        $old = @()
        if (-not $isDhcp -and $null -ne $backup.servers) {
            $old = @($backup.servers | Where-Object { Is-ValidIPv4 ([string]$_) })
        }
        if (-not $isDhcp -and $old.Count -gt 0) {
            Set-DnsClientServerAddress -InterfaceIndex $idx -ServerAddresses $old -ErrorAction SilentlyContinue
        } else {
            Set-DnsClientServerAddress -InterfaceIndex $idx -ResetServerAddresses -ErrorAction SilentlyContinue
        }
        ipconfig /flushdns | Out-Null
        Append-Log "DNS 已恢复 ($($backup.alias))"
    } catch {
        Append-Log "恢复 DNS 提示：$($_.Exception.Message)"
    } finally {
        Remove-Item -LiteralPath $DnsBackupFile -Force -ErrorAction SilentlyContinue
        Remove-Item -LiteralPath "$DnsBackupFile.tmp" -Force -ErrorAction SilentlyContinue
    }
}

function Cleanup-Routes([string]$ifName, [string[]]$routeList) {
    if ([string]::IsNullOrWhiteSpace($ifName) -or $null -eq $routeList -or $routeList.Count -eq 0) { return }
    foreach ($cidr in $routeList) {
        if ($cidr -match '^\d+\.\d+\.\d+\.\d+/\d+$') {
            try {
                & netsh.exe interface ipv4 delete route "prefix=$cidr" "interface=$ifName" 2>&1 | Out-Null
            } catch {}
        }
    }
}

# Build WPF XAML (Obsidian + Flame Orange + Emerald Green crossed-oars theme)
[xml]$xaml = @'
<Window xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation"
        xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml"
        Title="OarLink" Width="344" SizeToContent="Height"
        ResizeMode="CanMinimize" WindowStartupLocation="CenterScreen"
        Background="#0B0F1A" Foreground="White"
        FontFamily="Microsoft YaHei UI, Segoe UI">
    <Window.Resources>
        <Style x:Key="DarkTextBox" TargetType="TextBox">
            <Setter Property="Background" Value="#141B29"/>
            <Setter Property="Foreground" Value="White"/>
            <Setter Property="BorderBrush" Value="#253044"/>
            <Setter Property="BorderThickness" Value="1"/>
            <Setter Property="Padding" Value="9,6"/>
            <Setter Property="FontSize" Value="12.5"/>
            <Setter Property="CaretBrush" Value="#FC751F"/>
        </Style>
        <Style x:Key="DarkPassBox" TargetType="PasswordBox">
            <Setter Property="Background" Value="#141B29"/>
            <Setter Property="Foreground" Value="White"/>
            <Setter Property="BorderBrush" Value="#253044"/>
            <Setter Property="BorderThickness" Value="1"/>
            <Setter Property="Padding" Value="9,6"/>
            <Setter Property="FontSize" Value="12.5"/>
            <Setter Property="CaretBrush" Value="#FC751F"/>
        </Style>
        <Style x:Key="IconBtn" TargetType="Button">
            <Setter Property="Background" Value="#182132"/>
            <Setter Property="Foreground" Value="#94A3B8"/>
            <Setter Property="BorderThickness" Value="0"/>
            <Setter Property="Width" Value="28"/>
            <Setter Property="Height" Value="28"/>
            <Setter Property="Cursor" Value="Hand"/>
            <Setter Property="FontSize" Value="12"/>
            <Setter Property="Template">
                <Setter.Value>
                    <ControlTemplate TargetType="Button">
                        <Border Background="{TemplateBinding Background}" CornerRadius="7">
                            <ContentPresenter HorizontalAlignment="Center" VerticalAlignment="Center"/>
                        </Border>
                    </ControlTemplate>
                </Setter.Value>
            </Setter>
        </Style>
    </Window.Resources>

    <Grid Margin="18,16,18,16">
        <!-- HOME PANEL -->
        <StackPanel x:Name="HomePanel" Visibility="Visible">
            <!-- Header -->
            <DockPanel Margin="0,0,0,16">
                <StackPanel Orientation="Horizontal" VerticalAlignment="Center">
                    <Border x:Name="BrandBorder" Width="32" Height="32" CornerRadius="8" Background="#1A2232" Margin="0,0,10,0"/>
                    <StackPanel VerticalAlignment="Center">
                        <TextBlock Text="OarLink" FontSize="15" FontWeight="SemiBold" Foreground="White"/>
                        <TextBlock x:Name="GatewaySubText" Text="SSL VPN" FontSize="10.5" Foreground="#64748B" FontFamily="Consolas, Microsoft YaHei UI"/>
                    </StackPanel>
                </StackPanel>
                <StackPanel Orientation="Horizontal" HorizontalAlignment="Right" VerticalAlignment="Center">
                    <Button x:Name="BtnLogs" Style="{StaticResource IconBtn}" Content="日志" Width="42" Margin="0,0,6,0" ToolTip="查看日志"/>
                    <Button x:Name="BtnSettings" Style="{StaticResource IconBtn}" Content="设置" Width="42" ToolTip="连接设置"/>
                </StackPanel>
            </DockPanel>

            <!-- First-time configuration hint card -->
            <Border x:Name="ConfigHintCard" Background="#141C2B" BorderBrush="#3B2A1E" BorderThickness="1" CornerRadius="11" Padding="11,9" Margin="0,0,0,12" Visibility="Collapsed">
                <Button x:Name="BtnConfigHint" Background="Transparent" BorderThickness="0" Cursor="Hand" HorizontalContentAlignment="Stretch">
                    <Button.Template>
                        <ControlTemplate TargetType="Button">
                            <Border Background="Transparent">
                                <ContentPresenter/>
                            </Border>
                        </ControlTemplate>
                    </Button.Template>
                    <DockPanel>
                        <TextBlock Text="配置网关地址与证书指纹" FontSize="12" FontWeight="SemiBold" Foreground="#FDBA74" VerticalAlignment="Center"/>
                        <TextBlock Text="→" FontSize="12.5" Foreground="#94A3B8" HorizontalAlignment="Right" VerticalAlignment="Center"/>
                    </DockPanel>
                </Button>
            </Border>

            <!-- Hero circular connect button -->
            <StackPanel HorizontalAlignment="Center" Margin="0,4,0,16">
                <Grid Width="134" Height="134">
                    <Ellipse x:Name="HaloRing" Width="134" Height="134" Stroke="#33FC751F" StrokeThickness="10"/>
                    <Ellipse x:Name="OuterRing" Width="122" Height="122" Stroke="#FC751F" StrokeThickness="2.5"/>
                    <Border x:Name="CoreBorder" Width="106" Height="106" CornerRadius="53" Background="#1B2436" Cursor="Hand">
                        <Button x:Name="PowerBtn" Background="Transparent" BorderThickness="0" Cursor="Hand">
                            <Button.Template>
                                <ControlTemplate TargetType="Button">
                                    <Border Background="Transparent" CornerRadius="53">
                                        <ContentPresenter HorizontalAlignment="Center" VerticalAlignment="Center"/>
                                    </Border>
                                </ControlTemplate>
                            </Button.Template>
                            <StackPanel HorizontalAlignment="Center" VerticalAlignment="Center">
                                <Canvas Width="32" Height="32" Margin="0,0,0,4">
                                    <Path x:Name="PowerArc" Stroke="#FC751F" StrokeThickness="3.2" StrokeStartLineCap="Round" StrokeEndLineCap="Round"
                                          Data="M 9.2,8.5 A 11.5,11.5 0 1 0 22.8,8.5"/>
                                    <Line x:Name="PowerStem" X1="16" Y1="3.5" X2="16" Y2="15.5" Stroke="#FC751F" StrokeThickness="3.2" StrokeStartLineCap="Round" StrokeEndLineCap="Round"/>
                                </Canvas>
                                <TextBlock x:Name="PowerCaption" Text="连接" FontSize="12" FontWeight="SemiBold" Foreground="#CBD5E1" HorizontalAlignment="Center"/>
                            </StackPanel>
                        </Button>
                    </Border>
                </Grid>

                <StackPanel Orientation="Horizontal" HorizontalAlignment="Center" Margin="0,12,0,2">
                    <Ellipse x:Name="StatusDot" Width="7" Height="7" Fill="#64748B" Margin="0,0,6,0" VerticalAlignment="Center"/>
                    <TextBlock x:Name="StatusTitle" Text="未连接" FontSize="14" FontWeight="SemiBold" Foreground="White"/>
                </StackPanel>
                <TextBlock x:Name="StatusSub" Text="" FontSize="11.5" Foreground="#64748B" HorizontalAlignment="Center" Visibility="Collapsed"/>
                <TextBlock x:Name="TimerText" Text="00:00" FontSize="19" FontWeight="SemiBold" Foreground="#10B981" FontFamily="Consolas" HorizontalAlignment="Center" Visibility="Collapsed" Margin="0,2,0,0"/>
            </StackPanel>

            <!-- Office LAN notice pill -->
            <Border x:Name="OfficeBanner" Background="#14253B" BorderBrush="#264C7A" BorderThickness="1" CornerRadius="14" Padding="12,5" Margin="0,0,0,12" HorizontalAlignment="Center" Visibility="Collapsed">
                <TextBlock Text="已在直连网段 · 无需连接" FontSize="11.5" Foreground="#60A5FA"/>
            </Border>

            <!-- Error banner -->
            <Border x:Name="ErrorBanner" Background="#2B1418" BorderBrush="#6E232B" BorderThickness="1" CornerRadius="9" Padding="10,7" Margin="0,0,0,12" Visibility="Collapsed">
                <TextBlock x:Name="ErrorText" Text="" FontSize="11.5" Foreground="#FCA5A5" TextWrapping="Wrap"/>
            </Border>

            <!-- Inline login card -->
            <Border x:Name="LoginCard" Background="#141C2B" BorderBrush="#222D42" BorderThickness="1" CornerRadius="12" Padding="12" Margin="0,0,0,12">
                <StackPanel>
                    <TextBlock Text="账号" FontSize="11" Foreground="#94A3B8" Margin="0,0,0,4"/>
                    <TextBox x:Name="UserBox" Style="{StaticResource DarkTextBox}" Margin="0,0,0,10"/>
                    <TextBlock Text="密码" FontSize="11" Foreground="#94A3B8" Margin="0,0,0,4"/>
                    <PasswordBox x:Name="PassBox" Style="{StaticResource DarkPassBox}" Margin="0,0,0,12"/>
                    <DockPanel>
                        <Button x:Name="BtnCancelEdit" Content="取消" Visibility="Collapsed" Width="64" Margin="0,0,8,0"
                                Background="#1E293B" Foreground="#CBD5E1" BorderThickness="0" Padding="0,8" Cursor="Hand"/>
                        <Button x:Name="BtnSaveConnect" Content="保存并一键连接"
                                Background="#F97316" Foreground="White" FontWeight="SemiBold" FontSize="12.5"
                                BorderThickness="0" Padding="0,8" Cursor="Hand"/>
                    </DockPanel>
                </StackPanel>
            </Border>

            <!-- Saved account pill -->
            <Border x:Name="SavedAccountCard" Background="#141C2B" BorderBrush="#222D42" BorderThickness="1" CornerRadius="12" Padding="12,10" Margin="0,0,0,12" Visibility="Collapsed">
                <DockPanel>
                    <StackPanel VerticalAlignment="Center">
                        <TextBlock x:Name="SavedUserText" Text="" FontSize="13" FontWeight="SemiBold" Foreground="White"/>
                        <TextBlock Text="DPAPI" FontSize="10.5" Foreground="#64748B"/>
                    </StackPanel>
                    <Button x:Name="BtnEditCred" Content="更换" HorizontalAlignment="Right" VerticalAlignment="Center"
                            Background="#2A1C16" Foreground="#FB923C" BorderThickness="0" Padding="12,5" FontSize="11.5" Cursor="Hand"/>
                </DockPanel>
            </Border>

            <!-- Connected info card -->
            <Border x:Name="StatsCard" Background="#141C2B" BorderBrush="#1C5B47" BorderThickness="1" CornerRadius="12" Padding="12" Margin="0,0,0,12" Visibility="Collapsed">
                <StackPanel>
                    <Grid Margin="0,0,0,8">
                        <Grid.ColumnDefinitions>
                            <ColumnDefinition Width="*"/>
                            <ColumnDefinition Width="1"/>
                            <ColumnDefinition Width="*"/>
                        </Grid.ColumnDefinitions>
                        <StackPanel Grid.Column="0">
                            <TextBlock Text="内网 IP" FontSize="10.5" Foreground="#64748B"/>
                            <TextBlock x:Name="AssignedIpText" Text="—" FontSize="13.5" FontWeight="SemiBold" Foreground="White" FontFamily="Consolas"/>
                        </StackPanel>
                        <Rectangle Grid.Column="1" Fill="#222D42" Margin="0,2"/>
                        <StackPanel Grid.Column="2" Margin="12,0,0,0">
                            <TextBlock Text="隧道接口" FontSize="10.5" Foreground="#64748B"/>
                            <TextBlock x:Name="IfNameText" Text="—" FontSize="13.5" FontWeight="SemiBold" Foreground="#10B981" FontFamily="Consolas"/>
                        </StackPanel>
                    </Grid>
                    <Border BorderBrush="#222D42" BorderThickness="0,1,0,0" Padding="0,8,0,0">
                        <StackPanel>
                            <TextBlock Text="内网网段" FontSize="10.5" Foreground="#64748B" Margin="0,0,0,4"/>
                            <TextBlock x:Name="RoutesText" Text="—" FontSize="11" Foreground="#CBD5E1" FontFamily="Consolas" TextWrapping="Wrap"/>
                        </StackPanel>
                    </Border>
                    <Border x:Name="DnsRow" BorderBrush="#222D42" BorderThickness="0,1,0,0" Padding="0,8,0,0" Margin="0,8,0,0" Visibility="Collapsed">
                        <DockPanel>
                            <TextBlock Text="DNS" FontSize="10.5" Foreground="#64748B"/>
                            <TextBlock x:Name="DnsText" Text="" FontSize="11" Foreground="#CBD5E1" FontFamily="Consolas" HorizontalAlignment="Right"/>
                        </DockPanel>
                    </Border>
                </StackPanel>
            </Border>

            <!-- Footer -->
            <DockPanel Margin="0,2,0,0">
                <TextBlock x:Name="FooterDnsState" Text="● DNS 自动" FontSize="10.5" Foreground="#64748B"/>
                <TextBlock Text="Win x64 · v1.1.4" FontSize="10.5" Foreground="#475569" FontFamily="Consolas" HorizontalAlignment="Right"/>
            </DockPanel>
        </StackPanel>

        <!-- SETTINGS PANEL -->
        <StackPanel x:Name="SettingsPanel" Visibility="Collapsed">
            <StackPanel Orientation="Horizontal" Margin="0,0,0,14">
                <Button x:Name="BtnSettingsBack" Style="{StaticResource IconBtn}" Content="←" Margin="0,0,8,0"/>
                <TextBlock Text="设置" FontSize="15" FontWeight="SemiBold" Foreground="White" VerticalAlignment="Center"/>
            </StackPanel>
            <Border Background="#141C2B" BorderBrush="#222D42" BorderThickness="1" CornerRadius="12" Padding="12" Margin="0,0,0,12">
                <StackPanel>
                    <CheckBox x:Name="ChkAutoDns" Content="连上自动启用内网 DNS（断开自动恢复）" Foreground="White" FontSize="12" Margin="0,0,0,10"/>
                    <TextBlock Text="DNS 服务器（可选，逗号分隔）" FontSize="11" Foreground="#94A3B8" Margin="0,0,0,4"/>
                    <TextBox x:Name="DnsBox" Style="{StaticResource DarkTextBox}" FontFamily="Consolas" Margin="0,0,0,10"/>
                    <TextBlock Text="VPN 网关" FontSize="11" Foreground="#94A3B8" Margin="0,0,0,4"/>
                    <TextBox x:Name="GatewayBox" Style="{StaticResource DarkTextBox}" FontFamily="Consolas" Margin="0,0,0,10"/>
                    <TextBlock Text="网关证书 SHA-256 指纹" FontSize="11" Foreground="#94A3B8" Margin="0,0,0,4"/>
                    <DockPanel Margin="0,0,0,10">
                        <Button x:Name="BtnFetchCert" Content="获取" DockPanel.Dock="Right" Width="48" Margin="6,0,0,0"
                                Background="#2A1C16" Foreground="#FB923C" BorderThickness="0" FontSize="11.5" Cursor="Hand"/>
                        <TextBox x:Name="CertBox" Style="{StaticResource DarkTextBox}" FontFamily="Consolas" FontSize="10.5"/>
                    </DockPanel>
                    <TextBlock Text="直连网段前缀（可选，如 10.0.）" FontSize="11" Foreground="#94A3B8" Margin="0,0,0,4"/>
                    <TextBox x:Name="LanPrefixBox" Style="{StaticResource DarkTextBox}" FontFamily="Consolas" Margin="0,0,0,8"/>
                    <TextBlock x:Name="SettingsErrorText" Text="" FontSize="11" Foreground="#FCA5A5" TextWrapping="Wrap" Margin="0,0,0,8" Visibility="Collapsed"/>
                    <DockPanel>
                        <Button x:Name="BtnClearPwd" Content="清除已存密码" Background="#2B1418" Foreground="#FCA5A5" BorderThickness="0" Padding="10,6" FontSize="11.5" Cursor="Hand"/>
                        <Button x:Name="BtnSaveSettings" Content="保存设置" Background="#F97316" Foreground="White" FontWeight="SemiBold" BorderThickness="0" Padding="14,6" FontSize="11.5" HorizontalAlignment="Right" Cursor="Hand"/>
                    </DockPanel>
                </StackPanel>
            </Border>
            <Button x:Name="BtnResetDefault" Content="重置为默认设置" Background="#1E293B" Foreground="#94A3B8" BorderThickness="0" Padding="0,7" FontSize="11.5" Cursor="Hand"/>
        </StackPanel>

        <!-- LOGS PANEL -->
        <StackPanel x:Name="LogsPanel" Visibility="Collapsed">
            <DockPanel Margin="0,0,0,12">
                <StackPanel Orientation="Horizontal">
                    <Button x:Name="BtnLogsBack" Style="{StaticResource IconBtn}" Content="←" Margin="0,0,8,0"/>
                    <TextBlock Text="连接日志" FontSize="15" FontWeight="SemiBold" Foreground="White" VerticalAlignment="Center"/>
                </StackPanel>
                <Button x:Name="BtnCopyLogs" Content="复制" HorizontalAlignment="Right" Background="#2A1C16" Foreground="#FB923C" BorderThickness="0" Padding="12,5" FontSize="11.5" Cursor="Hand"/>
            </DockPanel>
            <Border Background="#070A12" BorderBrush="#222D42" BorderThickness="1" CornerRadius="10" Padding="8">
                <TextBox x:Name="LogTextBox" IsReadOnly="True" TextWrapping="Wrap" VerticalScrollBarVisibility="Auto"
                         Height="280" Background="Transparent" Foreground="#94A3B8" BorderThickness="0"
                         FontFamily="Consolas" FontSize="10.5"/>
            </Border>
        </StackPanel>
    </Grid>
</Window>
'@

$reader = New-Object System.Xml.XmlNodeReader $xaml
$window = [Windows.Markup.XamlReader]::Load($reader)

function Load-BitmapImage([string]$path) {
    if (-not (Test-Path -LiteralPath $path)) { return $null }
    try {
        $bmp = New-Object System.Windows.Media.Imaging.BitmapImage
        $bmp.BeginInit()
        $bmp.CacheOption = [System.Windows.Media.Imaging.BitmapCacheOption]::OnLoad
        $bmp.UriSource = [Uri]::new($path, [UriKind]::Absolute)
        $bmp.EndInit()
        $bmp.Freeze()
        return $bmp
    } catch { return $null }
}

$winIcon = Load-BitmapImage $IconPath
if ($winIcon) { $window.Icon = $winIcon }

# Grab controls
$HomePanel = $window.FindName('HomePanel')
$SettingsPanel = $window.FindName('SettingsPanel')
$LogsPanel = $window.FindName('LogsPanel')
$BrandBorder = $window.FindName('BrandBorder')
$GatewaySubText = $window.FindName('GatewaySubText')
$BtnLogs = $window.FindName('BtnLogs')
$BtnSettings = $window.FindName('BtnSettings')
$ConfigHintCard = $window.FindName('ConfigHintCard')
$BtnConfigHint = $window.FindName('BtnConfigHint')
$BtnSettingsBack = $window.FindName('BtnSettingsBack')
$BtnLogsBack = $window.FindName('BtnLogsBack')
$BtnCopyLogs = $window.FindName('BtnCopyLogs')
$HaloRing = $window.FindName('HaloRing')
$OuterRing = $window.FindName('OuterRing')
$CoreBorder = $window.FindName('CoreBorder')
$PowerBtn = $window.FindName('PowerBtn')
$PowerArc = $window.FindName('PowerArc')
$PowerStem = $window.FindName('PowerStem')
$PowerCaption = $window.FindName('PowerCaption')
$StatusDot = $window.FindName('StatusDot')
$StatusTitle = $window.FindName('StatusTitle')
$StatusSub = $window.FindName('StatusSub')
$TimerText = $window.FindName('TimerText')
$OfficeBanner = $window.FindName('OfficeBanner')
$ErrorBanner = $window.FindName('ErrorBanner')
$ErrorText = $window.FindName('ErrorText')
$LoginCard = $window.FindName('LoginCard')
$UserBox = $window.FindName('UserBox')
$PassBox = $window.FindName('PassBox')
$BtnCancelEdit = $window.FindName('BtnCancelEdit')
$BtnSaveConnect = $window.FindName('BtnSaveConnect')
$SavedAccountCard = $window.FindName('SavedAccountCard')
$SavedUserText = $window.FindName('SavedUserText')
$BtnEditCred = $window.FindName('BtnEditCred')
$StatsCard = $window.FindName('StatsCard')
$AssignedIpText = $window.FindName('AssignedIpText')
$IfNameText = $window.FindName('IfNameText')
$RoutesText = $window.FindName('RoutesText')
$DnsRow = $window.FindName('DnsRow')
$DnsText = $window.FindName('DnsText')
$FooterDnsState = $window.FindName('FooterDnsState')
$ChkAutoDns = $window.FindName('ChkAutoDns')
$DnsBox = $window.FindName('DnsBox')
$GatewayBox = $window.FindName('GatewayBox')
$CertBox = $window.FindName('CertBox')
$BtnFetchCert = $window.FindName('BtnFetchCert')
$LanPrefixBox = $window.FindName('LanPrefixBox')
$SettingsErrorText = $window.FindName('SettingsErrorText')
$BtnClearPwd = $window.FindName('BtnClearPwd')
$BtnSaveSettings = $window.FindName('BtnSaveSettings')
$BtnResetDefault = $window.FindName('BtnResetDefault')
$LogTextBox = $window.FindName('LogTextBox')

# Rounded clipped brand icon via ImageBrush
$brandBmp = Load-BitmapImage $BrandPng
if ($brandBmp) {
    $brush = New-Object System.Windows.Media.ImageBrush($brandBmp)
    $brush.Stretch = [System.Windows.Media.Stretch]::UniformToFill
    $brush.Freeze()
    $BrandBorder.Background = $brush
}

# Pre-cached frozen brushes (zero repeated allocations during UI updates)
$script:BrushCache = @{}
$script:BrushConv = New-Object System.Windows.Media.BrushConverter
function Brush([string]$hex) {
    if (-not $script:BrushCache.ContainsKey($hex)) {
        $b = $script:BrushConv.ConvertFromString($hex)
        if ($b -and $b.CanFreeze) { $b.Freeze() }
        $script:BrushCache[$hex] = $b
    }
    return $script:BrushCache[$hex]
}

# State variables
$script:Config = Load-Config
$script:State = 'disconnected' # disconnected | connecting | connected | disconnecting | failed
$script:Runner = $null
$script:StoppingRunner = $null
$script:StopTask = $null
$script:StopIfName = ''
$script:StopRoutes = @()
$script:CertTask = $null
$script:ConnectedAt = $null
$script:IfName = ''
$script:AssignedIp = ''
$script:Routes = @()
$script:ActiveDns = ''
$script:Logs = New-Object System.Collections.Generic.List[string]
$script:EditingCred = -not (Has-SavedPassword $script:Config.username)
$script:DnsApplied = $false
$script:IsExiting = $false
$script:OnOfficeLAN = Test-OfficeLAN
$script:Tray = $null

function Append-Log([string]$msg) {
    $stamp = Get-Date -Format 'HH:mm:ss'
    $script:Logs.Add("[$stamp] $msg")
    while ($script:Logs.Count -gt 150) { $script:Logs.RemoveAt(0) }
    if ($LogTextBox -and $LogsPanel.Visibility -eq 'Visible') {
        $LogTextBox.Text = ($script:Logs -join "`r`n")
        $LogTextBox.ScrollToEnd()
    }
}

function Update-TrayText {
    if (-not $script:Tray) { return }
    $tip = switch ($script:State) {
        'connected' {
            if ($script:AssignedIp) { "OarLink - 已连接 ($($script:AssignedIp))" } else { 'OarLink - 已连接' }
        }
        'connecting' { 'OarLink - 连接中…' }
        'disconnecting' { 'OarLink - 断开中…' }
        default { 'OarLink - 未连接' }
    }
    if ($tip.Length -gt 63) { $tip = $tip.Substring(0, 63) }
    $script:Tray.Text = $tip
}

function Open-SettingsPanel([string]$hintError) {
    $ChkAutoDns.IsChecked = [bool]$script:Config.autoDNS
    $DnsBox.Text = $script:Config.dnsServers
    $GatewayBox.Text = $script:Config.gateway
    $CertBox.Text = $script:Config.serverCert
    $LanPrefixBox.Text = $script:Config.directLanPrefix
    if ([string]::IsNullOrEmpty($hintError)) {
        $SettingsErrorText.Visibility = 'Collapsed'
    } else {
        $SettingsErrorText.Text = $hintError
        $SettingsErrorText.Visibility = 'Visible'
    }
    $HomePanel.Visibility = 'Collapsed'
    $LogsPanel.Visibility = 'Collapsed'
    $SettingsPanel.Visibility = 'Visible'
}

function Update-UI {
    $GatewaySubText.Text = 'SSL VPN'
    $configured = Is-Configured
    $isBusy = ($script:State -eq 'connecting' -or $script:State -eq 'disconnecting')

    $FooterDnsState.Text = if ($script:Config.autoDNS) { '● DNS 自动' } else { '○ DNS 默认' }
    $OfficeBanner.Visibility = if ($script:OnOfficeLAN -and $script:State -ne 'connected') { 'Visible' } else { 'Collapsed' }
    $ConfigHintCard.Visibility = if (-not $configured -and $script:State -ne 'connected' -and -not $isBusy) { 'Visible' } else { 'Collapsed' }
    $PowerBtn.IsEnabled = ($script:State -ne 'disconnecting')
    $BtnSaveConnect.IsEnabled = (-not $isBusy)
    $UserBox.IsEnabled = (-not $isBusy)
    $PassBox.IsEnabled = (-not $isBusy)

    switch ($script:State) {
        'connected' {
            $HaloRing.Stroke = Brush '#3810B981'
            $OuterRing.Stroke = Brush '#10B981'
            $CoreBorder.Background = Brush '#0D8A62'
            $PowerArc.Stroke = Brush '#FFFFFF'
            $PowerStem.Stroke = Brush '#FFFFFF'
            $PowerCaption.Text = '断开'
            $PowerCaption.Foreground = Brush '#FFFFFF'
            $StatusDot.Fill = Brush '#10B981'
            $StatusTitle.Text = '已安全连接'
            $StatusSub.Visibility = 'Collapsed'
            $TimerText.Visibility = 'Visible'
            $ErrorBanner.Visibility = 'Collapsed'
            $LoginCard.Visibility = 'Collapsed'
            $SavedAccountCard.Visibility = 'Collapsed'
            $StatsCard.Visibility = 'Visible'
            $AssignedIpText.Text = if ($script:AssignedIp) { $script:AssignedIp } else { '—' }
            $IfNameText.Text = if ($script:IfName) { $script:IfName } else { '—' }
            $RoutesText.Text = if ($script:Routes.Count -gt 0) { ($script:Routes -join '    ') } else { '—' }
            if ($script:ActiveDns) {
                $DnsRow.Visibility = 'Visible'
                $DnsText.Text = $script:ActiveDns
            } else {
                $DnsRow.Visibility = 'Collapsed'
            }
        }
        'connecting' {
            $HaloRing.Stroke = Brush '#40F97316'
            $OuterRing.Stroke = Brush '#FB923C'
            $CoreBorder.Background = Brush '#2B1F1B'
            $PowerArc.Stroke = Brush '#FB923C'
            $PowerStem.Stroke = Brush '#FB923C'
            $PowerCaption.Text = '取消'
            $PowerCaption.Foreground = Brush '#FDBA74'
            $StatusDot.Fill = Brush '#F97316'
            $StatusTitle.Text = '正在建立隧道…'
            $StatusSub.Text = '再次点击上方圆钮可取消'
            $StatusSub.Visibility = 'Visible'
            $TimerText.Visibility = 'Collapsed'
            $ErrorBanner.Visibility = 'Collapsed'
            $LoginCard.Visibility = 'Collapsed'
            $SavedAccountCard.Visibility = 'Collapsed'
            $StatsCard.Visibility = 'Collapsed'
        }
        'disconnecting' {
            $HaloRing.Stroke = Brush '#40F97316'
            $OuterRing.Stroke = Brush '#FB923C'
            $CoreBorder.Background = Brush '#2B1F1B'
            $PowerArc.Stroke = Brush '#FB923C'
            $PowerStem.Stroke = Brush '#FB923C'
            $PowerCaption.Text = '断开中'
            $PowerCaption.Foreground = Brush '#FDBA74'
            $StatusDot.Fill = Brush '#F97316'
            $StatusTitle.Text = '正在断开…'
            $StatusSub.Text = '正在登出并恢复路由与 DNS'
            $StatusSub.Visibility = 'Visible'
            $TimerText.Visibility = 'Collapsed'
            $LoginCard.Visibility = 'Collapsed'
            $SavedAccountCard.Visibility = 'Collapsed'
        }
        default {
            $HaloRing.Stroke = if ($script:State -eq 'failed') { Brush '#38EF4444' } else { Brush '#28FC751F' }
            $OuterRing.Stroke = if ($script:State -eq 'failed') { Brush '#EF4444' } else { Brush '#FC751F' }
            $CoreBorder.Background = if ($script:State -eq 'failed') { Brush '#2A1419' } else { Brush '#1B2436' }
            $PowerArc.Stroke = Brush '#FC751F'
            $PowerStem.Stroke = Brush '#FC751F'
            $PowerCaption.Text = '连接'
            $PowerCaption.Foreground = Brush '#CBD5E1'
            $StatusDot.Fill = if ($script:State -eq 'failed') { Brush '#EF4444' } else { Brush '#64748B' }
            $StatusTitle.Text = '未连接'
            $TimerText.Visibility = 'Collapsed'
            $StatusSub.Visibility = 'Collapsed'
            $StatsCard.Visibility = 'Collapsed'

            if (-not $configured) {
                $LoginCard.Visibility = 'Collapsed'
                $SavedAccountCard.Visibility = 'Collapsed'
            } else {
                $hasPwd = Has-SavedPassword $script:Config.username
                if ($script:EditingCred -or -not $hasPwd) {
                    $LoginCard.Visibility = 'Visible'
                    $SavedAccountCard.Visibility = 'Collapsed'
                    $BtnCancelEdit.Visibility = if ($hasPwd) { 'Visible' } else { 'Collapsed' }
                } else {
                    $LoginCard.Visibility = 'Collapsed'
                    $SavedAccountCard.Visibility = 'Visible'
                    $SavedUserText.Text = $script:Config.username
                }
            }
        }
    }
    Update-TrayText
}

function Show-Error([string]$msg) {
    $ErrorText.Text = $msg
    $ErrorBanner.Visibility = 'Visible'
}

function Start-VpnConnect {
    if ($script:State -eq 'connecting' -or $script:State -eq 'connected' -or $script:State -eq 'disconnecting') { return }

    $script:OnOfficeLAN = Test-OfficeLAN

    if (-not (Test-Path -LiteralPath $InodeExe) -or -not (Test-Path -LiteralPath $WintunDll)) {
        $script:State = 'failed'
        Show-Error '缺少 bin\inode.exe 或 bin\wintun.dll，请完整解压安装包。'
        Update-UI
        return
    }

    $gw = Normalize-Gateway $script:Config.gateway
    $cert = Normalize-Cert $script:Config.serverCert
    if (-not (Is-ValidGateway $gw) -or -not (Is-ValidCert $cert)) {
        Open-SettingsPanel '请先填写有效的 https:// 网关地址并获取 64 位证书指纹'
        return
    }
    $script:Config.gateway = $gw
    $script:Config.serverCert = $cert

    if ($script:Config.autoDNS -and -not [string]::IsNullOrWhiteSpace($script:Config.dnsServers)) {
        foreach ($ip in (Split-DnsTokens $script:Config.dnsServers)) {
            if (-not (Is-ValidIPv4 $ip)) {
                $script:State = 'failed'
                Show-Error "DNS 地址格式无效：$ip"
                Update-UI
                return
            }
        }
    }

    $user = $script:Config.username.Trim()
    if ($LoginCard.Visibility -eq 'Visible' -and -not [string]::IsNullOrWhiteSpace($UserBox.Text)) {
        $user = $UserBox.Text.Trim()
    }
    if ([string]::IsNullOrWhiteSpace($user) -or $user.Length -gt 128 -or $user -match '[\x00-\x1F\x7F"]' -or $user.StartsWith('-')) {
        $script:EditingCred = $true
        $script:State = 'failed'
        Show-Error '请输入有效的 VPN 账号'
        Update-UI
        return
    }
    if ($user -ne $script:Config.username) {
        $script:Config.username = $user
        Save-Config $script:Config
    }

    $plainPwd = $null
    if ($LoginCard.Visibility -eq 'Visible' -and $PassBox.Password.Length -gt 0) {
        $plainPwd = $PassBox.Password
        if (-not (Save-Password $user $plainPwd)) {
            $script:EditingCred = $true
            $script:State = 'failed'
            Show-Error 'DPAPI 加密保存密码失败，请检查本地目录权限'
            Update-UI
            return
        }
        $PassBox.Password = ''
        $script:EditingCred = $false
        Append-Log "密码已通过 Windows DPAPI 加密保存（账号：$user）"
    } else {
        $plainPwd = Load-Password $user
    }

    if ([string]::IsNullOrEmpty($plainPwd)) {
        $script:EditingCred = $true
        $script:State = 'failed'
        Show-Error '请先输入并保存 VPN 密码'
        Update-UI
        return
    }
    if ($plainPwd.Length -gt 4000) {
        $plainPwd = $null
        $script:EditingCred = $true
        $script:State = 'failed'
        Show-Error '密码长度超出限制'
        Update-UI
        return
    }

    $script:IfName = ''
    $script:AssignedIp = ''
    $script:Routes = @()
    $script:ActiveDns = ''
    $script:DnsApplied = $false
    $script:ConnectedAt = $null
    $script:State = 'connecting'
    $ErrorBanner.Visibility = 'Collapsed'
    Update-UI

    [string[]]$argList = @('connect', $gw, '--servercert', $cert, "--user=$user", '--password-stdin', '--gateway-routes')
    Append-Log "开始连接 $gw（账号：$user）…"

    try {
        $script:Runner = New-Object OarLink.ProcessRunner(
            $InodeExe,
            $argList,
            (Split-Path -Parent $InodeExe),
            $plainPwd
        )
        $plainPwd = $null
    } catch {
        $plainPwd = $null
        $script:Runner = $null
        $script:State = 'failed'
        Show-Error "启动内核失败：$($_.Exception.Message)"
        Append-Log "启动内核失败：$($_.Exception.Message)"
        Update-UI
    }
}

function Finish-VpnDisconnect {
    if ($script:StoppingRunner) {
        $line = $null
        while ($script:StoppingRunner.Lines.TryDequeue([ref]$line)) {
            $t = $line.Trim()
            if ($t) { Append-Log $t }
        }
        $script:StoppingRunner.Dispose()
        $script:StoppingRunner = $null
    }
    $script:StopTask = $null

    Cleanup-Routes $script:StopIfName $script:StopRoutes
    $script:StopIfName = ''
    $script:StopRoutes = @()

    if ($script:DnsApplied -or (Test-Path -LiteralPath $DnsBackupFile)) {
        Restore-VpnDns
        $script:DnsApplied = $false
    }

    $script:ConnectedAt = $null
    $script:IfName = ''
    $script:AssignedIp = ''
    $script:Routes = @()
    $script:ActiveDns = ''
    $script:OnOfficeLAN = Test-OfficeLAN
    $script:State = 'disconnected'
    Append-Log '已断开连接'
    Update-UI
}

function Stop-VpnDisconnect {
    if ($script:State -eq 'disconnecting') { return }
    $script:State = 'disconnecting'
    Update-UI
    Append-Log '正在断开连接并恢复路由/DNS…'

    $script:StoppingRunner = $script:Runner
    $script:StopIfName = $script:IfName
    $script:StopRoutes = @($script:Routes)
    $script:Runner = $null

    if ($script:StoppingRunner) {
        $script:StopTask = $script:StoppingRunner.StopAsync(2500, 1500)
    } else {
        Finish-VpnDisconnect
    }
}

function Stop-VpnDisconnectSync {
    $oldRunner = $script:Runner
    $script:Runner = $null
    if (-not $oldRunner -and $script:StoppingRunner) {
        $oldRunner = $script:StoppingRunner
        $script:StoppingRunner = $null
    }
    $ifToClean = if ($script:IfName) { $script:IfName } else { $script:StopIfName }
    $routesToClean = if ($script:Routes.Count -gt 0) { @($script:Routes) } else { @($script:StopRoutes) }

    if ($oldRunner) {
        $oldRunner.StopAndWait(2000, 1000)
        $oldRunner.Dispose()
    }
    Cleanup-Routes $ifToClean $routesToClean
    if ($script:DnsApplied -or (Test-Path -LiteralPath $DnsBackupFile)) {
        Restore-VpnDns
        $script:DnsApplied = $false
    }
}

function Handle-InodeLine([string]$line) {
    $t = $line.Trim()
    if (-not $t) { return }
    Append-Log $t

    if ($t -match 'Gateway offers routes:\s*(.+)$') {
        $script:Routes = @($Matches[1].Split(',') | ForEach-Object { $_.Trim() } | Where-Object { $_ })
    } elseif ($t -match 'Tunnel ready:\s*([^,]+),\s*IP\s+([0-9]+\.[0-9]+\.[0-9]+\.[0-9]+)') {
        $script:IfName = $Matches[1].Trim()
        $script:AssignedIp = $Matches[2].Trim()
        $script:ConnectedAt = Get-Date
        if ($script:Config.autoDNS -and -not $script:DnsApplied) {
            $applied = Apply-VpnDns $script:Config.dnsServers
            if ($applied) {
                $script:ActiveDns = $applied
                $script:DnsApplied = $true
                Append-Log "DNS 已设为：$applied"
            }
        }
        $script:State = 'connected'
        Update-UI
    } elseif ($t -match 'Tunnel lost:|Reconnect failed:') {
        $script:State = 'connecting'
        Update-UI
    } elseif ($t -match 'Reconnected:\s*([^,]+),\s*IP\s+([0-9]+\.[0-9]+\.[0-9]+\.[0-9]+)') {
        $script:IfName = $Matches[1].Trim()
        $script:AssignedIp = $Matches[2].Trim()
        $script:State = 'connected'
        Update-UI
    } elseif ($t -match 'Reconnected:') {
        $script:State = 'connected'
        Update-UI
    }
}

# UI Polling Timer (120ms for async task completion, snappy log/state updates, show-window signal & 1s clock)
$pollTimer = New-Object System.Windows.Threading.DispatcherTimer
$pollTimer.Interval = [TimeSpan]::FromMilliseconds(120)
$pollTimer.Add_Tick({
    if ($script:ShowEvent -and $script:ShowEvent.WaitOne(0)) {
        $window.Show()
        $window.WindowState = 'Normal'
        $window.Activate() | Out-Null
    }

    if ($script:StopTask -and $script:StopTask.IsCompleted) {
        Finish-VpnDisconnect
    }

    if ($script:CertTask -and $script:CertTask.IsCompleted) {
        $hex = ''
        try { $hex = $script:CertTask.Result } catch {}
        $script:CertTask = $null
        $BtnFetchCert.Content = '获取'
        $BtnFetchCert.IsEnabled = $true
        if ($hex -and $hex.Length -eq 64) {
            $CertBox.Text = $hex
            $SettingsErrorText.Foreground = Brush '#34D399'
            $SettingsErrorText.Text = '已获取指纹，请核对后点击保存设置'
            $SettingsErrorText.Visibility = 'Visible'
            Append-Log ("已读取网关证书指纹：" + $hex.Substring(0, 12) + "…")
        } else {
            $script:OnOfficeLAN = Test-OfficeLAN
            $SettingsErrorText.Foreground = Brush '#FCA5A5'
            $SettingsErrorText.Text = if ($script:OnOfficeLAN) { '已在直连网段，无法直探公网口' } else { '读取指纹超时或失败，请检查网络或网关地址' }
            $SettingsErrorText.Visibility = 'Visible'
        }
    }

    if ($script:Runner) {
        $line = $null
        while ($script:Runner.Lines.TryDequeue([ref]$line)) {
            Handle-InodeLine $line
        }

        if ($script:Runner.HasExited -and $script:State -ne 'disconnecting') {
            $script:Runner.DrainWait(250)
            while ($script:Runner.Lines.TryDequeue([ref]$line)) {
                Handle-InodeLine $line
            }
            $code = $script:Runner.ExitCode
            $script:Runner.Dispose()
            $script:Runner = $null

            if ($script:DnsApplied -or (Test-Path -LiteralPath $DnsBackupFile)) {
                Restore-VpnDns
                $script:DnsApplied = $false
            }
            Cleanup-Routes $script:IfName $script:Routes
            $script:ConnectedAt = $null
            $script:IfName = ''
            $script:AssignedIp = ''
            $script:Routes = @()
            $script:ActiveDns = ''

            $joined = ($script:Logs | Select-Object -Last 8) -join ' '
            $msg = '连接失败，请打开日志查看详情'
            if ($joined -match 'authentication failed') { $msg = '账号或密码错误' }
            elseif ($joined -match 'no such host|failed to lookup|11001|不知道这样的主机') { $msg = 'DNS 暂未就绪，请稍后重试' }
            elseif ($joined -match 'deadline has elapsed|timed out|timeout') {
                $script:OnOfficeLAN = Test-OfficeLAN
                $msg = if ($script:OnOfficeLAN) { '已在直连网段，无需连接' } else { '连接网关超时，请检查网络' }
            }
            elseif ($joined -match 'fingerprint mismatch|certificate') { $msg = '网关证书指纹不匹配，请在设置重新获取' }

            $script:State = 'failed'
            Show-Error $msg
            Append-Log "内核退出（代码 $code）"
            Update-UI
        }
    }

    if ($script:State -eq 'connected' -and $script:ConnectedAt) {
        $span = (Get-Date) - $script:ConnectedAt
        if ($span.TotalHours -ge 1) {
            $TimerText.Text = '{0}:{1:D2}:{2:D2}' -f [int][Math]::Floor($span.TotalHours), $span.Minutes, $span.Seconds
        } else {
            $TimerText.Text = '{0:D2}:{1:D2}' -f $span.Minutes, $span.Seconds
        }
    }
})
$pollTimer.Start()

# Button handlers
$PowerBtn.Add_Click({
    if ($script:State -eq 'disconnecting') { return }
    if ($script:State -eq 'connected' -or $script:State -eq 'connecting') { Stop-VpnDisconnect }
    else { Start-VpnConnect }
})
$BtnConfigHint.Add_Click({ Open-SettingsPanel '' })
$BtnSaveConnect.Add_Click({ Start-VpnConnect })
$PassBox.Add_KeyDown({
    if ($_.Key -eq 'Return') { Start-VpnConnect }
})
$UserBox.Add_TextChanged({
    $typed = $UserBox.Text.Trim()
    $has = Has-SavedPassword $typed
    $BtnCancelEdit.Visibility = if ($has) { 'Visible' } else { 'Collapsed' }
})
$BtnEditCred.Add_Click({
    $UserBox.Text = $script:Config.username
    $PassBox.Password = ''
    $script:EditingCred = $true
    Update-UI
})
$BtnCancelEdit.Add_Click({
    $PassBox.Password = ''
    $script:EditingCred = $false
    Update-UI
})
$BtnSettings.Add_Click({ Open-SettingsPanel '' })
$BtnSettingsBack.Add_Click({
    $SettingsPanel.Visibility = 'Collapsed'
    $HomePanel.Visibility = 'Visible'
    Update-UI
})
$BtnSaveSettings.Add_Click({
    $newGw = Normalize-Gateway $GatewayBox.Text
    $newCert = Normalize-Cert $CertBox.Text
    $dnsTokens = Split-DnsTokens $DnsBox.Text
    $SettingsErrorText.Foreground = Brush '#FCA5A5'

    if (-not (Is-ValidGateway $newGw)) {
        $SettingsErrorText.Text = '网关地址必须形如 https://host:port（1–65535）'
        $SettingsErrorText.Visibility = 'Visible'
        return
    }
    if (-not (Is-ValidCert $newCert)) {
        $SettingsErrorText.Text = '证书 SHA-256 指纹必须是 64 位十六进制字符'
        $SettingsErrorText.Visibility = 'Visible'
        return
    }
    foreach ($tip in $dnsTokens) {
        if (-not (Is-ValidIPv4 $tip)) {
            $SettingsErrorText.Text = "DNS IP 格式无效：$tip"
            $SettingsErrorText.Visibility = 'Visible'
            return
        }
    }

    $GatewayBox.Text = $newGw
    $CertBox.Text = $newCert
    $canonicalDns = ($dnsTokens -join ',')
    $DnsBox.Text = $canonicalDns

    $script:Config.autoDNS = [bool]$ChkAutoDns.IsChecked
    $script:Config.dnsServers = $canonicalDns
    $script:Config.gateway = $newGw
    $script:Config.serverCert = $newCert
    $script:Config.directLanPrefix = $LanPrefixBox.Text.Trim()
    Save-Config $script:Config
    $script:OnOfficeLAN = Test-OfficeLAN
    $SettingsErrorText.Visibility = 'Collapsed'
    Append-Log '设置已保存'
    $SettingsPanel.Visibility = 'Collapsed'
    $HomePanel.Visibility = 'Visible'
    Update-UI
})
$BtnFetchCert.Add_Click({
    if ($script:CertTask) { return }
    $gw = Normalize-Gateway $GatewayBox.Text
    $SettingsErrorText.Foreground = Brush '#FCA5A5'
    if (-not (Is-ValidGateway $gw)) {
        $SettingsErrorText.Text = '请先填写有效的 https:// 网关地址'
        $SettingsErrorText.Visibility = 'Visible'
        return
    }
    $GatewayBox.Text = $gw
    $uri = [Uri]$gw
    $port = if ($uri.IsDefaultPort) { 443 } else { $uri.Port }
    $SettingsErrorText.Visibility = 'Collapsed'
    $BtnFetchCert.Content = '…'
    $BtnFetchCert.IsEnabled = $false
    $script:CertTask = [OarLink.CertProbe]::FetchSha256Async($uri.Host, $port, 6000)
})
$BtnResetDefault.Add_Click({
    $GatewayBox.Text = $DefaultGateway
    $CertBox.Text = $DefaultCert
    $DnsBox.Text = $DefaultDNS
    $ChkAutoDns.IsChecked = [bool]($DefaultDNS -ne '')
    $LanPrefixBox.Text = ''
    $SettingsErrorText.Visibility = 'Collapsed'
})
$BtnClearPwd.Add_Click({
    Clear-SavedPassword $script:Config.username
    $PassBox.Password = ''
    $script:EditingCred = $true
    Append-Log '已清除本地保存的密码'
    $SettingsPanel.Visibility = 'Collapsed'
    $HomePanel.Visibility = 'Visible'
    Update-UI
})
$BtnLogs.Add_Click({
    $LogTextBox.Text = ($script:Logs -join "`r`n")
    $LogTextBox.ScrollToEnd()
    $HomePanel.Visibility = 'Collapsed'
    $SettingsPanel.Visibility = 'Collapsed'
    $LogsPanel.Visibility = 'Visible'
})
$BtnLogsBack.Add_Click({
    $LogsPanel.Visibility = 'Collapsed'
    $HomePanel.Visibility = 'Visible'
})
$BtnCopyLogs.Add_Click({
    try {
        $txt = ($script:Logs -join "`r`n")
        if (-not [string]::IsNullOrEmpty($txt)) {
            [System.Windows.Forms.Clipboard]::SetDataObject($txt, $true, 5, 50)
        }
    } catch {}
})

# Windows System Tray Icon (NotifyIcon)
$tray = New-Object System.Windows.Forms.NotifyIcon
$script:Tray = $tray
$tray.Text = 'OarLink - 未连接'
if (Test-Path -LiteralPath $IconPath) {
    $tray.Icon = New-Object System.Drawing.Icon($IconPath)
} else {
    $tray.Icon = [System.Drawing.SystemIcons]::Shield
}
$tray.Visible = $true

$menu = New-Object System.Windows.Forms.ContextMenuStrip
$itemShow = $menu.Items.Add('打开主界面')
$itemConnect = $menu.Items.Add('一键连接')
$itemDisconnect = $menu.Items.Add('断开连接')
[void]$menu.Items.Add('-')
$itemExit = $menu.Items.Add('退出（并断开还原 DNS）')
$tray.ContextMenuStrip = $menu

$showAction = {
    $window.Show()
    $window.WindowState = 'Normal'
    $window.Activate() | Out-Null
}
$itemShow.Add_Click($showAction)
$tray.Add_DoubleClick($showAction)
$itemConnect.Add_Click({ & $showAction; Start-VpnConnect })
$itemDisconnect.Add_Click({ Stop-VpnDisconnect })
$itemExit.Add_Click({
    $script:IsExiting = $true
    $window.Close()
})

# Ensure Windows Shutdown / Logoff is NEVER blocked by tray minimize and always restores DNS cleanly
$sessionEndingHandler = [Microsoft.Win32.SessionEndingEventHandler]{
    param($s, $e)
    $script:IsExiting = $true
    Stop-VpnDisconnectSync
}
[Microsoft.Win32.SystemEvents]::add_SessionEnding($sessionEndingHandler)

# Minimize to tray on manual window close unless explicitly exiting or Windows is shutting down
$window.Add_Closing({
    param($s, $e)
    if (-not $script:IsExiting) {
        $e.Cancel = $true
        $PassBox.Password = ''
        $window.Hide()
        $tray.ShowBalloonTip(1800, 'OarLink', '已最小化到右下角系统托盘，双击图标可重新打开。', [System.Windows.Forms.ToolTipIcon]::Info)
    } else {
        $pollTimer.Stop()
        if ($script:Runner -or $script:StoppingRunner -or $script:DnsApplied -or (Test-Path -LiteralPath $DnsBackupFile)) {
            Stop-VpnDisconnectSync
        }
        $tray.Visible = $false
        $tray.Dispose()
    }
})

# Sweep any orphaned kernel process from a prior crash, then auto-heal stale DNS backup
Stop-OrphanInode
if (Test-Path -LiteralPath $DnsBackupFile) {
    Append-Log '检测到上次异常退出残留的 DNS 备份，正在自动恢复…'
    Restore-VpnDns
}

# Initial populate
$UserBox.Text = $script:Config.username
Update-UI
Append-Log 'OarLink Windows 版已就绪 (v1.1.4)'

try {
    [void]$window.ShowDialog()
} finally {
    try { [Microsoft.Win32.SystemEvents]::remove_SessionEnding($sessionEndingHandler) } catch {}
    try { if ($script:ShowEvent) { $script:ShowEvent.Dispose() } } catch {}
    try { $script:Mutex.ReleaseMutex() } catch {}
    try { $script:Mutex.Dispose() } catch {}
}
