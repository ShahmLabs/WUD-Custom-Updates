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
import json
from datetime import datetime, timedelta, timezone
from pathlib import Path
import subprocess
import sys

root = Path(r'C:\Program Files\HomeLab\AWAC\Controller')
sys.path.insert(0, str(root))
from monitoring_production import read_protected

# The package pins this client with Window.py. One login serves the entire
# operation. Scope checks still precede every activation or pause.
CLIENT = r"""
const { io } = require('/app/node_modules/socket.io-client');
const socket = io('http://127.0.0.1:4301', {
    autoConnect: false, reconnection: false, timeout: 5000
});
async function rpc(event, ...args) {
    const login = event === 'login' || event === 'loginByToken';
    const result = await socket.timeout(login ? 25000 : 8000).emitWithAck(event, ...args);
    if (result?.ok !== true) throw Error(event);
    return result;
}

async function main() {
    const { auth, title, ids, mid, dates } = JSON.parse(require('fs').readFileSync(0, 'utf8'));
    await new Promise((resolve, reject) => {
        socket.once('connect', resolve);
        socket.once('connect_error', reject);
        socket.connect();
    });
    if (typeof auth.username === 'string') {
        await rpc('login', { username: auth.username, password: auth.password });
    } else {
        await rpc('loginByToken', auth.token);
    }

    async function verify(id) {
        const { maintenance } = await rpc('getMaintenance', id);
        const { monitors } = await rpc('getMonitorMaintenance', id);
        const { statusPages } = await rpc('getMaintenanceStatusPage', id);
        const actual = monitors.map(m => m.id).sort((a, b) => a - b);
        if (maintenance.title !== title || maintenance.strategy !== 'single' ||
            actual.length !== ids.length || actual.some((v, i) => v !== ids[i]) ||
            statusPages.length !== 0) throw Error('Unexpected maintenance scope');
    }

    if (mid) {
        await verify(mid);
        await rpc('pauseMaintenance', mid);
        if ((await rpc('getMaintenance', mid)).maintenance.active) throw Error('Still active');
        return;
    }
    const { maintenanceID: id } = await rpc('addMaintenance', {
        title, description: 'Verified WUD deployment', strategy: 'single', active: false,
        dateRange: dates, timeRange: [], timezoneOption: 'UTC'
    });
    if (!Number.isSafeInteger(id) || id <= 0) throw Error('Invalid maintenance ID');
    await rpc('addMonitorMaintenance', id, ids.map(id => ({ id })));
    await verify(id);
    try {
        await rpc('resumeMaintenance', id);
        if ((await rpc('getMaintenance', id)).maintenance.status !== 'under-maintenance') {
            throw Error('Maintenance did not start');
        }
    } catch (err) {
        await rpc('pauseMaintenance', id);
        throw err;
    }
    process.stdout.write(String(id));
}
main().catch(() => { process.exitCode = 1; }).finally(() => socket.disconnect());
"""

name = sys.argv[1]
title = 'WUD update - ' + name
policy = Path(sys.argv[3]) if len(sys.argv) == 4 else Path(__file__).with_name('media-kuma.json')
ids = json.loads(policy.read_text())[name]['Monitors']
mid = int(sys.argv[2])
if not ids or len(set(ids)) != len(ids) or any(type(i) is not int or i <= 0 for i in ids):
    raise ValueError('Invalid Kuma monitor mapping')
now = datetime.now(timezone.utc)
seconds = 1800 if len(sys.argv) == 4 else 600
dates = [(now + timedelta(seconds=s)).strftime('%Y-%m-%d %H:%M:%S') for s in (-15, seconds)]
auth = read_protected(root / 'state/credentials.dpapi')['kuma']
payload = dict(auth=auth, title=title, ids=sorted(ids), mid=mid, dates=dates)
result = subprocess.run(['docker.exe', '--context', 'desktop-linux', 'exec', '-i',
                         'local-uptime-kuma', 'node', '-e', CLIENT],
                        input=json.dumps(payload), text=True, capture_output=True, timeout=110)
if result.returncode:
    raise RuntimeError('Kuma scoped maintenance operation failed')
if not mid:
    print(int(result.stdout))
