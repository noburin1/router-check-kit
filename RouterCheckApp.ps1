# RouterCheckApp.ps1 - ルーター入り口検査（ソフト版 v1.0）
# 自分のPCから、自分のルーターに開いてはいけない入り口が無いか調べます（読み取り専用）。
# 外部への通信はしません（相手は自宅LAN内のルーターだけです）。

$ErrorActionPreference = 'SilentlyContinue'
$OutputEncoding = [System.Text.Encoding]::UTF8

# ===== 検査ロジック（検証済みの手順をそのまま使用） =====
$script:Report = New-Object System.Collections.Generic.List[string]
$script:BaseDir = if ($PSScriptRoot) { $PSScriptRoot } else { Split-Path ([System.Diagnostics.Process]::GetCurrentProcess().MainModule.FileName) }
function Add-Report($line) { $script:Report.Add($line) | Out-Null }

$script:Makers = @(
    @{ Name = 'バッファロー'; Url = 'https://www.buffalo.jp/support/'; Prefix = @('WSR','WXR','WHR','WZR','WCR') },
    @{ Name = 'エレコム'; Url = 'https://www.elecom.co.jp/support/'; Prefix = @('WRC','WMC','WAB') },
    @{ Name = 'NEC (Aterm)'; Url = 'https://www.aterm.jp/support/'; Prefix = @('WG','WX','PA-','WF','WR') },
    @{ Name = 'アイ・オー・データ'; Url = 'https://www.iodata.jp/support/'; Prefix = @('WN-','WN') },
    @{ Name = 'TP-Link'; Url = 'https://www.tp-link.com/jp/support/'; Prefix = @('Archer','Deco','TL-') },
    @{ Name = 'ASUS'; Url = 'https://www.asus.com/jp/support/'; Prefix = @('RT-AX','RT-AC','TUF','ROG') },
    @{ Name = 'NETGEAR'; Url = 'https://www.netgear.com/jp/support/'; Prefix = @('RAX','R6','R7','Orbi','RBK') },
    @{ Name = 'ヤマハ'; Url = 'https://network.yamaha.com/support/'; Prefix = @('RTX','NVR','WLX','YSL') }
)
function Get-MakerGuess($model) {
    foreach ($m in $script:Makers) {
        foreach ($p in $m.Prefix) { if ($model -like "$p*") { return $m } }
    }
    return $null
}

function Test-TunnelName($name) {
    if (-not $name) { return $false }
    return ($name -match 'VPN|TAP|Wintun|Tailscale|WireGuard|OpenVPN|Proton|Tunnel|トンネル')
}

function Get-GatewayAndDns {
    $gw = $null; $dns = @(); $gwAdapter = ''
    $cfgList = Get-NetIPConfiguration | Where-Object { $_.NetAdapter.Status -eq 'Up' -and $_.IPv4DefaultGateway }
    if ($cfgList) {
        $first = $cfgList | Select-Object -First 1
        $gw = $first.IPv4DefaultGateway.NextHop
        $gwAdapter = ("{0} {1}" -f $first.InterfaceAlias, $first.NetAdapter.InterfaceDescription)
        foreach ($c in $cfgList) {
            foreach ($s in $c.DNSServer.ServerAddresses) { if ($s -match '^\d+\.\d+\.\d+\.\d+$') { $dns += $s } }
        }
    }
    if (-not $dns) {
        $inDns = $false
        foreach ($line in (ipconfig /all | Out-String) -split "`n") {
            if ($line -match 'DNS') {
                $inDns = $true
                foreach ($m in [regex]::Matches($line, '\d+\.\d+\.\d+\.\d+')) { $dns += $m.Value }
            } elseif ($inDns -and $line -match '^\s+(\d+\.\d+\.\d+\.\d+)\s*$') {
                $dns += $Matches[1]
            } elseif ($line -match '\S') {
                if ($line -notmatch '^\s') { $inDns = $false }
            }
        }
    }
    if (-not $gw) {
        $ipcfg = ipconfig | Out-String
        if ($ipcfg -match '(?:デフォルト ゲートウェイ|Default Gateway)[ .:]*(\d+\.\d+\.\d+\.\d+)') { $gw = $Matches[1] }
    }
    return @{ Gateway = $gw; Dns = ($dns | Select-Object -Unique); Adapter = $gwAdapter }
}

function Test-Port($ip, $port) {
    $client = New-Object System.Net.Sockets.TcpClient
    $open = $false
    try {
        $iar = $client.BeginConnect($ip, $port, $null, $null)
        if ($iar.AsyncWaitHandle.WaitOne(800, $false)) { $client.EndConnect($iar); $open = $client.Connected }
    } catch { $open = $false }
    $client.Close()
    return $open
}

$script:Ports = @(
    @{ Port = 23;    Name = 'telnet';      Danger = 'アウト'; Why = '暗号化なしの管理入り口で、中古機器の事例ではパスワード無しで管理者に入れる状態でした。次にすること: 使い続けないでください。メーカー公式ファームウェアでの上書き初期化か、買い替えが確実です' },
    @{ Port = 22;    Name = 'SSH';         Danger = '注意';   Why = '管理用の入り口です。自分で使っている場合だけ正常です。次にすること: 有効にした覚えが無ければ、管理画面で SSH（リモート管理）を無効にしてください' },
    @{ Port = 53;    Name = 'DNS中継';     Danger = '情報';   Why = 'ルーターがDNSを中継する標準的な動作です' },
    @{ Port = 80;    Name = '管理画面(http)';  Danger = '情報'; Why = '管理画面です。自宅内からだけ開くのが前提です（外から開く設定はチェックリストで確認）' },
    @{ Port = 443;   Name = '管理画面(https)'; Danger = '情報'; Why = '管理画面です。自宅内からだけ開くのが前提です' },
    @{ Port = 7547;  Name = 'TR-069';      Danger = '注意';   Why = 'プロバイダが機器を管理するための入り口です。開いている機種がありますが、過去に悪用の対象になりました。次にすること: プロバイダの貸与品ならそのままで問題ありません（提供元が管理しています）。自分で買った機種なら、管理画面でリモート管理（TR-069）を無効にしてください' },
    @{ Port = 8000;  Name = '不明(8000)';   Danger = '注意';   Why = '通常の家庭用ルーターでは開いていません。中古機器の事例では試験用の入り口が開いたままになっていました。次にすること: 「チェックリストを開く」の項目（ポート転送・DMZ・リモート管理）を確認してください' },
    @{ Port = 8080;  Name = '管理画面(代替)'; Danger = '注意'; Why = '代替の管理画面ポートです。次にすること: ブラウザで http://ルーターの住所:8080 を開いて、ルーターの管理画面（認証画面）が出れば機種の仕様です。その場合、管理画面の設定で外部（インターネット側）から設定画面に入れる設定がオフか確認してください' },
    @{ Port = 8443;  Name = '管理画面(代替https)'; Danger = '注意'; Why = '代替の管理画面ポートです。次にすること: ブラウザで https://ルーターの住所:8443 を開いて、ルーターの管理画面が出れば機種の仕様です。出なければ「チェックリストを開く」の項目を確認してください' },
    @{ Port = 10240; Name = '不明(10240)'; Danger = '注意';   Why = '通常の家庭用ルーターでは開いていません。中古機器の事例で開いていた入り口です。次にすること: 「チェックリストを開く」の項目（ポート転送・DMZ・リモート管理）を確認してください' },
    @{ Port = 17171; Name = '不明(17171)'; Danger = '注意';   Why = '通常の家庭用ルーターでは開いていません。中古機器の事例で開いていた入り口です。次にすること: 「チェックリストを開く」の項目（ポート転送・DMZ・リモート管理）を確認してください' }
)

# 検査本体。結果は @{Item; Verdict; Reason} の配列で返す。$onStage は進捗表示用のコールバック。
function Invoke-RouterCheck($onStage) {
    $results = @()
    $script:Report.Clear()
    Add-Report ("ルーター入り口検査レポート  {0}" -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'))
    if ($onStage) { & $onStage 'ルーターの住所を調べています…' }
    $net = Get-GatewayAndDns
    $gw = $net.Gateway
    if (-not $gw) {
        $results += @{ Item = 'ルーターの住所'; Verdict = '不明'; Reason = 'ルーターの住所（デフォルトゲートウェイ）が分かりませんでした。ネットに接続してから実行してください' }
        Add-Report 'ゲートウェイ: 取得できず'
        return $results
    }
    if (Test-TunnelName $net.Adapter) {
        $results += @{ Item = 'VPN（トンネル）接続中です'; Verdict = '注意'; Reason = '今の接続は VPN 等のトンネル経由です。この状態で検査すると、相手が自宅のルーターではなくトンネルの先になってしまい、正しく調べられません。VPN を切ってから、もう一度検査してください' }
        Add-Report 'VPN/トンネル経由のため検査を中止'
        return $results
    }
    $results += @{ Item = ("ルーター: {0}" -f $gw); Verdict = '情報'; Reason = '検査の相手はこのルーターです' }
    Add-Report ("ルーター（ゲートウェイ）: {0}" -f $gw)

    if ($onStage) { & $onStage 'DNS の宛先を調べています…' }
    $knownPublicDns = @('8.8.8.8','8.8.4.4','1.1.1.1','1.0.0.1','9.9.9.9','208.67.222.222','208.67.220.220','203.141.128.33','203.141.128.35')
    if (-not $net.Dns) {
        $results += @{ Item = 'DNS の宛先'; Verdict = '不明'; Reason = 'DNS の宛先が取得できませんでした（この項目は判定できません）' }
        Add-Report 'DNS: 取得できず'
    }
    foreach ($d in $net.Dns) {
        if ($d -eq $gw) {
            $results += @{ Item = ("DNS: {0}" -f $d); Verdict = 'OK'; Reason = '宛先がルーター自身なので標準的な構成です。通常はこの形で問題ありません' }
            Add-Report "[OK] DNS はルーター経由 ($d)"
        } elseif ($knownPublicDns -contains $d) {
            $results += @{ Item = ("DNS: {0}" -f $d); Verdict = 'OK'; Reason = '広く使われている有名な公開DNSです。自分で設定した覚えがあるなら問題ありません。覚えが無い場合は、誰が設定したか確認してください' }
            Add-Report "[OK] DNS は有名な公開DNS ($d)"
        } else {
            $results += @{ Item = ("DNS: {0}" -f $d); Verdict = '注意'; Reason = 'ルーターでも有名な公開DNSでもありません。DNS をすり替えられると、銀行等の本物そっくりの偽サイトへ誘導される事があります。設定した覚えが無ければ、ルーターの管理画面で DNS 設定を確認してください' }
            Add-Report "[注意] DNS の宛先に見覚えのない住所: $d"
        }
    }

    if ($onStage) { & $onStage 'ルーターの入り口を調べています（少し時間がかかります）…' }
    foreach ($p in $script:Ports) {
        $open = Test-Port $gw $p.Port
        if ($open) {
            $results += @{ Item = ("{0}番（{1}）が開いています" -f $p.Port, $p.Name); Verdict = $p.Danger; Reason = $p.Why }
            Add-Report ("開いています: {0}番（{1}） 判定:{2}" -f $p.Port, $p.Name, $p.Danger)
        } else {
            Add-Report ("閉じています: {0}番（{1}）" -f $p.Port, $p.Name)
        }
        if ($onStage) { & $onStage ("ルーターの入り口を調べています… {0}番まで確認" -f $p.Port) }
    }
    $closedCount = $script:Ports.Count - ($results | Where-Object { $_.Item -match 'が開いています' }).Count
    $results += @{ Item = '閉じていた入り口'; Verdict = '情報'; Reason = ("{0} 種類の入り口は閉じていました（詳細はレポートに保存されます）" -f $closedCount) }

    if ($onStage) { & $onStage 'このPCのトンネル接続を調べています…' }
    $tsProc = Get-Process -Name 'tailscaled', 'tailscale-ipn'
    $tsExe = Test-Path 'C:\Program Files\Tailscale\tailscale.exe'
    if ($tsProc) {
        $results += @{ Item = 'このPCの Tailscale'; Verdict = '情報'; Reason = 'このPCで Tailscale が動作しています（ルーターではなくPC自身の状態です）。心当たりのある自分の物なら問題ありません。Tailscale の管理画面で、見覚えのない機器が登録されていないかも併せて確認してください' }
        Add-Report 'Tailscale: 動作中'
    } elseif ($tsExe) {
        $results += @{ Item = 'このPCの Tailscale'; Verdict = '情報'; Reason = 'このPCに Tailscale が入っています（動作は未確認）。心当たりのある自分の物なら問題ありません' }
        Add-Report 'Tailscale: インストールあり'
    } else {
        Add-Report 'Tailscale: なし'
    }
    Add-Report '検査終了（ファームウェア自体の仕掛けはこの検査では見つけられません）'
    return $results
}

function Save-Report($path) {
    $script:Report | Out-File -FilePath $path -Encoding UTF8
}

# ===== 自己テスト（画面なしで検査ロジックだけを実行し、レポートを保存する） =====
if ($env:ROUTERCHECK_SELFTEST -eq '1') {
    $r = Invoke-RouterCheck $null
    foreach ($row in $r) { Write-Output ("[{0}] {1} :: {2}" -f $row.Verdict, $row.Item, $row.Reason) }
    $p = Join-Path $script:BaseDir ("router-check-report-{0}.txt" -f (Get-Date -Format 'yyyyMMdd-HHmmss'))
    Save-Report $p
    Write-Output ("REPORT: {0}" -f $p)
    return
} else {
# ===== 画面 =====
Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing

$form = New-Object System.Windows.Forms.Form
$form.Text = 'ルーター入り口検査 v1.0'
$form.Size = New-Object System.Drawing.Size(1020, 700)
$form.MinimumSize = New-Object System.Drawing.Size(880, 580)
$form.StartPosition = 'CenterScreen'
$form.Font = New-Object System.Drawing.Font('Meiryo UI', 10)

$lblInfo = New-Object System.Windows.Forms.Label
$lblInfo.Text = "自宅のルーターに、開いてはいけない入り口が無いか調べます（読み取り専用）。`r`n外部への通信はしません。相手は自宅のルーターだけです。"
$lblInfo.Location = New-Object System.Drawing.Point(12, 10)
$lblInfo.Size = New-Object System.Drawing.Size(980, 36)
$lblInfo.Anchor = 'Top,Left,Right'
$form.Controls.Add($lblInfo)

$btnRun = New-Object System.Windows.Forms.Button
$btnRun.Text = '検査する'
$btnRun.Location = New-Object System.Drawing.Point(12, 52)
$btnRun.Size = New-Object System.Drawing.Size(160, 40)
$btnRun.Font = New-Object System.Drawing.Font('Meiryo UI', 12, [System.Drawing.FontStyle]::Bold)
$form.Controls.Add($btnRun)

$lblStatus = New-Object System.Windows.Forms.Label
$lblStatus.Text = 'まだ検査していません。'
$lblStatus.Location = New-Object System.Drawing.Point(184, 56)
$lblStatus.Size = New-Object System.Drawing.Size(800, 36)
$lblStatus.Anchor = 'Top,Left,Right'
$form.Controls.Add($lblStatus)

$list = New-Object System.Windows.Forms.ListView
$list.View = 'Details'
$list.FullRowSelect = $true
$list.GridLines = $true
$list.Location = New-Object System.Drawing.Point(12, 104)
$list.Size = New-Object System.Drawing.Size(980, 330)
$list.Anchor = 'Top,Left,Right,Bottom'
[void]$list.Columns.Add('項目', 300)
[void]$list.Columns.Add('判定', 70)
[void]$list.Columns.Add('理由・意味', 590)
$form.Controls.Add($list)

$lblModel = New-Object System.Windows.Forms.Label
$lblModel.Text = 'ルーターの型番（裏のシール）:'
$lblModel.Location = New-Object System.Drawing.Point(12, 452)
$lblModel.Anchor = 'Bottom,Left'
$lblModel.Size = New-Object System.Drawing.Size(190, 24)
$form.Controls.Add($lblModel)

$txtModel = New-Object System.Windows.Forms.TextBox
$txtModel.Location = New-Object System.Drawing.Point(204, 450)
$txtModel.Anchor = 'Bottom,Left'
$txtModel.Size = New-Object System.Drawing.Size(200, 24)
$form.Controls.Add($txtModel)

$lblMaker = New-Object System.Windows.Forms.Label
$lblMaker.Text = ''
$lblMaker.Location = New-Object System.Drawing.Point(412, 452)
$lblMaker.Anchor = 'Bottom,Left'
$lblMaker.Size = New-Object System.Drawing.Size(160, 24)
$form.Controls.Add($lblMaker)

$btnSite = New-Object System.Windows.Forms.Button
$btnSite.Text = 'メーカー公式ページを開く'
$btnSite.Location = New-Object System.Drawing.Point(700, 446)
$btnSite.Size = New-Object System.Drawing.Size(220, 32)
$btnSite.Anchor = 'Bottom,Right'
$btnSite.Enabled = $false
$form.Controls.Add($btnSite)

$lblFw = New-Object System.Windows.Forms.Label
$lblFw.Text = '型番を入れるとメーカーを推定します。公式ページで最新ファームウェアの版数を見て、管理画面の版数と比べてください。新しければ公式ページから更新します。'
$lblFw.Location = New-Object System.Drawing.Point(12, 484)
$lblFw.Size = New-Object System.Drawing.Size(980, 36)
$lblFw.Anchor = 'Bottom,Left,Right'
$form.Controls.Add($lblFw)

$btnSave = New-Object System.Windows.Forms.Button
$btnSave.Text = 'レポートを保存'
$btnSave.Location = New-Object System.Drawing.Point(12, 532)
$btnSave.Anchor = 'Bottom,Left'
$btnSave.Size = New-Object System.Drawing.Size(150, 36)
$btnSave.Enabled = $false
$form.Controls.Add($btnSave)

$btnCheck = New-Object System.Windows.Forms.Button
$btnCheck.Text = 'チェックリストを開く'
$btnCheck.Location = New-Object System.Drawing.Point(174, 532)
$btnCheck.Anchor = 'Bottom,Left'
$btnCheck.Size = New-Object System.Drawing.Size(170, 36)
$form.Controls.Add($btnCheck)

$btnClose = New-Object System.Windows.Forms.Button
$btnClose.Text = '閉じる'
$btnClose.Location = New-Object System.Drawing.Point(880, 532)
$btnClose.Anchor = 'Bottom,Right'
$btnClose.Size = New-Object System.Drawing.Size(112, 36)
$form.Controls.Add($btnClose)

$script:CurrentMaker = $null
$txtModel.Add_TextChanged({
    $m = $txtModel.Text.Trim()
    $script:CurrentMaker = $null
    if ($m) {
        $g = Get-MakerGuess $m
        if ($g) { $lblMaker.Text = ("メーカー: {0}" -f $g.Name); $script:CurrentMaker = $g }
        else { $lblMaker.Text = 'メーカー: 不明' }
    } else { $lblMaker.Text = '' }
    $btnSite.Enabled = ($null -ne $script:CurrentMaker)
})
$btnSite.Add_Click({
    if ($script:CurrentMaker) {
        Add-Report ("型番: {0} / メーカー: {1} / 公式: {2}" -f $txtModel.Text.Trim(), $script:CurrentMaker.Name, $script:CurrentMaker.Url)
        Start-Process $script:CurrentMaker.Url
    }
})
$btnRun.Add_Click({
    $btnRun.Enabled = $false
    $list.Items.Clear()
    $stage = {
        param($s)
        $lblStatus.Text = $s
        [System.Windows.Forms.Application]::DoEvents()
    }
    $results = Invoke-RouterCheck $stage
    foreach ($row in $results) {
        $item = New-Object System.Windows.Forms.ListViewItem($row.Item)
        [void]$item.SubItems.Add($row.Verdict)
        [void]$item.SubItems.Add($row.Reason)
        switch ($row.Verdict) {
            'アウト' { $item.ForeColor = [System.Drawing.Color]::Red }
            '注意' { $item.ForeColor = [System.Drawing.Color]::DarkOrange }
            'OK' { $item.ForeColor = [System.Drawing.Color]::Green }
            default { $item.ForeColor = [System.Drawing.Color]::Black }
        }
        [void]$list.Items.Add($item)
    }
    $lblStatus.Text = '検査が終わりました。この検査で分かるのは「入り口が開いているか」までです。ファームウェア自体の仕掛けは見つけられません。'
    $btnSave.Enabled = $true
    $btnRun.Enabled = $true
})
$btnSave.Add_Click({
    $dlg = New-Object System.Windows.Forms.SaveFileDialog
    $dlg.Filter = 'テキストファイル (*.txt)|*.txt'
    $dlg.FileName = ("router-check-report-{0}.txt" -f (Get-Date -Format 'yyyyMMdd-HHmmss'))
    $dlg.InitialDirectory = $script:BaseDir
    if ($dlg.ShowDialog() -eq 'OK') {
        Save-Report $dlg.FileName
        $lblStatus.Text = ("レポートを保存しました: {0}" -f $dlg.FileName)
    }
})
$btnCheck.Add_Click({
    $cl = Join-Path $script:BaseDir 'チェックリスト.txt'
    if (Test-Path $cl) { Start-Process $cl }
    else { $lblStatus.Text = 'チェックリスト.txt が見つかりませんでした。' }
})
$btnClose.Add_Click({ $form.Close() })

[void]$form.ShowDialog()
}
