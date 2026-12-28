"""Read-only AWAC 104 deployment interlock. Run with WUD locks held."""
import hashlib,json,sqlite3,sys
from pathlib import Path
from contextlib import closing
ROOT=Path(r'C:\Program Files\HomeLab\AWAC\Controller')
DRAIN=Path(r'D:\Docker\Automation\Media-HEVC-Worker')
TX='8500d4e6-0400-4cb9-ae26-3117011b32f7'
JOURNAL='3BD327DD33C2E3B56A0D75651640B150C459BC8A6376DF0628926D708EB3CE19'
PLAN='18CD138D2DC61FBF897E3C71A90D7EC81BD1F959A20CAF7AD59D30C44D7E073A'
ACTIVE_PLAN='380DE60D20361BCA623D6A2978B28B9BD5A7D992ECEE43E66F20E395E32E871D'
PINS={
 'production_host.py':'B9475EC184D288573ADCF0FE5E8A4C866AEF21492D312954BE7367C79B730036',
 'boot_gate.py':'9D522B0D17C1B59871D392A0124C92CC24FC18C9D181FEA13078C58739935A2C',
 'wud_reservation.py':'C22EC7DDB9DD2026FB584ABC0D6A3CD5FA7AD7914AC60BBEDFAA92CE87CBA588',
 'win_pipe.py':'1A25C832A67CDE85A3BDB695281FB437BEFFA108569C9FEC7978F18DE94630E7',
}
def require(condition,message):
    if not condition: raise RuntimeError(message)
def digest(p):return hashlib.sha256(p.read_bytes()).hexdigest().upper()
def read(p):
    def pairs(seq):
        result={}
        for k,v in seq:
            require(k not in result,'Duplicate JSON key');result[k]=v
        return result
    return json.loads(p.read_text(encoding='utf-8-sig'),object_pairs_hook=pairs)
def exists(p):
    # Unlike Path.exists(), lstat propagates access and I/O errors.
    try:p.lstat();return True
    except FileNotFoundError:return False
def no_markers(root,drain):
    current=Path(r'D:\Services\HEVC\State')
    for p in (current/'MaintenanceDrain.request.json',current/'CoordinatorStop.request',drain/'maintenance-drain.request.json',drain/'coordinator-stop.request',root/'state'/'backend-rollback-requested.json'):
        require(not exists(p),'Active marker: '+p.name)
def query(path,sql):
    require(path.is_file(),'Missing database: '+path.name)
    with closing(sqlite3.connect(path.resolve().as_uri()+'?mode=ro',uri=True,timeout=2)) as db:
        db.execute('PRAGMA query_only=ON')
        return db.execute(sql).fetchall()
def check_status(response):
    require(isinstance(response,dict) and response.get('ok') is True,'AWAC status unavailable')
    s=response.get('result')
    require(isinstance(s,dict) and set(s)=={'mode','target','ready','fault'},'Unknown AWAC status schema')
    require(s['mode']=='normal' and s['target'] is None and s['ready'] is True and s['fault'] is False,'AWAC not in stable normal mode')
def check_database_state(state,tx):
    require(query(state/'wud-reservations.db','SELECT 1 FROM reservation LIMIT 1')==[],'AWAC WUD reservation active')
    if exists(state/'update.db'):
        require(query(state/'update.db','SELECT 1 FROM update_intent LIMIT 1')==[],'AWAC image update pending')
    rows=query(state/'controller.db','SELECT data FROM coordination WHERE id=1')
    require(len(rows)==1,'AWAC coordination state missing')
    s=json.loads(rows[0][0]);require(s['mode']=='normal' and s['target'] is None and s['snapshots']=={},'AWAC coordination transition active')
    for table in ('ownership','lease_intent'):
        require(query(state/'controller.db','SELECT 1 FROM '+table+' LIMIT 1')==[],'AWAC training lease or intent exists')
    p=state/('maintenance-'+tx+'.sqlite')
    require(query(p,'PRAGMA quick_check')==[('ok',)],'Maintenance database integrity failure')
    require(query(p,'SELECT tx,record FROM binding')==[(tx,4)],'Maintenance ownership binding drift')
    require(query(p,'SELECT singleton,tx,record,phase FROM ownership')==[(1,tx,4,'Released')],'Maintenance ownership not released')
def verify(root,drain,client):
    state=root/'state';no_markers(root,drain)
    for name,expected in PINS.items():require(digest(root/name)==expected,'AWAC runtime fingerprint drift: '+name)
    journal=state/'backend-transaction.json';plan=state/'activation-plan.json'
    require(digest(journal)==JOURNAL and digest(plan)==ACTIVE_PLAN,'AWAC terminal transaction or plan fingerprint drift')
    j=read(journal);require(j.get('phase')=='Deployed' and j.get('maintenanceTransaction')==TX and j.get('maintenanceRecord')==4 and j.get('planHash')==PLAN and j.get('controllerStarting') is True,'AWAC backend not accepted')
    require(read(state/'activation.json')=={'state':'Active','plan_sha256':ACTIVE_PLAN},'AWAC activation receipt drift')
    require(read(Path(read(plan)['docker_stage'])/'transaction.json').get('state')=='DeployedClosed','AWAC nested deployment unsettled')
    check_database_state(state,TX)
    check_status(client('AWAC-Production',{'action':'status'},timeout=5))
    check_database_state(state,TX)
    no_markers(root,drain)
    require(digest(journal)==JOURNAL and digest(plan)==ACTIVE_PLAN,'AWAC terminal state changed during check')
def main():
    # Import only the pinned protected pipe transport; no controller commands other than status.
    for name,expected in PINS.items():require(digest(ROOT/name)==expected,'AWAC runtime fingerprint drift: '+name)
    sys.path.insert(0,str(ROOT))
    from win_pipe import client
    verify(ROOT,DRAIN,client)
    print('PASS: AWAC 104 stable normal mode; terminal deployment and released ownership; no reservation or pending update.')
if __name__=='__main__':
    try:main()
    except Exception as e:
        print('BLOCKED: AWAC interlock: '+str(e),file=sys.stderr);sys.exit(1)
