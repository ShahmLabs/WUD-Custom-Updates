# WUD-Custom-Updates

Custom container update workflows for What’s Up Docker, including build checks, reconciliation and recovery.

Read [update-policy.json](update-policy.json) and [Get-WUDUpdateStatus.ps1](Get-WUDUpdateStatus.ps1) before using the production coordinator. Review local paths and recovery settings for your deployment.

The [CoreDNS](BuildSources/coredns) and [RustDesk](BuildSources/rustdesk) Docker build contexts need the matching `health-probe` binary from the [release ZIP](https://github.com/ShahmLabs/WUD-Custom-Updates/releases/latest). Generated upstream dashboard bundles are excluded. Upstream images retain their own licenses.
