$ServerIP = $args[0]
Write-Output "Use $ServerIP"

# Git ref of JaneliaSciComp/workstation used to fetch the jpackage launcher source.
# It must match the version served by the site (Horta.zip). Change the default to
# master once the jpackage packaging is merged there.
$WorkstationRef = if ($args.Count -gt 1) { $args[1] } else { "upgrade-jdk" }
Write-Output "Use workstation ref $WorkstationRef"

[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12

add-type @"
    using System.Net;
    using System.Security.Cryptography.X509Certificates;
    public class TrustAllCertsPolicy : ICertificatePolicy {
        public bool CheckValidationResult(
            ServicePoint srvPoint, X509Certificate certificate,
            WebRequest request, int certificateProblem) {
            return true;
        }
    }
"@

[System.Net.ServicePointManager]::CertificatePolicy = New-Object TrustAllCertsPolicy

Write-Output "Download scoop"
Invoke-Expression (New-Object System.Net.WebClient).DownloadString("https://get.scoop.sh")
# enable powershell
Set-ExecutionPolicy unrestricted -s cu -f

Write-Output "Set environment"

Write-Output "Begin tool installation"
scoop install sudo
# install git
sudo scoop install git -g
sudo scoop bucket add java
sudo scoop install zulu21-jdk -g
$env:JAVA_HOME = "$env:SystemDrive\ProgramData\scoop\apps\zulu21-jdk\current"

$TmpDir = "$env:HOMEPATH\Downloads"

$ProgressPreference = "SilentlyContinue"
$AppFolderName = "Horta"
$AppIconName = "horta48"

Write-Output "Download certificate"
$certRes = Invoke-WebRequest `
   -Uri "https://$ServerIP/SCSW/cert.crt" `
   -OutFile $TmpDir\cert.crt
Write-Output "Downloaded cert: $certRes"

Write-Output "Install certificate"
sudo $env:JAVA_HOME\bin\keytool.exe -import `
    -noprompt `
    -alias mouse1selfcert -file $TmpDir\cert.crt `
    -keystore "$env:JAVA_HOME\lib\security\cacerts" `
    -keypass changeit -storepass changeit

# The site serves the NetBeans application layout (Horta.zip). The Windows
# application image is created below with jpackage, because jpackage can only
# build for the OS it runs on.
Write-Output "Download workstation application layout"
Invoke-WebRequest `
   -Uri https://$ServerIP/files/$AppFolderName.zip `
   -OutFile $TmpDir\$AppFolderName.zip
Write-Output "Downloaded $TmpDir\$AppFolderName.zip"

Write-Output "Download jpackage launcher source ($WorkstationRef)"
$LauncherClass = "org.janelia.workstation.application.NetBeansJPackageLauncher"
$LauncherSrcFile = "$TmpDir\NetBeansJPackageLauncher.java"
Invoke-WebRequest `
   -Uri "https://raw.githubusercontent.com/JaneliaSciComp/workstation/$WorkstationRef/modules/application_horta/src/main/java/org/janelia/workstation/application/NetBeansJPackageLauncher.java" `
   -OutFile $LauncherSrcFile

Write-Output "Download application icon"
$wsIconRes = Invoke-WebRequest `
   -Uri https://$ServerIP/files/$AppIconName.png `
   -OutFile $TmpDir\jws-icon.png
Write-Output "Downloaded application icon: $wsIconRes"

Write-Output "Download BLOSC Libraries"
$bloscRes = Invoke-WebRequest `
   -Uri "https://$ServerIP/SCSW/downloads/blosc.zip" `
   -OutFile $TmpDir\blosc.zip
Write-Output "Downloaded blosc libs result: $bloscRes"

$vc2010RedistDownloadLink = "https://download.microsoft.com/download/1/6/5/165255E7-1014-4D0A-B094-B6A430A6BFFC/vcredist_x64.exe"
$vc2010RedistPackage = "vc2010_redist.x64.exe"
$vc2010RedistInstallFlags = "/passive /norestart"

Write-Output "VS redist installer"
$vsRedistInstallerRes = Invoke-WebRequest `
   -Uri $vc2010RedistDownloadLink `
   -OutFile "$TmpDir\$vc2010RedistPackage"

# Run the VS redist installer
Write-Output "Install VS redist package"
Start-Process -Wait -FilePath "$TmpDir\$vc2010RedistPackage" -ArgumentList $vc2010RedistInstallFlags

# -------------------------------
# Build the Windows application image with jpackage
# -------------------------------
$AppsDir = "C:\apps"
$AppVersion = "10.0"
$MaxHeap = "-Xmx40960m"
New-Item -Path $AppsDir -ItemType Directory -Force | Out-Null
$WSInstallDir = "$AppsDir\$AppFolderName"

$BuildDir = "$TmpDir\horta-build"
if (Test-Path $BuildDir) { Remove-Item $BuildDir -Recurse -Force }
New-Item -Path "$BuildDir\classes", "$BuildDir\input", "$BuildDir\payload" -ItemType Directory -Force | Out-Null

Write-Output "Unpack application layout"
Expand-Archive -LiteralPath "$TmpDir\$AppFolderName.zip" -DestinationPath "$BuildDir\payload" -Force
$PayloadDir = Get-ChildItem "$BuildDir\payload" -Directory | Select-Object -First 1
if (-not $PayloadDir -or -not (Test-Path "$($PayloadDir.FullName)\platform")) {
    throw "Unexpected $AppFolderName.zip layout: no platform folder under $BuildDir\payload"
}

Write-Output "Compile launcher"
& "$env:JAVA_HOME\bin\javac.exe" -d "$BuildDir\classes" $LauncherSrcFile
if ($LASTEXITCODE -ne 0) { throw "javac failed for the launcher" }
& "$env:JAVA_HOME\bin\jar.exe" --create --file "$BuildDir\input\horta-launcher.jar" -C "$BuildDir\classes" .
if ($LASTEXITCODE -ne 0) { throw "jar failed for the launcher" }

# Same JVM options as the jpackage configuration in modules/application_horta/pom.xml
$JavaOptions = @(
    "-Dworkstation.brandingToken=$($PayloadDir.Name)",
    "-Dworkstation.clusterName=$AppFolderName",
    "-Dbranding.token=$($PayloadDir.Name)",
    "-Dapple.awt.brushMetalLook=false",
    "-XX:+UseParallelGC",
    "-Dhttp.maxConnections=20",
    "-Xms1024m",
    $MaxHeap,
    "-Dnetbeans.exception.alert.min.level=2000",
    "-Dnetbeans.exception.report.min.level=3000",
    "-Dplugin.manager.check.interval=10",
    "-Dplugin.manager.check.new.plugins=true",
    "-Dplugin.manager.check.updates=true",
    "--add-exports=java.desktop/sun.swing=ALL-UNNAMED",
    "--add-opens=java.base/java.lang=ALL-UNNAMED",
    "--add-opens=java.base/java.lang.reflect=ALL-UNNAMED",
    "--add-opens=java.base/java.net=ALL-UNNAMED",
    "--add-opens=java.base/java.nio=ALL-UNNAMED",
    "--add-opens=java.base/java.util=ALL-UNNAMED",
    "--add-opens=java.base/java.security=ALL-UNNAMED",
    "--add-opens=java.desktop/javax.swing=ALL-UNNAMED",
    "--add-opens=java.desktop/javax.swing.plaf.basic=ALL-UNNAMED",
    "--add-opens=java.desktop/java.awt=ALL-UNNAMED",
    "--add-opens=java.desktop/sun.awt=ALL-UNNAMED",
    "--add-opens=java.prefs/java.util.prefs=ALL-UNNAMED"
)

# The JDK is used as the runtime image, so the certificate imported above is part of the app.
$JPackageArgs = @(
    "--type", "app-image",
    "--name", $AppFolderName,
    "--app-version", $AppVersion,
    "--vendor", "Howard Hughes Medical Institute",
    "--dest", $AppsDir,
    "--input", "$BuildDir\input",
    "--main-jar", "horta-launcher.jar",
    "--main-class", $LauncherClass,
    "--runtime-image", $env:JAVA_HOME,
    "--app-content", $PayloadDir.FullName
)
foreach ($opt in $JavaOptions) { $JPackageArgs += @("--java-options", $opt) }

if (Test-Path $WSInstallDir) { Remove-Item $WSInstallDir -Recurse -Force }
Write-Output "Run jpackage"
& "$env:JAVA_HOME\bin\jpackage.exe" @JPackageArgs
if ($LASTEXITCODE -ne 0) { throw "jpackage failed (exit code $LASTEXITCODE)" }
if (-not (Test-Path "$WSInstallDir\$AppFolderName.exe")) { throw "jpackage did not create $WSInstallDir\$AppFolderName.exe" }
Write-Output "Created $WSInstallDir\$AppFolderName.exe"

# Copy the icon (used by createappimage.ps1)
Copy-Item $TmpDir\jws-icon.png $AppsDir -Force

# Unzip blosc
New-Item -Path "C:\apps" -Name "blosc" -ItemType "directory" -Force | Out-Null
Expand-Archive -LiteralPath "$TmpDir\blosc.zip" -DestinationPath "C:\apps\blosc" -Force
# Add blosc dlls location to the path
$env:Path += [IO.Path]::PathSeparator + "C:\apps\blosc"

$RunScriptContent = @"
# Give AppStream session time to finish initializing before DCV polling starts
Start-Sleep -Seconds 10

# Start DCV latency monitor in background
Start-Process -WindowStyle Hidden -FilePath "powershell.exe" -ArgumentList '-NoProfile -ExecutionPolicy Bypass -File C:\apps\monitorDcvLatency.ps1'

# Set API Gateway
`$ApiGateway = "$ServerIP"
`$WSInstallDir = "$WSInstallDir"

# get the appstream user
`$UserName = `$env:AppStream_UserName
`$WindowsUserName = `$env:USERNAME

Write-Debug "AppUser: `$UserName, WindowsUser: `$WindowsUserName"

`$DataDir = "C:\Users\`$WindowsUserName"

# The jpackage launcher does not take NetBeans -J options, so pass system properties to the JVM
`$JavaOpts = @("-Dapi.gateway=https://`$ApiGateway")
if (!`$UserName) {
    `$UserDir = `$DataDir
    `$JavaOpts += "-Duser.home=`$UserDir"
} else {
    `$UserDir = "`$DataDir\`$UserName"
    `$JavaOpts += "-Duser.home=`$UserDir"
    `$JavaOpts += "-Dconsole.serverLogin=`$UserName"
    `$JavaOpts += "-Dconsole.rememberPassword=true"
    `$JavaOpts += "-DSessionMgr.ShowReleaseNotes=false"
    `$JavaOpts += "-DLogin.Disabled=true"
}
`$env:JAVA_TOOL_OPTIONS = (`$JavaOpts | ForEach-Object { '"' + `$_ + '"' }) -join " "

Write-Output "UserDir: `$UserDir"

# Create user dir if needed
if (!(Get-Item -Path `$UserDir -ErrorAction Ignore)) {
    New-Item `$UserDir -ItemType Directory
}
# Add blosc dlls location to the path
`$env:Path += [IO.Path]::PathSeparator + `"C:\apps\blosc`"

Start-Process -Wait -FilePath "$WSInstallDir\$AppFolderName.exe"
"@

$RunScriptName = "C:\apps\runJaneliaWorkstation.ps1"
if(!(Get-Item -Path $RunScriptName -ErrorAction Ignore))
{
    New-Item $RunScriptName
}
Set-Content $RunScriptName "$RunScriptContent"


# -------------------------------
# DCV Latency Script (NEW)
# -------------------------------

$DcvLatencyContent = @"
# DCV Client Round Trip Latency Logger
`$SessionId = `$env:APPSTREAM_SESSION_ID
if (-not `$SessionId) { `$SessionId = "`$env:COMPUTERNAME-`$env:USERNAME" }

`$HomeDir = Join-Path `$env:USERPROFILE "My Files\Home Folder"
`$LogFile = Join-Path `$HomeDir "dcv_latency.log"
`$CounterPath = "\DCV Server\Round-Trip Time ms"

"`$(Get-Date -Format o) SESSION_START SessionId=`$SessionId" | Out-File -Append -Encoding UTF8 `$LogFile

while (`$true) {
    try {
        `$v = (Get-Counter `$CounterPath).CounterSamples[0].CookedValue
        "`$(Get-Date -Format o) RTT_MS=`$([math]::Round(`$v)) SessionId=`$SessionId" | Out-File -Append -Encoding UTF8 `$LogFile
    } catch {
        "`$(Get-Date -Format o) DCV_COUNTER_NOT_READY" | Out-File -Append -Encoding UTF8 `$LogFile
    }
    Start-Sleep -Seconds 10
}
"@

Set-Content "C:\apps\monitorDcvLatency.ps1" $DcvLatencyContent -Encoding UTF8
