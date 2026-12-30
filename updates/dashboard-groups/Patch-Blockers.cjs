// Patch only the reviewed WUD container dialog bundle. Use WUD's existing notifications.
const fs = require('node:fs');
const { createHash } = require('node:crypto');

function blocker(error) {
    const code = /WUD_OUTCOME Rejected [a-f0-9]{32} Blocked ([A-Za-z0-9_]{1,80})\b/.exec(error)?.[1];
    if (!code) return '';
    const messages = {
        CoordinateEncoding: 'HEVC is encoding media used by this service.',
        CleanTorrents: 'HEVC is cleaning up torrents used by this service.',
        ConvertNextcloudMedia: 'Nextcloud media conversion is running.',
        MediaMaintenance: 'HEVC is maintaining shared media files.',
        AIWorkload: 'The model controller is busy or unavailable.',
        StorageMaintenance: 'Docker storage maintenance is running.',
        NetworkMaintenance: 'The shared Docker network is under maintenance.',
        WudMaintenance: 'A conflicting maintenance task is running.',
        IntegrityDrift: 'WUD deployment integrity failed. Check the deployment integrity report.',
        UpcomingMaintenance: 'A conflicting job is due before this update can finish. See the WUD report for the job and start time.',
        UpdateInProgress: 'Another update holds the deployment lock.',
        DeploymentBreaker: 'An earlier deployment needs review.',
        ContainerChanged: 'The container changed. Refresh before trying again.',
        ExpiredRequest: 'The request expired. Refresh before trying again.',
        ContainerUnhealthy: 'The current container is unhealthy.',
        RegistryRecovery: 'Registry recovery is running.',
        WorkerUnavailable: 'The update worker could not verify or start its package.'
    };
    return 'Update blocked. ' + (Object.hasOwn(messages, code) ? messages[code] : 'Check the WUD maintenance report.');
}

function patch(source) {
    if (createHash('sha256').update(source).digest('hex') !== '1f8d32b5d2023e79a931bdd74f8793cbcf14251a55b6b2c0131ae9efa0724f5c')
        throw Error('Unexpected WUD dashboard bundle');
    function once(from, to) {
        if (source.split(from).length !== 2) throw Error('WUD notification anchor changed');
        source = source.replace(from, () => to);
    }
    const message = '(' + blocker.toString() + ')';
    once('t?.emit("notify",m?(r?', 't?.emit("notify",' + message + '(a)|| (m?(r?');
    once('||"Unknown error"})`,"error")}finally{this.isUpdating',
         '||"Unknown error"})`),"error")}finally{this.isUpdating');
    once('emit("notify",`Trigger executed with error',
         'emit("notify",' + message + '(e.message)||`Trigger executed with error');
    return source;
}

if (require.main === module) {
    const [, , source, destination] = process.argv;
    fs.writeFileSync(destination, patch(fs.readFileSync(source, 'utf8')), {flag:'wx'});
}
module.exports = {blocker, patch};
