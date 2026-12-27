"""Dashboard-only Nextcloud AIO transaction. AIO owns every child and database migration."""
from contextlib import contextmanager
import hashlib
import json
from pathlib import Path
import shutil
import time

from Manual import BLOCK, POLICY, ROOT, docker, healthy, inspect, monitors, require, window, write

MASTER = 'nextcloud-aio-mastercontainer'
RULE = POLICY[MASTER]
BACKUP = Path('D:/Services/Nextcloud/Backups')
DATA = '/mnt/docker-aio-config/data/'
BORG = 'nextcloud-aio-borgbackup'
CHILDREN = ['nextcloud-aio-' + n for n in
            ('database', 'redis', 'imaginary', 'collabora', 'nextcloud', 'notify-push', 'apache')]


def until(check, seconds, message):
    end = time.monotonic() + seconds
    while time.monotonic() < end:
        if check():
            return
        time.sleep(5)
    raise RuntimeError(message)


def running():
    return set(docker('ps', '--filter', 'name=^/nextcloud-aio-', '--format', '{{.Names}}').splitlines())


def status():
    state = json.loads(docker('exec', '--user', 'www-data', 'nextcloud-aio-nextcloud',
                              'php', 'occ', 'status', '--output=json'))
    require(state['installed'] and not state['maintenance'] and not state['needsDbUpgrade'], 'Nextcloud not ready')
    return state['version']


def preflight(old):
    require(old['Name'] == '/' + MASTER and healthy(old) and
            old['Config']['Image'] == RULE['repo'] + ':latest' and not old['HostConfig']['Privileged'],
            'Unexpected AIO master')
    mounts = {m['Destination']: (m.get('Name', m['Source']), m['RW']) for m in old['Mounts']}
    require(mounts == {'/mnt/docker-aio-config': ('nextcloud_aio_mastercontainer', True),
                       '/var/run/docker.sock': ('/run/host-services/docker.proxy.sock', False)}, 'AIO mounts changed')
    require(running() == set(CHILDREN + [MASTER]) and all(healthy(inspect(n)) for n in CHILDREN), 'AIO busy or unhealthy')
    docker('exec', MASTER, 'test', '!', '-e', DATA + 'daily_backup_running')
    docker('exec', MASTER, 'php', '-r',
           '$c=json_decode(file_get_contents("/mnt/docker-aio-config/data/configuration.json"),true);'
           'exit(($c["borg_backup_host_location"]??"")==="/run/desktop/mnt/host/d/Nextcloud/Backups"'
           '&& empty($c["borg_remote_repo"]) && empty($c["install_latest_major"])'
           '&& ($c["backup-mode"]??"")!=="restore" ? 0:1);')
    require(BACKUP.is_dir() and Path('D:/Nextcloud/Backups').resolve() == BACKUP
            and shutil.disk_usage(BACKUP).free > 30 * 1024**3, 'Backup location unavailable or low space')
    return status()


@contextmanager
def drain(request):
    # Use the upload watcher's existing scan-boundary handshake, never kill a worker.
    marker = Path('D:/Services/HEVC/State/MaintenanceDrain.request.json')
    receipt = Path('D:/Docker/Reports/PhotoPrism/Upload-Compression/maintenance-drain.receipt.json')
    data = json.dumps({'Owner': 'WUD-AIO', 'Request': request}).encode()
    with marker.open('xb') as f:
        f.write(data)

    def idle():
        if not receipt.exists():
            return False
        ack = json.loads(receipt.read_bytes())
        return ack['RequestSHA256'].lower() == hashlib.sha256(data).hexdigest() and ack['Boundary'] == 'ScanCompleted'

    try:
        until(idle, 360, 'Upload watcher did not acknowledge maintenance')
        yield
    finally:
        if marker.read_bytes() == data:
            marker.unlink()


def daily(flag, timeout):
    docker('exec', '-e', flag + '=1', MASTER, '/daily-backup.sh', timeout=timeout)


def archives():
    return set(docker('exec', MASTER, 'sh', '-ec',
                      'if test -f "$1"; then cat "$1"; fi', 'sh', DATA + 'backup_archives.list').splitlines())


def borg(check=False):
    previous = docker('ps', '-a', '--no-trunc', '--filter', 'name=^/' + BORG + '$', '--format', '{{.ID}}')
    daily('CHECK_BACKUP' if check else 'DAILY_BACKUP', 1200)
    job = inspect(BORG)
    require(job['Id'] != previous and 'BORG_MODE=' + ('check' if check else 'backup') in job['Config']['Env'],
            'No fresh Borg job')
    require(docker('wait', job['Id'], timeout=900) == '0', 'Borg job failed')
    return job['Id']


def backup():
    before = archives()
    created = borg()
    added = archives() - before
    require(len(added) == 1 and added != {''}, 'New archive not confirmed')
    checked = borg(True)
    require(added <= archives(), 'Verified archive unavailable')
    return dict(archive=added.pop(), backup=created, check=checked)


def upgrade(old, digest):
    try:
        daily('AUTOMATIC_UPDATES', 1200)
    except RuntimeError:
        # Replacing the master interrupts docker exec. Resume only on the approved new master.
        def replaced():
            if MASTER not in running() or 'nextcloud-aio-watchtower' in running():
                return False
            current = inspect(MASTER)
            return current['Id'] != old['Id'] and current['Image'] == digest and healthy(current)
        until(replaced, 240, 'Master replacement not verified')
        daily('AUTOMATIC_UPDATES', 1200)
    require(inspect(MASTER)['Image'] == digest, 'Master digest mismatch')


def ready():
    if not set(CHILDREN + [MASTER]) <= running():
        return False
    return all(healthy(inspect(n)) for n in CHILDREN + [MASTER])


def restore_links(links):
    for name, prior in links.items():
        row = inspect(name)
        nets = row['NetworkSettings']['Networks']
        if 'homelab-network' not in nets:
            require(name in CHILDREN and row['HostConfig']['NetworkMode'] == 'nextcloud-aio'
                    and row['Config']['Image'] == prior['image'] and healthy(row), 'Unexpected AIO member')
            aliases = ['--alias', name] if prior['alias'] else []
            docker('network', 'connect', *aliases, prior['network'], row['Id'])
            nets = inspect(name)['NetworkSettings']['Networks']
        require(nets['homelab-network']['NetworkID'] == prior['network'], 'Shared bridge changed')


def update(old, digest, request):
    before = preflight(old)
    require(old['Image'] != digest and docker('image', 'inspect', RULE['repo'] + '@' + digest,
            '--format', '{{.Id}} {{.Os}}/{{.Architecture}}') == digest + ' linux/amd64', 'Unexpected AIO image')
    ids = [*RULE['monitors'], 60, *range(62, 67), 69]
    monitors(ids)
    directory = ROOT / 'managed-receipts' / ('manual-' + request)
    directory.mkdir()
    receipt = directory / 'receipt.json'
    record = dict(Container=MASTER, Previous=old['Image'], Candidate=digest, VersionBefore=before)
    original = {}
    links = {}
    for name in CHILDREN:
        row = inspect(name)
        original[name] = row['Id']
        net = row['NetworkSettings']['Networks'].get('homelab-network')
        if net:
            require(net['Aliases'] in (None, [], [name]), 'Unexpected network alias')
            links[name] = dict(network=net['NetworkID'], alias=bool(net['Aliases']), image=row['Config']['Image'])

    def stage(value):
        record['Status'] = value
        write(receipt, record)

    stage('AwaitingIdle')
    write(directory / 'media-kuma.json', {MASTER: {'Monitors': ids}})
    with drain(request):
        require(inspect(MASTER)['Id'] == old['Id'] and all(inspect(n)['Id'] == cid for n, cid in original.items())
                and preflight(old) == before, 'AIO changed while draining')
        base = monitors(ids)
        mid = window(directory, MASTER)
        try:
            with BLOCK.open('x') as f:
                json.dump(dict(Container=MASTER, Receipt=str(directory), Status='TransactionInProgress'), f)
            stage('BackupInProgress')
            try:
                record['Backup'] = backup()
                require(docker('buildx', 'imagetools', 'inspect', RULE['repo'] + ':latest',
                               '--format', '{{.Manifest.Digest}}') == digest, 'Release changed during backup')
            except Exception as exc:
                record['Error'] = str(exc) if isinstance(exc, RuntimeError) else type(exc).__name__
                stage('BackupFailed')
                require(not running().intersection({BORG, 'nextcloud-aio-watchtower'}) and
                        all(inspect(n)['Id'] == cid for n, cid in original.items()), 'Recovery needs review')
                docker('exec', MASTER, 'test', '!', '-e', DATA + 'daily_backup_running')
                for cid in original.values():
                    if not json.loads(docker('inspect', cid))[0]['State']['Running']:
                        docker('start', cid)
                outcome = 'RollbackHealthy'
            else:
                stage('UpgradeInProgress')
                try:
                    upgrade(old, digest)
                except Exception:
                    stage('UpgradeNeedsReview')
                    raise
                outcome = 'Healthy'
            until(ready, 600, 'AIO service health timeout')
            restore_links(links)
            if outcome == 'Healthy':
                for name in CHILDREN:
                    row = inspect(name)
                    require(docker('image', 'inspect', row['Config']['Image'], '--format', '{{.Id}}') == row['Image'],
                            'AIO child does not match the downloaded image')
            record['VersionAfter'] = status()
            if record['VersionAfter'].split('.')[0] != before.split('.')[0]:
                stage('MajorVersionNeedsReview')
                raise RuntimeError('Major version changed. Verify the database and apps before releasing the hold.')
            stage('CheckingKuma')
        finally:
            window(directory, MASTER, mid)

    def refreshed():
        try:
            rows = monitors(ids)
            return all(rows[k] > base[k] for k in ids)
        except RuntimeError:
            return False
    until(refreshed, 900, 'Kuma did not recover')
    require(ready() and status() == record['VersionAfter'] and
            inspect(MASTER)['Image'] == (digest if outcome == 'Healthy' else old['Image']), 'Final AIO drift')
    require(json.loads(BLOCK.read_bytes())['Receipt'] == str(directory), 'Breaker ownership drift')
    stage(outcome)
    BLOCK.unlink()
    require(outcome == 'Healthy', 'Upgrade withheld, prior services recovered')
