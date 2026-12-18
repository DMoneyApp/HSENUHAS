'use strict';
// V9.0.0: runs the browser-side PTW helpers in a sandbox and checks which buttons each person sees.
// The server (ptw_transition) remains the authority; this guards the UI from offering wrong actions.
const fs=require('fs'),path=require('path'),vm=require('vm'),assert=require('assert');
const app=fs.readFileSync(path.join(__dirname,'..','app.js'),'utf8');
const start=app.indexOf('  const PTW_FLOW=['),end=app.indexOf('  function ptwOpenDialog(',start);
assert(start>0&&end>start,'could not isolate PTW helpers');
const U={ops:'u-ops',mnt:'u-mnt',area:'u-area',hse:'u-hse',adm:'u-adm',other:'u-oth'};
const sb={state:{session:{user:{id:U.ops}},membership:{role:'supervisor'},records:[]},PERMIT_TYPES:[{value:'hot_work',label:'Hot Work Permit'}],fmtDateTime:x=>String(x||''),esc:x=>String(x??''),roleLabel:x=>x,icon:()=>'',recs:m=>sb.state.records.filter(r=>r.module===m)};
vm.createContext(sb);vm.runInContext(app.slice(start,end),sb);
const as=(id,role='supervisor')=>{sb.state.session.user.id=id;sb.state.membership.role=role};
const route={maintenance_approver_id:U.mnt,area_incharge_id:U.area,hse_engineer_id:U.hse,maintenance_approver_name:'M',area_incharge_name:'A',hse_engineer_name:'H'};
const P=(status,stage,extra={})=>({id:'p1',module:'permits',status,created_by:U.ops,location:'Rod Mill',data:{workflow_stage:stage,...route,...extra}});
const acts=r=>sb.ptwActionsFor(r).map(a=>a.action).sort().join(',');
const checks=[];const t=(label,fn)=>{try{fn();checks.push([label,true])}catch(e){checks.push([label+' :: '+e.message,false])}};
t('issuer sees submit/edit/cancel on draft',()=>{as(U.ops);assert.equal(acts(P('draft','Draft')),'cancel,edit,submit')});
t('maintenance sees nothing on a draft',()=>{as(U.mnt);assert.equal(acts(P('draft','Draft')),'')});
t('only the maintenance approver can approve the first step',()=>{const r=P('pending_approval','Awaiting Maintenance');as(U.mnt);assert.equal(acts(r),'approve,return');as(U.area);assert.equal(acts(r),'');as(U.hse);assert.equal(acts(r),'')});
t('area in-charge approves second step',()=>{const r=P('pending_approval','Awaiting Area In-charge');as(U.area);assert.equal(acts(r),'approve,return');as(U.mnt);assert.equal(acts(r),'')});
t('HSE engineer gives safety approval at third step',()=>{const r=P('pending_approval','Awaiting HSE');as(U.hse,'hse_engineer');assert.equal(acts(r),'approve,return')});
t('issuer can reassign or cancel a pending permit',()=>{as(U.ops);assert.equal(acts(P('pending_approval','Awaiting HSE')),'cancel,reassign')});
t('active permit: HSE can suspend/handover/close, issuer handover/close, outsider nothing',()=>{const r=P('approved','Active');as(U.hse,'hse_engineer');assert.equal(acts(r),'close,handover,suspend');as(U.ops);assert.equal(acts(r),'close,handover');as(U.other,'employee');assert.equal(acts(r),'')});
t('suspended permit: only HSE resumes',()=>{const r=P('suspended','Suspended');as(U.hse,'hse_engineer');assert(acts(r).includes('resume'));as(U.area);assert(!acts(r).includes('resume'))});
t('closed permit offers no actions',()=>{as(U.adm,'super_admin');assert.equal(acts(P('closed','Closed')),'')});
t('V8 "Authorised" label maps to Active; legacy receiver stage is flagged',()=>{assert.equal(sb.ptwStage({status:'approved',data:{workflow_stage:'Authorised'}}),'Active');assert.equal(sb.ptwStage({status:'pending_approval',data:{workflow_stage:'Awaiting receiver'}}),'Legacy approval')});
t('approval inbox lists only permits waiting for me',()=>{sb.state.records=[P('pending_approval','Awaiting Maintenance'),{...P('pending_approval','Awaiting HSE'),id:'p2'}];as(U.mnt);assert.deepEqual(sb.permitTasksForCurrentUser().map(r=>r.id),['p1']);as(U.hse);assert.deepEqual(sb.permitTasksForCurrentUser().map(r=>r.id),['p2']);as(U.ops);assert.equal(sb.permitTasksForCurrentUser().length,0)});
t('SIMOPS: overlapping permits at same location are detected',()=>{const now=Date.now(),iso=x=>new Date(x).toISOString();const a={id:'a',module:'permits',status:'approved',location:'Rod Mill',data:{valid_from:iso(now),valid_until:iso(now+4e6)}},b={id:'b',module:'permits',status:'pending_approval',location:'rod mill',data:{valid_from:iso(now+1e6),valid_until:iso(now+5e6)}},c={id:'c',module:'permits',status:'approved',location:'Upcast',data:{valid_from:iso(now),valid_until:iso(now+4e6)}};assert.deepEqual(sb.ptwConflicts(b,[a,b,c]).map(x=>x.id),['a'])});
let fails=0;for(const [l,ok] of checks){console.log(`${ok?'PASS':'FAIL'} - ${l}`);if(!ok)fails++}
console.log(`V9.0.0 PTW WORKFLOW RUNTIME: ${checks.length-fails}/${checks.length} passed`);process.exitCode=fails?1:0;
