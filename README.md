# WUD-Custom-Updates

Custom container update workflows for What’s Up Docker, including build checks, reconciliation and recovery.

Run ./updates/Stage.ps1 and use the returned directory for coordinator commands. This also stages the V19 package. Read [update-policy.json](updates/configuration/update-policy.json) and [Get-WUDUpdateStatus.ps1](updates/checks/Get-WUDUpdateStatus.ps1) before using the production coordinator. Review local paths and recovery settings for your deployment.

For an AWAC upgrade, run `./updates/V19-Automatic/Stage.ps1 -PairAwac` with PowerShell 7.5 on the deployment PC. This builds a separate candidate from the approved installation, replacing only the runner, readiness check and shared conflict rules. Review the AWAC file paths and SHA-256 values once in `readiness/WudConflicts.ps1`. The build verifies the installed manifest and every input, keeps the local database adapter and policy files, and writes a new manifest in the returned folder. It leaves production files and approval unchanged. Keep this folder local and install through the paired updater.

The [CoreDNS](updates/BuildSources/coredns) and [RustDesk](updates/BuildSources/rustdesk) Docker build contexts need the matching `health-probe` binary from the [release ZIP](https://github.com/ShahmLabs/WUD-Custom-Updates/releases/latest). Generated upstream dashboard bundles are excluded. Upstream images retain their own licenses.

## Recovery and backup

[Registry recovery](Registry-Recovery) retries missed scans and reports completed scans to Kuma. Review the local paths, task schedule and Docker container names first. Keep DPAPI credentials, push URLs and runtime state outside Git. The launcher calls PowerShell 7 directly.

[SQLite automation](SQLite-Backup-Automation) includes the online backup, retention worker and installation checks. Verify the package from the repository root using the commands below. The installer defaults to Plan. Installation depends on local Docker, notification and scheduled task settings. Never copy another machine's deployment ownership marker.

~~~powershell
$package = ./SQLite-Backup-Automation/Stage.ps1
& "$package/Test-WUD-SQLite-Deployment-Package.ps1"
~~~

The staging commands keep the original filenames and byte content for manifest checks. The public V19 sources exclude machine approvals and protected pins. Supply the approved installation inputs separately.
Set WUD_DOCKER_ROOT for the manual adapter if the Compose and Maintenance directories are outside D:/Docker.
