"""Summary: Bounded Kuma maintenance for the one service about to stop.
Description: Create a temporary window for the configured monitors or verify its scope before pausing it.
Parameters: Service name, window ID (zero to create) and optional policy path.
Example: python -I -B Window.py <service> <verified-window-id> <policy-path>

Name: Window.py
Component: HomeLabVisualiser
Maintainer: HomeLab
Execution: Called by the V19 runner
Trigger: V19 dispatcher
Dependencies: Python 3 and the local dispatcher
Permissions: Deployment account with access to the protected service files
Inputs: Service name, window ID and policy
Outputs: Kuma maintenance result
Logging: V19 report and worker output
ExitCodes: Zero on success. Failures raise an exception or return a nonzero status.
SideEffects: Creates or closes a scoped maintenance window.
Recovery: Verify the recorded window ID and expiry in Kuma.
"""
import hashlib
import json
from datetime import datetime, timedelta, timezone
from pathlib import Path
import subprocess
import sys

root = Path(r'C:\Program Files\HomeLab\AWAC\Controller')
sys.path.insert(0, str(root))
from monitoring_production import read_protected

source = (root / 'state/whispersubs-monitor-v15/KumaRPC.js').read_bytes()
if hashlib.sha256(source).hexdigest() != '361bc4634bdf36d3cf17cbc69394716a859feec3b50fbb38855db65512cc1e81':
    raise RuntimeError('Kuma client changed')
auth = read_protected(root / 'state/credentials.dpapi')['kuma']


def rpc(event, *args):
    payload = json.dumps(dict(auth=auth, event=event, args=args))
    result = subprocess.run(['docker.exe', '--context', 'desktop-linux', 'exec', '-i',
                             'local-uptime-kuma', 'node', '-e', source.decode()],
                            input=payload, text=True, capture_output=True, timeout=25, check=True)
    return json.loads(result.stdout)


def check_scope():
    row = rpc('getMaintenance', mid)['maintenance']
    monitors = rpc('getMonitorMaintenance', mid)['monitors']
    if (row['title'] != title or row['strategy'] != 'single' or
            sorted(m['id'] for m in monitors) != sorted(ids) or
            rpc('getMaintenanceStatusPage', mid)['statusPages']):
        raise RuntimeError('Unexpected maintenance scope')
    return row


name = sys.argv[1]
title = 'WUD update - ' + name
policy = Path(sys.argv[3]) if len(sys.argv) == 4 else Path(__file__).with_name('media-kuma.json')
ids = json.loads(policy.read_text())[name]['Monitors']
mid = int(sys.argv[2])
if mid:
    check_scope()
    rpc('pauseMaintenance', mid)
    if rpc('getMaintenance', mid)['maintenance']['active']:
        raise RuntimeError('Kuma window still active')
else:
    now = datetime.now(timezone.utc)
    seconds = 1800 if len(sys.argv) == 4 else 600
    dates = [(now + timedelta(seconds=s)).strftime('%Y-%m-%d %H:%M:%S') for s in (-15, seconds)]
    mid = rpc('addMaintenance', dict(title=title, description='Verified WUD deployment',
              strategy='single', active=False, dateRange=dates, timeRange=[],
              timezoneOption='UTC'))['maintenanceID']
    rpc('addMonitorMaintenance', mid, [{'id': i} for i in ids])
    check_scope()
    rpc('resumeMaintenance', mid)
    if rpc('getMaintenance', mid)['maintenance']['status'] != 'under-maintenance':
        rpc('pauseMaintenance', mid)
        raise RuntimeError('Kuma window not active')
    print(mid)
