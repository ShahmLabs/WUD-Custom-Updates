# WUD-Custom-Updates

Custom container update workflows for What’s Up Docker, including build checks, reconciliation and recovery.

Run coordinator commands from [updates](updates). Read [update-policy.json](updates/update-policy.json) and [Get-WUDUpdateStatus.ps1](updates/Get-WUDUpdateStatus.ps1) before using the production coordinator. Review local paths and recovery settings for your deployment.

The [CoreDNS](updates/BuildSources/coredns) and [RustDesk](updates/BuildSources/rustdesk) Docker build contexts need the matching `health-probe` binary from the [release ZIP](https://github.com/ShahmLabs/WUD-Custom-Updates/releases/latest). Generated upstream dashboard bundles are excluded. Upstream images retain their own licenses.

## Recovery and backup

[Registry recovery](Registry-Recovery) retries missed scans and reports completed scans to Kuma. Review the local paths, task schedule and Docker container names first. Keep DPAPI credentials, push URLs and runtime state outside Git. The launcher calls PowerShell 7 directly.

[SQLite automation](SQLite-Backup-Automation) includes the online backup, retention worker and installation checks. Run `pwsh -NoProfile -File ./SQLite-Backup-Automation/Test-WUD-SQLite-Deployment-Package.ps1` from the repository root to verify the public package. The installer defaults to Plan. Installation depends on local Docker, notification and scheduled task settings. Never copy another machine's deployment ownership marker.
