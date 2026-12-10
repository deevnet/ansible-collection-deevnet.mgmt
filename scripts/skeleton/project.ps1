# Your project, from Windows PowerShell 5.1 or 7: the Makefile's targets, for a
# computer with no make, bash or python. `.\project.ps1 help` shows where each
# part runs. On macOS, Linux and WSL2, use the Makefile. Keep the two alike.
#
#   powershell -ExecutionPolicy Bypass -File project.ps1 <command> [-Device pico-1] [-Backend you@bench1.local] [-Arch arm64]
#
# Plain ASCII on purpose: Windows PowerShell 5.1 reads a script with no BOM
# as the local code page.

param(
  [Parameter(Position = 0)][string]$Command = 'help',
  [string]$Device = 'pico-1',
  [string]$Backend = '',
  [string]$Arch = '',
  [string]$App = 'my-app',
  [string]$Engine = 'podman'
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version 2
Set-Location $PSScriptRoot

# The site's backend workload is x86-64; a Raspberry Pi at home is arm64.
if (-not $Arch) { if ($Backend) { $Arch = 'arm64' } else { $Arch = 'amd64' } }

# This tenant's name, from infra\terraform.tfvars.
$Tenant = ''
if (Test-Path infra\terraform.tfvars) {
  foreach ($line in Get-Content infra\terraform.tfvars) {
    if ($line -match '^tenant_name *= *"(.*)"') { $Tenant = $Matches[1] }
  }
}

function Fail([string[]]$Lines) {
  foreach ($l in $Lines) { [Console]::Error.WriteLine($l) }
  exit 2
}

function Run {
  $exe, $rest = $args
  & $exe @rest
  if ($LASTEXITCODE -ne 0) { exit $LASTEXITCODE }
}

# terraform in infra\, with the state store's credentials once state-backend
# has written them. Returns its output as one string.
function TfOutput([string[]]$OutArgs) {
  if (Test-Path infra\.backend.env) {
    foreach ($line in Get-Content infra\.backend.env) {
      if ($line -match '^\s*([A-Za-z_][A-Za-z0-9_]*)=(.*)$') {
        Set-Item -Path ("env:" + $Matches[1]) -Value $Matches[2].TrimEnd("`r")
      }
    }
  }
  $out = & terraform -chdir=infra output @OutArgs
  if ($LASTEXITCODE -ne 0) { exit $LASTEXITCODE }
  return ($out -join "`n")
}

# UTF-8 without a BOM and LF endings: what Linux and MicroPython read.
function Write-Plain([string]$Path, [string]$Text) {
  [IO.File]::WriteAllText((Join-Path $PSScriptRoot $Path), $Text.Replace("`r`n", "`n").TrimEnd("`n") + "`n")
}

function BackendHost {
  if ($Backend) { return $Backend }
  $b = TfOutput @('-json', 'backend') | ConvertFrom-Json
  if (-not $b) {
    Fail @('Your tenant has no backend workload: set backend_workload = true in infra\ and .\project.ps1 tenant, or give -Backend.')
  }
  return ($b.login -split ' ')[-1]
}

function Show-Help {
  $t = if ($Tenant) { $Tenant } else { '<none: no tenant_name in infra\terraform.tfvars>' }
  $n = if ($Tenant) { $Tenant } else { '<tenant>' }
  Write-Output "Project for Deevnet tenant $t"
  Write-Output ''
  Write-Output 'Where each part runs:'
  Write-Output '  firmware\  your device (a Pico W here), on your tenant''s Wi-Fi, talking to the broker'
  Write-Output '  app\       your tenant''s backend workload at the site, a VM that is yours:'
  Write-Output "             backend.$n.mobile.deevnet.net"
  Write-Output '             (later a Pi or server of your own: see Take It Home in the guide)'
  Write-Output '  infra\     the Deevnet API: declares your tenant, its Wi-Fi, broker accounts and backend'
  Write-Output ''
  Write-Output '  .\project.ps1 tenant                 terraform apply in infra\ (needs DEEVNET_API_TOKEN)'
  Write-Output '  .\project.ps1 flash [-Device pico-1] put firmware\ on the Pico W plugged in here, with its'
  Write-Output '                                       Wi-Fi and broker login from your tenant'
  Write-Output "  .\project.ps1 app                    build app\ as a container image ($App, linux/$Arch)"
  Write-Output '  .\project.ps1 run                    run the app here, on your computer, against the site'
  Write-Output '  .\project.ps1 deploy                 the app onto your backend workload at the site, under systemd'
  Write-Output '  .\project.ps1 deploy -Backend you@bench1.local'
  Write-Output '                                       the same, onto a backend of your own (arm64 by default)'
  Write-Output '  .\project.ps1 logs [-Backend ...]    follow the app''s output on the backend'
  Write-Output ''
  Write-Output 'Each step by hand: https://deevnet.github.io/deevnet-docs/docs/runbook/tenant/'
}

function Write-FirmwareConfig {
  $flash = TfOutput @('-json', 'flash') | ConvertFrom-Json
  $acct = $flash.mqtt.PSObject.Properties[$Device]
  if (-not $acct) {
    $have = ($flash.mqtt.PSObject.Properties | ForEach-Object { $_.Name }) -join ', '
    Fail @("No device '$Device' in your tenant; it has: $have.", 'Pick one with -Device, or add yours to devices in infra\ and .\project.ps1 tenant.')
  }
  $q = { param($s) "'" + ($s -replace '\\', '\\' -replace "'", "\'") + "'" }
  Write-Plain 'firmware\secrets.py' (@(
    '# Written by `make flash` from your tenant. Secret: keep it out of git.',
    "TENANT = $(& $q $Tenant)",
    "DEVICE = $(& $q $Device)",
    "SSID = $(& $q $flash.wifi.ssid)",
    "PSK = $(& $q $flash.wifi.psk)",
    "USER = $(& $q $acct.Value.user)",
    "PASS = $(& $q $acct.Value.pass)",
    "BROKER = 'mqtt.mobile.deevnet.net'"
  ) -join "`n")
  $pem = Get-Content -Raw infra\deevnet-root-ca.pem
  $b64 = ($pem -replace '-----[^-]+-----', '') -replace '\s', ''
  [IO.File]::WriteAllBytes((Join-Path $PSScriptRoot 'firmware\deevnet-root-ca.der'), [Convert]::FromBase64String($b64))
  Write-Output "firmware: secrets.py for $Device on $($flash.wifi.ssid), and deevnet-root-ca.der"
}

function Build-App { Run $Engine build --platform "linux/$Arch" -t $App app }

function Write-KitEnv { Write-Plain '.kit.env' (TfOutput @('-raw', 'kit_env')) }

switch ($Command) {
  'help'   { Show-Help }
  'tenant' { & (Join-Path $PSScriptRoot 'infra\tenant.ps1') apply; exit $LASTEXITCODE }
  'flash'  {
    Write-FirmwareConfig
    Run mpremote mip install umqtt.simple
    Run mpremote cp firmware\deevnet-root-ca.der firmware\secrets.py firmware\main.py :
    Run mpremote reset
  }
  'app'    { Build-App }
  'run'    {
    Build-App
    Write-KitEnv
    try {
      & $Engine run --rm -it --name $App --env-file .kit.env -e MQTT_CA_FILE=/kit/deevnet-root-ca.pem `
        -v "$((Resolve-Path infra\deevnet-root-ca.pem).Path):/kit/deevnet-root-ca.pem:ro" $App
    } finally { Remove-Item -Force .kit.env -ErrorAction SilentlyContinue }
  }
  'logs'   { $h = BackendHost; & ssh $h sudo journalctl -u $App -f }
  'deploy' {
    Build-App
    $h = BackendHost
    Write-Output "deploy: $App to $h"
    # Windows PowerShell's pipe re-encodes bytes: the image goes as a file.
    Run $Engine save -o "$App.tar" $App
    try {
      Run scp -q "$App.tar" "${h}:"
      Run ssh $h "sudo podman load -i $App.tar && rm $App.tar"
    } finally { Remove-Item -Force "$App.tar" -ErrorAction SilentlyContinue }
    if ($Backend) {
      & ssh $h systemctl cat $App 2>$null | Out-Null
      if ($LASTEXITCODE -ne 0) {
        Fail @("deploy: the image is on $h. The first time, set up its settings and unit there:",
               '  see Take It Home, Move Your Tenant, "Run your app", in the guide')
      }
      Run ssh $h sudo systemctl restart $App
      Write-Output "deploy: $App restarted on $h; .\project.ps1 logs -Backend $h follows it"
      exit 0
    }
    Write-KitEnv
    Write-Plain "$App.service" (@(
      '[Unit]',
      "Description=$App (container)",
      'Wants=network-online.target',
      'After=network-online.target',
      '',
      '[Service]',
      "ExecStartPre=-/usr/bin/podman rm -f $App",
      "ExecStart=/usr/bin/podman run --rm --name $App --network host \",
      "  --env-file /opt/$App/kit.env \",
      "  -v /opt/$App/deevnet-root-ca.pem:/kit/deevnet-root-ca.pem:ro -e MQTT_CA_FILE=/kit/deevnet-root-ca.pem \",
      "  localhost/${App}:latest",
      "ExecStop=/usr/bin/podman stop -t 10 $App",
      'Restart=on-failure',
      'RestartSec=10',
      '',
      '[Install]',
      'WantedBy=multi-user.target'
    ) -join "`n")
    try {
      Run scp -q .kit.env "${h}:kit.env"
      Run scp -q infra\deevnet-root-ca.pem "${h}:deevnet-root-ca.pem"
      Run scp -q "$App.service" "${h}:$App.service"
    } finally { Remove-Item -Force .kit.env, "$App.service" -ErrorAction SilentlyContinue }
    Run ssh $h ("sudo install -d -m 0755 /opt/$App && sudo install -m 0600 kit.env /opt/$App/ && " +
                "sudo install -m 0644 deevnet-root-ca.pem /opt/$App/ && sudo install -m 0644 $App.service /etc/systemd/system/ && " +
                "rm kit.env deevnet-root-ca.pem $App.service && " +
                "sudo systemctl daemon-reload && sudo systemctl enable -q $App && sudo systemctl restart $App")
    Write-Output "deploy: $App running on $h; .\project.ps1 logs follows it"
  }
  default  { Fail @("Unknown command '$Command'.", 'Try: .\project.ps1 help') }
}
