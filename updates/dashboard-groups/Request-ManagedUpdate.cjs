'use strict';
const fs=require('node:fs'), crypto=require('node:crypto'), path=require('node:path');
const base='/managed-bridge';
async function main(){
 const c=JSON.parse(process.env.container_json||'null');
 if(!c||process.argv.length!==3||require('./Route.cjs').route(c)!==process.argv[2]||c.isSnoozed||c.isCoolingDown||c.watcher!=='local'||!c.updateAvailable||!/^[a-f0-9]{64}$/.test(c.id)) throw Error('Ineligible container');
 const kind=c.updateKind?.kind, remote=c.updateKind?.remoteValue;
 if(!['tag','digest'].includes(kind)||typeof remote!=='string'||!(kind==='tag'?/^[A-Za-z0-9_][A-Za-z0-9_.-]{0,127}$/:/^sha256:[a-f0-9]{64}$/).test(remote))throw Error('Invalid candidate metadata');
 const id=crypto.randomUUID().replaceAll('-','');
 const payload=JSON.stringify({schema:1,id,created:new Date().toISOString(),container:c.name,containerId:c.id,kind,remote});
 const key=fs.readFileSync(path.join(base,'key','secret')).toString().trim();if(!/^[a-f0-9]{64}$/.test(key))throw Error('Invalid bridge key');
 const mac=crypto.createHmac('sha256',Buffer.from(key,'hex')).update(payload).digest('hex');
 const dir=path.join(base,'requests'), temp=path.join(dir,id+'.tmp'), target=path.join(dir,id+'.wud');
 fs.writeFileSync(temp,JSON.stringify({payload,mac}),{flag:'wx',mode:0o600});fs.renameSync(temp,target);
 const result=path.join(base,'responses',id+'.wud'), until=Date.now()+3500000;
 while(Date.now()<until){if(fs.existsSync(result)){let r;try{r=JSON.parse(fs.readFileSync(result,'utf8'));}catch{throw Error('WUD_OUTCOME Unknown '+id+' InvalidResponse MalformedResponse');}if(!r||r.id!==id)throw Error('WUD_OUTCOME Unknown '+id+' InvalidResponse IdentityMismatch');if(r.status!=='Healthy'){const status=['Rejected','FailedOrUncertain'].includes(r.status)?r.status:'Unknown';const safe=v=>typeof v==='string'&&/^[A-Za-z0-9_]{1,80}$/.test(v)?v:'Unspecified';throw Error('WUD_OUTCOME '+status+' '+id+' '+safe(r.stage)+' '+safe(r.reasonCode));}console.log('Verified managed update '+id);return;}await new Promise(r=>setTimeout(r,1000));}
 throw Error('WUD_OUTCOME Unknown '+id+' ResponseTimeout ReconcileBeforeRetry');
}
main().catch(e=>{console.error(e.message);process.exitCode=1;});
